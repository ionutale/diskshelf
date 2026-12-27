import XCTest
@testable import DiskShelfCore

final class VolumeAvailabilityCheckerTests: IsolatedTestCase {
    private func makeTempDir(prefix: String = "DiskShelfAvailability") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func folderVolume(endpoint: String, name: String = "Folder") -> Volume {
        Volume(kind: .folder, name: name, identityKey: "local:test:\(name)", endpoint: endpoint)
    }

    private func removableVolume(endpoint: String, identityKey: String, name: String = "Removable") -> Volume {
        Volume(kind: .removable, name: name, identityKey: identityKey, endpoint: endpoint)
    }

    private func mountedVolumeUUID(for url: URL) -> String {
        let info = VolumeIdentity.localVolumeInfo(for: url)
        return VolumeAvailabilityChecker.parseLocalIdentity(info.identityKey)?.uuid ?? info.volumeUUID?.lowercased() ?? ""
    }

    func testParseLocalIdentity() {
        let parsed = VolumeAvailabilityChecker.parseLocalIdentity("local:ABC-123:Folder/Sub Folder")
        XCTAssertEqual(parsed?.uuid, "abc-123")
        XCTAssertEqual(parsed?.relativePath, "Folder/Sub Folder")
        XCTAssertEqual(VolumeAvailabilityChecker.parseLocalIdentity("local:ABC-123:")?.relativePath, "")
        XCTAssertNil(VolumeAvailabilityChecker.parseLocalIdentity("local::x"))
        XCTAssertNil(VolumeAvailabilityChecker.parseLocalIdentity("smb:host/share"))
        XCTAssertNil(VolumeAvailabilityChecker.parseLocalIdentity("local:no-colon"))
    }

