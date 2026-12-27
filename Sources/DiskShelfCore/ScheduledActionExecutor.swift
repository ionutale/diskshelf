import Foundation

public struct ActionExecutionResult: Sendable {
    public var action: ScheduledAction
    public var affectedVolumeIDs: [Int64]

    public init(action: ScheduledAction, affectedVolumeIDs: [Int64]) {
        self.action = action
        self.affectedVolumeIDs = affectedVolumeIDs
    }
}

public enum ScheduledActionExecutor {
    public typealias BackendFactory = @Sendable (Volume) throws -> any FileOperationBackend

    public static func execute(
        actionID: Int64,
        overrideConflict: Bool = false,
        at date: Date = Date(),
        store: LibraryStore,
        availabilityChecker: VolumeAvailabilityChecker = VolumeAvailabilityChecker(),
        backendFactory: BackendFactory
    ) async throws -> ActionExecutionResult {
        guard let originalAction = try await store.scheduledAction(id: actionID) else {
            throw DiskShelfError.notFound("Scheduled action \(actionID)")
        }
        guard originalAction.status == .pending || originalAction.status == .conflict else {
            throw DiskShelfError.invalidInput("Only pending or conflict actions can be approved")
        }
        let effectiveOverride = overrideConflict && originalAction.status == .conflict
        if let notBefore = originalAction.notBefore, date < notBefore {
            let formatter = ISO8601DateFormatter()
            throw DiskShelfError.invalidInput("Action is not due until \(formatter.string(from: notBefore))")
        }

        // Claim atomically before any slow preflight or filesystem work. This prevents double
        // execution, lost cancellations, and Volume deletion while execution is in flight.
        guard var action = try await store.claimScheduledAction(
            id: actionID,
            at: date,
            overrideConflict: effectiveOverride
        ) else {
            throw DiskShelfError.invalidInput("Action is no longer pending or was cancelled")
        }

        var sourceVolume: Volume?
        var destinationVolume: Volume?
        var sourcePath = ""
        var destinationPath: String?
        var samePhysicalRoot = true

        do {
            guard let resolvedSourceVolume = try await store.volume(id: action.sourceVolumeID) else {
                throw DiskShelfError.notFound("Volume \(action.sourceVolumeID)")
            }
            sourceVolume = resolvedSourceVolume
            sourcePath = try ScheduledActionRules.validateRelativePath(action.sourceRelativePath)

            if action.kind == .move {
                guard let destinationVolumeID = action.destinationVolumeID,
                      let resolvedDestinationVolume = try await store.volume(id: destinationVolumeID) else {
                    throw DiskShelfError.notFound("Destination Volume \(action.destinationVolumeID ?? 0)")
                }
                guard let rawDestinationPath = action.destinationRelativePath else {
                    throw DiskShelfError.invalidInput("Move destination path is missing")
                }
                if resolvedDestinationVolume.id == resolvedSourceVolume.id {
                    destinationPath = try ScheduledActionRules.validateMove(
                        sourceRelativePath: sourcePath,
                        destinationRelativePath: rawDestinationPath
                    )
                } else {
                    destinationPath = try ScheduledActionRules.validateRelativePath(rawDestinationPath)
                }
                destinationVolume = resolvedDestinationVolume
            }

            if let destinationVolume,
               destinationVolume.id != resolvedSourceVolume.id,
               Self.isFTPKind(resolvedSourceVolume.kind),
               Self.isFTPKind(destinationVolume.kind),
               let destinationPath {
                try ScheduledActionRules.validateFTPVolumeOverlap(
                    sourceEndpoint: resolvedSourceVolume.endpoint,
                    sourceRelativePath: sourcePath,
                    destinationEndpoint: destinationVolume.endpoint,
                    destinationRelativePath: destinationPath,
                    sourceUsername: resolvedSourceVolume.username,
                    destinationUsername: destinationVolume.username
                )
            }
            guard Self.supportsScheduledActions(resolvedSourceVolume.kind) else {
                throw DiskShelfError.unsupported("Scheduled actions for \(resolvedSourceVolume.kind.displayName) Volumes are not available yet.")
            }
            if let destinationVolume {
                guard Self.supportsScheduledActions(destinationVolume.kind) else {
                    throw DiskShelfError.unsupported("Scheduled actions for \(destinationVolume.kind.displayName) Volumes are not available yet.")
                }
            }
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }

        guard let sourceVolume else {
            return try await fail(
                action: action,
                error: DiskShelfError.notFound("Source Volume missing"),
                affectedVolumeIDs: [],
                store: store
            )
        }

        let sourceAvailability = availabilityChecker.check(sourceVolume)
        guard sourceAvailability == .online else {
            _ = try? await store.restoreClaimedScheduledAction(originalAction)
            throw DiskShelfError.unavailable(
                "Source Volume “\(sourceVolume.name)” is offline — \(sourceAvailability.offlineReason ?? "unavailable")"
            )
        }
        var destinationAvailability: VolumeAvailability = sourceAvailability
        if let destinationVolume, destinationVolume.id != sourceVolume.id {
            destinationAvailability = availabilityChecker.check(destinationVolume)
            guard destinationAvailability == .online else {
                _ = try? await store.restoreClaimedScheduledAction(originalAction)
                throw DiskShelfError.unavailable(
                    "Destination Volume “\(destinationVolume.name)” is offline — \(destinationAvailability.offlineReason ?? "unavailable")"
                )
            }
        }

        // Resolve physical roots where possible and reject all destination-inside-source overlaps.
        do {
            samePhysicalRoot = destinationVolume == nil || destinationVolume?.id == sourceVolume.id
            if let destinationVolume, destinationVolume.id != sourceVolume.id {
                if Self.supportsLocalRootResolution(sourceVolume.kind),
                   Self.supportsLocalRootResolution(destinationVolume.kind) {
                    guard let sourceRoot = availabilityChecker.resolveLocalRoot(for: sourceVolume),
                          let destinationRoot = availabilityChecker.resolveLocalRoot(for: destinationVolume) else {
                        _ = try? await store.restoreClaimedScheduledAction(originalAction)
                        throw DiskShelfError.unavailable("Unable to resolve Volume physical roots.")
                    }
                    let sourcePhysicalRoot = sourceRoot.resolvingSymlinksInPath().standardizedFileURL.path
                    let destinationPhysicalRoot = destinationRoot.resolvingSymlinksInPath().standardizedFileURL.path
                    samePhysicalRoot = sourcePhysicalRoot == destinationPhysicalRoot
                    if samePhysicalRoot, let destinationPath {
                        _ = try ScheduledActionRules.validateMove(
                            sourceRelativePath: sourcePath,
                            destinationRelativePath: destinationPath
                        )
                    } else if let destinationPath {
                        let sourcePhysicalPath = ScheduledActionRules.canonicalizedPath(
                            URL(fileURLWithPath: sourcePhysicalRoot).appendingPathComponent(sourcePath).path
                        )
                        let destinationPhysicalPath = ScheduledActionRules.canonicalizedPath(
                            URL(fileURLWithPath: destinationPhysicalRoot).appendingPathComponent(destinationPath).path
                        )
                        if ScheduledActionRules.endpointPathIsInside(destinationPhysicalPath, of: sourcePhysicalPath) {
                            throw DiskShelfError.invalidInput("Destination overlaps the source tree.")
                        }
                    }
                } else if Self.isFTPKind(sourceVolume.kind), Self.isFTPKind(destinationVolume.kind) {
                    samePhysicalRoot = false
                    if let destinationPath {
                        try ScheduledActionRules.validateFTPVolumeOverlap(
                            sourceEndpoint: sourceVolume.endpoint,
                            sourceRelativePath: sourcePath,
                            destinationEndpoint: destinationVolume.endpoint,
                            destinationRelativePath: destinationPath,
                            sourceUsername: sourceVolume.username,
                            destinationUsername: destinationVolume.username
                        )
                    }
                } else if sourceVolume.kind == .smb, destinationVolume.kind == .smb {
                    samePhysicalRoot = Self.smbShareIdentity(sourceVolume) != nil
                        && Self.smbShareIdentity(sourceVolume) == Self.smbShareIdentity(destinationVolume)
                    if samePhysicalRoot, let destinationPath {
                        _ = try ScheduledActionRules.validateMove(
                            sourceRelativePath: sourcePath,
                            destinationRelativePath: destinationPath
                        )
                    } else {
                        samePhysicalRoot = false
                    }
                } else {
                    samePhysicalRoot = false
                }
            }
        } catch let error as DiskShelfError where error == .unavailable("Unable to resolve Volume physical roots.") {
            throw error
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }

        let sourceBackend: any FileOperationBackend
        do {
            sourceBackend = try backendFactory(sourceVolume)
        } catch {
            if Self.isUnavailable(error) {
                _ = try? await store.restoreClaimedScheduledAction(originalAction)
                throw error
            }
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }
        defer { sourceBackend.close() }

        var ownedDestinationBackend: (any FileOperationBackend)?
        let destinationBackend: any FileOperationBackend
        if let destinationVolume, !samePhysicalRoot {
            do {
                let created = try backendFactory(destinationVolume)
                ownedDestinationBackend = created
                destinationBackend = created
            } catch {
                if Self.isUnavailable(error) {
                    _ = try? await store.restoreClaimedScheduledAction(originalAction)
                    throw error
                }
                return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
            }
        } else {
            destinationBackend = sourceBackend
        }
        defer { ownedDestinationBackend?.close() }

        let liveSource: BackendMetadata?
        do {
            liveSource = try sourceBackend.metadata(at: sourcePath)
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }

        var destinationParentLive: BackendMetadata?
        if action.kind == .move, let destinationPath {
            let parent = ScheduledActionRules.parentFolder(of: destinationPath)
            do {
                destinationParentLive = try destinationBackend.metadata(at: parent)
            } catch {
                return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
            }
        }

        let evaluation = ScheduledActionEvaluator.evaluate(
            action: action,
            availability: sourceAvailability,
            live: liveSource,
            volumeKind: sourceVolume.kind,
            destinationAvailability: action.kind == .move ? destinationAvailability : nil,
            destinationParentLive: destinationParentLive,
            overrideConflict: effectiveOverride
        )
        if evaluation.action.status == .conflict {
            var conflict = evaluation.action
            conflict.status = .conflict
            conflict.approvedAt = originalAction.approvedAt
            conflict.startedAt = nil
            conflict.completedAt = nil
            conflict.didOverrideConflict = originalAction.didOverrideConflict
            try await store.updateScheduledAction(conflict)
            return ActionExecutionResult(action: conflict, affectedVolumeIDs: [])
        }

        action = evaluation.action
        action.status = .running
        action.approvedAt = date
        action.startedAt = date
        action.errorMessage = nil
        action.resultMessage = nil
        action.completedAt = nil
        action.didOverrideConflict = effectiveOverride

        // For a normal run the reference is the approved Snapshot fingerprint. For an explicit
        // conflict override, compare against the live metadata accepted at approval time so
        // changes made while copying or before deletion still abort safely.
        let referenceFingerprint: ActionFingerprint
        if effectiveOverride, let liveSource {
            referenceFingerprint = ActionFingerprint(metadata: liveSource)
        } else {
            referenceFingerprint = originalAction.fingerprint
        }

        switch action.kind {
        case .delete:
            do {
                try sourceBackend.delete(at: sourcePath)
                action.status = .completed
                action.completedAt = Date()
                action.resultMessage = "Permanently deleted"
                try await store.updateScheduledAction(action)
                return ActionExecutionResult(action: action, affectedVolumeIDs: [sourceVolume.id])
            } catch {
                return try await fail(action: action, error: error, affectedVolumeIDs: [sourceVolume.id], store: store)
            }

        case .move:
            let affectedVolumes = Self.affectedVolumeIDs(source: sourceVolume, destination: destinationVolume)
            guard let destinationPath else {
                return try await fail(
                    action: action,
                    error: DiskShelfError.invalidInput("Move destination is missing"),
                    affectedVolumeIDs: affectedVolumes,
                    store: store
                )
            }

            if samePhysicalRoot {
                do {
                    let resolved = try ScheduledActionRules.uniqueDestinationPath(for: destinationPath) { candidate in
                        try sourceBackend.metadata(at: candidate) != nil
                    }
                    try sourceBackend.rename(from: sourcePath, to: resolved)
                    action.resolvedDestinationPath = resolved
                    action.status = .completed
                    action.completedAt = Date()
                    action.resultMessage = Self.moveResultMessage(resolved: resolved, desired: destinationPath)
                    try await store.updateScheduledAction(action)
                    return ActionExecutionResult(action: action, affectedVolumeIDs: affectedVolumes)
                } catch {
                    return try await fail(action: action, error: error, affectedVolumeIDs: affectedVolumes, store: store)
                }
            }

            // Cross-Volume: copy + verify into a temporary destination path, finalize, then delete source.
            let tempPath = TransferEngine.temporaryPath(near: destinationPath)
            action.workingTempPath = tempPath
            try await store.updateScheduledAction(action)

            do {
                try TransferEngine.copyAndVerify(
                    sourcePath: sourcePath,
                    source: sourceBackend,
                    destinationPath: tempPath,
                    destination: destinationBackend
                )
            } catch {
                let cleaned = TransferEngine.cleanupPartial(destination: destinationBackend, at: tempPath)
                if cleaned {
                    action.workingTempPath = nil
                }
                return try await fail(action: action, error: error, affectedVolumeIDs: affectedVolumes, store: store)
            }

            // The source may have changed while copying. Abort and clean the temp tree if it no longer
            // matches the approved fingerprint so a cross-Volume move never deletes newer data.
            do {
                let currentSource = try sourceBackend.metadata(at: sourcePath)
                let recheck = ActionFingerprintVerifier.verify(
                    recorded: referenceFingerprint,
                    live: currentSource,
                    volumeKind: sourceVolume.kind
                )
                guard recheck.isMatch else {
                    throw DiskShelfError.fileOperation(
                        recheck.isMissing
                            ? "Source disappeared during copy; destination copy discarded."
                            : "Source changed during copy; destination copy discarded: \(recheck.reasons.joined(separator: "; "))"
                    )
                }
            } catch {
                let cleaned = TransferEngine.cleanupPartial(destination: destinationBackend, at: tempPath)
                if cleaned {
                    action.workingTempPath = nil
                }
                return try await fail(action: action, error: error, affectedVolumeIDs: affectedVolumes, store: store)
            }

            let resolved: String
            do {
                resolved = try ScheduledActionRules.uniqueDestinationPath(for: destinationPath) { candidate in
                    try destinationBackend.metadata(at: candidate) != nil
                }
                try destinationBackend.rename(from: tempPath, to: resolved)
            } catch {
                let cleaned = TransferEngine.cleanupPartial(destination: destinationBackend, at: tempPath)
                if cleaned {
                    action.workingTempPath = nil
                }
                let wrapped = DiskShelfError.fileOperation(
                    "Copied item could not be finalized at /\(destinationPath): \(error.localizedDescription)"
                )
                return try await fail(action: action, error: wrapped, affectedVolumeIDs: affectedVolumes, store: store)
            }

            action.resolvedDestinationPath = resolved
            action.workingTempPath = nil
            // Persist final destination before deleting source so crash recovery reports it.
            try await store.updateScheduledAction(action)

            // Re-verify immediately before deleting the source (after the persistence await).
            do {
                let currentSource = try sourceBackend.metadata(at: sourcePath)
                let recheck = ActionFingerprintVerifier.verify(
                    recorded: referenceFingerprint,
                    live: currentSource,
                    volumeKind: sourceVolume.kind
                )
                guard recheck.isMatch else {
                    throw DiskShelfError.fileOperation(
                        "Destination copied to /\(resolved), but the source changed before deletion; source was not deleted."
                    )
                }
            } catch {
                return try await fail(action: action, error: error, affectedVolumeIDs: affectedVolumes, store: store)
            }

            do {
                try sourceBackend.delete(at: sourcePath)
            } catch {
                let wrapped = DiskShelfError.fileOperation(
                    "Destination copied to /\(resolved), but deleting the source failed: \(error.localizedDescription)"
                )
                return try await fail(action: action, error: wrapped, affectedVolumeIDs: affectedVolumes, store: store)
            }

            action.status = .completed
            action.completedAt = Date()
            action.errorMessage = nil
            action.resultMessage = Self.moveResultMessage(resolved: resolved, desired: destinationPath)
            try await store.updateScheduledAction(action)
            return ActionExecutionResult(action: action, affectedVolumeIDs: affectedVolumes)
        }
    }

