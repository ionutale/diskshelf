import XCTest
@testable import DiskShelfCore

final class CrossVolumeMoveTests: XCTestCase {
    private func makeTempDir(prefix: String = "DiskShelfCrossVolume") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func insertVolume(store: LibraryStore, root: URL, name: String, kind: VolumeKind = .folder) async throws -> Volume {
        try await store.insertVolume(Volume(
            kind: kind,
            name: name,
            identityKey: "local:\(UUID().uuidString)",
            endpoint: root.path
        ))
    }

    private func scheduleMoveAction(
        store: LibraryStore,
        entry: Entry,
        sourceVolume: Volume,
        destinationVolume: Volume,
        destinationPath: String
    ) async throws -> ScheduledAction {
        try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: sourceVolume.id,
            sourceRelativePath: entry.relativePath,
            destinationVolumeID: destinationVolume.id,
            destinationRelativePath: destinationPath,
            fingerprint: ActionFingerprint(entry: entry)
        ))
    }

    private func scanEntry(root: URL, relativePath: String) throws -> Entry {
        let result = try LocalScanner.scan(rootURL: root)
        return try XCTUnwrap(result.entries.first { $0.relativePath == relativePath })
    }

    private func hiddenPartialNames(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(".diskshelf-partial-") }
    }

    private func realFactory() -> ScheduledActionExecutor.BackendFactory {
        { volume in
            MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
        }
    }

    func testCrossVolumeMoveCopiesVerifiesDeletesSourceAndReportsBothVolumes() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfDest")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let projects = srcRoot.appendingPathComponent("Projects", isDirectory: true)
        let nested = projects.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("EmptyFolder"), withIntermediateDirectories: true)
        try Data("alpha content".utf8).write(to: projects.appendingPathComponent("alpha.txt"))
        try Data("beta content".utf8).write(to: nested.appendingPathComponent("beta.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: projects.appendingPathComponent("link.txt").path,
            withDestinationPath: "alpha.txt"
        )
        let destArchive = destRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: destArchive, withIntermediateDirectories: true)

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: destRoot, name: "Destination")
        let initialScan = try LocalScanner.scan(rootURL: srcRoot)
        let initialSnapshot = try await store.createSnapshot(volumeID: sourceVolume.id, entries: initialScan.entries)
        XCTAssertGreaterThan(initialSnapshot.id, 0)
        let entry = try XCTUnwrap(initialScan.entries.first { $0.relativePath == "Projects" })
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "Archive/Projects"
        )

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: realFactory()
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [sourceVolume.id, destVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/Projects")
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertNil(execution.action.errorMessage)
        XCTAssertTrue(execution.action.resultMessage?.contains("Moved to /Archive/Projects") == true)
        XCTAssertNotNil(execution.action.completedAt)

        // Source tree is gone.
        XCTAssertFalse(FileManager.default.fileExists(atPath: projects.path))
        // Destination tree is complete.
        let moved = destArchive.appendingPathComponent("Projects", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("alpha.txt")), Data("alpha content".utf8))
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("nested/beta.txt")), Data("beta content".utf8))
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("EmptyFolder").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        let movedLink = moved.appendingPathComponent("link.txt")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: movedLink.path), "alpha.txt")

        // No temporary tree remains.
        XCTAssertEqual(hiddenPartialNames(in: destArchive), [])
        XCTAssertEqual(hiddenPartialNames(in: destRoot), [])

        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .completed)
        XCTAssertEqual(stored.resolvedDestinationPath, "Archive/Projects")
        XCTAssertNil(stored.workingTempPath)
        XCTAssertEqual(stored.destinationVolumeID, destVolume.id)

        // Both Volumes can be rescanned into fresh Snapshots after the move.
        let srcScan = try LocalScanner.scan(rootURL: srcRoot)
        let srcSnapshot = try await store.createSnapshot(volumeID: sourceVolume.id, entries: srcScan.entries)
        let srcEntries = try await store.entries(snapshotID: srcSnapshot.id, includeTombstones: true)
        let srcByPath = Dictionary(uniqueKeysWithValues: srcEntries.map { ($0.relativePath, $0) })
        XCTAssertEqual(srcByPath["Projects"]?.isTombstone, true)
        XCTAssertEqual(srcByPath["Projects/alpha.txt"]?.isTombstone, true)
        XCTAssertFalse(srcEntries.contains { $0.relativePath == "Projects" && !$0.isTombstone })

        let destScan = try LocalScanner.scan(rootURL: destRoot)
        let destSnapshot = try await store.createSnapshot(volumeID: destVolume.id, entries: destScan.entries)
        let destEntries = try await store.entries(snapshotID: destSnapshot.id, includeTombstones: true)
        XCTAssertTrue(destEntries.contains { $0.relativePath == "Archive/Projects/alpha.txt" && !$0.isTombstone })
    }

    func testCrossVolumeMoveAutoRenamesCollidingFileAndNeverOverwrites() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfDest")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let inbox = srcRoot.appendingPathComponent("Inbox", isDirectory: true)
        let archive = destRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let sourceFile = inbox.appendingPathComponent("report.pdf")
        let existingFile = archive.appendingPathComponent("report.pdf")
        try Data("new cross content".utf8).write(to: sourceFile)
        try Data("existing destination".utf8).write(to: existingFile)

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: destRoot, name: "Destination")
        let entry = try scanEntry(root: srcRoot, relativePath: "Inbox/report.pdf")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "Archive/report.pdf"
        )

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: realFactory()
        )
        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [sourceVolume.id, destVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/report 2.pdf")
        XCTAssertTrue(execution.action.resultMessage?.contains("auto-renamed") == true)
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertEqual(try Data(contentsOf: existingFile), Data("existing destination".utf8))
        XCTAssertEqual(
            try Data(contentsOf: archive.appendingPathComponent("report 2.pdf")),
            Data("new cross content".utf8)
        )
        XCTAssertEqual(hiddenPartialNames(in: archive), [])
    }

    func testCrossVolumeCopyFailureCleansTempAndLeavesSourceUntouched() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfDest")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("file.txt")
        try Data("source content".utf8).write(to: sourceFile)
        let archive = destRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: destRoot, name: "Destination")
        let entry = try scanEntry(root: srcRoot, relativePath: "file.txt")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "Archive/file.txt"
        )

        let factory: ScheduledActionExecutor.BackendFactory = { volume in
            let real = MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
            if volume.id == destVolume.id {
                return FailingImportBackend(inner: real, failure: .throwAfterImport)
            }
            return real
        }
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(execution.action.status, .failed)
        XCTAssertEqual(execution.affectedVolumeIDs, [sourceVolume.id, destVolume.id])
        XCTAssertTrue(execution.action.errorMessage?.contains("simulated copy failure") == true)
        XCTAssertNil(execution.action.resolvedDestinationPath)
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertNotNil(execution.action.startedAt)
        XCTAssertNotNil(execution.action.completedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertEqual(try Data(contentsOf: sourceFile), Data("source content".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.appendingPathComponent("file.txt").path))
        XCTAssertEqual(hiddenPartialNames(in: archive), [])
        XCTAssertEqual(hiddenPartialNames(in: destRoot), [])
    }

    func testCrossVolumeVerificationFailureCleansTempAndLeavesSourceUntouched() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfDest")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("file.txt")
        try Data("hello world".utf8).write(to: sourceFile)
        let archive = destRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: destRoot, name: "Destination")
        let entry = try scanEntry(root: srcRoot, relativePath: "file.txt")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "Archive/file.txt"
        )

        let factory: ScheduledActionExecutor.BackendFactory = { volume in
            let real = MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
            if volume.id == destVolume.id {
                return FailingImportBackend(inner: real, failure: .corruptSameSize)
            }
            return real
        }
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(execution.action.status, .failed)
        XCTAssertEqual(execution.affectedVolumeIDs, [sourceVolume.id, destVolume.id])
        XCTAssertTrue(execution.action.errorMessage?.contains("SHA-256 mismatch") == true)
        XCTAssertNil(execution.action.resolvedDestinationPath)
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.appendingPathComponent("file.txt").path))
        XCTAssertEqual(hiddenPartialNames(in: archive), [])
    }

    func testCrossVolumeSourceDeleteFailureKeepsVerifiedDestinationAndReportsBothVolumes() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfDest")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("file.txt")
        try Data("keep both".utf8).write(to: sourceFile)
        let archive = destRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: destRoot, name: "Destination")
        let entry = try scanEntry(root: srcRoot, relativePath: "file.txt")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "Archive/file.txt"
        )

        let factory: ScheduledActionExecutor.BackendFactory = { volume in
            let real = MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
            if volume.id == sourceVolume.id {
                return FailingDeleteBackend(inner: real)
            }
            return real
        }
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(execution.action.status, .failed)
        XCTAssertEqual(execution.affectedVolumeIDs, [sourceVolume.id, destVolume.id])
        XCTAssertTrue(execution.action.errorMessage?.contains("deleting the source failed") == true)
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/file.txt")
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertNotNil(execution.action.completedAt)
        // Source remains, destination is complete.
        XCTAssertEqual(try Data(contentsOf: sourceFile), Data("keep both".utf8))
        XCTAssertEqual(
            try Data(contentsOf: archive.appendingPathComponent("file.txt")),
            Data("keep both".utf8)
        )
        XCTAssertEqual(hiddenPartialNames(in: archive), [])
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .failed)
        XCTAssertEqual(stored.resolvedDestinationPath, "Archive/file.txt")
    }

    func testSamePhysicalRootActsAsSameVolumeMove() async throws {
        let sharedRoot = try makeTempDir(prefix: "DiskShelfShared")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: sharedRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let inbox = sharedRoot.appendingPathComponent("In", isDirectory: true)
        let outbox = sharedRoot.appendingPathComponent("Out", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        try Data("same root".utf8).write(to: inbox.appendingPathComponent("A.txt"))

        let store = try makeStore(in: dbDir)
        // Two cataloged Volumes pointing at the same physical root.
        let sourceVolume = try await insertVolume(store: store, root: sharedRoot, name: "Alias Source")
        let destVolume = try await insertVolume(store: store, root: sharedRoot, name: "Alias Destination")
        XCTAssertNotEqual(sourceVolume.id, destVolume.id)
        let entry = try scanEntry(root: sharedRoot, relativePath: "In/A.txt")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "Out/A.txt"
        )

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: realFactory()
        )
        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [sourceVolume.id, destVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Out/A.txt")
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("A.txt").path))
        XCTAssertEqual(try Data(contentsOf: outbox.appendingPathComponent("A.txt")), Data("same root".utf8))
        // No partial temp path was needed for a same-physical-root move.
        XCTAssertEqual(hiddenPartialNames(in: sharedRoot), [])
    }

    func testSamePhysicalRootWithSameRelativePathIsRejected() async throws {
        let sharedRoot = try makeTempDir(prefix: "DiskShelfShared")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: sharedRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let file = sharedRoot.appendingPathComponent("A.txt")
        try Data("same".utf8).write(to: file)
        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: sharedRoot, name: "Alias Source")
        let destVolume = try await insertVolume(store: store, root: sharedRoot, name: "Alias Destination")
        let entry = try scanEntry(root: sharedRoot, relativePath: "A.txt")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "A.txt"
        )
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                backendFactory: realFactory()
            )
            XCTFail("Expected same-path rejection")
        } catch {
            // expected
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let status = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(status, .pending)
    }

    func testNestedCatalogedVolumeDestinationInsideSourceIsRejectedAtExecution() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let projects = srcRoot.appendingPathComponent("Projects", isDirectory: true)
        let nestedVolumeRoot = projects.appendingPathComponent("NestedVolume", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedVolumeRoot, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: projects.appendingPathComponent("a.txt"))

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let nestedVolume = try await insertVolume(store: store, root: nestedVolumeRoot, name: "Nested")
        let entry = try scanEntry(root: srcRoot, relativePath: "Projects")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: nestedVolume,
            destinationPath: "MovedProjects"
        )

        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                backendFactory: realFactory()
            )
            XCTFail("Expected physical overlap rejection")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("overlaps the source tree"), message)
        }
        XCTAssertEqual(try Data(contentsOf: projects.appendingPathComponent("a.txt")), Data("original".utf8))
        XCTAssertEqual(hiddenPartialNames(in: nestedVolumeRoot), [])
        XCTAssertEqual(hiddenPartialNames(in: srcRoot), [])
        let status = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(status, .pending)
    }

    func testSymlinkedDestinationRootPhysicallyInsideSourceIsRejectedAtExecution() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let linkParent = try makeTempDir(prefix: "DiskShelfLinks")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: linkParent)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let projects = srcRoot.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: projects.appendingPathComponent("a.txt"))
        let aliasToProjects = linkParent.appendingPathComponent("AliasToProjects")
        try FileManager.default.createSymbolicLink(atPath: aliasToProjects.path, withDestinationPath: projects.path)

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let aliasVolume = try await insertVolume(store: store, root: aliasToProjects, name: "Alias Volume")
        let entry = try scanEntry(root: srcRoot, relativePath: "Projects")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: aliasVolume,
            destinationPath: "Moved"
        )

        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                backendFactory: realFactory()
            )
            XCTFail("Expected physical overlap rejection through symlink")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("overlaps the source tree"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: projects.appendingPathComponent("a.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: aliasToProjects.appendingPathComponent("Moved").path))
    }

    func testCrossVolumeDestinationOfflineRejectsExecution() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSrc")
        let dbDir = try makeTempDir(prefix: "DiskShelfDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("file.txt")
        try Data("source".utf8).write(to: sourceFile)
        let missingDestRoot = srcRoot.appendingPathComponent("MissingDestination-\(UUID().uuidString)")

        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: missingDestRoot, name: "Offline Destination")
        let entry = try scanEntry(root: srcRoot, relativePath: "file.txt")
        let action = try await scheduleMoveAction(
            store: store,
            entry: entry,
            sourceVolume: sourceVolume,
            destinationVolume: destVolume,
            destinationPath: "file.txt"
        )

        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                backendFactory: realFactory()
            )
            XCTFail("Expected offline destination rejection")
        } catch let error as DiskShelfError {
            guard case .unavailable(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Destination Volume"), message)
            XCTAssertTrue(message.contains("offline"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceFile.path))
        let status = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(status, .pending)
    }
}

