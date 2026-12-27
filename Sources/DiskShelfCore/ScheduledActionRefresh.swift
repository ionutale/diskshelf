import Foundation

public struct ScheduledActionRefreshOutcome: Sendable {
    public var availability: [Int64: VolumeAvailability]
    public var missingSourceIDs: Set<Int64>
    public var missingDestinationIDs: Set<Int64>
    public var changedActionIDs: [Int64]

    public init(
        availability: [Int64: VolumeAvailability],
        missingSourceIDs: Set<Int64>,
        missingDestinationIDs: Set<Int64>,
        changedActionIDs: [Int64]
    ) {
        self.availability = availability
        self.missingSourceIDs = missingSourceIDs
        self.missingDestinationIDs = missingDestinationIDs
        self.changedActionIDs = changedActionIDs
    }
}

/// Runs live metadata probes and availability checks off the main actor.
/// Updates only rows that are still pending/conflict and returns current flags.
public enum ScheduledActionRefreshService {
    public static func refresh(
        actions: [ScheduledAction],
        store: LibraryStore,
        checker: VolumeAvailabilityChecker,
        factory: VolumeBackendFactory,
        cachedAvailability: [Int64: VolumeAvailability]
    ) async -> ScheduledActionRefreshOutcome {
        var localChecked: [Int64: VolumeAvailability] = [:]
        var missingSource: Set<Int64> = []
        var missingDestination: Set<Int64> = []
        var changed: [Int64] = []

        func supports(_ kind: VolumeKind) -> Bool {
            kind == .folder || kind == .removable || kind == .smb || kind == .ftp || kind == .ftps
        }

        func availability(for volume: Volume) -> VolumeAvailability {
            if let cached = localChecked[volume.id] { return cached }
            let value: VolumeAvailability
            if (volume.kind == .smb || volume.kind == .ftp || volume.kind == .ftps),
               let existing = cachedAvailability[volume.id],
               existing != .checking {
                value = existing
            } else {
                value = checker.check(volume)
            }
            localChecked[volume.id] = value
            return value
        }

        for candidate in actions where candidate.status == .pending || candidate.status == .conflict {
            guard let action = try? await store.scheduledAction(id: candidate.id),
                  action.status == .pending || action.status == .conflict else {
                continue
            }
            guard let sourceVolume = try? await store.volume(id: action.sourceVolumeID),
                  supports(sourceVolume.kind) else {
                continue
            }

            var destinationVolume: Volume?
            if action.kind == .move {
                let destinationID = action.destinationVolumeID ?? action.sourceVolumeID
                if destinationID == sourceVolume.id {
                    destinationVolume = sourceVolume
                } else if let resolved = try? await store.volume(id: destinationID),
                          supports(resolved.kind) {
                    destinationVolume = resolved
                } else {
                    continue
                }
            }

            var sourceAvailability = availability(for: sourceVolume)
            var destinationAvailability: VolumeAvailability?
            if action.kind == .move {
                destinationAvailability = destinationVolume.map { availability(for: $0) }
            }

            guard let normalizedSource = try? ScheduledActionRules.validateRelativePath(action.sourceRelativePath) else {
                var revised = action
                revised.status = .conflict
                revised.errorMessage = ScheduledActionRules.missingSourceMessage
                revised.completedAt = nil
                if revised != action {
                    if (try? await store.updateActiveScheduledAction(revised)) == true {
                        changed.append(revised.id)
                        missingSource.insert(revised.id)
                    }
                } else {
                    missingSource.insert(action.id)
                }
                continue
            }

            let destinationPath = action.destinationRelativePath.flatMap { try? ScheduledActionRules.validateRelativePath($0) }
            var liveSource: BackendMetadata?
            var liveDestinationParent: BackendMetadata?

            if sourceAvailability == .online {
                do {
                    let sourceBackend = try factory.makeBackend(for: sourceVolume)
                    defer { sourceBackend.close() }
                    liveSource = try sourceBackend.metadata(at: normalizedSource)
                    if action.kind == .move,
                       let destinationVolume,
                       destinationVolume.id == sourceVolume.id,
                       destinationAvailability == .online,
                       let destinationPath {
                        let parent = ScheduledActionRules.parentFolder(of: destinationPath)
                        liveDestinationParent = try sourceBackend.metadata(at: parent)
                    }
                } catch {
                    sourceAvailability = .offline(reason: error.localizedDescription)
                    localChecked[sourceVolume.id] = sourceAvailability
                }
            }

            if action.kind == .move,
               sourceAvailability == .online,
               destinationAvailability == .online,
               let destinationVolume,
               destinationVolume.id != sourceVolume.id,
               let destinationPath {
                do {
                    let destinationBackend = try factory.makeBackend(for: destinationVolume)
                    defer { destinationBackend.close() }
                    let parent = ScheduledActionRules.parentFolder(of: destinationPath)
                    liveDestinationParent = try destinationBackend.metadata(at: parent)
                } catch {
                    destinationAvailability = .offline(reason: error.localizedDescription)
                    localChecked[destinationVolume.id] = destinationAvailability
                }
            }

            let evaluation = ScheduledActionEvaluator.evaluate(
                action: action,
                availability: sourceAvailability,
                live: liveSource,
                volumeKind: sourceVolume.kind,
                destinationAvailability: destinationAvailability,
                destinationParentLive: liveDestinationParent
            )

            if evaluation.action != action {
                guard (try? await store.updateActiveScheduledAction(evaluation.action)) == true else {
                    // The row changed concurrently (cancelled/running/final); do not report stale flags.
                    continue
                }
                changed.append(evaluation.action.id)
            }
            if evaluation.isMissingSource {
                missingSource.insert(action.id)
            }
            if evaluation.isMissingDestinationParent {
                missingDestination.insert(action.id)
            }
        }

        return ScheduledActionRefreshOutcome(
            availability: localChecked,
            missingSourceIDs: missingSource,
            missingDestinationIDs: missingDestination,
            changedActionIDs: changed
        )
    }
}
