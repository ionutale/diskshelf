import XCTest
import Darwin
@testable import DiskShelfCore

private struct TestFailure: Error {}

final class StoreTransitionHardeningTests: IsolatedTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfStoreHardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func action(
        sourceVolumeID: Int64,
        kind: ScheduledActionKind = .delete,
        status: ScheduledActionStatus = .pending,
        path: String = "item.txt",
        workingTempPath: String? = nil,
        errorMessage: String? = nil,
        didOverrideConflict: Bool = false
    ) -> ScheduledAction {
        ScheduledAction(
            kind: kind,
            sourceVolumeID: sourceVolumeID,
            sourceRelativePath: path,
            destinationVolumeID: kind == .move ? sourceVolumeID : nil,
            destinationRelativePath: kind == .move ? "Archive/item.txt" : nil,
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 4, name: "item.txt"),
            status: status,
            workingTempPath: workingTempPath,
            errorMessage: errorMessage,
            didOverrideConflict: didOverrideConflict
        )
    }

    func testConditionalClaimRestoreUpdateActiveAndCancelTransitions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(kind: .folder, name: "V", identityKey: "local:v", endpoint: "/tmp/v"))
        let inserted = try await store.insertScheduledAction(action(sourceVolumeID: volume.id))
        let at = Date(timeIntervalSince1970: 1000)

        let claimedResult = try await store.claimScheduledAction(id: inserted.id, at: at)
        let claimed = try XCTUnwrap(claimedResult)
        XCTAssertEqual(claimed.status, .running)
        XCTAssertEqual(claimed.approvedAt, at)
        XCTAssertEqual(claimed.startedAt, at)
        XCTAssertFalse(claimed.didOverrideConflict)
        let secondClaim = try await store.claimScheduledAction(id: inserted.id, at: at.addingTimeInterval(1))
        XCTAssertNil(secondClaim)

        // Refresh updates must not overwrite running/final rows.
        var stale = inserted
        stale.status = .conflict
        stale.errorMessage = "stale"
        let updatedRunning = try await store.updateActiveScheduledAction(stale)
        XCTAssertFalse(updatedRunning)
        let stillRunningRaw = try await store.scheduledAction(id: inserted.id)
        let stillRunning = try XCTUnwrap(stillRunningRaw)
        XCTAssertEqual(stillRunning.status, .running)
        XCTAssertNil(stillRunning.errorMessage)

        do {
            _ = try await store.cancelScheduledAction(id: inserted.id, at: at)
            XCTFail("Expected cancel of running action to throw")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("pending or conflict"), message)
        }

        // Restore returns to the exact pre-claim row and can only affect running rows.
        let restoredFirst = try await store.restoreClaimedScheduledAction(inserted)
        XCTAssertTrue(restoredFirst)
        let restoredSecond = try await store.restoreClaimedScheduledAction(inserted)
        XCTAssertFalse(restoredSecond)
        let restoredRaw = try await store.scheduledAction(id: inserted.id)
        let restored = try XCTUnwrap(restoredRaw)
        XCTAssertEqual(restored.status, .pending)
        XCTAssertNil(restored.startedAt)
        XCTAssertNil(restored.approvedAt)

        let updatedConflict = try await store.updateActiveScheduledAction(stale)
        XCTAssertTrue(updatedConflict)
        let conflictedRaw = try await store.scheduledAction(id: inserted.id)
        let conflicted = try XCTUnwrap(conflictedRaw)
        XCTAssertEqual(conflicted.status, .conflict)
        XCTAssertEqual(conflicted.errorMessage, "stale")

        let overrideClaimedRaw = try await store.claimScheduledAction(id: inserted.id, at: at, overrideConflict: true)
        let overrideClaimed = try XCTUnwrap(overrideClaimedRaw)
        XCTAssertTrue(overrideClaimed.didOverrideConflict)
        let restoredOverride = try await store.restoreClaimedScheduledAction(conflicted)
        XCTAssertTrue(restoredOverride)
        let restoredConflictRaw = try await store.scheduledAction(id: inserted.id)
        let restoredConflict = try XCTUnwrap(restoredConflictRaw)
        XCTAssertEqual(restoredConflict.status, .conflict)
        XCTAssertEqual(restoredConflict.errorMessage, "stale")
        XCTAssertFalse(restoredConflict.didOverrideConflict)

        let cancelledRaw = try await store.cancelScheduledAction(id: inserted.id, at: at)
        let cancelled = try XCTUnwrap(cancelledRaw)
        XCTAssertEqual(cancelled.status, .cancelled)
        let updatedCancelled = try await store.updateActiveScheduledAction(stale)
        XCTAssertFalse(updatedCancelled)

        var missing = inserted
        missing.id = 999_999
        do {
            try await store.updateScheduledAction(missing)
            XCTFail("Expected notFound error")
        } catch let error as DiskShelfError {
            guard case .notFound(let detail) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(detail.contains("999999"), detail)
        }
    }

    func testClearHistoryRetainsCleanupPendingAndVolumeDeleteBlocksUntilCleanupCleared() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
        let volume = try await store.insertVolume(Volume(kind: .folder, name: "V", identityKey: "local:v", endpoint: "/tmp/v"))
        let cleanupPending = try await store.insertScheduledAction(action(
            sourceVolumeID: volume.id,
            kind: .move,
            status: .failed,
            path: "pending.txt",
            workingTempPath: "Archive/.diskshelf-partial-abc",
            errorMessage: "Copy failed"
        ))
        let completed = try await store.insertScheduledAction(action(
            sourceVolumeID: volume.id,
            status: .completed,
            path: "done.txt"
        ))
        let pending = try await store.insertScheduledAction(action(sourceVolumeID: volume.id, path: "still-pending.txt"))

        let impact = try await store.volumeDeletionImpact(volumeID: volume.id)
        XCTAssertEqual(impact.cleanupPendingCount, 1)
        XCTAssertFalse(impact.canDelete)
        let clearedFirst = try await store.clearFinalScheduledActions()
        XCTAssertEqual(clearedFirst, 1)
        let remaining = try await store.scheduledActions()
        XCTAssertTrue(remaining.contains { $0.id == pending.id })
        XCTAssertFalse(remaining.contains { $0.id == completed.id })
        let retainedRaw = try await store.scheduledAction(id: cleanupPending.id)
        let retained = try XCTUnwrap(retainedRaw)
        XCTAssertEqual(retained.workingTempPath, "Archive/.diskshelf-partial-abc")

        do {
            try await store.deleteVolume(id: volume.id)
            XCTFail("Expected volume deletion refusal while cleanup is pending")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("partial temporary copy"), message)
        }

        let didClear = try await store.clearWorkingTempPath(id: cleanupPending.id)
        XCTAssertTrue(didClear)
        let didClearAgain = try await store.clearWorkingTempPath(id: cleanupPending.id)
        XCTAssertFalse(didClearAgain)
        let clearedRaw = try await store.scheduledAction(id: cleanupPending.id)
        let cleared = try XCTUnwrap(clearedRaw)
        XCTAssertNil(cleared.workingTempPath)
        XCTAssertEqual(cleared.status, .failed)

        let impactAfter = try await store.volumeDeletionImpact(volumeID: volume.id)
        XCTAssertEqual(impactAfter.cleanupPendingCount, 0)
        XCTAssertTrue(impactAfter.canDelete)

        let clearedFinal = try await store.clearFinalScheduledActions()
        XCTAssertEqual(clearedFinal, 1)
        let afterClear = try await store.scheduledActions()
        XCTAssertEqual(afterClear.map(\.id), [pending.id])
    }
}