private enum ImportFailureMode {
    case throwAfterImport
    case corruptSameSize
}

private final class FailingImportBackend: FileOperationBackend, @unchecked Sendable {
    let inner: MountedFileBackend
    let failure: ImportFailureMode

    init(inner: MountedFileBackend, failure: ImportFailureMode) {
        self.inner = inner
        self.failure = failure
    }

    func metadata(at relativePath: String) throws -> BackendMetadata? {
        try inner.metadata(at: relativePath)
    }
    func children(at relativePath: String) throws -> [String] {
        try inner.children(at: relativePath)
    }
    func rename(from: String, to: String) throws {
        try inner.rename(from: from, to: to)
    }
    func delete(at relativePath: String) throws {
        try inner.delete(at: relativePath)
    }
    func createDirectory(at relativePath: String) throws {
        try inner.createDirectory(at: relativePath)
    }
    func createSymbolicLink(at relativePath: String, target: String) throws {
        try inner.createSymbolicLink(at: relativePath, target: target)
    }
    func exportFile(at relativePath: String, to localURL: URL) throws {
        try inner.exportFile(at: relativePath, to: localURL)
    }
    func importFile(from localURL: URL, to relativePath: String) throws {
        try inner.importFile(from: localURL, to: relativePath)
        switch failure {
        case .throwAfterImport:
            throw DiskShelfError.fileOperation("simulated copy failure")
        case .corruptSameSize:
            let destination = inner.rootURL.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: destination)
            let corrupted = Data(data.reversed())
            try corrupted.write(to: destination)
        }
    }
    func hashFile(at relativePath: String) throws -> String {
        try inner.hashFile(at: relativePath)
    }
    func close() {
        inner.close()
    }
}

