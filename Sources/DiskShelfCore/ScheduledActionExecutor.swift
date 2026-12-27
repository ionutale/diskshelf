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
            destinationPath = try ScheduledActionRules.validateMove(
                sourceRelativePath: sourcePath,
                destinationRelativePath: rawDestinationPath
            )
            guard resolvedDestinationVolume.id == sourceVolume.id else {
                throw DiskShelfError.unsupported("Cross-Volume Move is not available yet.")
            }
            destinationVolume = resolvedDestinationVolume
        }

        let sourceAvailability = availabilityChecker.check(sourceVolume)
        guard sourceAvailability == .online else {
            throw DiskShelfError.unavailable(
                "Source Volume “\(sourceVolume.name)” is offline — \(sourceAvailability.offlineReason ?? "unavailable")"
            )
        }
        var destinationAvailability: VolumeAvailability = .online
        if let destinationVolume, destinationVolume.id != sourceVolume.id {
            destinationAvailability = availabilityChecker.check(destinationVolume)
            guard destinationAvailability == .online else {
                throw DiskShelfError.unavailable(
                    "Destination Volume “\(destinationVolume.name)” is offline — \(destinationAvailability.offlineReason ?? "unavailable")"
                )
            }
        } else if destinationVolume != nil {
            destinationAvailability = sourceAvailability
        }

        let backend: any FileOperationBackend
        do {
            backend = try backendFactory(sourceVolume)
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }
        defer { backend.close() }

        let liveSource: BackendMetadata?
        do {
            liveSource = try backend.metadata(at: sourcePath)
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }

        var destinationParentLive: BackendMetadata?
        if action.kind == .move, let destinationPath {
            let parent = ScheduledActionRules.parentFolder(of: destinationPath)
            do {
                destinationParentLive = try backend.metadata(at: parent)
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
                try backend.delete(at: sourcePath)
                action.status = .completed
                action.completedAt = Date()
                action.resultMessage = "Permanently deleted"
                try await store.updateScheduledAction(action)
                return ActionExecutionResult(action: action, affectedVolumeIDs: [sourceVolume.id])
            } catch {
                return try await fail(action: action, error: error, affectedVolumeIDs: [sourceVolume.id], store: store)
            }

        case .move:
            let affectedVolumes = affectedVolumeIDs(source: sourceVolume, destination: destinationVolume)
            guard let destinationPath else {
                return try await fail(
                    action: action,
                    error: DiskShelfError.invalidInput("Move destination path is missing"),
                    affectedVolumeIDs: affectedVolumes,
                    store: store
                )
            }
            do {
                let resolved = try ScheduledActionRules.uniqueDestinationPath(for: destinationPath) { candidate in
                    try backend.metadata(at: candidate) != nil
                }
                try backend.rename(from: sourcePath, to: resolved)
                action.resolvedDestinationPath = resolved
                action.status = .completed
                action.completedAt = Date()
                if resolved == destinationPath {
                    action.resultMessage = "Moved to /\(resolved)"
                } else {
                    action.resultMessage = "Moved to /\(resolved) (auto-renamed to avoid overwriting an existing item)"
                }
                try await store.updateScheduledAction(action)
                return ActionExecutionResult(action: action, affectedVolumeIDs: affectedVolumes)
            } catch {
                return try await fail(action: action, error: error, affectedVolumeIDs: affectedVolumes, store: store)
            }
        }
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
