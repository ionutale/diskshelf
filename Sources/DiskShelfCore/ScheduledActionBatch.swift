import Foundation

public struct ScheduledActionBatchResult: Sendable {
    public var results: [ActionExecutionResult]
    public var skippedActionIDs: [Int64]

    public init(results: [ActionExecutionResult], skippedActionIDs: [Int64]) {
        self.results = results
        self.skippedActionIDs = skippedActionIDs
    }

    public var affectedVolumeIDs: [Int64] {
        var seen = Set<Int64>()
        var ordered: [Int64] = []
        for result in results {
            for volumeID in result.affectedVolumeIDs where seen.insert(volumeID).inserted {
                ordered.append(volumeID)
            }
        }
        return ordered
    }
}

/// Executes eligible pending scheduled actions sequentially in creation order.
/// Non-pending, conflicted, offline, not-due, or concurrently cancelled actions are skipped.
/// Each action is re-verified immediately before it runs; failures do not stop later actions.
public enum ScheduledActionBatchExecutor {
    public static func executeReady(
        store: LibraryStore,
        at date: Date? = nil,
        availabilityChecker: VolumeAvailabilityChecker = VolumeAvailabilityChecker(),
        backendFactory: @escaping ScheduledActionExecutor.BackendFactory
    ) async -> ScheduledActionBatchResult {
        let candidates: [ScheduledAction]
        do {
            candidates = try await store.pendingScheduledActions()
        } catch {
            return ScheduledActionBatchResult(results: [], skippedActionIDs: [])
        }

        var results: [ActionExecutionResult] = []
        var skipped: [Int64] = []
        for candidate in candidates {
            let current: ScheduledAction?
            do {
                current = try await store.scheduledAction(id: candidate.id)
            } catch {
                current = nil
            }
            guard let current, current.status == .pending else {
                skipped.append(candidate.id)
                continue
            }
            let turnDate = date ?? Date()
            if let notBefore = current.notBefore, turnDate < notBefore {
                skipped.append(candidate.id)
                continue
            }
            do {
                let result = try await ScheduledActionExecutor.execute(
                    actionID: current.id,
                    at: turnDate,
                    store: store,
                    availabilityChecker: availabilityChecker,
                    backendFactory: backendFactory
                )
                results.append(result)
            } catch {
                // Offline/not-due/cancelled between turns or other preflight rejection:
                // leave the action untouched and continue with later actions.
                skipped.append(current.id)
            }
        }
        return ScheduledActionBatchResult(results: results, skippedActionIDs: skipped)
    }
}
