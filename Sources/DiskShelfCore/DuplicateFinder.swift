import Foundation

public enum DuplicateFinder {
    public static func find(
        snapshotIDs: [Int64],
        store: LibraryStore,
        hasher: any ContentHasher = LocalContentHasher(),
        progress: (@Sendable (_ processed: Int, _ total: Int) -> Void)? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) async throws -> DuplicateReport {
        let locations = try await store.liveFileLocations(snapshotIDs: snapshotIDs)
        // De-duplicate the same Volume + relative path across selected Snapshots.
        var seen = Set<String>()
        var unique: [EntryLocation] = []
        for location in locations {
            let key = "\(location.volume.id)|\(location.entry.relativePath)"
            if seen.insert(key).inserted {
                unique.append(location)
            }
        }

        let bySize = Dictionary(grouping: unique, by: { $0.entry.logicalSize })
        let candidates = bySize.values.filter { $0.count >= 2 }.flatMap { $0 }
        guard !candidates.isEmpty else {
            return DuplicateReport(
                scopeSnapshotIDs: snapshotIDs,
                groups: [],
                filesConsidered: unique.count,
                candidateFiles: 0,
                hashedFiles: 0
            )
        }

        let candidateIDs = candidates.map(\.entry.id)
        var hashCache = try await store.hashes(for: candidateIDs)
        var hashedFiles = 0
        var processed = 0
        var digestByLocation: [EntryLocation: String] = [:]

        for candidate in candidates {
            if isCancelled() { throw DiskShelfError.cancelled }
            defer {
                processed += 1
                progress?(processed, candidates.count)
            }
            var digest = hashCache[candidate.entry.id]
            if digest == nil {
                do {
                    digest = try await hasher.hash(entry: candidate.entry, volume: candidate.volume, isCancelled: isCancelled)
                } catch DiskShelfError.cancelled {
                    throw DiskShelfError.cancelled
                } catch {
                    digest = nil
                }
                if let digest {
                    try await store.saveHash(entryID: candidate.entry.id, digest: digest)
                    hashCache[candidate.entry.id] = digest
                    hashedFiles += 1
                }
            }
            if let digest {
                digestByLocation[candidate] = digest
            }
        }

        var groupsByKey: [String: [Entry]] = [:]
        var sizeAndDigest: [String: (size: Int64, digest: String)] = [:]
        for candidate in candidates {
            guard let digest = digestByLocation[candidate] else { continue }
            let key = "\(candidate.entry.logicalSize):\(digest)"
            groupsByKey[key, default: []].append(candidate.entry)
            sizeAndDigest[key] = (candidate.entry.logicalSize, digest)
        }

        let groups = groupsByKey.compactMap { key, entries -> DuplicateGroup? in
            guard entries.count > 1, let info = sizeAndDigest[key] else { return nil }
            let sortedEntries = entries.sorted {
                if $0.relativePath != $1.relativePath { return $0.relativePath < $1.relativePath }
                return $0.snapshotID < $1.snapshotID
            }
            return DuplicateGroup(id: key, logicalSize: info.size, digest: info.digest, entries: sortedEntries)
        }.sorted {
            if $0.reclaimableBytes != $1.reclaimableBytes { return $0.reclaimableBytes > $1.reclaimableBytes }
            return $0.id < $1.id
        }

        return DuplicateReport(
            scopeSnapshotIDs: snapshotIDs,
            groups: groups,
            filesConsidered: unique.count,
            candidateFiles: candidates.count,
            hashedFiles: hashedFiles
        )
    }

    public static func csvString(report: DuplicateReport) -> String {
        var lines = ["group_id,digest,logical_size,reclaimable_bytes,relative_path,snapshot_id"]
        for group in report.groups {
            for entry in group.entries {
                let fields = [
                    csvEscape(group.id),
                    csvEscape(group.digest),
                    String(group.logicalSize),
                    String(group.reclaimableBytes),
                    csvEscape(entry.relativePath),
                    String(entry.snapshotID)
                ]
                lines.append(fields.joined(separator: ","))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }
}