    func testFolderAvailabilityPresentMissingAndNotDirectory() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] })

        let online = checker.check(folderVolume(endpoint: root.path))
        XCTAssertEqual(online, .online)
        XCTAssertEqual(checker.resolveLocalRoot(for: folderVolume(endpoint: root.path))?.path, root.standardizedFileURL.path)

        let missingPath = root.appendingPathComponent("DoesNotExist").path
        let missing = checker.check(folderVolume(endpoint: missingPath))
        guard case .offline(let reason) = missing else {
            return XCTFail("Expected offline for missing folder")
        }
        XCTAssertTrue(reason.contains("does not exist"), reason)
        XCTAssertNil(checker.resolveLocalRoot(for: folderVolume(endpoint: missingPath)))

        let file = root.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        let notDir = checker.check(folderVolume(endpoint: file.path))
        guard case .offline(let fileReason) = notDir else {
            return XCTFail("Expected offline for file path")
        }
        XCTAssertTrue(fileReason.contains("not a folder"), fileReason)
    }

    func testFolderUnreadableIsOffline() throws {
        if getuid() == 0 { throw XCTSkip("Root can read mode-000 directories") }
        let parent = try makeTempDir()
        let root = parent.appendingPathComponent("Unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            _ = chmod(root.path, 0o700)
            try? FileManager.default.removeItem(at: parent)
        }
        XCTAssertEqual(chmod(root.path, 0o000), 0)
        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] })
        let availability = checker.check(folderVolume(endpoint: root.path))
        guard case .offline(let reason) = availability else {
            return XCTFail("Expected offline for unreadable folder")
        }
        XCTAssertTrue(reason.contains("not readable"), reason)
    }

    func testRemovableUsesStoredEndpointWhenPresent() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] })
        let volume = removableVolume(endpoint: root.path, identityKey: "local:ignored:whatever")
        XCTAssertEqual(checker.check(volume), .online)
        XCTAssertEqual(checker.resolveLocalRoot(for: volume)?.path, root.standardizedFileURL.path)
    }

    func testRemovableFallsBackToMountedVolumeByUUIDAndReconstructsRelativeRoot() throws {
        let mount = try makeTempDir(prefix: "DiskShelfMount")
        defer { try? FileManager.default.removeItem(at: mount) }
        let rootFolder = mount.appendingPathComponent("RootFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: rootFolder, withIntermediateDirectories: true)
        let uuid = mountedVolumeUUID(for: mount)
        XCTAssertFalse(uuid.isEmpty)

        let missingEndpoint = mount.appendingPathComponent("StoredPath-\(UUID().uuidString)").path
        let checker = VolumeAvailabilityChecker(mountedVolumes: { [mount] })
        let volume = removableVolume(endpoint: missingEndpoint, identityKey: "local:\(uuid):RootFolder")
        XCTAssertEqual(checker.check(volume), .online)
        XCTAssertEqual(checker.resolveLocalRoot(for: volume)?.path, rootFolder.standardizedFileURL.path)

        // Relative root at the mount root.
        let rootVolume = removableVolume(endpoint: missingEndpoint, identityKey: "local:\(uuid):")
        XCTAssertEqual(checker.check(rootVolume), .online)
        XCTAssertEqual(checker.resolveLocalRoot(for: rootVolume)?.path, mount.standardizedFileURL.path)
    }

    func testRemovableFallbackOfflineReasons() throws {
        let mount = try makeTempDir(prefix: "DiskShelfMount")
        defer { try? FileManager.default.removeItem(at: mount) }
        let uuid = mountedVolumeUUID(for: mount)
        let missingEndpoint = mount.appendingPathComponent("StoredPath-\(UUID().uuidString)").path
        let checker = VolumeAvailabilityChecker(mountedVolumes: { [mount] })

        let missingRelative = removableVolume(endpoint: missingEndpoint, identityKey: "local:\(uuid):MissingFolder")
        guard case .offline(let relativeReason) = checker.check(missingRelative) else {
            return XCTFail("Expected offline for missing relative folder")
        }
        XCTAssertTrue(relativeReason.contains("was not found on mounted Volume"), relativeReason)

        let unmatched = removableVolume(
            endpoint: missingEndpoint,
            identityKey: "local:00000000-0000-0000-0000-000000000000:Root"
        )
        guard case .offline(let unmatchedReason) = checker.check(unmatched) else {
            return XCTFail("Expected offline for unmatched UUID")
        }
        XCTAssertTrue(unmatchedReason.contains("not mounted"), unmatchedReason)

        let invalidIdentity = removableVolume(endpoint: missingEndpoint, identityKey: "not-a-local-identity")
        guard case .offline(let invalidReason) = checker.check(invalidIdentity) else {
            return XCTFail("Expected offline for invalid identity")
        }
        XCTAssertTrue(invalidReason.contains("not mounted"), invalidReason)

        let endpointIsFile = mount.appendingPathComponent("plain.txt")
        try Data("x".utf8).write(to: endpointIsFile)
        let fileEndpoint = removableVolume(endpoint: endpointIsFile.path, identityKey: "local:\(uuid):")
        guard case .offline(let fileReason) = checker.check(fileEndpoint) else {
            return XCTFail("Expected offline for file endpoint")
        }
        XCTAssertTrue(fileReason.contains("not a folder"), fileReason)
    }

    func testCheckAllReturnsResultPerVolume() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        var online = folderVolume(endpoint: root.path, name: "Online")
        online.id = 1
        var offline = folderVolume(endpoint: root.appendingPathComponent("Missing").path, name: "Offline")
        offline.id = 2
        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] })
        let results = await checker.checkAll([online, offline])
        XCTAssertEqual(results[online.id], .online)
        if case .offline(let reason) = results[offline.id] {
            XCTAssertTrue(reason.contains("does not exist"))
        } else {
            XCTFail("Expected offline result")
        }
    }

    func testVolumeBackendFactoryUsesRemovableFallbackRoot() throws {
        let mount = try makeTempDir(prefix: "DiskShelfMount")
        defer { try? FileManager.default.removeItem(at: mount) }
        let rootFolder = mount.appendingPathComponent("RootFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: rootFolder, withIntermediateDirectories: true)
        let file = rootFolder.appendingPathComponent("inside.txt")
        try Data("hello".utf8).write(to: file)

        let uuid = mountedVolumeUUID(for: mount)
        let missingEndpoint = mount.appendingPathComponent("StoredPath-\(UUID().uuidString)").path
        let volume = Volume(
            id: 7,
            kind: .removable,
            name: "USB",
            identityKey: "local:\(uuid):RootFolder",
            endpoint: missingEndpoint
        )
        let factory = VolumeBackendFactory(
            credentialStore: InMemoryCredentialStore(),
            mounter: NoopMounting(),
            mountedVolumes: { [mount] }
        )
        let backend = try factory.makeBackend(for: volume)
        defer { backend.close() }
        let metadata = try backend.metadata(at: "inside.txt")
        XCTAssertEqual(metadata?.entryType, .file)
        XCTAssertEqual(metadata?.logicalSize, 5)
        let hash = try backend.hashFile(at: "inside.txt")
        XCTAssertEqual(hash.count, 64)
    }

    func testVolumeBackendFactoryThrowsOfflineForMissingRemovable() throws {
        let factory = VolumeBackendFactory(
            credentialStore: InMemoryCredentialStore(),
            mounter: NoopMounting(),
            mountedVolumes: { [] }
        )
        let volume = Volume(
            id: 8,
            kind: .removable,
            name: "USB",
            identityKey: "local:00000000-0000-0000-0000-000000000000:",
            endpoint: "/Volumes/DefinitelyNotMounted-\(UUID().uuidString)"
        )
        do {
            _ = try factory.makeBackend(for: volume)
            XCTFail("Expected offline failure")
        } catch let error as DiskShelfError {
            guard case .unavailable(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("not mounted"), message)
        }
    }
}