private final class FailingDeleteBackend: FileOperationBackend, @unchecked Sendable {
    let inner: MountedFileBackend

    init(inner: MountedFileBackend) {
        self.inner = inner
    }

    func metadata(at relativePath: String) throws -> BackendMetadata? {
        try inner.metadata(at: relativePath)
    }
    func children(at relativePath: String) throws -> [String] {
        try inner.children(at: relativePath)
    }
    func rename(from: String, to: String) throws {
        try inner.rename(from: from, to: to)
    }
    func delete(at relativePath: String) throws {
        throw DiskShelfError.fileOperation("simulated source delete failure")
    }
    func createDirectory(at relativePath: String) throws {
        try inner.createDirectory(at: relativePath)
    }
    func createSymbolicLink(at relativePath: String, target: String) throws {
        try inner.createSymbolicLink(at: relativePath, target: target)
    }
    func exportFile(at relativePath: String, to localURL: URL) throws {
        try inner.exportFile(at: relativePath, to: localURL)
    }
    func importFile(from localURL: URL, to relativePath: String) throws {
        try inner.importFile(from: localURL, to: relativePath)
    }
    func hashFile(at relativePath: String) throws -> String {
        try inner.hashFile(at: relativePath)
    }
    func close() {
        inner.close()
    }
}

