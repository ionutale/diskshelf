import XCTest
@testable import DiskShelfCore

final class ScheduledActionMoveTests: IsolatedTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfMoves-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func localFactory() -> ScheduledActionExecutor.BackendFactory {
        { volume in
            MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
        }
    }

    private func setupVolume(root: URL, dbDir: URL, kind: VolumeKind = .folder) async throws -> (LibraryStore, Volume, Snapshot, [Entry]) {
        let store = try makeStore(in: dbDir)
        let volume = try await store.insertVolume(Volume(
            kind: kind,
            name: "Move Volume",
            identityKey: "local:\(UUID().uuidString)",
            endpoint: root.path
        ))
        let scan = try LocalScanner.scan(rootURL: root)
        let snapshot = try await store.createSnapshot(volumeID: volume.id, entries: scan.entries)
        let entries = try await store.entries(snapshotID: snapshot.id, includeTombstones: false)
        return (store, volume, snapshot, entries)
    }

    private func scheduleMove(
        store: LibraryStore,
        entry: Entry,
        snapshot: Snapshot,
        source: Volume,
        destination: Volume? = nil,
        destinationPath: String,
        notBefore: Date? = nil
    ) async throws -> ScheduledAction {
        let destinationVolume = destination ?? source
        return try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: source.id,
            sourceRelativePath: entry.relativePath,
            destinationVolumeID: destinationVolume.id,
            destinationRelativePath: destinationPath,
            sourceSnapshotID: snapshot.id,
            sourceSnapshotScannedAt: snapshot.scannedAt,
            fingerprint: ActionFingerprint(entry: entry),
            notBefore: notBefore,
            status: .pending
        ))
    }

    func testSameVolumeMoveFileCompletesRecordsResolvedPathAndRescanAddsTombstone() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        let archive = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try Data("report data".utf8).write(to: inbox.appendingPathComponent("report.txt"))

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Inbox/report.txt" })
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "Archive/report.txt"
        )

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [volume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/report.txt")
        XCTAssertEqual(execution.action.resultMessage, "Moved to /Archive/report.txt")
        XCTAssertNil(execution.action.errorMessage)
        XCTAssertNotNil(execution.action.approvedAt)
        XCTAssertNotNil(execution.action.startedAt)
        XCTAssertNotNil(execution.action.completedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("report.txt").path))
        XCTAssertEqual(
            try Data(contentsOf: archive.appendingPathComponent("report.txt")),
            Data("report data".utf8)
        )

        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .completed)
        XCTAssertEqual(stored.destinationRelativePath, "Archive/report.txt")
        XCTAssertEqual(stored.resolvedDestinationPath, "Archive/report.txt")

        // Simulate the post-execution rescan: the source is a tombstone, destination is live.
        let secondScan = try LocalScanner.scan(rootURL: root)
        let secondSnapshot = try await store.createSnapshot(volumeID: volume.id, entries: secondScan.entries)
        let secondEntries = try await store.entries(snapshotID: secondSnapshot.id, includeTombstones: true)
        let byPath = Dictionary(uniqueKeysWithValues: secondEntries.map { ($0.relativePath, $0) })
        XCTAssertEqual(byPath["Inbox/report.txt"]?.isTombstone, true)
        XCTAssertEqual(byPath["Archive/report.txt"]?.isTombstone, false)
        XCTAssertEqual(byPath["Archive/report.txt"]?.logicalSize, Int64("report data".utf8.count))
    }

    func testMoveAutoRenamesCollidingFileAndNeverOverwrites() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        let archive = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let sourceFile = inbox.appendingPathComponent("report.pdf")
        let existingFile = archive.appendingPathComponent("report.pdf")
        try Data("new content".utf8).write(to: sourceFile)
        try Data("existing content".utf8).write(to: existingFile)

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Inbox/report.pdf" })
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "Archive/report.pdf"
        )

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/report 2.pdf")
        XCTAssertTrue(execution.action.resultMessage?.contains("auto-renamed") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertEqual(try Data(contentsOf: existingFile), Data("existing content".utf8))
        XCTAssertEqual(
            try Data(contentsOf: archive.appendingPathComponent("report 2.pdf")),
            Data("new content".utf8)
        )
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.resolvedDestinationPath, "Archive/report 2.pdf")
    }

    func testMoveFolderWithSymlinkAutoRenamesAndPreservesContents() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFolder = root.appendingPathComponent("Photos", isDirectory: true)
        let existingFolder = root.appendingPathComponent("Archive/Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existingFolder, withIntermediateDirectories: true)
        try Data("photo".utf8).write(to: sourceFolder.appendingPathComponent("a.jpg"))
        try FileManager.default.createSymbolicLink(
            atPath: sourceFolder.appendingPathComponent("link.jpg").path,
            withDestinationPath: "a.jpg"
        )
        try Data("old".utf8).write(to: existingFolder.appendingPathComponent("old.jpg"))

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Photos" })
        XCTAssertEqual(entry.entryType, .folder)
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "Archive/Photos"
        )

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/Photos 2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFolder.path))
        XCTAssertEqual(try Data(contentsOf: existingFolder.appendingPathComponent("old.jpg")), Data("old".utf8))
        let moved = root.appendingPathComponent("Archive/Photos 2", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("a.jpg")), Data("photo".utf8))
        let movedLink = moved.appendingPathComponent("link.jpg")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: movedLink.path), "a.jpg")
    }

    func testMissingDestinationParentBecomesNonOverridableConflict() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = root.appendingPathComponent("file.txt")
        try Data("content".utf8).write(to: sourceFile)

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "file.txt" })
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "MissingFolder/file.txt"
        )

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            overrideConflict: true,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(result.action.status, .conflict)
        XCTAssertEqual(result.affectedVolumeIDs, [])
        XCTAssertTrue(result.action.errorMessage?.contains("Destination folder no longer exists: /MissingFolder") == true)
        XCTAssertNil(result.action.startedAt)
        XCTAssertNil(result.action.completedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("MissingFolder").path))
        let storedStatus = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(storedStatus, .conflict)
    }

    func testDestinationParentThatIsAFileBecomesNonOverridableConflict() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("source".utf8).write(to: root.appendingPathComponent("file.txt"))
        try Data("not a folder".utf8).write(to: root.appendingPathComponent("Archive"))

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "file.txt" })
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "Archive/file.txt"
        )

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            overrideConflict: true,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(result.action.status, .conflict)
        XCTAssertTrue(result.action.errorMessage?.contains("Destination parent is not a folder: /Archive") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("file.txt").path))
    }

    func testMoveMetadataMismatchBecomesConflictThenRunAnywayMoves() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        let archive = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let source = inbox.appendingPathComponent("doc.txt")
        let destination = archive.appendingPathComponent("doc.txt")
        try Data("one".utf8).write(to: source)

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Inbox/doc.txt" })
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "Archive/doc.txt"
        )

        try Data("two-longer".utf8).write(to: source)

        let conflict = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(conflict.action.status, .conflict)
        XCTAssertEqual(conflict.affectedVolumeIDs, [])
        XCTAssertTrue(conflict.action.errorMessage?.contains("Size changed") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let override = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            overrideConflict: true,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(override.action.status, .completed)
        XCTAssertEqual(override.affectedVolumeIDs, [volume.id])
        XCTAssertEqual(override.action.resolvedDestinationPath, "Archive/doc.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: destination), Data("two-longer".utf8))
    }

    func testMoveRejectsDestinationInsideSourceFolder() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Folder" })
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "Folder/Sub/FolderDestination"
        )

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(result.action.status, .failed)
        XCTAssertTrue(result.action.errorMessage?.contains("inside the source") == true, result.action.errorMessage ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.txt").path))
        let storedStatus = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(storedStatus, .failed)
    }

    func testMoveNotBeforeGatingPreventsEarlyMove() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        let archive = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let source = inbox.appendingPathComponent("later.txt")
        try Data("later".utf8).write(to: source)

        let (store, volume, snapshot, entries) = try await setupVolume(root: root, dbDir: dbDir)
        let entry = try XCTUnwrap(entries.first { $0.relativePath == "Inbox/later.txt" })
        let due = Date(timeIntervalSince1970: 2_000_000)
        let action = try await scheduleMove(
            store: store,
            entry: entry,
            snapshot: snapshot,
            source: volume,
            destinationPath: "Archive/later.txt",
            notBefore: due
        )

        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                at: due.addingTimeInterval(-1),
                store: store,
                backendFactory: localFactory()
            )
            XCTFail("Expected early move to be rejected")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("not due until"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let status = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(status, .pending)

        let executed = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            at: due,
            store: store,
            backendFactory: localFactory()
        )
        XCTAssertEqual(executed.action.status, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.appendingPathComponent("later.txt").path))
    }

    func testMoveRenameFailureMarksActionFailed() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let source = root.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: source)
        let store = try makeStore(in: dbDir)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Move Volume",
            identityKey: "local:\(UUID().uuidString)",
            endpoint: root.path
        ))
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: volume.id,
            sourceRelativePath: "a.txt",
            destinationVolumeID: volume.id,
            destinationRelativePath: "b.txt",
            fingerprint: ActionFingerprint(
                entryType: .file,
                logicalSize: 1,
                modifiedAt: nil,
                fileID: nil,
                name: "a.txt"
            )
        ))

        let factory: ScheduledActionExecutor.BackendFactory = { _ in
            FailingRenameBackend(rootPath: root.path, sourceSize: 1)
        }
        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(result.action.status, .failed)
        XCTAssertEqual(result.action.errorMessage, "simulated rename failure")
        XCTAssertEqual(result.affectedVolumeIDs, [volume.id])
        XCTAssertNotNil(result.action.startedAt)
        XCTAssertNotNil(result.action.completedAt)
        XCTAssertNil(result.action.resolvedDestinationPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}

