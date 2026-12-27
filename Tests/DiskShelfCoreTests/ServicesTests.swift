import XCTest
import CryptoKit
@testable import DiskShelfCore

final class ServicesTests: IsolatedTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfServices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func entry(
        id: Int64,
        snapshotID: Int64,
        path: String,
        name: String? = nil,
        type: EntryType = .file,
        size: Int64 = 10,
        modified: Date? = Date(timeIntervalSince1970: 100),
        fileID: UInt64? = nil
    ) -> Entry {
        Entry(
            id: id,
            snapshotID: snapshotID,
            relativePath: path,
            parentPath: path.isEmpty ? nil : "",
            name: name ?? (path.isEmpty ? "root" : path),
            depth: path.isEmpty ? 0 : 1,
            entryType: type,
            kind: type == .folder ? "Folder" : "File",
            logicalSize: size,
            physicalSize: size,
            modifiedAt: modified,
            fileID: fileID
        )
    }

    func testDiffClassifiesAddedRemovedChangedAndMoved() {
        let base = [
            entry(id: 1, snapshotID: 1, path: "", type: .folder, size: 0, modified: nil),
            entry(id: 2, snapshotID: 1, path: "keep.txt", size: 10, modified: Date(timeIntervalSince1970: 100)),
            entry(id: 3, snapshotID: 1, path: "mod.txt", size: 10, modified: Date(timeIntervalSince1970: 100)),
            entry(id: 4, snapshotID: 1, path: "del.txt", size: 10, modified: Date(timeIntervalSince1970: 100)),
            entry(id: 5, snapshotID: 1, path: "move.txt", size: 10, modified: Date(timeIntervalSince1970: 100), fileID: 42),
            entry(id: 6, snapshotID: 1, path: "hashmove.txt", size: 20, modified: Date(timeIntervalSince1970: 100), fileID: 100)
        ]
        let candidate = [
            entry(id: 11, snapshotID: 2, path: "", type: .folder, size: 0, modified: nil),
            entry(id: 12, snapshotID: 2, path: "keep.txt", size: 10, modified: Date(timeIntervalSince1970: 100)),
            entry(id: 13, snapshotID: 2, path: "mod.txt", size: 20, modified: Date(timeIntervalSince1970: 200)),
            entry(id: 14, snapshotID: 2, path: "moved.txt", size: 10, modified: Date(timeIntervalSince1970: 100), fileID: 42),
            entry(id: 15, snapshotID: 2, path: "movedhash.txt", size: 20, modified: Date(timeIntervalSince1970: 100), fileID: 101),
            entry(id: 16, snapshotID: 2, path: "added.txt", size: 5, modified: Date(timeIntervalSince1970: 300))
        ]
        let hashes: [Int64: String] = [6: "abc123", 15: "abc123"]
        let diff = DiffService.diff(baseEntries: base, candidateEntries: candidate, hashes: hashes, baseSnapshotID: 1, candidateSnapshotID: 2)
        XCTAssertEqual(diff.count(.added), 1)
        XCTAssertEqual(diff.count(.removed), 1)
        XCTAssertEqual(diff.count(.changed), 1)
        XCTAssertEqual(diff.count(.moved), 2)
        XCTAssertEqual(Set(diff.entries.filter { $0.kind == DiffKind.moved }.map { $0.displayPath }), ["moved.txt", "movedhash.txt"])
        let removed = diff.entries.first { $0.kind == .removed }
        XCTAssertEqual(removed?.oldEntry?.relativePath, "del.txt")
        let added = diff.entries.first { $0.kind == .added }
        XCTAssertEqual(added?.newEntry?.relativePath, "added.txt")
        let changed = diff.entries.first { $0.kind == .changed }
        XCTAssertEqual(changed?.headlinePath, "mod.txt")
        XCTAssertTrue(changed?.reasons.contains("size") == true)
        XCTAssertTrue(changed?.reasons.contains("modified") == true)
        // Root entry is excluded from noise.
        XCTAssertFalse(diff.entries.contains { $0.displayPath.isEmpty })
    }

    func testDuplicateFinderOnDemandHashingCacheAndCancellation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let contentA = Data(repeating: 65, count: 100)
        let contentC = Data(repeating: 67, count: 100)
        try contentA.write(to: root.appendingPathComponent("a.bin"))
        try contentA.write(to: root.appendingPathComponent("b.bin"))
        try contentC.write(to: root.appendingPathComponent("c.bin"))
        try Data(repeating: 68, count: 50).write(to: root.appendingPathComponent("d.bin"))

        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let store = try LibraryStore(path: dbDir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(kind: .folder, name: "DupeTest", identityKey: "local:dupe", endpoint: root.path))
        let entries = [
            entry(id: 0, snapshotID: 0, path: "", name: "DupeTest", type: .folder, size: 0, modified: nil),
            entry(id: 0, snapshotID: 0, path: "a.bin", size: 100),
            entry(id: 0, snapshotID: 0, path: "b.bin", size: 100),
            entry(id: 0, snapshotID: 0, path: "c.bin", size: 100),
            entry(id: 0, snapshotID: 0, path: "d.bin", size: 50)
        ]
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: entries, scannedAt: Date(timeIntervalSince1970: 1000))

        final class Progress: @unchecked Sendable {
            var values: [Int] = []
        }
        let progress = Progress()
        let report = try await DuplicateFinder.find(snapshotIDs: [snapshot.id], store: store) { processed, _ in
            progress.values.append(processed)
        }
        XCTAssertEqual(report.totalGroups, 1)
        XCTAssertEqual(report.groups.first?.entries.map(\.relativePath), ["a.bin", "b.bin"])
        XCTAssertEqual(report.groups.first?.logicalSize, 100)
        XCTAssertEqual(report.groups.first?.digest.count, 64)
        XCTAssertEqual(report.filesConsidered, 4)
        XCTAssertEqual(report.candidateFiles, 3)
        XCTAssertEqual(report.hashedFiles, 3)
        XCTAssertEqual(report.totalReclaimableBytes, 100)
        XCTAssertEqual(progress.values.last, 3)

        // Second run reuses cached hashes and does not call the file I/O hasher.
        struct FailingHasher: ContentHasher {
            func hash(entry: Entry, volume: Volume, isCancelled: @Sendable () -> Bool) async throws -> String? {
                XCTFail("Should use cached hashes")
                return nil
            }
        }
        let cachedReport = try await DuplicateFinder.find(snapshotIDs: [snapshot.id], store: store, hasher: FailingHasher())
        XCTAssertEqual(cachedReport.totalGroups, 1)
        XCTAssertEqual(cachedReport.hashedFiles, 0)

        let csv = DuplicateFinder.csvString(report: report)
        XCTAssertTrue(csv.contains("a.bin"))
        XCTAssertTrue(csv.contains("b.bin"))

        final class Flag: @unchecked Sendable { var cancelled = true }
        let flag = Flag()
        do {
            _ = try await DuplicateFinder.find(snapshotIDs: [snapshot.id], store: store, isCancelled: { flag.cancelled })
            XCTFail("Expected cancellation")
        } catch let error as DiskShelfError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testTreemapLayoutProportionalBoundedAndAggregates() {
        let entries = [
            entry(id: 1, snapshotID: 1, path: "a", size: 50),
            entry(id: 2, snapshotID: 1, path: "b", size: 30),
            entry(id: 3, snapshotID: 1, path: "c", size: 20),
            entry(id: 4, snapshotID: 1, path: "deleted", size: 100).withTombstone()
        ]
        let blocks = TreemapLayout.layout(entries: entries, metric: .logical, width: 400, height: 300, maxItems: 10)
        XCTAssertEqual(blocks.count, 3)
        let totalArea = blocks.reduce(0.0) { $0 + $1.rect.area }
        XCTAssertEqual(totalArea, 120_000, accuracy: 0.01)
        for block in blocks {
            XCTAssertGreaterThanOrEqual(block.rect.x, -0.001)
            XCTAssertGreaterThanOrEqual(block.rect.y, -0.001)
            XCTAssertLessThanOrEqual(block.rect.x + block.rect.width, 400.001)
            XCTAssertLessThanOrEqual(block.rect.y + block.rect.height, 300.001)
            XCTAssertNotNil(block.entry)
            XCTAssertFalse(block.isAggregate)
        }
        let aBlock = blocks.first { $0.entry?.relativePath == "a" }!
        XCTAssertEqual(aBlock.rect.area / totalArea, 0.5, accuracy: 0.001)
        let cBlock = blocks.first { $0.entry?.relativePath == "c" }!
        XCTAssertEqual(cBlock.rect.area / totalArea, 0.2, accuracy: 0.001)

        // Non-overlap check (center points).
        for i in blocks.indices {
            for j in blocks.indices where i < j {
                let r1 = blocks[i].rect
                let r2 = blocks[j].rect
                let overlap = r1.x < r2.x + r2.width - 0.001 && r2.x < r1.x + r1.width - 0.001 && r1.y < r2.y + r2.height - 0.001 && r2.y < r1.y + r1.height - 0.001
                XCTAssertFalse(overlap)
            }
        }

        let aggregated = TreemapLayout.layout(entries: entries, metric: .logical, width: 100, height: 100, maxItems: 2)
        XCTAssertEqual(aggregated.count, 2)
        let aggregate = aggregated.first { $0.isAggregate }
        XCTAssertEqual(aggregate?.aggregateCount, 2)
        XCTAssertNil(aggregate?.entry)
        XCTAssertEqual(aggregated.reduce(0.0) { $0 + $1.rect.area }, 10_000, accuracy: 0.01)
    }

    func testFTPListingParserMLSDUnixAndSymlink() throws {
        let mlsd = """
        type=file;size=1234;modify=20240102030405;unix.mode=0644; name with spaces.txt
        type=dir;modify=20240102030405; photos
        type=OS.unix=slink:/some/target;size=11;modify=20240102030405; latest
        """
        let parsed = FTPListingParser.parse(mlsd)
        XCTAssertEqual(parsed.map(\.name), ["latest", "name with spaces.txt", "photos"])
        let file = parsed.first { $0.name == "name with spaces.txt" }!
        XCTAssertEqual(file.entryType, .file)
        XCTAssertEqual(file.size, 1234)
        XCTAssertEqual(file.permissions, 0o644)
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(secondsFromGMT: 0)!, from: file.modifiedAt!)
        XCTAssertEqual(components.year, 2024)
        XCTAssertEqual(components.month, 1)
        XCTAssertEqual(components.day, 2)
        XCTAssertEqual(components.hour, 3)
        XCTAssertEqual(components.minute, 4)
        let link = parsed.first { $0.name == "latest" }!
        XCTAssertEqual(link.entryType, .symlink)
        XCTAssertEqual(link.symlinkTarget, "/some/target")

        let unix = """
        total 12
        -rw-r--r-- 1 alice staff 42 Jan 2 12:34 hello world.txt
        drwxr-xr-x 2 alice staff 4096 Feb 3 2023 Photos
        lrwxrwxrwx 1 alice staff 7 Mar 4 2022 latest -> Photos
        """
        let now = ISO8601DateFormatter().date(from: "2026-12-27T00:00:00Z")!
        let unixParsed = FTPListingParser.parse(unix, now: now)
        XCTAssertEqual(unixParsed.map(\.name), ["hello world.txt", "latest", "Photos"])
        let unixFile = unixParsed.first { $0.name == "hello world.txt" }!
        XCTAssertEqual(unixFile.entryType, .file)
        XCTAssertEqual(unixFile.size, 42)
        XCTAssertEqual(unixFile.permissions, 0o644)
        XCTAssertEqual(unixFile.owner, "alice")
        XCTAssertEqual(unixFile.group, "staff")
        let unixDir = unixParsed.first { $0.name == "Photos" }!
        XCTAssertEqual(unixDir.entryType, .folder)
        let unixLink = unixParsed.first { $0.name == "latest" }!
        XCTAssertEqual(unixLink.entryType, .symlink)
        XCTAssertEqual(unixLink.symlinkTarget, "Photos")
    }

    func testDefaultContentHasherLocalAndUnavailableSMB() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("abc".utf8).write(to: root.appendingPathComponent("file.txt"))
        let localVolume = Volume(kind: .folder, name: "Local", identityKey: "local:test", endpoint: root.path)
        let localEntry = entry(id: 1, snapshotID: 1, path: "file.txt", size: 3)
        let hasher = DefaultContentHasher(credentialStore: InMemoryCredentialStore())
        let hash = try await hasher.hash(entry: localEntry, volume: localVolume, isCancelled: { false })
        XCTAssertEqual(hash?.count, 64)

        let smbVolume = Volume(kind: .smb, name: "SMB", identityKey: "smb:x/y", endpoint: "smb://x/y")
        let smbHash = try await hasher.hash(entry: localEntry, volume: smbVolume, isCancelled: { false })
        XCTAssertNil(smbHash)
    }

    func testFTPURLBuilderIdentitySMBAndCredentialStore() throws {
        let config = FTPConfiguration(scheme: "ftps", host: "ftp.example.com", port: 2121, username: "user", password: "secret", rootPath: "/pub/root/")
        XCTAssertEqual(config.identityKey, "ftps://ftp.example.com:2121/pub/root")
        XCTAssertEqual(config.endpoint, "ftps://ftp.example.com:2121/pub/root")
        XCTAssertEqual(FTPURLBuilder.url(configuration: config, relativePath: "dir with space", isDirectory: true), "ftps://ftp.example.com:2121/pub/root/dir%20with%20space/")
        XCTAssertEqual(FTPURLBuilder.url(configuration: config, relativePath: "file.txt", isDirectory: false), "ftps://ftp.example.com:2121/pub/root/file.txt")
        let rootConfig = FTPConfiguration(host: "ftp.example.com", rootPath: "/")
        XCTAssertEqual(FTPURLBuilder.url(configuration: rootConfig, relativePath: "a/b.txt", isDirectory: false), "ftp://ftp.example.com/a/b.txt")

        let smb = try SMBTarget(host: "NAS", share: "/Media Library/")
        XCTAssertEqual(smb.identityKey, "smb:nas/media library")
        XCTAssertEqual(smb.endpoint, "smb://NAS/Media%20Library")
        let smbURL = try smb.makeURL()
        XCTAssertEqual(smbURL.scheme, "smb")
        XCTAssertEqual(smbURL.host, "NAS")
        XCTAssertEqual(SMBTarget.parseEndpoint(smb.endpoint)?.share, "Media Library")
        XCTAssertThrowsError(try SMBTarget(host: "", share: "x"))
        XCTAssertThrowsError(try SMBTarget(host: "host", share: " "))

        let fixturePath = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfIdentityFixture")
        let localIdentity = VolumeIdentity.localIdentity(for: fixturePath)
        XCTAssertTrue(localIdentity.hasPrefix("local:"))
        let localInfo = VolumeIdentity.localIdentity(for: fixturePath)
        XCTAssertEqual(localIdentity, localInfo)

        let credentials = InMemoryCredentialStore()
        XCTAssertNil(try credentials.password(forKey: "k"))
        try credentials.setPassword("secret", forKey: "k")
        XCTAssertEqual(try credentials.password(forKey: "k"), "secret")
        try credentials.setPassword("new", forKey: "k")
        XCTAssertEqual(try credentials.password(forKey: "k"), "new")
        try credentials.deletePassword(forKey: "k")
        XCTAssertNil(try credentials.password(forKey: "k"))

        XCTAssertNotEqual(KindPalette.colorIndex(for: "Folder"), -1)
        XCTAssertEqual(KindPalette.colorIndex(for: "JPEG image"), KindPalette.colorIndex(for: "jpeg image"))
    }
}

private extension Entry {
    func withTombstone() -> Entry {
        var copy = self
        copy.isTombstone = true
        copy.deletedAt = Date(timeIntervalSince1970: 200)
        return copy
    }
}

private extension DiffEntry {
    var headlinePath: String? { displayPath.isEmpty ? nil : displayPath }
}
