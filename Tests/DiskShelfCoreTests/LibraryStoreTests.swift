import XCTest
@testable import DiskShelfCore

final class LibraryStoreTests: IsolatedTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sampleEntry(
        path: String,
        name: String,
        parent: String?,
        type: EntryType = .file,
        size: Int64 = 0,
        kind: String = "File",
        ext: String? = nil,
        modified: Date? = nil,
        fileID: UInt64? = nil,
        isTombstone: Bool = false,
        deletedAt: Date? = nil
    ) -> Entry {
        Entry(
            relativePath: path,
            parentPath: parent,
            name: name,
            depth: path.isEmpty ? 0 : path.split(separator: "/").count,
            entryType: type,
            fileExtension: ext,
            kind: kind,
            logicalSize: size,
            physicalSize: size == 0 ? 0 : max(4096, size),
            modifiedAt: modified,
            deletedAt: deletedAt,
            flags: [],
            fileID: fileID,
            isTombstone: isTombstone
        )
    }

    func testVolumeSnapshotTombstonesAndImmutability() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)

        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Test Volume",
            identityKey: "local:test:",
            endpoint: "/tmp/test"
        ))
        XCTAssertGreaterThan(volume.id, 0)

        let t1 = Date(timeIntervalSince1970: 1_000_000)
        let entries1 = [
            sampleEntry(path: "", name: "Test Volume", parent: nil, type: .folder, kind: "Folder"),
            sampleEntry(path: "a.txt", name: "a.txt", parent: "", size: 10, ext: "txt", modified: Date(timeIntervalSince1970: 100), fileID: 10),
            sampleEntry(path: "docs", name: "docs", parent: "", type: .folder, size: 20, kind: "Folder", fileID: 11),
            sampleEntry(path: "docs/b.pdf", name: "b.pdf", parent: "docs", size: 20, kind: "PDF document", ext: "pdf", modified: Date(timeIntervalSince1970: 200), fileID: 12)
        ]
        let snapshot1 = try await store.createSnapshot(volumeID: volume.id, entries: entries1, metadata: ScannedVolumeMetadata(label: "Test Volume", filesystem: "APFS", capacityBytes: 1000, freeBytes: 500), errorCount: 0, scannedAt: t1, durationSeconds: 1.5)
        XCTAssertEqual(snapshot1.entryCount, 4)
        XCTAssertEqual(snapshot1.fileCount, 2)
        XCTAssertEqual(snapshot1.folderCount, 2)
        XCTAssertEqual(snapshot1.totalLogicalBytes, 30)
        let latest1 = try await store.latestSnapshot(volumeID: volume.id)
        XCTAssertEqual(latest1?.id, snapshot1.id)

        let children = try await store.children(snapshotID: snapshot1.id, parentPath: "")
        XCTAssertEqual(children.map(\.name), ["a.txt", "docs"])
        let sortedBySize = try await store.children(snapshotID: snapshot1.id, parentPath: "", sortKey: .logicalSize, ascending: false)
        XCTAssertEqual(sortedBySize.map(\.name), ["docs", "a.txt"])

        let tag = try await store.setTag(volumeID: volume.id, relativePath: "a.txt", name: "important", color: "#ff0000")
        XCTAssertEqual(tag.name, "important")
        let note = try await store.setNote(volumeID: volume.id, relativePath: "a.txt", body: "remember this")
        XCTAssertEqual(note?.body, "remember this")

        // Second scan: a.txt changed, b.pdf deleted, docs folder still present, c.jpg added.
        let t2 = t1.addingTimeInterval(1000)
        let entries2 = [
            sampleEntry(path: "", name: "Test Volume", parent: nil, type: .folder, kind: "Folder"),
            sampleEntry(path: "a.txt", name: "a.txt", parent: "", size: 12, ext: "txt", modified: Date(timeIntervalSince1970: 1100), fileID: 10),
            sampleEntry(path: "docs", name: "docs", parent: "", type: .folder, size: 0, kind: "Folder", fileID: 11),
            sampleEntry(path: "c.jpg", name: "c.jpg", parent: "", size: 50, kind: "JPEG image", ext: "jpg", modified: Date(timeIntervalSince1970: 1200), fileID: 13)
        ]
        let snapshot2 = try await store.createSnapshot(volumeID: volume.id, entries: entries2, metadata: ScannedVolumeMetadata(label: "Test Volume", filesystem: "APFS"), scannedAt: t2)

        let tomb = try await store.entry(snapshotID: snapshot2.id, relativePath: "docs/b.pdf")
        XCTAssertEqual(tomb?.isTombstone, true)
        XCTAssertEqual(tomb?.deletedAt, t2)
        XCTAssertEqual(tomb?.logicalSize, 20)

        // Old snapshot remains unchanged.
        let oldB = try await store.entry(snapshotID: snapshot1.id, relativePath: "docs/b.pdf")
        XCTAssertEqual(oldB?.isTombstone, false)
        XCTAssertNil(oldB?.deletedAt)

        // Tags/notes survive the new snapshot and are shared by path.
        let tags2 = try await store.tags(volumeID: volume.id, relativePath: "a.txt")
        XCTAssertEqual(tags2.map(\.name), ["important"])
        let note2 = try await store.note(volumeID: volume.id, relativePath: "a.txt")
        XCTAssertEqual(note2?.body, "remember this")

        // Third scan: b.pdf reappears; tombstone is cleared and deletedAt gone.
        let entries3 = entries2 + [sampleEntry(path: "docs/b.pdf", name: "b.pdf", parent: "docs", size: 25, kind: "PDF document", ext: "pdf", fileID: 12)]
        let snapshot3 = try await store.createSnapshot(volumeID: volume.id, entries: entries3, scannedAt: t2.addingTimeInterval(1000))
        let reappeared = try await store.entry(snapshotID: snapshot3.id, relativePath: "docs/b.pdf")
        XCTAssertEqual(reappeared?.isTombstone, false)
        XCTAssertNil(reappeared?.deletedAt)
        XCTAssertEqual(reappeared?.logicalSize, 25)

        // Deleting snapshot2 keeps tags/notes; deleting volume cascades them.
        try await store.deleteSnapshot(id: snapshot2.id)
        let deletedSnapshot = try await store.snapshot(id: snapshot2.id)
        XCTAssertNil(deletedSnapshot)
        let tagsAfterDelete = try await store.tags(volumeID: volume.id, relativePath: "a.txt")
        XCTAssertEqual(tagsAfterDelete.count, 1)
        let noteAfterDelete = try await store.note(volumeID: volume.id, relativePath: "a.txt")
        XCTAssertEqual(noteAfterDelete?.body, "remember this")

        try await store.deleteVolume(id: volume.id)
        let remainingTags = try await store.tags(volumeID: volume.id)
        let remainingNotes = try await store.notes(volumeID: volume.id)
        let remainingVolumes = try await store.volumes()
        XCTAssertTrue(remainingTags.isEmpty)
        XCTAssertTrue(remainingNotes.isEmpty)
        XCTAssertTrue(remainingVolumes.isEmpty)
    }

    func testSearchTombstonesFiltersScopesAndUnicode() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(kind: .folder, name: "Docs", identityKey: "local:x", endpoint: "/tmp/x"))
        let date1 = Date(timeIntervalSince1970: 1000)
        let date2 = Date(timeIntervalSince1970: 2000)
        let entries1 = [
            sampleEntry(path: "", name: "Docs", parent: nil, type: .folder, kind: "Folder"),
            sampleEntry(path: "Été.txt", name: "Été.txt", parent: "", size: 10, ext: "txt", modified: date1),
            sampleEntry(path: "O'Brien; DROP TABLE entries.txt", name: "O'Brien; DROP TABLE entries.txt", parent: "", size: 100, ext: "txt", modified: date1),
            sampleEntry(path: "old.bin", name: "old.bin", parent: "", size: 50, ext: "bin", modified: date1),
            sampleEntry(path: "photo.JPG", name: "photo.JPG", parent: "", size: 200, kind: "JPEG image", ext: "jpg", modified: date1)
        ]
        let snap1 = try await store.createSnapshot(volumeID: volume.id, entries: entries1, scannedAt: date1)
        try await store.setTag(volumeID: volume.id, relativePath: "Été.txt", name: "Vacances", color: "#00ff00")
        try await store.setNote(volumeID: volume.id, relativePath: "photo.JPG", body: "summer beach")

        let entries2 = [
            sampleEntry(path: "", name: "Docs", parent: nil, type: .folder, kind: "Folder"),
            sampleEntry(path: "Été.txt", name: "Été.txt", parent: "", size: 10, ext: "txt", modified: date1),
            sampleEntry(path: "O'Brien; DROP TABLE entries.txt", name: "O'Brien; DROP TABLE entries.txt", parent: "", size: 100, ext: "txt", modified: date1),
            sampleEntry(path: "photo.JPG", name: "photo.JPG", parent: "", size: 200, kind: "JPEG image", ext: "jpg", modified: date2)
        ]
        let snap2 = try await store.createSnapshot(volumeID: volume.id, entries: entries2, scannedAt: date2)

        // Unicode case-insensitive search via dix_lower.
        let unicodeHits = try await store.search(query: "été", filter: SearchFilter(scope: .snapshot(snap1.id)))
        XCTAssertEqual(unicodeHits.map { $0.entry.relativePath }, ["Été.txt"])

        // Tag and note search.
        let tagHits = try await store.search(query: "vacances", filter: SearchFilter(scope: .snapshot(snap1.id)))
        XCTAssertEqual(tagHits.map { $0.entry.relativePath }, ["Été.txt"])
        let noteHits = try await store.search(query: "beach", filter: SearchFilter(scope: .snapshot(snap1.id)))
        XCTAssertEqual(noteHits.map { $0.entry.relativePath }, ["photo.JPG"])

        // SQL-special filename search binds safely.
        let specialHits = try await store.search(query: "'Brien", filter: SearchFilter(scope: .snapshot(snap1.id)))
        XCTAssertEqual(specialHits.count, 1)
        XCTAssertTrue(specialHits[0].entry.name.contains("DROP TABLE"))

        // Latest snapshot excludes tombstone by default; includeTombstones finds old.bin only in snap2.
        let latestDefault = try await store.search(query: "old.bin", filter: SearchFilter(scope: .latestPerVolume))
        XCTAssertTrue(latestDefault.isEmpty)
        let latestWithTombs = try await store.search(query: "old.bin", filter: SearchFilter(scope: .latestPerVolume, includeTombstones: true))
        XCTAssertEqual(latestWithTombs.count, 1)
        XCTAssertTrue(latestWithTombs[0].entry.isTombstone)
        let allHits = try await store.search(query: "old.bin", filter: SearchFilter(scope: .allSnapshots, includeTombstones: true))
        XCTAssertEqual(allHits.count, 2)
        XCTAssertEqual(Set(allHits.map(\.snapshotID)), Set([snap1.id, snap2.id]))

        // Filters.
        let jpgOnly = try await store.search(query: "", filter: SearchFilter(scope: .snapshot(snap2.id), extensions: ["jpg"], minLogicalSize: 100, maxLogicalSize: 300))
        XCTAssertEqual(jpgOnly.map { $0.entry.relativePath }, ["photo.JPG"])
        let modifiedAfter = try await store.search(query: "", filter: SearchFilter(scope: .snapshot(snap2.id), maxLogicalSize: 300, modifiedAfter: date1.addingTimeInterval(500)))
        XCTAssertEqual(modifiedAfter.map { $0.entry.relativePath }, ["photo.JPG"])
        let limited = try await store.search(query: "", filter: SearchFilter(scope: .snapshot(snap2.id), limit: 2, offset: 1))
        XCTAssertEqual(limited.count, 2)
    }

    func testVolumeAndSnapshotLookupAndUpdate() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        var volume = try await store.insertVolume(Volume(kind: .smb, name: "Share", identityKey: VolumeIdentity.smbIdentity(host: "NAS", share: "Media"), endpoint: VolumeIdentity.smbEndpoint(host: "NAS", share: "Media"), username: "ion"))
        let matched = try await store.volumes(identityKey: VolumeIdentity.smbIdentity(host: "nas", share: "media"))
        XCTAssertEqual(matched.map(\.id), [volume.id])
        volume.name = "Renamed Share"
        volume.updatedAt = Date(timeIntervalSince1970: 5000)
        volume.exclusions = ["*.tmp", "Library/Caches"]
        try await store.updateVolume(volume)
        let renamed = try await store.volume(id: volume.id)
        XCTAssertEqual(renamed?.name, "Renamed Share")
        XCTAssertEqual(renamed?.exclusions, ["*.tmp", "Library/Caches"])
        try await store.updateVolumeLastScanned(volumeID: volume.id, at: Date(timeIntervalSince1970: 6000))
        let rescanned = try await store.volume(id: volume.id)
        XCTAssertEqual(rescanned?.lastScannedAt, Date(timeIntervalSince1970: 6000))
        let snap = try await store.createSnapshot(volumeID: volume.id, entries: [sampleEntry(path: "", name: "Share", parent: nil, type: .folder, kind: "Folder")], scannedAt: Date(timeIntervalSince1970: 7000))
        let snapshotList = try await store.snapshots(volumeID: volume.id)
        XCTAssertEqual(snapshotList.map(\.id), [snap.id])
        let childCount = try await store.childrenCount(snapshotID: snap.id, parentPath: "")
        XCTAssertEqual(childCount, 0)
    }
}