final class RulesAndBackendContainmentHardeningTests: IsolatedTestCase {
    private func makeTempDir(prefix: String = "DiskShelfRulesHardening") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testPathValidationRejectsScalarControlAndCombiningSlashBypasses() throws {
        for bad in [
            "", "/absolute", "~", "a//b", "a/./b", "a/../b", "a/", "a/b/",
            "safe/\u{0000}root", "safe/\u{001F}root", "safe/\u{007F}root",
            "/\u{0338}etc", "safe/\u{0338}/../escape"
        ] {
            XCTAssertThrowsError(try ScheduledActionRules.validateRelativePath(bad), "Should reject \(bad.debugDescription)")
        }
        // A combining mark after a scalar slash is still split at the real slash; no component traversal.
        XCTAssertEqual(try ScheduledActionRules.validateRelativePath("safe/\u{0338}name"), "safe/\u{0338}name")
        XCTAssertThrowsError(try ScheduledActionRules.destinationPath(folder: "docs", filename: "bad\nname"))
        XCTAssertThrowsError(try ScheduledActionRules.destinationPath(folder: "docs", filename: "a/b"))
        XCTAssertThrowsError(try ScheduledActionRules.destinationPath(folder: "docs", filename: ".."))
        XCTAssertEqual(try ScheduledActionRules.destinationPath(folder: " / ", filename: "ok.txt"), "ok.txt")
    }

