import XCTest
@testable import DiskShelfCore

final class ScheduledActionRecoveryTests: IsolatedTestCase {
    private func makeTempDir(prefix: String = "DiskShelfRecovery") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func sampleAction(
        kind: ScheduledActionKind = .delete,
        sourceVolumeID: Int64,
        destinationVolumeID: Int64? = nil,
        sourcePath: String = "item.txt",
        destinationPath: String? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 1000),
        status: ScheduledActionStatus = .pending,
        approvedAt: Date? = nil,
        startedAt: Date? = nil,
        completedAt: Date? = nil,
        workingTempPath: String? = nil,
        errorMessage: String? = nil
    ) -> ScheduledAction {
        ScheduledAction(
            kind: kind,
            sourceVolumeID: sourceVolumeID,
            sourceRelativePath: sourcePath,
            destinationVolumeID: destinationVolumeID,
            destinationRelativePath: destinationPath,
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 10, name: "item.txt"),
            createdAt: createdAt,
            status: status,
            approvedAt: approvedAt,
            startedAt: startedAt,
            completedAt: completedAt,
            workingTempPath: workingTempPath,
            errorMessage: errorMessage
        )
    }

    func testReconcileInterruptedRunningActionsMarksFailedAndPreservesOtherStatuses() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeStore(in: dir)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "V",
            identityKey: "local:v",
            endpoint: "/tmp/v"
        ))
        let pending = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            sourcePath: "pending.txt",
            createdAt: Date(timeIntervalSince1970: 1000),
            status: .pending
        ))
        let conflict = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            sourcePath: "conflict.txt",
            createdAt: Date(timeIntervalSince1970: 2000),
            status: .conflict,
            errorMessage: "Conflict: changed"
        ))
        let started = Date(timeIntervalSince1970: 3500)
        let running = try await store.insertScheduledAction(sampleAction(
            kind: .move,
            sourceVolumeID: volume.id,
            destinationVolumeID: volume.id,
            sourcePath: "a.txt",
            destinationPath: "b.txt",
            createdAt: Date(timeIntervalSince1970: 3000),
            status: .running,
            approvedAt: Date(timeIntervalSince1970: 3400),
            startedAt: started,
            workingTempPath: "Archive/.diskshelf-partial-abc"
        ))
        let completed = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            sourcePath: "done.txt",
            createdAt: Date(timeIntervalSince1970: 4000),
            status: .completed,
            completedAt: Date(timeIntervalSince1970: 4100)
        ))

        let reconciledAt = Date(timeIntervalSince1970: 5000)
        let reconciled = try await store.reconcileInterruptedScheduledActions(at: reconciledAt)
        XCTAssertEqual(reconciled.map(\.id), [running.id])
        let reconciledAction = try XCTUnwrap(reconciled.first)
        XCTAssertEqual(reconciledAction.status, .failed)
        XCTAssertEqual(reconciledAction.errorMessage, "Interrupted by app quit")
        XCTAssertEqual(reconciledAction.errorMessage, ScheduledActionRules.interruptedMessage)
        XCTAssertEqual(reconciledAction.completedAt, reconciledAt)
        XCTAssertEqual(reconciledAction.approvedAt, Date(timeIntervalSince1970: 3400))
        XCTAssertEqual(reconciledAction.startedAt, started)
        XCTAssertEqual(reconciledAction.workingTempPath, "Archive/.diskshelf-partial-abc")
        XCTAssertNil(reconciledAction.resultMessage)

        let storedRunningRaw = try await store.scheduledAction(id: running.id)
        let storedRunning = try XCTUnwrap(storedRunningRaw)
        XCTAssertEqual(storedRunning.status, .failed)
        XCTAssertEqual(storedRunning.errorMessage, "Interrupted by app quit")
        XCTAssertEqual(storedRunning.completedAt, reconciledAt)
        XCTAssertEqual(storedRunning.workingTempPath, "Archive/.diskshelf-partial-abc")

        let storedPending = try await store.scheduledAction(id: pending.id)
        XCTAssertEqual(storedPending?.status, .pending)
        XCTAssertNil(storedPending?.completedAt)
        let storedConflict = try await store.scheduledAction(id: conflict.id)
        XCTAssertEqual(storedConflict?.status, .conflict)
        XCTAssertEqual(storedConflict?.errorMessage, "Conflict: changed")
        let storedCompleted = try await store.scheduledAction(id: completed.id)
        XCTAssertEqual(storedCompleted?.status, .completed)

        let secondRun = try await store.reconcileInterruptedScheduledActions(at: reconciledAt.addingTimeInterval(10))
        XCTAssertTrue(secondRun.isEmpty)
    }

    func testTemporaryPathCleanupOnlineRetriesOfflineRetainsUnsafeAndPending() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let dbDir = base.appendingPathComponent("DB", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let onlineRoot = base.appendingPathComponent("OnlineVolume", isDirectory: true)
        try FileManager.default.createDirectory(at: onlineRoot.appendingPathComponent("Archive"), withIntermediateDirectories: true)
        let offlineMissingPath = base.appendingPathComponent("OfflineVolumeWillAppear", isDirectory: true)
        let offlineBackupRoot = base.appendingPathComponent("OfflineVolumeBackup", isDirectory: true)
        try FileManager.default.createDirectory(at: offlineBackupRoot.appendingPathComponent("Archive"), withIntermediateDirectories: true)

        // Online partial folder with nested content.
        let partialDir = onlineRoot.appendingPathComponent("Archive/.diskshelf-partial-dir1", isDirectory: true)
        try FileManager.default.createDirectory(at: partialDir.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: partialDir.appendingPathComponent("nested/file.txt"))
        // Online partial file at Volume root.
        let partialFile = onlineRoot.appendingPathComponent(".diskshelf-partial-file1")
        try Data("partial-file".utf8).write(to: partialFile)
        // Unsafe non-partial folder that must never be deleted.
        let precious = onlineRoot.appendingPathComponent("Archive/precious", isDirectory: true)
        try FileManager.default.createDirectory(at: precious, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: precious.appendingPathComponent("keep.txt"))
        // Pending action temp path must not be touched.
        let pendingPartial = onlineRoot.appendingPathComponent("Archive/.diskshelf-partial-pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingPartial, withIntermediateDirectories: true)

        // Backup partial tree for the offline Volume, restored when it comes online.
        let offlinePartialBackup = offlineBackupRoot.appendingPathComponent("Archive/.diskshelf-partial-offline", isDirectory: true)
        try FileManager.default.createDirectory(at: offlinePartialBackup, withIntermediateDirectories: true)
        try Data("offline".utf8).write(to: offlinePartialBackup.appendingPathComponent("file.txt"))

        let store = try makeStore(in: dbDir)
        let onlineVolume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Online",
            identityKey: "local:online",
            endpoint: onlineRoot.path
        ))
        let offlineVolume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Eventually Online",
            identityKey: "local:eventual",
            endpoint: offlineMissingPath.path
        ))

        let onlineDirAction = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: onlineVolume.id,
            destinationVolumeID: onlineVolume.id,
            sourcePath: "src1",
            destinationPath: "Archive/target1",
            createdAt: Date(timeIntervalSince1970: 1000),
            status: .failed,
            completedAt: Date(timeIntervalSince1970: 1100),
            workingTempPath: "Archive/.diskshelf-partial-dir1",
            errorMessage: "Verification failed"
        ))
        let onlineFileAction = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: onlineVolume.id,
            destinationVolumeID: onlineVolume.id,
            sourcePath: "src2",
            destinationPath: "target2",
            createdAt: Date(timeIntervalSince1970: 2000),
            status: .failed,
            completedAt: Date(timeIntervalSince1970: 2100),
            workingTempPath: ".diskshelf-partial-file1",
            errorMessage: "Copy failed"
        ))
        let unsafeAction = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: onlineVolume.id,
            destinationVolumeID: onlineVolume.id,
            sourcePath: "src3",
            destinationPath: "archive/precious",
            createdAt: Date(timeIntervalSince1970: 3000),
            status: .failed,
            completedAt: Date(timeIntervalSince1970: 3100),
            workingTempPath: "Archive/precious",
            errorMessage: "Failed"
        ))
        let pendingAction = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: onlineVolume.id,
            destinationVolumeID: onlineVolume.id,
            sourcePath: "src4",
            destinationPath: "pending-target",
            createdAt: Date(timeIntervalSince1970: 4000),
            status: .pending,
            workingTempPath: "Archive/.diskshelf-partial-pending"
        ))
        let offlineAction = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: onlineVolume.id,
            destinationVolumeID: offlineVolume.id,
            sourcePath: "src5",
            destinationPath: "Archive/offline-target",
            createdAt: Date(timeIntervalSince1970: 5000),
            status: .failed,
            completedAt: Date(timeIntervalSince1970: 5100),
            workingTempPath: "Archive/.diskshelf-partial-offline",
            errorMessage: "Interrupted by app quit"
        ))

        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] })
        let factory: ScheduledActionExecutor.BackendFactory = { volume in
            MountedFileBackend(rootURL: URL(fileURLWithPath: volume.endpoint))
        }

        let firstCleaned = await ScheduledActionRecovery.cleanupTemporaryPaths(
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )
        XCTAssertEqual(Set(firstCleaned), Set([onlineDirAction.id, onlineFileAction.id]))

        // Online partial entries were removed and their working paths cleared.
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialFile.path))
        let storedDirAction = try await store.scheduledAction(id: onlineDirAction.id)
        XCTAssertNil(storedDirAction?.workingTempPath)
        XCTAssertEqual(storedDirAction?.status, .failed)
        let storedFileAction = try await store.scheduledAction(id: onlineFileAction.id)
        XCTAssertNil(storedFileAction?.workingTempPath)

        // Unsafe path was not deleted and retains its working path.
        XCTAssertTrue(FileManager.default.fileExists(atPath: precious.appendingPathComponent("keep.txt").path))
        let storedUnsafe = try await store.scheduledAction(id: unsafeAction.id)
        XCTAssertEqual(storedUnsafe?.workingTempPath, "Archive/precious")

        // Pending action temp path was not touched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingPartial.path))
        let storedPending = try await store.scheduledAction(id: pendingAction.id)
        XCTAssertEqual(storedPending?.workingTempPath, "Archive/.diskshelf-partial-pending")
        XCTAssertEqual(storedPending?.status, .pending)

        // Offline volume's temp path is retained while it stays offline.
        let storedOffline = try await store.scheduledAction(id: offlineAction.id)
        XCTAssertEqual(storedOffline?.workingTempPath, "Archive/.diskshelf-partial-offline")

        // A second run while still offline does not report new cleanup.
        let secondCleaned = await ScheduledActionRecovery.cleanupTemporaryPaths(
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )
        XCTAssertTrue(secondCleaned.isEmpty)

        // Bring the previously offline Volume online; cleanup retries and succeeds.
        var editedVolume = offlineVolume
        editedVolume.endpoint = offlineBackupRoot.path
        editedVolume.updatedAt = Date()
        try await store.updateVolume(editedVolume)

        let retryCleaned = await ScheduledActionRecovery.cleanupTemporaryPaths(
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )
        XCTAssertEqual(retryCleaned, [offlineAction.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: offlinePartialBackup.path))
        let storedOfflineAfter = try await store.scheduledAction(id: offlineAction.id)
        XCTAssertNil(storedOfflineAfter?.workingTempPath)
        XCTAssertEqual(storedOfflineAfter?.errorMessage, "Interrupted by app quit")
    }

    func testClearHistoryDeletesOnlyFinalActions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeStore(in: dir)
        let volume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "V",
            identityKey: "local:v",
            endpoint: "/tmp/v"
        ))
        let pending = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id, sourcePath: "p", createdAt: Date(timeIntervalSince1970: 1), status: .pending
        ))
        let conflict = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id, sourcePath: "c", createdAt: Date(timeIntervalSince1970: 2), status: .conflict
        ))
        let running = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id, sourcePath: "r", createdAt: Date(timeIntervalSince1970: 3), status: .running
        ))
        let completed = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            sourcePath: "done",
            createdAt: Date(timeIntervalSince1970: 4),
            status: .completed,
            completedAt: Date(timeIntervalSince1970: 400)
        ))
        let failed = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            sourcePath: "failed",
            createdAt: Date(timeIntervalSince1970: 5),
            status: .failed,
            completedAt: Date(timeIntervalSince1970: 500),
            errorMessage: "boom"
        ))
        let cancelled = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volume.id,
            sourcePath: "cancelled",
            createdAt: Date(timeIntervalSince1970: 6),
            status: .cancelled,
            completedAt: Date(timeIntervalSince1970: 600)
        ))

        let finals = try await store.finalScheduledActions()
        XCTAssertEqual(Set(finals.map(\.id)), Set([completed.id, failed.id, cancelled.id]))
        XCTAssertEqual(finals.map(\.id), [cancelled.id, failed.id, completed.id])

        let cleared = try await store.clearFinalScheduledActions()
        XCTAssertEqual(cleared, 3)
        let remaining = try await store.scheduledActions()
        XCTAssertEqual(Set(remaining.map(\.id)), Set([pending.id, conflict.id, running.id]))
        let finalsAfterClear = try await store.finalScheduledActions()
        XCTAssertTrue(finalsAfterClear.isEmpty)
        let pendingAndConflict = try await store.pendingScheduledActions()
        XCTAssertEqual(Set(pendingAndConflict.map(\.id)), Set([pending.id, conflict.id]))
        let runningStored = try await store.scheduledAction(id: running.id)
        XCTAssertEqual(runningStored?.status, .running)
        let clearedAgain = try await store.clearFinalScheduledActions()
        XCTAssertEqual(clearedAgain, 0)
    }

    func testVolumeDeletionImpactRefusesRunningAndCascadesRelatedActions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeStore(in: dir)
        let volumeA = try await store.insertVolume(Volume(
            kind: .folder, name: "Volume A", identityKey: "local:a", endpoint: "/tmp/a"
        ))
        let volumeB = try await store.insertVolume(Volume(
            kind: .folder, name: "Volume B", identityKey: "local:b", endpoint: "/tmp/b"
        ))

        let pendingA = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volumeA.id, sourcePath: "pending-a", createdAt: Date(timeIntervalSince1970: 1), status: .pending
        ))
        let conflictMoveAtoB = try await store.insertScheduledAction(sampleAction(
            kind: .move,
            sourceVolumeID: volumeA.id,
            destinationVolumeID: volumeB.id,
            sourcePath: "a.txt",
            destinationPath: "archive/a.txt",
            createdAt: Date(timeIntervalSince1970: 2),
            status: .conflict
        ))
        let completedA = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volumeA.id,
            sourcePath: "done-a",
            createdAt: Date(timeIntervalSince1970: 3),
            status: .completed,
            completedAt: Date(timeIntervalSince1970: 30)
        ))
        let runningBtoA = try await store.insertScheduledAction(sampleAction(
            kind: .move,
            sourceVolumeID: volumeB.id,
            destinationVolumeID: volumeA.id,
            sourcePath: "b.txt",
            destinationPath: "incoming/b.txt",
            createdAt: Date(timeIntervalSince1970: 4),
            status: .running
        ))
        let failedB = try await store.insertScheduledAction(sampleAction(
            sourceVolumeID: volumeB.id,
            sourcePath: "failed-b",
            createdAt: Date(timeIntervalSince1970: 5),
            status: .failed,
            completedAt: Date(timeIntervalSince1970: 50),
            errorMessage: "boom"
        ))

        let impactA = try await store.volumeDeletionImpact(volumeID: volumeA.id)
        XCTAssertEqual(impactA.pendingCount, 1)
        XCTAssertEqual(impactA.conflictCount, 1)
        XCTAssertEqual(impactA.runningCount, 1)
        XCTAssertEqual(impactA.finalCount, 1)
        XCTAssertEqual(impactA.cascadeCount, 2)
        XCTAssertEqual(impactA.totalCount, 4)
        XCTAssertFalse(impactA.canDelete)

        let impactB = try await store.volumeDeletionImpact(volumeID: volumeB.id)
        XCTAssertEqual(impactB.pendingCount, 0)
        XCTAssertEqual(impactB.conflictCount, 1)
        XCTAssertEqual(impactB.runningCount, 1)
        XCTAssertEqual(impactB.finalCount, 1)
        XCTAssertEqual(impactB.cascadeCount, 1)
        XCTAssertEqual(impactB.totalCount, 3)
        XCTAssertFalse(impactB.canDelete)

        // Refuses delete while a running action references the Volume (as source or destination).
        for volume in [volumeA, volumeB] {
            do {
                try await store.deleteVolume(id: volume.id)
                XCTFail("Expected delete refusal for running action on Volume \(volume.name)")
            } catch let error as DiskShelfError {
                guard case .invalidInput(let message) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertTrue(message.contains("running"), message)
            }
        }
        let volumesAfterRefusal = try await store.volumes()
        XCTAssertEqual(Set(volumesAfterRefusal.map(\.id)), Set([volumeA.id, volumeB.id]))
        let actionsAfterRefusal = try await store.scheduledActions()
        XCTAssertEqual(actionsAfterRefusal.count, 5)

        // Execution finishes/fails the running action -> Volume A becomes deletable.
        var finishedRunning = runningBtoA
        finishedRunning.status = .failed
        finishedRunning.errorMessage = "Interrupted by app quit"
        finishedRunning.completedAt = Date(timeIntervalSince1970: 60)
        try await store.updateScheduledAction(finishedRunning)

        let impactAUnblocked = try await store.volumeDeletionImpact(volumeID: volumeA.id)
        XCTAssertTrue(impactAUnblocked.canDelete)
        XCTAssertEqual(impactAUnblocked.runningCount, 0)
        XCTAssertEqual(impactAUnblocked.finalCount, 2)

        try await store.deleteVolume(id: volumeA.id)
        let remainingVolumes = try await store.volumes()
        XCTAssertEqual(remainingVolumes.map(\.id), [volumeB.id])
        let remainingActions = try await store.scheduledActions()
        // Every action referencing A (source or destination) cascades; only B's own failed action remains.
        XCTAssertEqual(remainingActions.map(\.id), [failedB.id])
        XCTAssertFalse(remainingActions.contains { $0.id == pendingA.id })
        XCTAssertFalse(remainingActions.contains { $0.id == conflictMoveAtoB.id })
        XCTAssertFalse(remainingActions.contains { $0.id == completedA.id })
        XCTAssertFalse(remainingActions.contains { $0.id == runningBtoA.id })

        let impactBAfter = try await store.volumeDeletionImpact(volumeID: volumeB.id)
        XCTAssertTrue(impactBAfter.canDelete)
        XCTAssertEqual(impactBAfter.finalCount, 1)
        XCTAssertEqual(impactBAfter.cascadeCount, 0)

        try await store.deleteVolume(id: volumeB.id)
        let finalVolumes = try await store.volumes()
        let finalActions = try await store.scheduledActions()
        XCTAssertTrue(finalVolumes.isEmpty)
        XCTAssertTrue(finalActions.isEmpty)
    }

    func testSafeTemporaryPathValidation() {
        XCTAssertTrue(ScheduledActionRecovery.isSafeTemporaryPath("Archive/.diskshelf-partial-abc"))
        XCTAssertTrue(ScheduledActionRecovery.isSafeTemporaryPath(".diskshelf-partial-file"))
        XCTAssertFalse(ScheduledActionRecovery.isSafeTemporaryPath(".diskshelf-partial-"))
        XCTAssertFalse(ScheduledActionRecovery.isSafeTemporaryPath("Archive/precious"))
        XCTAssertFalse(ScheduledActionRecovery.isSafeTemporaryPath("../.diskshelf-partial-escape"))
        XCTAssertFalse(ScheduledActionRecovery.isSafeTemporaryPath("/abs/.diskshelf-partial-abc"))
        XCTAssertFalse(ScheduledActionRecovery.isSafeTemporaryPath("Archive/.diskshelf-partial-abc/child"))
    }
}