private final class FailingRenameBackend: FileOperationBackend, @unchecked Sendable {
    let rootPath: String
    let sourceSize: Int64

    init(rootPath: String, sourceSize: Int64) {
        self.rootPath = rootPath
        self.sourceSize = sourceSize
    }

    func metadata(at relativePath: String) throws -> BackendMetadata? {
        if relativePath == "" {
            return BackendMetadata(entryType: .folder, logicalSize: 0, modifiedAt: Date(), fileID: 1, name: "root")
        }
        if relativePath == "a.txt" {
            return BackendMetadata(entryType: .file, logicalSize: sourceSize, modifiedAt: nil, fileID: 2, name: "a.txt")
        }
        return nil
    }
    func children(at relativePath: String) throws -> [String] { [] }
    func rename(from: String, to: String) throws {
        throw DiskShelfError.fileOperation("simulated rename failure")
    }
    func delete(at relativePath: String) throws {}
    func createDirectory(at relativePath: String) throws {}
    func createSymbolicLink(at relativePath: String, target: String) throws {}
    func exportFile(at relativePath: String, to localURL: URL) throws {}
    func importFile(from localURL: URL, to relativePath: String) throws {}
    func hashFile(at relativePath: String) throws -> String { "" }
    func close() {}
}

final class ScheduledActionMoveRulesTests: IsolatedTestCase {
    func testDestinationPathCombinesFolderAndFilename() throws {
        XCTAssertEqual(try ScheduledActionRules.destinationPath(folder: "", filename: "a.txt"), "a.txt")
        XCTAssertEqual(try ScheduledActionRules.destinationPath(folder: "/", filename: "a.txt"), "a.txt")
        XCTAssertEqual(try ScheduledActionRules.destinationPath(folder: "docs", filename: "a.txt"), "docs/a.txt")
        XCTAssertEqual(try ScheduledActionRules.destinationPath(folder: " docs/sub ", filename: "a.txt"), "docs/sub/a.txt")

        for (folder, filename) in [
            ("/docs", "a.txt"),
            ("docs/", "a.txt"),
            ("../docs", "a.txt"),
            ("docs/./sub", "a.txt"),
            ("docs", ""),
            ("docs", "a/b.txt"),
            ("docs", "."),
            ("docs", "..")
        ] {
            XCTAssertThrowsError(
                try ScheduledActionRules.destinationPath(folder: folder, filename: filename),
                "Should reject folder '\(folder)' filename '\(filename)'"
            )
        }
    }