    func testUniqueDestinationPathPropagatesErrorsAndIsBounded() throws {
        XCTAssertThrowsError(try ScheduledActionRules.uniqueDestinationPath(for: "a.txt") { _ in
            throw TestFailure()
        }) { error in
            XCTAssertTrue(error is TestFailure, "Unexpected error: \(error)")
        }
        XCTAssertThrowsError(try ScheduledActionRules.uniqueDestinationPath(for: "folder/a.txt") { _ in true }) { error in
            guard let dsError = error as? DiskShelfError, case .fileOperation(let message) = dsError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Unable to find an available destination name"), message)
        }
    }

    func testCanonicalizedPathAndEndpointContainmentResolveSymlinksCaseInsensitively() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let real = base.appendingPathComponent("Real", isDirectory: true)
        let nested = real.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)

        let canonical = ScheduledActionRules.canonicalizedPath(link.appendingPathComponent("Nested/child.txt").path)
        let expected = real.resolvingSymlinksInPath().appendingPathComponent("Nested/child.txt").standardizedFileURL.path
        XCTAssertEqual(canonical, expected)

        XCTAssertThrowsError(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base.path,
            sourceRelativePath: "Real",
            destinationEndpoint: link.path,
            destinationRelativePath: "Nested/Moved"
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("overlaps the source tree"), error.localizedDescription)
        }
        XCTAssertNoThrow(try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
            sourceEndpoint: base.path,
            sourceRelativePath: "Real/Nested",
            destinationEndpoint: base.path,
            destinationRelativePath: "Moved"
        ))

        XCTAssertTrue(ScheduledActionRules.endpointPathIsInside("/A/B/child", of: "/a/b"))
        XCTAssertFalse(ScheduledActionRules.endpointPathIsInside("/a/bc", of: "/a/b"))
        XCTAssertFalse(ScheduledActionRules.endpointPathIsInside("/a/b2/child", of: "/a/b"))
    }

    func testMountedFileBackendRejectsSymlinkedParentsAndFinalSymlinkHashExport() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Root", isDirectory: true)
        let outside = base.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        let insideFile = root.appendingPathComponent("inside.txt")
        try Data("inside".utf8).write(to: insideFile)
        let link = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outside.path)

        final class CloseCounter: @unchecked Sendable {
            var value = 0
        }
        let closes = CloseCounter()
        let backend = MountedFileBackend(rootURL: root) {
            closes.value += 1
        }
        XCTAssertEqual(try backend.metadata(at: "inside.txt")?.logicalSize, 6)
        XCTAssertEqual(try backend.metadata(at: "Link")?.entryType, .symlink)
        XCTAssertThrowsError(try backend.metadata(at: "Link/secret.txt")) { error in
            XCTAssertTrue(error.localizedDescription.contains("symbolic link"), error.localizedDescription)
        }
        XCTAssertThrowsError(try backend.children(at: "Link"))
        XCTAssertThrowsError(try backend.delete(at: "Link/secret.txt"))
        XCTAssertThrowsError(try backend.importFile(from: insideFile, to: "Link/copied.txt"))
        XCTAssertThrowsError(try backend.hashFile(at: "Link"))
        let exported = base.appendingPathComponent("exported.txt")
        XCTAssertThrowsError(try backend.exportFile(at: "Link", to: exported))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secret.path))
        XCTAssertEqual(try Data(contentsOf: secret), Data("secret".utf8))

        backend.close()
        backend.close()
        XCTAssertEqual(closes.value, 1)

        // A Volume root that is itself a symlink resolves to its canonical root and still enforces containment.
        let rootAlias = base.appendingPathComponent("RootAlias")
        try FileManager.default.createSymbolicLink(atPath: rootAlias.path, withDestinationPath: root.path)
        let aliasBackend = MountedFileBackend(rootURL: rootAlias)
        XCTAssertEqual(try aliasBackend.metadata(at: "inside.txt")?.logicalSize, 6)
        XCTAssertThrowsError(try aliasBackend.metadata(at: "Link/secret.txt"))
        XCTAssertThrowsError(try aliasBackend.metadata(at: "../Outside/secret.txt"))
    }

    func testFingerprintVerifierIgnoresLiveSymlinkTargetWhenNoneWasRecorded() {
        let recorded = ActionFingerprint(
            entryType: .symlink,
            logicalSize: 5,
            modifiedAt: nil,
            fileID: nil,
            symlinkTarget: nil,
            name: "link"
        )
        let live = BackendMetadata(
            entryType: .symlink,
            logicalSize: 5,
            modifiedAt: nil,
            fileID: nil,
            symlinkTarget: "SomeTarget",
            name: "link"
        )
        let result = ActionFingerprintVerifier.verify(recorded: recorded, live: live, volumeKind: .ftp)
        XCTAssertTrue(result.isMatch)
        XCTAssertFalse(result.isMissing)
    }
}

