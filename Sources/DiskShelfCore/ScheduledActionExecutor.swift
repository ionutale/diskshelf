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
        guard var action = try await store.scheduledAction(id: actionID) else {
            throw DiskShelfError.notFound("Scheduled action \(actionID)")
        }
        guard action.status == .pending || action.status == .conflict else {
            throw DiskShelfError.invalidInput("Only pending or conflict actions can be approved")
        }
        if let notBefore = action.notBefore, date < notBefore {
            let formatter = ISO8601DateFormatter()
            throw DiskShelfError.invalidInput("Action is not due until \(formatter.string(from: notBefore))")
        }
        guard let sourceVolume = try await store.volume(id: action.sourceVolumeID) else {
            throw DiskShelfError.notFound("Volume \(action.sourceVolumeID)")
        }
        let sourcePath = try ScheduledActionRules.validateRelativePath(action.sourceRelativePath)

        var destinationVolume: Volume?
        var destinationPath: String?
        if action.kind == .move {
            guard let destinationVolumeID = action.destinationVolumeID,
                  let resolvedDestinationVolume = try await store.volume(id: destinationVolumeID) else {
                throw DiskShelfError.notFound("Destination Volume \(action.destinationVolumeID ?? 0)")
            }
            guard let rawDestinationPath = action.destinationRelativePath else {
                throw DiskShelfError.invalidInput("Move destination path is missing")
            }
            if resolvedDestinationVolume.id == sourceVolume.id {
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
           destinationVolume.id != sourceVolume.id,
           Self.isFTPKind(sourceVolume.kind),
           Self.isFTPKind(destinationVolume.kind),
           let destinationPath {
            try ScheduledActionRules.validateFTPVolumeOverlap(
                sourceEndpoint: sourceVolume.endpoint,
                sourceRelativePath: sourcePath,
                destinationEndpoint: destinationVolume.endpoint,
                destinationRelativePath: destinationPath
            )
        }
        guard Self.supportsScheduledActions(sourceVolume.kind) else {
            throw DiskShelfError.unsupported("Scheduled actions for \(sourceVolume.kind.displayName) Volumes are not available yet.")
        }
        if let destinationVolume {
            guard Self.supportsScheduledActions(destinationVolume.kind) else {
                throw DiskShelfError.unsupported("Scheduled actions for \(destinationVolume.kind.displayName) Volumes are not available yet.")
            }
        }

        let sourceAvailability = availabilityChecker.check(sourceVolume)
        guard sourceAvailability == .online else {
            throw DiskShelfError.unavailable(
                "Source Volume “\(sourceVolume.name)” is offline — \(sourceAvailability.offlineReason ?? "unavailable")"
            )
        }
        var destinationAvailability: VolumeAvailability = sourceAvailability
        if let destinationVolume, destinationVolume.id != sourceVolume.id {
            destinationAvailability = availabilityChecker.check(destinationVolume)
            guard destinationAvailability == .online else {
                throw DiskShelfError.unavailable(
                    "Destination Volume “\(destinationVolume.name)” is offline — \(destinationAvailability.offlineReason ?? "unavailable")"
                )
            }
        }

        // Resolve physical roots for local/removable Move. Two cataloged Volumes pointing at the same
        // physical root behave as a same-Volume Move; a destination inside the source tree is rejected.
        // SMB Volumes are always distinct roots unless they are the same Volume record.
        var samePhysicalRoot = destinationVolume == nil || destinationVolume?.id == sourceVolume.id
        if let destinationVolume, destinationVolume.id != sourceVolume.id {
            if Self.supportsLocalRootResolution(sourceVolume.kind),
               Self.supportsLocalRootResolution(destinationVolume.kind) {
                guard let sourceRoot = availabilityChecker.resolveLocalRoot(for: sourceVolume),
                      let destinationRoot = availabilityChecker.resolveLocalRoot(for: destinationVolume) else {
                    throw DiskShelfError.unavailable("Unable to resolve Volume physical roots.")
                }
                let sourcePhysicalRoot = sourceRoot.resolvingSymlinksInPath().standardizedFileURL.path
                let destinationPhysicalRoot = destinationRoot.resolvingSymlinksInPath().standardizedFileURL.path
                samePhysicalRoot = sourcePhysicalRoot == destinationPhysicalRoot
                if !samePhysicalRoot, action.fingerprint.entryType == .folder, let destinationPath {
                    let sourcePhysicalPath = URL(fileURLWithPath: sourcePhysicalRoot)
                        .appendingPathComponent(sourcePath)
                        .resolvingSymlinksInPath()
                        .standardizedFileURL.path
                    let destinationPhysicalPath = URL(fileURLWithPath: destinationPhysicalRoot)
                        .appendingPathComponent(destinationPath)
                        .resolvingSymlinksInPath()
                        .standardizedFileURL.path
                    if ScheduledActionRules.endpointPathIsInside(destinationPhysicalPath, of: sourcePhysicalPath) {
                        throw DiskShelfError.invalidInput("Destination overlaps the source tree.")
                    }
                } else if samePhysicalRoot, let destinationPath {
                    // Two cataloged Volumes can resolve to the same physical root; apply same-Volume rules.
                    _ = try ScheduledActionRules.validateMove(
                        sourceRelativePath: sourcePath,
                        destinationRelativePath: destinationPath
                    )
                }
            } else {
                samePhysicalRoot = false
            }
        }

        let sourceBackend: any FileOperationBackend
        do {
            sourceBackend = try backendFactory(sourceVolume)
        } catch {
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
            overrideConflict: overrideConflict
        )
        if evaluation.action.status == .conflict {
            try await store.updateScheduledAction(evaluation.action)
            return ActionExecutionResult(action: evaluation.action, affectedVolumeIDs: [])
        }

        action = evaluation.action
        action.approvedAt = date
        action.startedAt = date
        action.status = .running
        action.errorMessage = nil
        action.resultMessage = nil
        action.completedAt = nil
        try await store.updateScheduledAction(action)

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

    private static func supportsScheduledActions(_ kind: VolumeKind) -> Bool {
        kind == .folder || kind == .removable || kind == .smb || kind == .ftp || kind == .ftps
    }

    private static func isFTPKind(_ kind: VolumeKind) -> Bool {
        kind == .ftp || kind == .ftps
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
