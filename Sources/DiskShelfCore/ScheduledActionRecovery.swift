import Foundation

/// Startup/recovery helpers for interrupted actions and partial cross-Volume temp trees.
public enum ScheduledActionRecovery {
    public static let temporaryPrefix = ".diskshelf-partial-"

    /// Only `.diskshelf-partial-*` entries validated inside a Volume root may be cleaned up.
    public static func isSafeTemporaryPath(_ relativePath: String) -> Bool {
        guard let validated = try? ScheduledActionRules.validateRelativePath(relativePath) else {
            return false
        }
        guard let last = validated.split(separator: "/").last.map(String.init) else {
            return false
        }
        return last.hasPrefix(temporaryPrefix) && last.count > temporaryPrefix.count
    }

    /// Attempts cleanup of `workingTempPath` for failed actions whose destination Volume is online.
    /// Remaining `workingTempPath` values are retained for later retries.
    /// Returns the action IDs whose temporary paths were cleaned.
    @discardableResult
    public static func cleanupTemporaryPaths(
        store: LibraryStore,
        availabilityChecker checkers: VolumeAvailabilityChecker = VolumeAvailabilityChecker(),
        backendFactory: ScheduledActionExecutor.BackendFactory
    ) async -> [Int64] {
        let actions: [ScheduledAction]
        do {
            actions = try await store.scheduledActions()
        } catch {
            return []
        }
        var cleaned: [Int64] = []
        for var action in actions where action.status == .failed {
            guard let tempPath = action.workingTempPath, !tempPath.isEmpty else { continue }
            guard isSafeTemporaryPath(tempPath) else { continue }
            let destinationVolumeID = action.destinationVolumeID ?? action.sourceVolumeID
            guard let volume = try? await store.volume(id: destinationVolumeID) else { continue }
            guard checkers.check(volume) == .online else { continue }
            let backend: any FileOperationBackend
            do {
                backend = try backendFactory(volume)
            } catch {
                continue
            }
            let cleanedUp = TransferEngine.cleanupPartial(destination: backend, at: tempPath)
            backend.close()
            guard cleanedUp else { continue }
            do {
                if try await store.clearWorkingTempPath(id: action.id) {
                    action.workingTempPath = nil
                    cleaned.append(action.id)
                }
            } catch {
                // Retain workingTempPath in the store if persisting cleanup failed.
            }
        }
        return cleaned
    }
}