    func testValidateMove() throws {
        XCTAssertEqual(
            try ScheduledActionRules.validateMove(sourceRelativePath: "docs/a.txt", destinationRelativePath: "docs/b.txt"),
            "docs/b.txt"
        )
        XCTAssertEqual(
            try ScheduledActionRules.validateMove(sourceRelativePath: "docs", destinationRelativePath: "docs2/a"),
            "docs2/a"
        )
        XCTAssertEqual(
            try ScheduledActionRules.validateMove(sourceRelativePath: "docs/a.txt", destinationRelativePath: "other/docs/a.txt"),
            "other/docs/a.txt"
        )
        XCTAssertThrowsError(try ScheduledActionRules.validateMove(sourceRelativePath: "docs/a.txt", destinationRelativePath: "docs/a.txt"))
        XCTAssertThrowsError(try ScheduledActionRules.validateMove(sourceRelativePath: "docs", destinationRelativePath: "docs"))
        XCTAssertThrowsError(try ScheduledActionRules.validateMove(sourceRelativePath: "docs", destinationRelativePath: "docs/sub/new"))
        XCTAssertThrowsError(try ScheduledActionRules.validateMove(sourceRelativePath: "a.txt", destinationRelativePath: "a.txt/x"))
        XCTAssertThrowsError(try ScheduledActionRules.validateMove(sourceRelativePath: "a.txt", destinationRelativePath: "../a.txt"))
        XCTAssertThrowsError(try ScheduledActionRules.validateMove(sourceRelativePath: "a.txt", destinationRelativePath: "/tmp/a.txt"))
    }