final class ExecutorHardeningTests: IsolatedTestCase {
    private func makeTempDir(prefix: String = "DiskShelfExecutorHardening") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func insertVolume(store: LibraryStore, root: URL, name: String) async throws -> Volume {
        try await store.insertVolume(Volume(kind: .folder, name: name, identityKey: "local:\(UUID().uuidString)", endpoint: root.path))
    }

    private func scanEntry(root: URL, relativePath: String) throws -> Entry {
        let result = try LocalScanner.scan(rootURL: root)
        return try XCTUnwrap(result.entries.first { $0.relativePath == relativePath })
    }

    func testCrossVolumeMoveOverrideUsesLiveReferenceAndCompletes() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfExecSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfExecDest")
        let dbDir = try makeTempDir(prefix: "DiskShelfExecDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("notes.txt")
        try Data("one".utf8).write(to: sourceFile)
        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: destRoot, name: "Destination")
        let entry = try scanEntry(root: srcRoot, relativePath: "notes.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: sourceVolume.id,
            sourceRelativePath: "notes.txt",
            destinationVolumeID: destVolume.id,
            destinationRelativePath: "moved.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))
        try Data("two-longer".utf8).write(to: sourceFile)
        let factory: ScheduledActionExecutor.BackendFactory = { volume in
            MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
        }
        let conflict = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(conflict.action.status, .conflict)
        XCTAssertFalse(conflict.action.didOverrideConflict)

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            overrideConflict: true,
            store: store,
            backendFactory: factory
        )
        XCTAssertEqual(result.action.status, .completed)
        XCTAssertTrue(result.action.didOverrideConflict)
        XCTAssertEqual(result.action.resolvedDestinationPath, "moved.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertEqual(try Data(contentsOf: destRoot.appendingPathComponent("moved.txt")), Data("two-longer".utf8))
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .completed)
        XCTAssertTrue(stored.didOverrideConflict)
    }

    func testCrossVolumeMoveDetectsSourceChangeBeforeDeleteAndPersistsResolvedDestination() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfExecSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfExecDest")
        let dbDir = try makeTempDir(prefix: "DiskShelfExecDB")
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("data.txt")
        try Data("original".utf8).write(to: sourceFile)
        let store = try makeStore(in: dbDir)
        let sourceVolume = try await insertVolume(store: store, root: srcRoot, name: "Source")
        let destVolume = try await insertVolume(store: store, root: destRoot, name: "Destination")
        let entry = try scanEntry(root: srcRoot, relativePath: "data.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: sourceVolume.id,
            sourceRelativePath: "data.txt",
            destinationVolumeID: destVolume.id,
            destinationRelativePath: "copied.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        final class MutatingDestinationBackend: FileOperationBackend, @unchecked Sendable {
            let inner: MountedFileBackend
            let sourceFile: URL
            init(inner: MountedFileBackend, sourceFile: URL) {
                self.inner = inner
                self.sourceFile = sourceFile
            }
            func metadata(at relativePath: String) throws -> BackendMetadata? { try inner.metadata(at: relativePath) }
            func children(at relativePath: String) throws -> [String] { try inner.children(at: relativePath) }
            func rename(from: String, to: String) throws {
                try inner.rename(from: from, to: to)
                // Simulate another process modifying the source after verification but before deletion.
                try Data("changed after finalize".utf8).write(to: sourceFile)
            }
            func delete(at relativePath: String) throws { try inner.delete(at: relativePath) }
            func createDirectory(at relativePath: String) throws { try inner.createDirectory(at: relativePath) }
            func createSymbolicLink(at relativePath: String, target: String) throws { try inner.createSymbolicLink(at: relativePath, target: target) }
            func exportFile(at relativePath: String, to localURL: URL) throws { try inner.exportFile(at: relativePath, to: localURL) }
            func importFile(from localURL: URL, to relativePath: String) throws { try inner.importFile(from: localURL, to: relativePath) }
            func hashFile(at relativePath: String) throws -> String { try inner.hashFile(at: relativePath) }
            func close() { inner.close() }
        }

        let result = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            backendFactory: { volume in
                let real = MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
                if volume.id == destVolume.id {
                    return MutatingDestinationBackend(inner: real, sourceFile: sourceFile)
                }
                return real
            }
        )
        XCTAssertEqual(result.action.status, .failed)
        XCTAssertEqual(result.action.resolvedDestinationPath, "copied.txt")
        XCTAssertNil(result.action.workingTempPath)
        XCTAssertTrue(result.action.errorMessage?.contains("source changed before deletion") == true, result.action.errorMessage ?? "")
        XCTAssertEqual(try Data(contentsOf: sourceFile), Data("changed after finalize".utf8))
        XCTAssertEqual(try Data(contentsOf: destRoot.appendingPathComponent("copied.txt")), Data("original".utf8))
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .failed)
        XCTAssertEqual(stored.resolvedDestinationPath, "copied.txt")
    }

    func testUnavailableBackendCreationRestoresClaimWithoutChangingAction() async throws {
        let root = try makeTempDir()
        let dbDir = try makeTempDir(prefix: "DiskShelfExecDB")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try Data("x".utf8).write(to: root.appendingPathComponent("item.txt"))
        let store = try makeStore(in: dbDir)
        let volume = try await insertVolume(store: store, root: root, name: "Source")
        let entry = try scanEntry(root: root, relativePath: "item.txt")
        let conflictAction = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "item.txt",
            fingerprint: ActionFingerprint(entry: entry),
            status: .conflict,
            errorMessage: "Conflict: old"
        ))
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: conflictAction.id,
                store: store,
                backendFactory: { _ in
                    throw DiskShelfError.unavailable("backend disappeared")
                }
            )
            XCTFail("Expected unavailable error")
        } catch let error as DiskShelfError {
            XCTAssertEqual(error, .unavailable("backend disappeared"))
        }
        let storedRaw = try await store.scheduledAction(id: conflictAction.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .conflict)
        XCTAssertEqual(stored.errorMessage, "Conflict: old")
        XCTAssertNil(stored.startedAt)
        XCTAssertNil(stored.approvedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("item.txt").path))
    }

    func testOfflineClaimRestoresConflictStateAndError() async throws {
        let dbDir = try makeTempDir(prefix: "DiskShelfExecDB")
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let store = try makeStore(in: dbDir)
        let missingEndpoint = dbDir.appendingPathComponent("OfflineVolume").path
        let volume = try await store.insertVolume(Volume(
            kind: .removable,
            name: "Offline USB",
            identityKey: "local:00000000-0000-0000-0000-000000000000:",
            endpoint: missingEndpoint
        ))
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "item.txt",
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 1, name: "item.txt"),
            status: .conflict,
            errorMessage: "Conflict: old"
        ))
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                backendFactory: { _ in throw DiskShelfError.fileOperation("must not be called") }
            )
            XCTFail("Expected unavailable error")
        } catch let error as DiskShelfError {
            guard case .unavailable = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .conflict)
        XCTAssertEqual(stored.errorMessage, "Conflict: old")
        XCTAssertNil(stored.startedAt)
        XCTAssertNil(stored.approvedAt)
    }
}

