import XCTest
@testable import DiskShelfCore

final class ScannerAndExportTests: IsolatedTestCase {
    private func makeFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfFixture-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100).write(to: root.appendingPathComponent("alpha.txt"))
        try fm.createDirectory(at: root.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        try Data(repeating: 2, count: 250).write(to: root.appendingPathComponent("Sub/beta.bin"))
        try Data(repeating: 3, count: 30).write(to: root.appendingPathComponent("Sub/deep.txt"))
        try fm.createDirectory(at: root.appendingPathComponent("Nested"), withIntermediateDirectories: true)
        try Data(repeating: 4, count: 40).write(to: root.appendingPathComponent("Nested/nested.txt"))
        try Data(repeating: 5, count: 10).write(to: root.appendingPathComponent(".hidden"))
        try Data(repeating: 6, count: 70).write(to: root.appendingPathComponent("Été; 'quote'.txt"))
        try fm.createDirectory(at: root.appendingPathComponent("Demo.app/Contents"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 80).write(to: root.appendingPathComponent("Demo.app/Contents/Info.plist"))
        try fm.createDirectory(at: root.appendingPathComponent("Skipped"), withIntermediateDirectories: true)
        try Data(repeating: 8, count: 20).write(to: root.appendingPathComponent("Skipped/skip.tmp"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link-to-sub").path, withDestinationPath: "Sub")
        try fm.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        return root
    }

    func testLocalScannerMetadataSymlinkPackageFolderSizesExclusionsAndProgress() throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        final class ProgressBox: @unchecked Sendable {
            var events: [ScanProgress] = []
        }
        let progressBox = ProgressBox()
        let options = ScanOptions(exclusions: ["*.tmp", "Skipped"], progressInterval: 2)
        let result = try LocalScanner.scan(rootURL: root, options: options) { progress in
            progressBox.events.append(progress)
        }
        let progressEvents = progressBox.events

        let byPath = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.relativePath, $0) })
        let rootEntry = try XCTUnwrap(byPath[""])
        XCTAssertEqual(rootEntry.entryType, .folder)
        XCTAssertEqual(rootEntry.name, root.lastPathComponent)
        // Includes the symlink's target-path length (3 bytes for "Sub").
        XCTAssertEqual(rootEntry.logicalSize, 100 + 250 + 30 + 40 + 10 + 70 + 80 + 3)

        let alpha = try XCTUnwrap(byPath["alpha.txt"])
        XCTAssertEqual(alpha.entryType, .file)
        XCTAssertEqual(alpha.logicalSize, 100)
        XCTAssertEqual(alpha.fileExtension, "txt")
        XCTAssertEqual(alpha.mimeType, "text/plain")
        XCTAssertNotNil(alpha.createdAt)
        XCTAssertNotNil(alpha.modifiedAt)
        XCTAssertNotNil(alpha.permissions)
        XCTAssertNotNil(alpha.uid)
        XCTAssertNotNil(alpha.owner)
        XCTAssertNotNil(alpha.fileID)

        let nested = try XCTUnwrap(byPath["Nested"])
        XCTAssertEqual(nested.logicalSize, 40)
        let sub = try XCTUnwrap(byPath["Sub"])
        XCTAssertEqual(sub.logicalSize, 280)
        XCTAssertTrue(try XCTUnwrap(byPath["Sub/deep.txt"]).relativePath.hasSuffix("Sub/deep.txt"))

        let hidden = try XCTUnwrap(byPath[".hidden"])
        XCTAssertTrue(hidden.flags.contains(.hidden))

        let packageFile = try XCTUnwrap(byPath["Demo.app/Contents/Info.plist"])
        XCTAssertFalse(packageFile.isTombstone)
        let package = try XCTUnwrap(byPath["Demo.app"])
        XCTAssertTrue(package.flags.contains(.package))
        XCTAssertEqual(package.kind, "Application")

        let symlink = try XCTUnwrap(byPath["link-to-sub"])
        XCTAssertEqual(symlink.entryType, .symlink)
        XCTAssertTrue(symlink.flags.contains(.symlink))
        XCTAssertEqual(symlink.symlinkTarget, "Sub")
        XCTAssertNil(byPath["link-to-sub/nested.txt"])

        let unicode = try XCTUnwrap(byPath["Été; 'quote'.txt"])
        XCTAssertEqual(unicode.name, "Été; 'quote'.txt")

        XCTAssertNil(byPath["Skipped/skip.tmp"])
        XCTAssertNil(byPath["Skipped"])
        XCTAssertNotNil(byPath["Empty"])
        XCTAssertEqual(try XCTUnwrap(byPath["Empty"]).logicalSize, 0)

        XCTAssertTrue(progressEvents.contains { $0.phase == "Complete" })
        XCTAssertEqual(progressEvents.last?.errors, 0)
        XCTAssertGreaterThan(result.elapsed, 0)
    }

    func testLocalScannerCancellation() throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        final class Flag: @unchecked Sendable {
            var cancelled = false
        }
        let flag = Flag()
        XCTAssertThrowsError(try LocalScanner.scan(rootURL: root, options: ScanOptions(progressInterval: 1), progress: { _ in
            flag.cancelled = true
        }, isCancelled: { flag.cancelled })) { error in
            XCTAssertEqual(error as? DiskShelfError, .cancelled)
        }
    }

    func testRescanTombstonesAndExportCSVJSON() async throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfExports-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let store = try LibraryStore(path: dbDir.appendingPathComponent("library.sqlite").path)

        let scan1 = try LocalScanner.scan(rootURL: root)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Fixture",
            identityKey: VolumeIdentity.localIdentity(for: root),
            endpoint: root.path
        ))
        let snap1 = try await store.createSnapshot(volumeID: volume.id, entries: scan1.entries, metadata: scan1.metadata, scannedAt: Date(timeIntervalSince1970: 10_000))
        try await store.setTag(volumeID: volume.id, relativePath: "alpha.txt", name: "tag,one", color: "#123456")
        try await store.setNote(volumeID: volume.id, relativePath: "alpha.txt", body: "line1\n\"quoted\"")

        try FileManager.default.removeItem(at: root.appendingPathComponent("alpha.txt"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("Sub/beta.bin"))
        let scan2 = try LocalScanner.scan(rootURL: root)
        let snap2 = try await store.createSnapshot(volumeID: volume.id, entries: scan2.entries, metadata: scan2.metadata, scannedAt: Date(timeIntervalSince1970: 20_000))

        // Both deleted paths are tombstones in snap2.
        let alphaTomb = try await store.entry(snapshotID: snap2.id, relativePath: "alpha.txt")
        XCTAssertEqual(alphaTomb?.isTombstone, true)
        XCTAssertEqual(alphaTomb?.deletedAt, Date(timeIntervalSince1970: 20_000))
        // Old snapshot unchanged.
        let oldAlpha = try await store.entry(snapshotID: snap1.id, relativePath: "alpha.txt")
        XCTAssertEqual(oldAlpha?.isTombstone, false)

        let entries = try await store.entries(snapshotID: snap2.id, rootPath: nil, includeTombstones: true)
        let annotations = try await store.annotations(volumeID: volume.id)

        // CSV inline values + escaping.
        let csv = ExportService.csvString(entries: entries, annotations: annotations)
        XCTAssertTrue(csv.hasPrefix(ExportService.csvHeader + "\n"))
        XCTAssertTrue(csv.contains("Été; 'quote'.txt"))
        XCTAssertTrue(csv.contains("\"tag,one\"") || csv.contains("tag,one"))
        let lines = csv.split(separator: "\n")
        XCTAssertGreaterThan(lines.count, 5)

        // Write CSV file and JSON tree; parse JSON.
        let csvURL = dbDir.appendingPathComponent("export.csv")
        try ExportService.write(entries: entries, annotations: annotations, format: .csv, to: csvURL)
        let writtenCSV = try String(contentsOf: csvURL, encoding: .utf8)
        XCTAssertEqual(writtenCSV, csv)

        let jsonURL = dbDir.appendingPathComponent("export.json")
        try ExportService.write(entries: entries, annotations: annotations, format: .json, to: jsonURL)
        let jsonData = try Data(contentsOf: jsonURL)
        let rootObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(rootObject["format"] as? String, "diskshelf-export")
        let tree = try XCTUnwrap(rootObject["entries"] as? [String: Any])
        XCTAssertEqual(tree["path"] as? String, "")
        let children = try XCTUnwrap(tree["children"] as? [[String: Any]])
        let alphaNode = try XCTUnwrap(children.first { ($0["path"] as? String) == "alpha.txt" })
        XCTAssertEqual(alphaNode["is_tombstone"] as? Bool, true)
        XCTAssertNotNil(alphaNode["deleted_at"] as? String)
        XCTAssertEqual(alphaNode["tags"] as? [String], ["tag,one"])
        XCTAssertEqual(alphaNode["note"] as? String, "line1\n\"quoted\"")
        let subNode = try XCTUnwrap(children.first { ($0["path"] as? String) == "Sub" })
        let subChildren = try XCTUnwrap(subNode["children"] as? [[String: Any]])
        XCTAssertTrue(subChildren.contains { ($0["path"] as? String) == "Sub/beta.bin" && ($0["is_tombstone"] as? Bool) == true })

        // Subtree export only contains root path + descendants.
        let subtreeEntries = ExportService.filterSubtree(entries, rootPath: "Nested")
        XCTAssertEqual(subtreeEntries.map(\.relativePath), ["Nested", "Nested/nested.txt"])
        let subtreeJSON = try ExportService.jsonData(entries: entries, annotations: annotations, rootPath: "Nested")
        let subtreeRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: subtreeJSON) as? [String: Any])
        let subtreeTree = try XCTUnwrap(subtreeRoot["entries"] as? [String: Any])
        XCTAssertEqual(subtreeTree["path"] as? String, "Nested")
        let subtreeChildren = try XCTUnwrap(subtreeTree["children"] as? [[String: Any]])
        XCTAssertEqual(subtreeChildren.count, 1)
        XCTAssertEqual(subtreeChildren.first?["path"] as? String, "Nested/nested.txt")
    }
}