final class CrossVolumeRulesTests: XCTestCase {
    func testValidateCrossVolumeMoveEndpointsRejectsContainment() throws {
        let base = "/tmp/diskshelf-rules-\(UUID().uuidString)"
        // Destination physically inside source folder is rejected.
        XCTAssertThrowsError(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base + "/Source",
            sourceRelativePath: "Projects",
            destinationEndpoint: base + "/Source/Projects/NestedVolume",
            destinationRelativePath: "Moved"
        ))
        // Same physical path is rejected.
        XCTAssertThrowsError(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base + "/Source",
            sourceRelativePath: "A.txt",
            destinationEndpoint: base + "/Source",
            destinationRelativePath: "A.txt"
        ))
        // A separate destination tree is allowed.
        XCTAssertNoThrow(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base + "/Source",
            sourceRelativePath: "Projects",
            destinationEndpoint: base + "/Destination",
            destinationRelativePath: "Archive/Projects"
        ))
        // The same relative path is allowed across different Volume roots.
        XCTAssertNoThrow(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base + "/Source",
            sourceRelativePath: "file.txt",
            destinationEndpoint: base + "/Destination",
            destinationRelativePath: "file.txt"
        ))
        // Sibling name prefix is not containment.
        XCTAssertNoThrow(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base + "/Source",
            sourceRelativePath: "Projects",
            destinationEndpoint: base + "/Source2",
            destinationRelativePath: "Projects"
        ))
        // Destination outside the source folder on a nested endpoint is allowed.
        XCTAssertNoThrow(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base + "/Source",
            sourceRelativePath: "Projects",
            destinationEndpoint: base + "/Source/Archive",
            destinationRelativePath: "Projects"
        ))
    }
}