final class LibraryPathsHardeningTests: IsolatedTestCase {
    func testMountsDirectoryIsCanonicalTempLocationOutsideApplicationSupport() throws {
        let mounts = try LibraryPaths.mountsDirectory()
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        XCTAssertNotNil(realpath(mounts.path, &resolved))
        XCTAssertEqual(mounts.path, String(cString: resolved))
        XCTAssertFalse(mounts.path.hasPrefix("/var/"), mounts.path)
        XCTAssertFalse(mounts.path.contains("/Library/Application Support/DiskShelf/Mounts"), mounts.path)
        let temp = LibraryPaths.tempDirectory()
        XCTAssertEqual(mounts.path, temp.appendingPathComponent("Mounts", isDirectory: true).path)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: mounts.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }
}

final class SMBDiscoveryHardeningTests: IsolatedTestCase {
    func testServerAddressParsesFinderStyleInputs() throws {
        let bare = try SMBServerAddress.parse("192.168.1.14")
        XCTAssertEqual(bare.host, "192.168.1.14")
        XCTAssertNil(bare.share)
        XCTAssertNil(bare.username)

        let urlOnly = try SMBServerAddress.parse("smb://192.168.1.14/")
        XCTAssertEqual(urlOnly.host, "192.168.1.14")
        XCTAssertNil(urlOnly.share)

        let userAndShare = try SMBServerAddress.parse("smb://ionutale@192.168.1.14/AirPort%20Disk")
        XCTAssertEqual(userAndShare.host, "192.168.1.14")
        XCTAssertEqual(userAndShare.share, "AirPort Disk")
        XCTAssertEqual(userAndShare.username, "ionutale")

        let shareWithSubpath = try SMBServerAddress.parse("smb://host/Media/2026/photos")
        XCTAssertEqual(shareWithSubpath.host, "host")
        XCTAssertEqual(shareWithSubpath.share, "Media")

        let ipv6 = try SMBServerAddress.parse("smb://[fe80::1]/Shared%20Docs")
        XCTAssertEqual(ipv6.host, "fe80::1")
        XCTAssertEqual(ipv6.share, "Shared Docs")

        let guest = try SMBServerAddress.parse("smb://guest@host/share")
        XCTAssertNil(guest.username)

        XCTAssertThrowsError(try SMBServerAddress.parse(""))
        XCTAssertThrowsError(try SMBServerAddress.parse("smb://"))
        XCTAssertThrowsError(try SMBServerAddress.parse("smb://host:22/share"))
        XCTAssertThrowsError(try SMBServerAddress.parse("http://host/share"))
        XCTAssertThrowsError(try SMBServerAddress.parse("smb://host/bad%2Fshare"))
        XCTAssertThrowsError(try SMBServerAddress.parse("smb://host/.."))
    }

