import Foundation

public enum DiffService {
    public static func diff(
        baseEntries: [Entry],
        candidateEntries: [Entry],
        hashes: [Int64: String] = [:],
        baseSnapshotID: Int64,
        candidateSnapshotID: Int64
    ) -> SnapshotDiff {
        let baseLive = baseEntries.filter { !$0.isTombstone && $0.relativePath != "" }
        let candidateLive = candidateEntries.filter { !$0.isTombstone && $0.relativePath != "" }

        let baseByPath = Dictionary(uniqueKeysWithValues: baseLive.map { ($0.relativePath, $0) })
        let candidateByPath = Dictionary(uniqueKeysWithValues: candidateLive.map { ($0.relativePath, $0) })

        var results: [DiffEntry] = []
        var removals: [Entry] = []
        var additions: [Entry] = []

        for (path, baseEntry) in baseByPath {
            if let candidateEntry = candidateByPath[path] {
                let reasons = changeReasons(baseEntry, candidateEntry, hashes: hashes)
                if !reasons.isEmpty {
                    results.append(DiffEntry(
                        id: "changed:\(path)",
                        kind: .changed,
                        oldEntry: baseEntry,
                        newEntry: candidateEntry,
                        reasons: reasons
                    ))
                }
            } else {
                removals.append(baseEntry)
            }
        }

        for (path, candidateEntry) in candidateByPath where baseByPath[path] == nil {
            additions.append(candidateEntry)
        }

        removals.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        additions.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }

        var matchedAdditionIndices = Set<Int>()
        var remainingRemovals: [Entry] = []

        for removal in removals {
            if let index = additions.indices.first(where: { !matchedAdditionIndices.contains($0) && canBeSameFile(removal, additions[$0], hashes: hashes) }) {
                matchedAdditionIndices.insert(index)
                let addition = additions[index]
                var reasons: [String] = []
                if let oldID = removal.fileID, let newID = addition.fileID, oldID == newID, oldID != 0 {
                    reasons.append("fileID")
                }
                if let oldHash = hashes[removal.id], let newHash = hashes[addition.id], oldHash == newHash {
                    reasons.append("contentHash")
                }
                results.append(DiffEntry(
                    id: "moved:\(removal.relativePath)->\(addition.relativePath)",
                    kind: .moved,
                    oldEntry: removal,
                    newEntry: addition,
                    reasons: reasons
                ))
            } else {
                remainingRemovals.append(removal)
            }
        }

        for removal in remainingRemovals {
            results.append(DiffEntry(
                id: "removed:\(removal.relativePath)",
                kind: .removed,
                oldEntry: removal,
                newEntry: nil
            ))
        }

        for (index, addition) in additions.enumerated() where !matchedAdditionIndices.contains(index) {
            results.append(DiffEntry(
                id: "added:\(addition.relativePath)",
                kind: .added,
                oldEntry: nil,
                newEntry: addition
            ))
        }

        results.sort {
            let pathComparison = $0.displayPath.localizedStandardCompare($1.displayPath)
            if pathComparison != .orderedSame { return pathComparison == .orderedAscending }
            return $0.kind.rawValue < $1.kind.rawValue
        }

        return SnapshotDiff(baseSnapshotID: baseSnapshotID, candidateSnapshotID: candidateSnapshotID, entries: results)
    }

    private static func canBeSameFile(_ old: Entry, _ new: Entry, hashes: [Int64: String]) -> Bool {
        if let oldID = old.fileID, let newID = new.fileID, oldID == newID, oldID != 0 {
            return true
        }
        if let oldHash = hashes[old.id], let newHash = hashes[new.id], oldHash == newHash, old.logicalSize == new.logicalSize {
            return true
        }
        return false
    }

    private static func changeReasons(_ old: Entry, _ new: Entry, hashes: [Int64: String]) -> [String] {
        var reasons: [String] = []
        if old.entryType != new.entryType { reasons.append("type") }
        if old.kind != new.kind { reasons.append("kind") }
        if old.fileExtension != new.fileExtension { reasons.append("extension") }
        if old.logicalSize != new.logicalSize || old.physicalSize != new.physicalSize { reasons.append("size") }
        if old.modifiedAt != new.modifiedAt { reasons.append("modified") }
        if old.createdAt != new.createdAt { reasons.append("created") }
        if old.permissions != new.permissions { reasons.append("permissions") }
        if old.uid != new.uid || old.gid != new.gid { reasons.append("ownership") }
        if old.flags != new.flags { reasons.append("flags") }
        if old.symlinkTarget != new.symlinkTarget { reasons.append("symlinkTarget") }
        if let oldHash = hashes[old.id], let newHash = hashes[new.id], oldHash != newHash {
            reasons.append("content")
        }
        return reasons
    }
}