    func testUniqueDestinationPathAutoRenameVariants() throws {
        // No collision.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "report.pdf") { _ in false },
            "report.pdf"
        )
        // Basic extension.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "report.pdf") { $0 == "report.pdf" },
            "report 2.pdf"
        )
        // Skips occupied numbered names.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "report.pdf") {
                ["report.pdf", "report 2.pdf", "report 3.pdf"].contains($0)
            },
            "report 4.pdf"
        )
        // Folder without extension.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "Photos") { $0 == "Photos" },
            "Photos 2"
        )
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "Photos") { ["Photos", "Photos 2"].contains($0) },
            "Photos 3"
        )
        // Nested path.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "Archive/2026/report.pdf") { $0 == "Archive/2026/report.pdf" },
            "Archive/2026/report 2.pdf"
        )
        // Hidden file without extension.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: ".bashrc") { $0 == ".bashrc" },
            ".bashrc 2"
        )
        // Hidden file with extension.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: ".env.local") { $0 == ".env.local" },
            ".env 2.local"
        )
        // Multiple extensions: insert before the final extension.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "archive.tar.gz") { $0 == "archive.tar.gz" },
            "archive.tar 2.gz"
        )
        // Package directory.
        XCTAssertEqual(
            try ScheduledActionRules.uniqueDestinationPath(for: "Photos.app") { $0 == "Photos.app" },
            "Photos 2.app"
        )
    }
}

final class MoveEvaluatorTests: IsolatedTestCase {
    private let modified = Date(timeIntervalSince1970: 1000)