    private static func isUnavailable(_ error: Error) -> Bool {
        guard let dsError = error as? DiskShelfError else { return false }
        if case .unavailable = dsError { return true }
        return false
    }

    private static func supportsScheduledActions(_ kind: VolumeKind) -> Bool {
        kind == .folder || kind == .removable || kind == .smb || kind == .ftp || kind == .ftps
    }

    private static func isFTPKind(_ kind: VolumeKind) -> Bool {
        kind == .ftp || kind == .ftps
    }

    private static func smbShareIdentity(_ volume: Volume) -> String? {
        guard let target = SMBTarget.parseEndpoint(volume.endpoint) else { return nil }
        return "\(target.host.lowercased())/\(target.share.lowercased())"
    }

    private static func supportsLocalRootResolution(_ kind: VolumeKind) -> Bool {
        kind == .folder || kind == .removable
    }

    private static func moveResultMessage(resolved: String, desired: String) -> String {
        if resolved == desired {
            return "Moved to /\(resolved)"
        }
        return "Moved to /\(resolved) (auto-renamed to avoid overwriting an existing item)"
    }

    private static func affectedVolumeIDs(source: Volume, destination: Volume?) -> [Int64] {
        var ids = [source.id]
        if let destination, destination.id != source.id {
            ids.append(destination.id)
        }
        return ids
    }

    private static func fail(
        action: ScheduledAction,
        error: Error,
        affectedVolumeIDs: [Int64],
        store: LibraryStore
    ) async throws -> ActionExecutionResult {
        var failed = action
        failed.status = .failed
        failed.errorMessage = error.localizedDescription
        failed.completedAt = Date()
        try await store.updateScheduledAction(failed)
        return ActionExecutionResult(action: failed, affectedVolumeIDs: affectedVolumeIDs)
    }
}