final class ScheduledActionEvaluatorTests: IsolatedTestCase {
    private let modified = Date(timeIntervalSince1970: 5000)

    private func action(status: ScheduledActionStatus, errorMessage: String? = nil) -> ScheduledAction {
        ScheduledAction(
            id: 1,
            kind: .delete,
            sourceVolumeID: 10,
            sourceRelativePath: "file.txt",
            fingerprint: ActionFingerprint(
                entryType: .file,
                logicalSize: 10,
                modifiedAt: modified,
                fileID: 99,
                name: "file.txt"
            ),
            status: status,
            errorMessage: errorMessage
        )
    }

    private func live(size: Int64 = 10, modifiedAt: Date? = nil, fileID: UInt64? = 99) -> BackendMetadata {
        BackendMetadata(
            entryType: .file,
            logicalSize: size,
            modifiedAt: modifiedAt ?? modified,
            fileID: fileID,
            name: "file.txt"
        )
    }

    func testMatchingPendingStaysPending() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: action(status: .pending),
            availability: .online,
            live: live(),
            volumeKind: .folder
        )
        XCTAssertEqual(evaluation.action.status, .pending)
        XCTAssertNil(evaluation.action.errorMessage)
        XCTAssertFalse(evaluation.isMissingSource)
    }

    func testMismatchPendingBecomesConflict() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: action(status: .pending),
            availability: .online,
            live: live(size: 11),
            volumeKind: .folder
        )
        XCTAssertEqual(evaluation.action.status, .conflict)
        XCTAssertTrue(evaluation.action.errorMessage?.hasPrefix("Conflict:") == true)
        XCTAssertTrue(evaluation.action.errorMessage?.contains("Size changed") == true)
        XCTAssertFalse(evaluation.isMissingSource)
    }

    func testConflictReturnsToPendingWhenMetadataMatchesAgain() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: action(status: .conflict, errorMessage: "Conflict: Size changed (was 10, now 11)"),
            availability: .online,
            live: live(),
            volumeKind: .folder
        )
        XCTAssertEqual(evaluation.action.status, .pending)
        XCTAssertNil(evaluation.action.errorMessage)
        XCTAssertNil(evaluation.action.completedAt)
        XCTAssertFalse(evaluation.isMissingSource)
    }

    func testOfflineVolumePreservesExistingConflictState() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: action(status: .conflict, errorMessage: "Conflict: Modified time changed"),
            availability: .offline(reason: "not mounted"),
            live: nil,
            volumeKind: .removable
        )
        XCTAssertEqual(evaluation.action.status, .conflict)
        XCTAssertEqual(evaluation.action.errorMessage, "Conflict: Modified time changed")
        XCTAssertFalse(evaluation.isMissingSource)
    }

    func testMissingSourceIsConflictAndReportedAsMissing() {
        let evaluation = ScheduledActionEvaluator.evaluate(
            action: action(status: .pending),
            availability: .online,
            live: nil,
            volumeKind: .folder
        )
        XCTAssertEqual(evaluation.action.status, .conflict)
        XCTAssertEqual(evaluation.action.errorMessage, ScheduledActionRules.missingSourceMessage)
        XCTAssertTrue(evaluation.isMissingSource)
    }
}

private struct NoopMounting: SMBMounting {
    func mount(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        mountPoint
    }
    func unmount(_ mountPoint: URL) -> Bool { true }
}
