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
        guard action.kind == .delete else {
            throw DiskShelfError.unsupported("Move actions are not available yet.")
        }
        guard let volume = try await store.volume(id: action.sourceVolumeID) else {
            throw DiskShelfError.notFound("Volume \(action.sourceVolumeID)")
        }
        let normalizedPath = try ScheduledActionRules.validateRelativePath(action.sourceRelativePath)

        let sourceAvailability = availabilityChecker.check(volume)
        guard sourceAvailability == .online else {
            throw DiskShelfError.unavailable(
                "Source Volume “\(volume.name)” is offline — \(sourceAvailability.offlineReason ?? "unavailable")"
            )
        }

        let backend: any FileOperationBackend
        do {
            backend = try backendFactory(volume)
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }
        defer { backend.close() }

        let live: BackendMetadata?
        do {
            live = try backend.metadata(at: normalizedPath)
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [], store: store)
        }

        let verification = ActionFingerprintVerifier.verify(
            recorded: action.fingerprint,
            live: live,
            volumeKind: volume.kind
        )

        if verification.isMissing {
            action.status = .conflict
            action.errorMessage = ScheduledActionRules.missingSourceMessage
            action.completedAt = nil
            try await store.updateScheduledAction(action)
            return ActionExecutionResult(action: action, affectedVolumeIDs: [])
        }

        if !verification.isMatch && !overrideConflict {
            action.status = .conflict
            action.errorMessage = "Conflict: " + verification.reasons.joined(separator: "; ")
            action.completedAt = nil
            try await store.updateScheduledAction(action)
            return ActionExecutionResult(action: action, affectedVolumeIDs: [])
        }

        action.approvedAt = date
        action.startedAt = date
        action.status = .running
        action.errorMessage = nil
        action.resultMessage = nil
        action.completedAt = nil
        try await store.updateScheduledAction(action)

        do {
            try backend.delete(at: normalizedPath)
            action.status = .completed
            action.completedAt = Date()
            action.resultMessage = "Permanently deleted"
            try await store.updateScheduledAction(action)
            return ActionExecutionResult(action: action, affectedVolumeIDs: [volume.id])
        } catch {
            return try await fail(action: action, error: error, affectedVolumeIDs: [volume.id], store: store)
        }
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