final class TransferEngineTests: XCTestCase {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testTemporaryPathNames() {
        let topLevel = TransferEngine.temporaryPath(near: "file.txt", uuid: "abc")
        XCTAssertEqual(topLevel, ".diskshelf-partial-abc")
        let nested = TransferEngine.temporaryPath(near: "Archive/2026/file.txt", uuid: "abc")
        XCTAssertEqual(nested, "Archive/2026/.diskshelf-partial-abc")
    }

    func testCopyAndVerifyTreeThenCorruptionDetectedAndCleanupWorks() throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfTESrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfTEDest")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
        }
        let tree = srcRoot.appendingPathComponent("Tree", isDirectory: true)
        let sub = tree.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("same content".utf8).write(to: tree.appendingPathComponent("a.txt"))
        try Data("nested".utf8).write(to: sub.appendingPathComponent("b.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: tree.appendingPathComponent("link").path,
            withDestinationPath: "a.txt"
        )
        try FileManager.default.createDirectory(at: destRoot.appendingPathComponent("Copied"), withIntermediateDirectories: true)
        let srcBackend = MountedFileBackend(rootURL: srcRoot)
        let destBackend = MountedFileBackend(rootURL: destRoot)
        let tempPath = "Copied/.diskshelf-partial-test"

        try TransferEngine.copyAndVerify(
            sourcePath: "Tree",
            source: srcBackend,
            destinationPath: tempPath,
            destination: destBackend
        )
        let copiedTree = destRoot.appendingPathComponent("Copied/.diskshelf-partial-test")
        XCTAssertEqual(try Data(contentsOf: copiedTree.appendingPathComponent("a.txt")), Data("same content".utf8))
        XCTAssertEqual(try Data(contentsOf: copiedTree.appendingPathComponent("Sub/b.txt")), Data("nested".utf8))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: copiedTree.appendingPathComponent("link").path),
            "a.txt"
        )

        // Corrupt copied file with different bytes of the same length: SHA-256 verification fails.
        try Data("DIFF content".utf8).write(to: copiedTree.appendingPathComponent("a.txt"))
        XCTAssertThrowsError(try TransferEngine.verifyTree(
            sourcePath: "Tree",
            source: srcBackend,
            copiedPath: tempPath,
            copied: destBackend
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("SHA-256 mismatch"), error.localizedDescription)
        }

        // Restore, then test missing child detection.
        try Data("same content".utf8).write(to: copiedTree.appendingPathComponent("a.txt"))
        XCTAssertNoThrow(try TransferEngine.verifyTree(
            sourcePath: "Tree",
            source: srcBackend,
            copiedPath: tempPath,
            copied: destBackend
        ))
        try FileManager.default.removeItem(at: copiedTree.appendingPathComponent("Sub/b.txt"))
        XCTAssertThrowsError(try TransferEngine.verifyTree(
            sourcePath: "Tree",
            source: srcBackend,
            copiedPath: tempPath,
            copied: destBackend
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("folder contents differ"), error.localizedDescription)
        }

        // Cleanup removes the partial tree completely.
        XCTAssertTrue(TransferEngine.cleanupPartial(destination: destBackend, at: tempPath))
        XCTAssertNil(try destBackend.metadata(at: tempPath))
        XCTAssertTrue(TransferEngine.cleanupPartial(destination: destBackend, at: tempPath))
    }
}