    private func moveAction(status: ScheduledActionStatus = .pending, errorMessage: String? = nil, destinationPath: String = "Archive/file.txt") -> ScheduledAction {
        ScheduledAction(
            id: 5,
            kind: .move,
            sourceVolumeID: 1,
            sourceRelativePath: "Inbox/file.txt",
            destinationVolumeID: 1,
            destinationRelativePath: destinationPath,
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 10, modifiedAt: modified, fileID: 7, name: "file.txt"),
            status: status,
            errorMessage: errorMessage
        )
    }

    private func file(size: Int64 = 10) -> BackendMetadata {
        BackendMetadata(entryType: .file, logicalSize: size, modifiedAt: modified, fileID: 7, name: "file.txt")
    }

    private func parentFolder() -> BackendMetadata {
        BackendMetadata(entryType: .folder, logicalSize: 0, modifiedAt: modified, fileID: 3, name: "Archive")
    }

    func testMoveWithExistingParentAndMatchingSourceIsPending() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: moveAction(),
            availability: .online,
            live: file(),
            volumeKind: .folder,
            destinationAvailability: .online,
            destinationParentLive: parentFolder()
        )
        XCTAssertEqual(evaluation.action.status, .pending)
        XCTAssertNil(evaluation.action.errorMessage)
        XCTAssertFalse(evaluation.isMissingDestinationParent)
        XCTAssertFalse(evaluation.canRunAnyway)
    }

    func testMissingDestinationParentIsNonOverridableConflict() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: moveAction(),
            availability: .online,
            live: file(),
            volumeKind: .folder,
            destinationAvailability: .online,
            destinationParentLive: nil,
            overrideConflict: true
        )
        XCTAssertEqual(evaluation.action.status, .conflict)
        XCTAssertTrue(evaluation.isMissingDestinationParent)
        XCTAssertFalse(evaluation.isMissingSource)
        XCTAssertFalse(evaluation.canRunAnyway)
        XCTAssertTrue(evaluation.action.errorMessage?.contains("Destination folder no longer exists: /Archive") == true)
    }

    func testDestinationParentThatIsFileIsNonOverridableConflict() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: moveAction(),
            availability: .online,
            live: file(),
            volumeKind: .folder,
            destinationAvailability: .online,
            destinationParentLive: BackendMetadata(entryType: .file, logicalSize: 1, name: "Archive"),
            overrideConflict: true
        )
        XCTAssertEqual(evaluation.action.status, .conflict)
        XCTAssertTrue(evaluation.isMissingDestinationParent)
        XCTAssertFalse(evaluation.canRunAnyway)
        XCTAssertTrue(evaluation.action.errorMessage?.contains("Destination parent is not a folder: /Archive") == true)
    }

    func testMetadataMismatchCanRunAnywayOnlyWhenDestinationParentExists() {
        let noOverride = ScheduledActionEvaluator.evaluate(
            action: moveAction(),
            availability: .online,
            live: file(size: 11),
            volumeKind: .folder,
            destinationAvailability: .online,
            destinationParentLive: parentFolder()
        )
        XCTAssertEqual(noOverride.action.status, .conflict)
        XCTAssertFalse(noOverride.isMissingDestinationParent)
        XCTAssertTrue(noOverride.canRunAnyway)

        let withOverride = ScheduledActionEvaluator.evaluate(
            action: moveAction(status: .conflict, errorMessage: noOverride.action.errorMessage),
            availability: .online,
            live: file(size: 11),
            volumeKind: .folder,
            destinationAvailability: .online,
            destinationParentLive: parentFolder(),
            overrideConflict: true
        )
        XCTAssertEqual(withOverride.action.status, .pending)
        XCTAssertNil(withOverride.action.errorMessage)

        let overrideButParentMissing = ScheduledActionEvaluator.evaluate(
            action: moveAction(status: .conflict, errorMessage: noOverride.action.errorMessage),
            availability: .online,
            live: file(size: 11),
            volumeKind: .folder,
            destinationAvailability: .online,
            destinationParentLive: nil,
            overrideConflict: true
        )
        XCTAssertEqual(overrideButParentMissing.action.status, .conflict)
        XCTAssertTrue(overrideButParentMissing.isMissingDestinationParent)
        XCTAssertFalse(overrideButParentMissing.canRunAnyway)
    }

    func testOfflineDestinationPreservesConflictState() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: moveAction(status: .conflict, errorMessage: "Conflict: old"),
            availability: .online,
            live: file(),
            volumeKind: .folder,
            destinationAvailability: .offline(reason: "not mounted"),
            destinationParentLive: nil
        )
        XCTAssertEqual(evaluation.action.status, .conflict)
        XCTAssertEqual(evaluation.action.errorMessage, "Conflict: old")
        XCTAssertFalse(evaluation.isMissingDestinationParent)
    }

    func testInvalidDestinationPathIsNonOverridableConflict() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: moveAction(destinationPath: "../escape.txt"),
            availability: .online,
            live: file(),
            volumeKind: .folder,
            destinationAvailability: .online,
            destinationParentLive: parentFolder(),
            overrideConflict: true
        )
        XCTAssertEqual(evaluation.action.status, .conflict)
        XCTAssertTrue(evaluation.isMissingDestinationParent)
        XCTAssertTrue(evaluation.action.errorMessage?.contains("Destination path is missing or invalid") == true)
    }
}
