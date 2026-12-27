import Foundation
import SQLite3

public actor LibraryStore {
    private let db: SQLiteDatabase

    private static let entryColumns = """
    e.id, e.snapshot_id, e.relative_path, e.parent_path, e.name, e.depth, e.entry_type, e.extension, e.kind, e.uti, e.mime_type, e.logical_size, e.physical_size, e.created_at, e.modified_at, e.accessed_at, e.deleted_at, e.permissions, e.uid, e.gid, e.owner, e.group_name, e.flags, e.symlink_target, e.file_id, e.is_tombstone
    """

    private static let volumeColumns = """
    id, uuid, kind, name, identity_key, endpoint, username, filesystem, capacity_bytes, created_at, updated_at, last_scanned_at, exclusions
    """

    private static let snapshotColumns = """
    id, volume_id, scanned_at, status, entry_count, file_count, folder_count, total_logical_bytes, total_physical_bytes, error_count, duration_seconds, volume_label, filesystem, capacity_bytes, free_bytes
    """

    public init(path: String) throws {
        let db = try SQLiteDatabase(path: path)
        try Schema.migrate(db)
        self.db = db
    }

    public init(url: URL) throws {
        try self.init(path: url.path)
    }

    public func close() {
        // Connection is closed when the actor is released.
    }

    // MARK: - Row decoding

    private static func date(_ value: Double) -> Date {
        Date(timeIntervalSince1970: value)
    }

    private func decodeVolume(_ stmt: SQLiteStatement, offset: Int32 = 0) throws -> Volume {
        let kindRaw = stmt.string(offset + 2) ?? ""
        guard let kind = VolumeKind(rawValue: kindRaw) else {
            throw DiskShelfError.invalidInput("Unknown volume kind \(kindRaw)")
        }
        return Volume(
            id: stmt.int64(offset + 0),
            uuid: stmt.string(offset + 1) ?? "",
            kind: kind,
            name: stmt.string(offset + 3) ?? "",
            identityKey: stmt.string(offset + 4) ?? "",
            endpoint: stmt.string(offset + 5) ?? "",
            username: stmt.string(offset + 6),
            filesystem: stmt.string(offset + 7),
            capacityBytes: stmt.optionalInt64(offset + 8),
            createdAt: Self.date(stmt.double(offset + 9)),
            updatedAt: Self.date(stmt.double(offset + 10)),
            lastScannedAt: stmt.optionalDouble(offset + 11).map(Self.date),
            exclusions: (stmt.string(offset + 12) ?? "").split(separator: "\n").map(String.init)
        )
    }

    private func decodeSnapshot(_ stmt: SQLiteStatement, offset: Int32 = 0) -> Snapshot {
        Snapshot(
            id: stmt.int64(offset + 0),
            volumeID: stmt.int64(offset + 1),
            scannedAt: Self.date(stmt.double(offset + 2)),
            status: stmt.string(offset + 3) ?? "complete",
            entryCount: stmt.int(offset + 4),
            fileCount: stmt.int(offset + 5),
            folderCount: stmt.int(offset + 6),
            totalLogicalBytes: stmt.int64(offset + 7),
            totalPhysicalBytes: stmt.int64(offset + 8),
            errorCount: stmt.int(offset + 9),
            durationSeconds: stmt.double(offset + 10),
            volumeLabel: stmt.string(offset + 11),
            filesystem: stmt.string(offset + 12),
            capacityBytes: stmt.optionalInt64(offset + 13),
            freeBytes: stmt.optionalInt64(offset + 14)
        )
    }

    private func decodeEntry(_ stmt: SQLiteStatement, offset: Int32 = 0) throws -> Entry {
        let typeRaw = stmt.string(offset + 6) ?? ""
        guard let entryType = EntryType(rawValue: typeRaw) else {
            throw DiskShelfError.invalidInput("Unknown entry type \(typeRaw)")
        }
        return Entry(
            id: stmt.int64(offset + 0),
            snapshotID: stmt.int64(offset + 1),
            relativePath: stmt.string(offset + 2) ?? "",
            parentPath: stmt.string(offset + 3),
            name: stmt.string(offset + 4) ?? "",
            depth: stmt.int(offset + 5),
            entryType: entryType,
            fileExtension: stmt.string(offset + 7),
            kind: stmt.string(offset + 8) ?? "File",
            uti: stmt.string(offset + 9),
            mimeType: stmt.string(offset + 10),
            logicalSize: stmt.int64(offset + 11),
            physicalSize: stmt.int64(offset + 12),
            createdAt: stmt.optionalDouble(offset + 13).map(Self.date),
            modifiedAt: stmt.optionalDouble(offset + 14).map(Self.date),
            accessedAt: stmt.optionalDouble(offset + 15).map(Self.date),
            deletedAt: stmt.optionalDouble(offset + 16).map(Self.date),
            permissions: stmt.optionalInt(offset + 17),
            uid: stmt.optionalInt(offset + 18),
            gid: stmt.optionalInt(offset + 19),
            owner: stmt.string(offset + 20),
            groupName: stmt.string(offset + 21),
            flags: EntryFlags(rawValue: stmt.int64(offset + 22)),
            symlinkTarget: stmt.string(offset + 23),
            fileID: stmt.optionalInt64(offset + 24).flatMap { $0 >= 0 ? UInt64($0) : nil },
            isTombstone: stmt.bool(offset + 25)
        )
    }

    private func decodeTag(_ stmt: SQLiteStatement, offset: Int32 = 0) -> Tag {
        Tag(
            id: stmt.int64(offset + 0),
            volumeID: stmt.int64(offset + 1),
            relativePath: stmt.string(offset + 2) ?? "",
            name: stmt.string(offset + 3) ?? "",
            color: stmt.string(offset + 4),
            createdAt: Self.date(stmt.double(offset + 5))
        )
    }

    // MARK: - Volumes

    @discardableResult
    public func insertVolume(_ volume: Volume) throws -> Volume {
        let stmt = try db.prepare("""
        INSERT INTO volumes (uuid, kind, name, identity_key, endpoint, username, filesystem, capacity_bytes, created_at, updated_at, last_scanned_at, exclusions)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        defer { stmt.finalize() }
        stmt.bind(1, volume.uuid)
        stmt.bind(2, volume.kind.rawValue)
        stmt.bind(3, volume.name)
        stmt.bind(4, volume.identityKey)
        stmt.bind(5, volume.endpoint)
        stmt.bind(6, volume.username)
        stmt.bind(7, volume.filesystem)
        stmt.bind(8, volume.capacityBytes)
        stmt.bind(9, volume.createdAt.timeIntervalSince1970)
        stmt.bind(10, volume.updatedAt.timeIntervalSince1970)
        stmt.bind(11, volume.lastScannedAt?.timeIntervalSince1970)
        stmt.bind(12, volume.exclusions.joined(separator: "\n"))
        try stmt.step()
        var inserted = volume
        inserted.id = db.lastInsertRowID
        return inserted
    }

    public func updateVolume(_ volume: Volume) throws {
        let stmt = try db.prepare("""
        UPDATE volumes SET kind = ?, name = ?, identity_key = ?, endpoint = ?, username = ?, filesystem = ?, capacity_bytes = ?, updated_at = ?, last_scanned_at = ?, exclusions = ?
        WHERE id = ?
        """)
        defer { stmt.finalize() }
        stmt.bind(1, volume.kind.rawValue)
        stmt.bind(2, volume.name)
        stmt.bind(3, volume.identityKey)
        stmt.bind(4, volume.endpoint)
        stmt.bind(5, volume.username)
        stmt.bind(6, volume.filesystem)
        stmt.bind(7, volume.capacityBytes)
        stmt.bind(8, volume.updatedAt.timeIntervalSince1970)
        stmt.bind(9, volume.lastScannedAt?.timeIntervalSince1970)
        stmt.bind(10, volume.exclusions.joined(separator: "\n"))
        stmt.bind(11, volume.id)
        try stmt.step()
    }

    public func updateVolumeLastScanned(volumeID: Int64, at date: Date) throws {
        let stmt = try db.prepare("UPDATE volumes SET last_scanned_at = ?, updated_at = ? WHERE id = ?")
        defer { stmt.finalize() }
        stmt.bind(1, date.timeIntervalSince1970)
        stmt.bind(2, date.timeIntervalSince1970)
        stmt.bind(3, volumeID)
        try stmt.step()
    }

    public func deleteVolume(id: Int64) throws {
        try db.transaction {
            let runningCount = try scheduledActionCount(volumeID: id, status: .running)
            guard runningCount == 0 else {
                throw DiskShelfError.invalidInput("Cannot delete a Volume while one of its scheduled actions is running.")
            }
            guard try scheduledActionCleanupPendingCount(volumeID: id) == 0 else {
                throw DiskShelfError.invalidInput("Cannot delete a Volume while a partial temporary copy is awaiting cleanup.")
            }
            let stmt = try db.prepare("DELETE FROM volumes WHERE id = ?")
            stmt.bind(1, id)
            try stmt.step()
            stmt.finalize()
        }
    }

    private func scheduledActionCleanupPendingCount(volumeID: Int64) throws -> Int {
        let stmt = try db.prepare("""
        SELECT COUNT(*) FROM scheduled_actions
        WHERE status = 'failed' AND working_temp_path IS NOT NULL AND working_temp_path != ''
          AND (source_volume_id = ? OR destination_volume_id = ?)
        """)
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        stmt.bind(2, volumeID)
        guard try stmt.step() else { return 0 }
        return stmt.int(0)
    }

    private func scheduledActionCount(volumeID: Int64, status: ScheduledActionStatus) throws -> Int {
        let stmt = try db.prepare("""
        SELECT COUNT(*) FROM scheduled_actions
        WHERE status = ? AND (source_volume_id = ? OR destination_volume_id = ?)
        """)
        defer { stmt.finalize() }
        stmt.bind(1, status.rawValue)
        stmt.bind(2, volumeID)
        stmt.bind(3, volumeID)
        guard try stmt.step() else { return 0 }
        return stmt.int(0)
    }

    public func volumeDeletionImpact(volumeID: Int64) throws -> VolumeDeletionImpact {
        let stmt = try db.prepare("""
        SELECT status, COUNT(*) FROM scheduled_actions
        WHERE source_volume_id = ? OR destination_volume_id = ?
        GROUP BY status
        """)
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        stmt.bind(2, volumeID)
        var impact = VolumeDeletionImpact()
        while try stmt.step() {
            let count = stmt.int(1)
            switch stmt.string(0) {
            case ScheduledActionStatus.pending.rawValue: impact.pendingCount = count
            case ScheduledActionStatus.conflict.rawValue: impact.conflictCount = count
            case ScheduledActionStatus.running.rawValue: impact.runningCount = count
            case ScheduledActionStatus.completed.rawValue,
                 ScheduledActionStatus.failed.rawValue,
                 ScheduledActionStatus.cancelled.rawValue:
                impact.finalCount += count
            default:
                break
            }
        }
        impact.cleanupPendingCount = try scheduledActionCleanupPendingCount(volumeID: volumeID)
        return impact
    }

    public func volume(id: Int64) throws -> Volume? {
        let stmt = try db.prepare("SELECT \(Self.volumeColumns) FROM volumes WHERE id = ?")
        defer { stmt.finalize() }
        stmt.bind(1, id)
        guard try stmt.step() else { return nil }
        return try decodeVolume(stmt)
    }

    public func volumes() throws -> [Volume] {
        let stmt = try db.prepare("SELECT \(Self.volumeColumns) FROM volumes ORDER BY name COLLATE NOCASE, id")
        defer { stmt.finalize() }
        var result: [Volume] = []
        while try stmt.step() {
            result.append(try decodeVolume(stmt))
        }
        return result
    }

    public func volumes(identityKey: String) throws -> [Volume] {
        let stmt = try db.prepare("SELECT \(Self.volumeColumns) FROM volumes WHERE identity_key = ? ORDER BY id")
        defer { stmt.finalize() }
        stmt.bind(1, identityKey)
        var result: [Volume] = []
        while try stmt.step() {
            result.append(try decodeVolume(stmt))
        }
        return result
    }

    // MARK: - Snapshots

    public func snapshots(volumeID: Int64) throws -> [Snapshot] {
        let stmt = try db.prepare("SELECT \(Self.snapshotColumns) FROM snapshots WHERE volume_id = ? ORDER BY scanned_at DESC, id DESC")
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        var result: [Snapshot] = []
        while try stmt.step() {
            result.append(decodeSnapshot(stmt))
        }
        return result
    }

    public func snapshot(id: Int64) throws -> Snapshot? {
        let stmt = try db.prepare("SELECT \(Self.snapshotColumns) FROM snapshots WHERE id = ?")
        defer { stmt.finalize() }
        stmt.bind(1, id)
        guard try stmt.step() else { return nil }
        return decodeSnapshot(stmt)
    }

    public func latestSnapshot(volumeID: Int64) throws -> Snapshot? {
        let stmt = try db.prepare("SELECT \(Self.snapshotColumns) FROM snapshots WHERE volume_id = ? ORDER BY scanned_at DESC, id DESC LIMIT 1")
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        guard try stmt.step() else { return nil }
        return decodeSnapshot(stmt)
    }

    public func deleteSnapshot(id: Int64) throws {
        let stmt = try db.prepare("DELETE FROM snapshots WHERE id = ?")
        defer { stmt.finalize() }
        stmt.bind(1, id)
        try stmt.step()
    }

    @discardableResult
    public func createSnapshot(
        volumeID: Int64,
        entries scannedEntries: [Entry],
        metadata: ScannedVolumeMetadata = ScannedVolumeMetadata(),
        errorCount: Int = 0,
        scannedAt: Date = Date(),
        durationSeconds: TimeInterval = 0
    ) throws -> Snapshot {
        let liveEntries = scannedEntries.map { entry -> Entry in
            var copy = entry
            copy.id = 0
            copy.snapshotID = 0
            copy.isTombstone = false
            copy.deletedAt = nil
            return copy
        }

        let previous = try latestSnapshot(volumeID: volumeID)
        let previousEntries: [Entry]
        if let previous {
            previousEntries = try entries(snapshotID: previous.id, rootPath: nil, includeTombstones: true)
        } else {
            previousEntries = []
        }

        let newPaths = Set(liveEntries.map(\.relativePath))
        var tombstoneByPath: [String: Entry] = [:]
        for previousEntry in previousEntries where !newPaths.contains(previousEntry.relativePath) {
            var tombstone = previousEntry
            tombstone.id = 0
            tombstone.snapshotID = 0
            if !previousEntry.isTombstone {
                tombstone.isTombstone = true
                tombstone.deletedAt = scannedAt
            }
            tombstoneByPath[previousEntry.relativePath] = tombstone
        }
        let tombstones = Array(tombstoneByPath.values).sorted { $0.relativePath < $1.relativePath }

        let fileCount = liveEntries.lazy.filter { $0.entryType == .file }.count
        let folderCount = liveEntries.lazy.filter { $0.entryType == .folder }.count
        let totalLogical = liveEntries.lazy.filter { $0.entryType != .folder }.reduce(Int64(0)) { $0 + $1.logicalSize }
        let totalPhysical = liveEntries.lazy.filter { $0.entryType != .folder }.reduce(Int64(0)) { $0 + $1.physicalSize }

        return try db.transaction {
            let insertSnapshot = try db.prepare("""
            INSERT INTO snapshots (volume_id, scanned_at, status, entry_count, file_count, folder_count, total_logical_bytes, total_physical_bytes, error_count, duration_seconds, volume_label, filesystem, capacity_bytes, free_bytes)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
            defer { insertSnapshot.finalize() }
            insertSnapshot.bind(1, volumeID)
            insertSnapshot.bind(2, scannedAt.timeIntervalSince1970)
            insertSnapshot.bind(3, "complete")
            insertSnapshot.bind(4, Int64(liveEntries.count))
            insertSnapshot.bind(5, Int64(fileCount))
            insertSnapshot.bind(6, Int64(folderCount))
            insertSnapshot.bind(7, totalLogical)
            insertSnapshot.bind(8, totalPhysical)
            insertSnapshot.bind(9, Int64(errorCount))
            insertSnapshot.bind(10, durationSeconds)
            insertSnapshot.bind(11, metadata.label)
            insertSnapshot.bind(12, metadata.filesystem)
            insertSnapshot.bind(13, metadata.capacityBytes)
            insertSnapshot.bind(14, metadata.freeBytes)
            try insertSnapshot.step()
            let snapshotID = db.lastInsertRowID

            let insertEntry = try db.prepare("""
            INSERT INTO entries (snapshot_id, relative_path, parent_path, name, depth, entry_type, extension, kind, uti, mime_type, logical_size, physical_size, created_at, modified_at, accessed_at, deleted_at, permissions, uid, gid, owner, group_name, flags, symlink_target, file_id, is_tombstone)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
            defer { insertEntry.finalize() }

            func insert(_ entry: Entry, snapshotID: Int64) throws {
                insertEntry.reset()
                insertEntry.bind(1, snapshotID)
                insertEntry.bind(2, entry.relativePath)
                insertEntry.bind(3, entry.parentPath)
                insertEntry.bind(4, entry.name)
                insertEntry.bind(5, Int64(entry.depth))
                insertEntry.bind(6, entry.entryType.rawValue)
                insertEntry.bind(7, entry.fileExtension)
                insertEntry.bind(8, entry.kind)
                insertEntry.bind(9, entry.uti)
                insertEntry.bind(10, entry.mimeType)
                insertEntry.bind(11, entry.logicalSize)
                insertEntry.bind(12, entry.physicalSize)
                insertEntry.bind(13, entry.createdAt?.timeIntervalSince1970)
                insertEntry.bind(14, entry.modifiedAt?.timeIntervalSince1970)
                insertEntry.bind(15, entry.accessedAt?.timeIntervalSince1970)
                insertEntry.bind(16, entry.deletedAt?.timeIntervalSince1970)
                insertEntry.bind(17, entry.permissions)
                insertEntry.bind(18, entry.uid)
                insertEntry.bind(19, entry.gid)
                insertEntry.bind(20, entry.owner)
                insertEntry.bind(21, entry.groupName)
                insertEntry.bind(22, entry.flags.rawValue)
                insertEntry.bind(23, entry.symlinkTarget)
                insertEntry.bind(24, entry.fileID)
                insertEntry.bind(25, entry.isTombstone)
                try insertEntry.step()
            }

            for entry in liveEntries {
                try insert(entry, snapshotID: snapshotID)
            }
            for tombstone in tombstones {
                try insert(tombstone, snapshotID: snapshotID)
            }

            let updateVolume = try db.prepare("""
            UPDATE volumes SET last_scanned_at = ?, updated_at = ?, filesystem = COALESCE(?, filesystem), capacity_bytes = COALESCE(?, capacity_bytes) WHERE id = ?
            """)
            defer { updateVolume.finalize() }
            updateVolume.bind(1, scannedAt.timeIntervalSince1970)
            updateVolume.bind(2, scannedAt.timeIntervalSince1970)
            updateVolume.bind(3, metadata.filesystem)
            updateVolume.bind(4, metadata.capacityBytes)
            updateVolume.bind(5, volumeID)
            try updateVolume.step()

            return Snapshot(
                id: snapshotID,
                volumeID: volumeID,
                scannedAt: scannedAt,
                status: "complete",
                entryCount: liveEntries.count,
                fileCount: fileCount,
                folderCount: folderCount,
                totalLogicalBytes: totalLogical,
                totalPhysicalBytes: totalPhysical,
                errorCount: errorCount,
                durationSeconds: durationSeconds,
                volumeLabel: metadata.label,
                filesystem: metadata.filesystem,
                capacityBytes: metadata.capacityBytes,
                freeBytes: metadata.freeBytes
            )
        }
    }

    // MARK: - Entries

    public func entry(snapshotID: Int64, relativePath: String) throws -> Entry? {
        let stmt = try db.prepare("SELECT \(Self.entryColumns) FROM entries e WHERE e.snapshot_id = ? AND e.relative_path = ?")
        defer { stmt.finalize() }
        stmt.bind(1, snapshotID)
        stmt.bind(2, relativePath)
        guard try stmt.step() else { return nil }
        return try decodeEntry(stmt)
    }

    public func children(
        snapshotID: Int64,
        parentPath: String,
        includeTombstones: Bool = false,
        sortKey: EntrySortKey = .name,
        ascending: Bool = true,
        limit: Int? = nil,
        offset: Int = 0
    ) throws -> [Entry] {
        var sql = "SELECT \(Self.entryColumns) FROM entries e WHERE e.snapshot_id = ? AND e.parent_path = ?"
        if !includeTombstones {
            sql += " AND e.is_tombstone = 0"
        }
        let direction = ascending ? "ASC" : "DESC"
        switch sortKey {
        case .name:
            sql += " ORDER BY dix_lower(e.name) \(direction), e.name \(direction)"
        case .kind:
            sql += " ORDER BY dix_lower(e.kind) \(direction), dix_lower(e.name) \(direction)"
        case .logicalSize:
            sql += " ORDER BY e.logical_size \(direction), dix_lower(e.name) ASC"
        case .physicalSize:
            sql += " ORDER BY e.physical_size \(direction), dix_lower(e.name) ASC"
        case .modifiedAt:
            sql += " ORDER BY (e.modified_at IS NULL) ASC, e.modified_at \(direction), dix_lower(e.name) ASC"
        case .createdAt:
            sql += " ORDER BY (e.created_at IS NULL) ASC, e.created_at \(direction), dix_lower(e.name) ASC"
        }
        var bindIndex: Int32 = 3
        if limit != nil {
            sql += " LIMIT ? OFFSET ?"
        }
        let stmt = try db.prepare(sql)
        defer { stmt.finalize() }
        stmt.bind(1, snapshotID)
        stmt.bind(2, parentPath)
        if let limit {
            stmt.bind(bindIndex, Int64(limit))
            bindIndex += 1
            stmt.bind(bindIndex, Int64(offset))
        }
        var result: [Entry] = []
        while try stmt.step() {
            result.append(try decodeEntry(stmt))
        }
        return result
    }

    public func childrenCount(snapshotID: Int64, parentPath: String, includeTombstones: Bool = false) throws -> Int {
        var sql = "SELECT COUNT(*) FROM entries WHERE snapshot_id = ? AND parent_path = ?"
        if !includeTombstones { sql += " AND is_tombstone = 0" }
        let stmt = try db.prepare(sql)
        defer { stmt.finalize() }
        stmt.bind(1, snapshotID)
        stmt.bind(2, parentPath)
        guard try stmt.step() else { return 0 }
        return stmt.int(0)
    }

    public func entries(snapshotID: Int64, rootPath: String? = nil, includeTombstones: Bool = true) throws -> [Entry] {
        var sql = "SELECT \(Self.entryColumns) FROM entries e WHERE e.snapshot_id = ?"
        if !includeTombstones { sql += " AND e.is_tombstone = 0" }
        if let rootPath, !rootPath.isEmpty {
            sql += " AND (e.relative_path = ? OR (e.relative_path >= ? AND e.relative_path < ?))"
        }
        sql += " ORDER BY e.relative_path COLLATE BINARY"
        let stmt = try db.prepare(sql)
        defer { stmt.finalize() }
        var index: Int32 = 2
        stmt.bind(1, snapshotID)
        if let rootPath, !rootPath.isEmpty {
            let prefix = rootPath + "/"
            let upper = rootPath + "0"
            stmt.bind(index, rootPath); index += 1
            stmt.bind(index, prefix); index += 1
            stmt.bind(index, upper)
        }
        var result: [Entry] = []
        while try stmt.step() {
            result.append(try decodeEntry(stmt))
        }
        return result
    }

    public func search(query: String, filter: SearchFilter = SearchFilter()) throws -> [SearchHit] {
        var sql = """
        SELECT \(Self.entryColumns), v.id, v.name, s.scanned_at
        FROM entries e
        JOIN snapshots s ON s.id = e.snapshot_id
        JOIN volumes v ON v.id = s.volume_id
        WHERE 1 = 1
        """
        var binds: [Any] = []

        switch filter.scope {
        case .snapshot(let snapshotID):
            sql += " AND e.snapshot_id = ?"
            binds.append(Int64(snapshotID))
        case .allSnapshots:
            break
        case .latestPerVolume:
            sql += """
             AND e.snapshot_id IN (
                SELECT s2.id FROM snapshots s2
                WHERE s2.id = (
                    SELECT s3.id FROM snapshots s3
                    WHERE s3.volume_id = s2.volume_id
                    ORDER BY s3.scanned_at DESC, s3.id DESC LIMIT 1
                )
             )
            """
        }

        if let volumeID = filter.volumeID {
            sql += " AND v.id = ?"
            binds.append(volumeID)
        }
        if !filter.includeTombstones {
            sql += " AND e.is_tombstone = 0"
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let lowered = trimmed.lowercased()
            sql += """
             AND (
                instr(dix_lower(e.name), ?) > 0
                OR instr(dix_lower(e.relative_path), ?) > 0
                OR instr(dix_lower(COALESCE(e.extension, '')), ?) > 0
                OR instr(dix_lower(e.kind), ?) > 0
                OR EXISTS (SELECT 1 FROM tags t WHERE t.volume_id = v.id AND t.relative_path = e.relative_path AND instr(dix_lower(t.name), ?) > 0)
                OR EXISTS (SELECT 1 FROM notes n WHERE n.volume_id = v.id AND n.relative_path = e.relative_path AND instr(dix_lower(n.body), ?) > 0)
             )
            """
            for _ in 0..<6 { binds.append(lowered) }
        }

        if let extensions = filter.extensions {
            let values = extensions.map { $0.lowercased() }.filter { !$0.isEmpty }
            if values.isEmpty {
                sql += " AND 0"
            } else {
                sql += " AND e.extension IN (\(placeholders(values.count)))"
                binds.append(contentsOf: values)
            }
        }
        if let kinds = filter.kinds {
            if kinds.isEmpty {
                sql += " AND 0"
            } else {
                sql += " AND e.kind IN (\(placeholders(kinds.count)))"
                binds.append(contentsOf: Array(kinds))
            }
        }
        if let minLogicalSize = filter.minLogicalSize {
            sql += " AND e.logical_size >= ?"
            binds.append(minLogicalSize)
        }
        if let maxLogicalSize = filter.maxLogicalSize {
            sql += " AND e.logical_size <= ?"
            binds.append(maxLogicalSize)
        }
        if let modifiedAfter = filter.modifiedAfter {
            sql += " AND e.modified_at IS NOT NULL AND e.modified_at >= ?"
            binds.append(modifiedAfter.timeIntervalSince1970)
        }
        if let modifiedBefore = filter.modifiedBefore {
            sql += " AND e.modified_at IS NOT NULL AND e.modified_at <= ?"
            binds.append(modifiedBefore.timeIntervalSince1970)
        }

        sql += " ORDER BY v.name COLLATE NOCASE ASC, s.scanned_at DESC, s.id DESC, e.relative_path COLLATE NOCASE ASC"
        if let limit = filter.limit {
            sql += " LIMIT ? OFFSET ?"
            binds.append(Int64(limit))
            binds.append(Int64(filter.offset))
        }

        let stmt = try db.prepare(sql)
        defer { stmt.finalize() }
        try bindSearchArguments(stmt, binds)
        var hits: [SearchHit] = []
        while try stmt.step() {
            let entry = try decodeEntry(stmt)
            let volumeID = stmt.int64(26)
            let volumeName = stmt.string(27) ?? ""
            let scannedAt = Self.date(stmt.double(28))
            let tags = try tags(volumeID: volumeID, relativePath: entry.relativePath)
            let note = try note(volumeID: volumeID, relativePath: entry.relativePath)?.body
            hits.append(SearchHit(
                entry: entry,
                volumeID: volumeID,
                volumeName: volumeName,
                snapshotID: entry.snapshotID,
                snapshotScannedAt: scannedAt,
                tags: tags,
                note: note
            ))
        }
        return hits
    }

    private func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    private func bindSearchArguments(_ stmt: SQLiteStatement, _ arguments: [Any]) throws {
        var index: Int32 = 1
        for argument in arguments {
            switch argument {
            case let value as Int64:
                stmt.bind(index, value)
            case let value as Int:
                stmt.bind(index, Int64(value))
            case let value as Double:
                stmt.bind(index, value)
            case let value as String:
                stmt.bind(index, value)
            default:
                throw DiskShelfError.invalidInput("Unsupported search argument \(argument)")
            }
            index += 1
        }
    }

    public func liveFileLocations(snapshotIDs: [Int64]) throws -> [EntryLocation] {
        guard !snapshotIDs.isEmpty else { return [] }
        let sql = """
        SELECT \(Self.entryColumns), v.id, v.uuid, v.kind, v.name, v.identity_key, v.endpoint, v.username, v.filesystem, v.capacity_bytes, v.created_at, v.updated_at, v.last_scanned_at, v.exclusions
        FROM entries e
        JOIN snapshots s ON s.id = e.snapshot_id
        JOIN volumes v ON v.id = s.volume_id
        WHERE e.snapshot_id IN (\(placeholders(snapshotIDs.count)))
          AND e.entry_type = 'file'
          AND e.is_tombstone = 0
          AND e.logical_size > 0
        ORDER BY v.id, e.relative_path, s.scanned_at DESC, s.id DESC
        """
        let stmt = try db.prepare(sql)
        defer { stmt.finalize() }
        var index: Int32 = 1
        for id in snapshotIDs {
            stmt.bind(index, id)
            index += 1
        }
        var result: [EntryLocation] = []
        while try stmt.step() {
            let entry = try decodeEntry(stmt)
            let volume = try decodeVolume(stmt, offset: 26)
            result.append(EntryLocation(entry: entry, volume: volume))
        }
        return result
    }

    // MARK: - Tags & notes

    public func tags(volumeID: Int64) throws -> [Tag] {
        let stmt = try db.prepare("SELECT id, volume_id, relative_path, name, color, created_at FROM tags WHERE volume_id = ? ORDER BY relative_path, dix_lower(name)")
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        var result: [Tag] = []
        while try stmt.step() {
            result.append(decodeTag(stmt))
        }
        return result
    }

    public func tags(volumeID: Int64, relativePath: String) throws -> [Tag] {
        let stmt = try db.prepare("SELECT id, volume_id, relative_path, name, color, created_at FROM tags WHERE volume_id = ? AND relative_path = ? ORDER BY dix_lower(name)")
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        stmt.bind(2, relativePath)
        var result: [Tag] = []
        while try stmt.step() {
            result.append(decodeTag(stmt))
        }
        return result
    }

    @discardableResult
    public func setTag(volumeID: Int64, relativePath: String, name: String, color: String? = nil) throws -> Tag {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DiskShelfError.invalidInput("Tag name cannot be empty") }
        let now = Date()
        let upsert = try db.prepare("""
        INSERT INTO tags (volume_id, relative_path, name, color, created_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(volume_id, relative_path, name) DO UPDATE SET color = excluded.color
        """)
        defer { upsert.finalize() }
        upsert.bind(1, volumeID)
        upsert.bind(2, relativePath)
        upsert.bind(3, trimmed)
        upsert.bind(4, color)
        upsert.bind(5, now.timeIntervalSince1970)
        try upsert.step()

        let fetch = try db.prepare("SELECT id, volume_id, relative_path, name, color, created_at FROM tags WHERE volume_id = ? AND relative_path = ? AND name = ?")
        defer { fetch.finalize() }
        fetch.bind(1, volumeID)
        fetch.bind(2, relativePath)
        fetch.bind(3, trimmed)
        guard try fetch.step() else { throw DiskShelfError.invalidInput("Unable to save tag") }
        return decodeTag(fetch)
    }

    public func deleteTag(id: Int64) throws {
        let stmt = try db.prepare("DELETE FROM tags WHERE id = ?")
        defer { stmt.finalize() }
        stmt.bind(1, id)
        try stmt.step()
    }

    public func note(volumeID: Int64, relativePath: String) throws -> Note? {
        let stmt = try db.prepare("SELECT volume_id, relative_path, body, updated_at FROM notes WHERE volume_id = ? AND relative_path = ?")
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        stmt.bind(2, relativePath)
        guard try stmt.step() else { return nil }
        return Note(
            volumeID: stmt.int64(0),
            relativePath: stmt.string(1) ?? "",
            body: stmt.string(2) ?? "",
            updatedAt: Self.date(stmt.double(3))
        )
    }

    public func notes(volumeID: Int64) throws -> [Note] {
        let stmt = try db.prepare("SELECT volume_id, relative_path, body, updated_at FROM notes WHERE volume_id = ? ORDER BY relative_path")
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        var result: [Note] = []
        while try stmt.step() {
            result.append(Note(
                volumeID: stmt.int64(0),
                relativePath: stmt.string(1) ?? "",
                body: stmt.string(2) ?? "",
                updatedAt: Self.date(stmt.double(3))
            ))
        }
        return result
    }

    @discardableResult
    public func setNote(volumeID: Int64, relativePath: String, body: String) throws -> Note? {
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let stmt = try db.prepare("DELETE FROM notes WHERE volume_id = ? AND relative_path = ?")
            defer { stmt.finalize() }
            stmt.bind(1, volumeID)
            stmt.bind(2, relativePath)
            try stmt.step()
            return nil
        }
        let now = Date()
        let stmt = try db.prepare("""
        INSERT INTO notes (volume_id, relative_path, body, updated_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(volume_id, relative_path) DO UPDATE SET body = excluded.body, updated_at = excluded.updated_at
        """)
        defer { stmt.finalize() }
        stmt.bind(1, volumeID)
        stmt.bind(2, relativePath)
        stmt.bind(3, body)
        stmt.bind(4, now.timeIntervalSince1970)
        try stmt.step()
        return Note(volumeID: volumeID, relativePath: relativePath, body: body, updatedAt: now)
    }

    public func annotations(volumeID: Int64) throws -> [String: EntryAnnotation] {
        var result: [String: EntryAnnotation] = [:]
        for tag in try tags(volumeID: volumeID) {
            result[tag.relativePath, default: EntryAnnotation()].tags.append(tag)
        }
        for note in try notes(volumeID: volumeID) {
            result[note.relativePath, default: EntryAnnotation()].note = note.body
        }
        return result
    }

    // MARK: - Hashes

    public func cachedHash(entryID: Int64) throws -> String? {
        let stmt = try db.prepare("SELECT digest FROM entry_hashes WHERE entry_id = ?")
        defer { stmt.finalize() }
        stmt.bind(1, entryID)
        guard try stmt.step() else { return nil }
        return stmt.string(0)
    }

    public func saveHash(entryID: Int64, digest: String, algorithm: String = "sha256") throws {
        let stmt = try db.prepare("""
        INSERT INTO entry_hashes (entry_id, algorithm, digest, computed_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(entry_id) DO UPDATE SET algorithm = excluded.algorithm, digest = excluded.digest, computed_at = excluded.computed_at
        """)
        defer { stmt.finalize() }
        stmt.bind(1, entryID)
        stmt.bind(2, algorithm)
        stmt.bind(3, digest)
        stmt.bind(4, Date().timeIntervalSince1970)
        try stmt.step()
    }

    public func hashes(for entryIDs: [Int64]) throws -> [Int64: String] {
        guard !entryIDs.isEmpty else { return [:] }
        var result: [Int64: String] = [:]
        var start = 0
        while start < entryIDs.count {
            let end = min(start + 500, entryIDs.count)
            let chunk = Array(entryIDs[start..<end])
            let sql = "SELECT entry_id, digest FROM entry_hashes WHERE entry_id IN (\(placeholders(chunk.count)))"
            let stmt = try db.prepare(sql)
            defer { stmt.finalize() }
            for (offset, id) in chunk.enumerated() {
                stmt.bind(Int32(offset + 1), id)
            }
            while try stmt.step() {
                result[stmt.int64(0)] = stmt.string(1)
            }
            start = end
        }
        return result
    }

    // MARK: - Diff

    public func diff(baseSnapshotID: Int64, candidateSnapshotID: Int64) throws -> SnapshotDiff {
        let baseEntries = try entries(snapshotID: baseSnapshotID, rootPath: nil, includeTombstones: true)
        let candidateEntries = try entries(snapshotID: candidateSnapshotID, rootPath: nil, includeTombstones: true)
        let allIDs = (baseEntries + candidateEntries).map(\.id)
        let hashMap = try hashes(for: allIDs)
        return DiffService.diff(
            baseEntries: baseEntries,
            candidateEntries: candidateEntries,
            hashes: hashMap,
            baseSnapshotID: baseSnapshotID,
            candidateSnapshotID: candidateSnapshotID
        )
    }

    // MARK: - Scheduled Actions

    private static let scheduledActionColumns = """
    id, kind, source_volume_id, source_relative_path, destination_volume_id, destination_relative_path, source_snapshot_id, source_snapshot_scanned_at, fingerprint_type, fingerprint_logical_size, fingerprint_physical_size, fingerprint_modified_at, fingerprint_file_id, fingerprint_symlink_target, fingerprint_name, created_at, not_before, status, approved_at, started_at, completed_at, resolved_destination_path, working_temp_path, error_message, result_message, override_conflict
    """

    private func decodeScheduledAction(_ stmt: SQLiteStatement, offset: Int32 = 0) throws -> ScheduledAction {
        let kindRaw = stmt.string(offset + 1) ?? ""
        guard let kind = ScheduledActionKind(rawValue: kindRaw) else {
            throw DiskShelfError.invalidInput("Unknown scheduled action kind \(kindRaw)")
        }
        let statusRaw = stmt.string(offset + 17) ?? ""
        guard let status = ScheduledActionStatus(rawValue: statusRaw) else {
            throw DiskShelfError.invalidInput("Unknown scheduled action status \(statusRaw)")
        }
        let typeRaw = stmt.string(offset + 8) ?? ""
        guard let entryType = EntryType(rawValue: typeRaw) else {
            throw DiskShelfError.invalidInput("Unknown fingerprint entry type \(typeRaw)")
        }
        let fingerprint = ActionFingerprint(
            entryType: entryType,
            logicalSize: stmt.int64(offset + 9),
            physicalSize: stmt.int64(offset + 10),
            modifiedAt: stmt.optionalDouble(offset + 11).map(Self.date),
            fileID: stmt.optionalInt64(offset + 12).flatMap { $0 >= 0 ? UInt64($0) : nil },
            symlinkTarget: stmt.string(offset + 13),
            name: stmt.string(offset + 14) ?? ""
        )
        return ScheduledAction(
            id: stmt.int64(offset + 0),
            kind: kind,
            sourceVolumeID: stmt.int64(offset + 2),
            sourceRelativePath: stmt.string(offset + 3) ?? "",
            destinationVolumeID: stmt.optionalInt64(offset + 4),
            destinationRelativePath: stmt.string(offset + 5),
            sourceSnapshotID: stmt.optionalInt64(offset + 6),
            sourceSnapshotScannedAt: stmt.optionalDouble(offset + 7).map(Self.date),
            fingerprint: fingerprint,
            createdAt: Self.date(stmt.double(offset + 15)),
            notBefore: stmt.optionalDouble(offset + 16).map(Self.date),
            status: status,
            approvedAt: stmt.optionalDouble(offset + 18).map(Self.date),
            startedAt: stmt.optionalDouble(offset + 19).map(Self.date),
            completedAt: stmt.optionalDouble(offset + 20).map(Self.date),
            resolvedDestinationPath: stmt.string(offset + 21),
            workingTempPath: stmt.string(offset + 22),
            errorMessage: stmt.string(offset + 23),
            resultMessage: stmt.string(offset + 24),
            didOverrideConflict: stmt.bool(offset + 25)
        )
    }

    @discardableResult
    public func insertScheduledAction(_ action: ScheduledAction) throws -> ScheduledAction {
        let stmt = try db.prepare("""
        INSERT INTO scheduled_actions (kind, source_volume_id, source_relative_path, destination_volume_id, destination_relative_path, source_snapshot_id, source_snapshot_scanned_at, fingerprint_type, fingerprint_logical_size, fingerprint_physical_size, fingerprint_modified_at, fingerprint_file_id, fingerprint_symlink_target, fingerprint_name, created_at, not_before, status, approved_at, started_at, completed_at, resolved_destination_path, working_temp_path, error_message, result_message, override_conflict)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        defer { stmt.finalize() }
        bindScheduledActionFields(action, to: stmt)
        try stmt.step()
        var inserted = action
        inserted.id = db.lastInsertRowID
        return inserted
    }

    private func bindScheduledActionFields(_ action: ScheduledAction, to stmt: SQLiteStatement) {
        stmt.bind(1, action.kind.rawValue)
        stmt.bind(2, action.sourceVolumeID)
        stmt.bind(3, action.sourceRelativePath)
        stmt.bind(4, action.destinationVolumeID)
        stmt.bind(5, action.destinationRelativePath)
        stmt.bind(6, action.sourceSnapshotID)
        stmt.bind(7, action.sourceSnapshotScannedAt?.timeIntervalSince1970)
        stmt.bind(8, action.fingerprint.entryType.rawValue)
        stmt.bind(9, action.fingerprint.logicalSize)
        stmt.bind(10, action.fingerprint.physicalSize)
        stmt.bind(11, action.fingerprint.modifiedAt?.timeIntervalSince1970)
        stmt.bind(12, action.fingerprint.fileID)
        stmt.bind(13, action.fingerprint.symlinkTarget)
        stmt.bind(14, action.fingerprint.name)
        stmt.bind(15, action.createdAt.timeIntervalSince1970)
        stmt.bind(16, action.notBefore?.timeIntervalSince1970)
        stmt.bind(17, action.status.rawValue)
        stmt.bind(18, action.approvedAt?.timeIntervalSince1970)
        stmt.bind(19, action.startedAt?.timeIntervalSince1970)
        stmt.bind(20, action.completedAt?.timeIntervalSince1970)
        stmt.bind(21, action.resolvedDestinationPath)
        stmt.bind(22, action.workingTempPath)
        stmt.bind(23, action.errorMessage)
        stmt.bind(24, action.resultMessage)
        stmt.bind(25, action.didOverrideConflict)
    }

    public func scheduledAction(id: Int64) throws -> ScheduledAction? {
        let stmt = try db.prepare("SELECT \(Self.scheduledActionColumns) FROM scheduled_actions WHERE id = ?")
        defer { stmt.finalize() }
        stmt.bind(1, id)
        guard try stmt.step() else { return nil }
        return try decodeScheduledAction(stmt)
    }

    public func scheduledActions() throws -> [ScheduledAction] {
        let stmt = try db.prepare("SELECT \(Self.scheduledActionColumns) FROM scheduled_actions ORDER BY created_at ASC, id ASC")
        defer { stmt.finalize() }
        var result: [ScheduledAction] = []
        while try stmt.step() {
            result.append(try decodeScheduledAction(stmt))
        }
        return result
    }

    public func pendingScheduledActions() throws -> [ScheduledAction] {
        let stmt = try db.prepare("SELECT \(Self.scheduledActionColumns) FROM scheduled_actions WHERE status IN ('pending', 'conflict') ORDER BY created_at ASC, id ASC")
        defer { stmt.finalize() }
        var result: [ScheduledAction] = []
        while try stmt.step() {
            result.append(try decodeScheduledAction(stmt))
        }
        return result
    }

    public func updateScheduledAction(_ action: ScheduledAction) throws {
        let stmt = try db.prepare("""
        UPDATE scheduled_actions SET kind = ?, source_volume_id = ?, source_relative_path = ?, destination_volume_id = ?, destination_relative_path = ?, source_snapshot_id = ?, source_snapshot_scanned_at = ?, fingerprint_type = ?, fingerprint_logical_size = ?, fingerprint_physical_size = ?, fingerprint_modified_at = ?, fingerprint_file_id = ?, fingerprint_symlink_target = ?, fingerprint_name = ?, created_at = ?, not_before = ?, status = ?, approved_at = ?, started_at = ?, completed_at = ?, resolved_destination_path = ?, working_temp_path = ?, error_message = ?, result_message = ?, override_conflict = ? WHERE id = ?
        """)
        defer { stmt.finalize() }
        bindScheduledActionFields(action, to: stmt)
        stmt.bind(26, action.id)
        try stmt.step()
        guard db.changes == 1 else {
            throw DiskShelfError.notFound("Scheduled action \(action.id)")
        }
    }

    /// Atomically claims a pending/conflict action for execution.
    /// Returns nil if another operation already changed or removed the row.
    public func claimScheduledAction(id: Int64, at date: Date = Date(), overrideConflict: Bool = false) throws -> ScheduledAction? {
        let stmt = try db.prepare("""
        UPDATE scheduled_actions
        SET status = 'running', approved_at = ?, started_at = ?, completed_at = NULL,
            error_message = NULL, result_message = NULL, override_conflict = ?
        WHERE id = ? AND status IN ('pending', 'conflict')
        """)
        defer { stmt.finalize() }
        stmt.bind(1, date.timeIntervalSince1970)
        stmt.bind(2, date.timeIntervalSince1970)
        stmt.bind(3, overrideConflict)
        stmt.bind(4, id)
        try stmt.step()
        guard db.changes == 1 else { return nil }
        return try scheduledAction(id: id)
    }

    /// Restores a claimed (`running`) action to its pre-claim state when preflight rejects it.
    @discardableResult
    public func restoreClaimedScheduledAction(_ previous: ScheduledAction) throws -> Bool {
        guard previous.status == .pending || previous.status == .conflict else { return false }
        let stmt = try db.prepare("""
        UPDATE scheduled_actions
        SET status = ?, approved_at = ?, started_at = ?, completed_at = ?, error_message = ?,
            result_message = ?, resolved_destination_path = ?, working_temp_path = ?, override_conflict = ?
        WHERE id = ? AND status = 'running'
        """)
        defer { stmt.finalize() }
        stmt.bind(1, previous.status.rawValue)
        stmt.bind(2, previous.approvedAt?.timeIntervalSince1970)
        stmt.bind(3, previous.startedAt?.timeIntervalSince1970)
        stmt.bind(4, previous.completedAt?.timeIntervalSince1970)
        stmt.bind(5, previous.errorMessage)
        stmt.bind(6, previous.resultMessage)
        stmt.bind(7, previous.resolvedDestinationPath)
        stmt.bind(8, previous.workingTempPath)
        stmt.bind(9, previous.didOverrideConflict)
        stmt.bind(10, previous.id)
        try stmt.step()
        return db.changes == 1
    }

    /// Updates a pending/conflict row during refresh without overwriting running/final/cancelled rows.
    @discardableResult
    public func updateActiveScheduledAction(_ action: ScheduledAction) throws -> Bool {
        let stmt = try db.prepare("""
        UPDATE scheduled_actions
        SET status = ?, error_message = ?, completed_at = ?
        WHERE id = ? AND status IN ('pending', 'conflict')
        """)
        defer { stmt.finalize() }
        stmt.bind(1, action.status.rawValue)
        stmt.bind(2, action.errorMessage)
        stmt.bind(3, action.completedAt?.timeIntervalSince1970)
        stmt.bind(4, action.id)
        try stmt.step()
        return db.changes == 1
    }

    /// Clears only the temporary cleanup path after a confirmed cleanup; preserves the failed history row.
    @discardableResult
    public func clearWorkingTempPath(id: Int64) throws -> Bool {
        let stmt = try db.prepare("""
        UPDATE scheduled_actions SET working_temp_path = NULL
        WHERE id = ? AND status = 'failed' AND working_temp_path IS NOT NULL
        """)
        defer { stmt.finalize() }
        stmt.bind(1, id)
        try stmt.step()
        return db.changes == 1
    }

    /// Marks actions left in `running` from a previous process as failed without auto-resuming.
    @discardableResult
    public func reconcileInterruptedScheduledActions(at date: Date = Date()) throws -> [ScheduledAction] {
        try db.transaction {
            let select = try db.prepare("SELECT \(Self.scheduledActionColumns) FROM scheduled_actions WHERE status = 'running' ORDER BY created_at ASC, id ASC")
            var interrupted: [ScheduledAction] = []
            while try select.step() {
                interrupted.append(try decodeScheduledAction(select))
            }
            select.finalize()
            var reconciled: [ScheduledAction] = []
            for var action in interrupted {
                action.status = .failed
                action.errorMessage = ScheduledActionRules.interruptedMessage
                action.resultMessage = nil
                action.completedAt = date
                let update = try db.prepare("""
                UPDATE scheduled_actions SET status = 'failed', error_message = ?, result_message = NULL, completed_at = ?
                WHERE id = ? AND status = 'running'
                """)
                update.bind(1, action.errorMessage)
                update.bind(2, date.timeIntervalSince1970)
                update.bind(3, action.id)
                try update.step()
                update.finalize()
                if db.changes == 1 {
                    reconciled.append(action)
                }
            }
            return reconciled
        }
    }

    public func finalScheduledActions() throws -> [ScheduledAction] {
        let stmt = try db.prepare("""
        SELECT \(Self.scheduledActionColumns) FROM scheduled_actions
        WHERE status IN ('completed', 'failed', 'cancelled')
        ORDER BY completed_at DESC, id DESC
        """)
        defer { stmt.finalize() }
        var result: [ScheduledAction] = []
        while try stmt.step() {
            result.append(try decodeScheduledAction(stmt))
        }
        return result
    }

    /// Deletes clearable final history rows; failed rows that still own a temporary cleanup path are retained.
    @discardableResult
    public func clearFinalScheduledActions() throws -> Int {
        let stmt = try db.prepare("""
        DELETE FROM scheduled_actions
        WHERE status IN ('completed', 'cancelled')
           OR (status = 'failed' AND (working_temp_path IS NULL OR working_temp_path = ''))
        """)
        defer { stmt.finalize() }
        try stmt.step()
        return db.changes
    }

    @discardableResult
    public func cancelScheduledAction(id: Int64, at date: Date = Date()) throws -> ScheduledAction? {
        let stmt = try db.prepare("""
        UPDATE scheduled_actions SET status = 'cancelled', completed_at = ?
        WHERE id = ? AND status IN ('pending', 'conflict')
        """)
        defer { stmt.finalize() }
        stmt.bind(1, date.timeIntervalSince1970)
        stmt.bind(2, id)
        try stmt.step()
        if db.changes == 1 {
            return try scheduledAction(id: id)
        }
        if try scheduledAction(id: id) == nil {
            return nil
        }
        throw DiskShelfError.invalidInput("Only pending or conflict actions can be cancelled")
    }

}