    func testMountedSMBShareParsesRemountingURLAndFiltersByHost() throws {
        let url = try XCTUnwrap(URL(string: "smb://ionutale@192.168.1.14/AirPort%20Disk"))
        let share = try XCTUnwrap(MountedSMBShare(remountingURL: url))
        XCTAssertEqual(share.host, "192.168.1.14")
        XCTAssertEqual(share.share, "AirPort Disk")
        XCTAssertEqual(share.username, "ionutale")

        let guestURL = try XCTUnwrap(URL(string: "smb://guest@NAS/Public"))
        let guestShare = try XCTUnwrap(MountedSMBShare(remountingURL: guestURL))
        XCTAssertNil(guestShare.username)
        XCTAssertEqual(guestShare.share, "Public")

        let ipv6URL = try XCTUnwrap(URL(string: "smb://[fe80::1]/Share"))
        XCTAssertEqual(MountedSMBShare(remountingURL: ipv6URL)?.host, "fe80::1")

        let otherURL = try XCTUnwrap(URL(string: "afp://host/Share"))
        XCTAssertNil(MountedSMBShare(remountingURL: otherURL))
        XCTAssertNil(MountedSMBShare(remountingURL: URL(string: "smb://host/")!))

        let shares = [share, guestShare]
        XCTAssertEqual(SMBMountedShares.matching(host: "192.168.1.14", in: shares), [share])
        XCTAssertEqual(SMBMountedShares.matching(host: "nas", in: shares), [guestShare])
        XCTAssertTrue(SMBMountedShares.matching(host: "missing", in: shares).isEmpty)
    }
}
