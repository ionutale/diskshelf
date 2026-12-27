import XCTest
@testable import DiskShelfCore

final class RecordingSMBMounter: SMBMounting, @unchecked Sendable {
    struct Request: Equatable, Sendable {
        let host: String
        let share: String
        let username: String?
        let password: String?
        let mountPoint: String
    }

    private let lock = NSLock()
    private var _requests: [Request] = []
    private var _unmounts: [String] = []
    private var _handler: (@Sendable (Request) throws -> URL)?

    var handler: (@Sendable (Request) throws -> URL)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _handler
        }
        set {
            lock.lock()
            _handler = newValue
            lock.unlock()
        }
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var unmounts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _unmounts
    }

    func mount(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        let request = Request(
            host: host,
            share: share,
            username: username,
            password: password,
            mountPoint: mountPoint.path
        )
        lock.lock()
        _requests.append(request)
        let currentHandler = _handler
        lock.unlock()
        if let currentHandler {
            return try currentHandler(request)
        }
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        return mountPoint
    }

    func unmount(_ mountPoint: URL) {
        lock.lock()
        _unmounts.append(mountPoint.path)
        lock.unlock()
    }
}

private struct ThrowingCredentialStore: CredentialStore {
    func setPassword(_ password: String?, forKey key: String) throws {
        throw DiskShelfError.keychain("Keychain locked")
    }
    func password(forKey key: String) throws -> String? {
        throw DiskShelfError.keychain("Keychain locked")
    }
    func deletePassword(forKey key: String) throws {
        throw DiskShelfError.keychain("Keychain locked")
    }
}

final class SMBAvailabilityTests: XCTestCase {
    private func makeTempDir(prefix: String = "DiskShelfSMB") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeVolumeWithMatchingShare(username: String? = "alice", endpoint: String? = nil) -> Volume {
        let share = "Media-\(UUID().uuidString.prefix(8))"
        return Volume(
            kind: .smb,
            name: "NAS Media",
            identityKey: VolumeIdentity.smbIdentity(host: "nas.local", share: share),
            endpoint: endpoint ?? VolumeIdentity.smbEndpoint(host: "nas.local", share: share),
            username: username
        )
    }

    private func storePassword(_ password: String, for volume: Volume, in store: InMemoryCredentialStore) throws {
        try store.setPassword(password, forKey: DefaultContentHasher.key(for: volume))
    }

    func testSMBAvailabilityMountsWithCredentialsListsAndUnmounts() throws {
        let mounter = RecordingSMBMounter()
        let credentials = InMemoryCredentialStore()
        let volume = makeVolumeWithMatchingShare(username: "alice")
        try storePassword("secret", for: volume, in: credentials)
        let checker = VolumeAvailabilityChecker(
            mountedVolumes: { [] },
            credentialStore: credentials,
            mounter: mounter
        )

        let availability = checker.check(volume)
        XCTAssertEqual(availability, .online)
        XCTAssertEqual(mounter.requests.count, 1)
        let request = try XCTUnwrap(mounter.requests.first)
        XCTAssertEqual(request.host, "nas.local")
        XCTAssertEqual(request.share, String(volume.endpoint.split(separator: "/").last!))
        XCTAssertEqual(request.username, "alice")
        XCTAssertEqual(request.password, "secret")
        XCTAssertTrue(request.mountPoint.contains("check-\(volume.uuid)"), request.mountPoint)
        XCTAssertEqual(mounter.unmounts, [request.mountPoint])
        // Temporary dedicated mount point is cleaned up.
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.mountPoint))
    }

    func testSMBGuestWithoutCredentialsCanBeOnline() throws {
        let mounter = RecordingSMBMounter()
        let credentials = InMemoryCredentialStore()
        let volume = makeVolumeWithMatchingShare(username: nil)
        let checker = VolumeAvailabilityChecker(
            mountedVolumes: { [] },
            credentialStore: credentials,
            mounter: mounter
        )
        XCTAssertEqual(checker.check(volume), .online)
        let request = try XCTUnwrap(mounter.requests.first)
        XCTAssertNil(request.username)
        XCTAssertNil(request.password)
        XCTAssertEqual(mounter.unmounts.count, 1)
    }

    func testSMBAvailabilityOfflineReasons() throws {
        let credentials = InMemoryCredentialStore()

        // Missing credentials for a named user.
        let mounter = RecordingSMBMounter()
        let missingCredsVolume = makeVolumeWithMatchingShare(username: "alice")
        var checker = VolumeAvailabilityChecker(
            mountedVolumes: { [] },
            credentialStore: credentials,
            mounter: mounter
        )
        if case .offline(let reason) = checker.check(missingCredsVolume) {
            XCTAssertTrue(reason.contains("Missing stored credentials"), reason)
        } else {
            XCTFail("Expected offline for missing credentials")
        }
        XCTAssertTrue(mounter.requests.isEmpty)

        // Keychain read error.
        let throwingMounter = RecordingSMBMounter()
        let throwingVolume = makeVolumeWithMatchingShare(username: "alice")
        checker = VolumeAvailabilityChecker(
            mountedVolumes: { [] },
            credentialStore: ThrowingCredentialStore(),
            mounter: throwingMounter
        )
        if case .offline(let reason) = checker.check(throwingVolume) {
            XCTAssertTrue(reason.contains("Unable to read SMB credentials"), reason)
        } else {
            XCTFail("Expected offline for credential read error")
        }
        XCTAssertTrue(throwingMounter.requests.isEmpty)

        // Invalid endpoint.
        let invalidVolume = makeVolumeWithMatchingShare(username: "alice", endpoint: "not a valid url")
        let invalidMounter = RecordingSMBMounter()
        checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: invalidMounter)
        if case .offline(let reason) = checker.check(invalidVolume) {
            XCTAssertTrue(reason.contains("Invalid SMB endpoint"), reason)
        } else {
            XCTFail("Expected offline for invalid endpoint")
        }
        XCTAssertTrue(invalidMounter.requests.isEmpty)

        // Mount failure.
        let failingMounter = RecordingSMBMounter()
        failingMounter.handler = { _ in throw DiskShelfError.smb("authentication failed") }
        let mountFailureVolume = makeVolumeWithMatchingShare(username: "alice")
        try storePassword("wrong", for: mountFailureVolume, in: credentials)
        checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: failingMounter)
        if case .offline(let reason) = checker.check(mountFailureVolume) {
            XCTAssertTrue(reason.contains("SMB mount failed"), reason)
            XCTAssertTrue(reason.contains("authentication failed"), reason)
        } else {
            XCTFail("Expected offline for mount failure")
        }
        XCTAssertEqual(failingMounter.requests.count, 1)
        XCTAssertTrue(failingMounter.unmounts.isEmpty)

        // Mounted URL is not a directory.
        let invalidMountedMounter = RecordingSMBMounter()
        let nonexistentMountedURL = try makeTempDir().appendingPathComponent("Missing")
        invalidMountedMounter.handler = { _ in nonexistentMountedURL }
        let inaccessibleVolume = makeVolumeWithMatchingShare(username: "alice")
        try storePassword("secret", for: inaccessibleVolume, in: credentials)
        checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: invalidMountedMounter)
        if case .offline(let reason) = checker.check(inaccessibleVolume) {
            XCTAssertTrue(reason.contains("not accessible"), reason)
        } else {
            XCTFail("Expected offline for inaccessible mount")
        }
        XCTAssertEqual(invalidMountedMounter.unmounts, [nonexistentMountedURL.path])
    }
}

final class SMBBackendFactoryTests: XCTestCase {
    private func makeTempDir(prefix: String = "DiskShelfSMBAction") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func smbVolume() -> Volume {
        let share = "Media-\(UUID().uuidString.prefix(8))"
        return Volume(
            kind: .smb,
            name: "NAS Media",
            identityKey: VolumeIdentity.smbIdentity(host: "nas.local", share: share),
            endpoint: VolumeIdentity.smbEndpoint(host: "nas.local", share: share),
            username: "alice"
        )
    }

    func testFactoryMountsSMBBackendAndUnmountsOnClose() throws {
        let sharedRoot = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sharedRoot)
        }
        let file = sharedRoot.appendingPathComponent("data.txt")
        try Data("hello".utf8).write(to: file)

        let mounter = RecordingSMBMounter()
        mounter.handler = { _ in sharedRoot }
        let credentials = InMemoryCredentialStore()
        let volume = smbVolume()
        try credentials.setPassword("secret", forKey: DefaultContentHasher.key(for: volume))
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: mounter)

        let backend = try factory.makeBackend(for: volume)
        let metadata = try backend.metadata(at: "data.txt")
        XCTAssertEqual(metadata?.entryType, .file)
        XCTAssertEqual(metadata?.logicalSize, 5)
        XCTAssertEqual(try backend.hashFile(at: "data.txt").count, 64)
        XCTAssertEqual(mounter.requests.count, 1)
        let request = try XCTUnwrap(mounter.requests.first)
        XCTAssertEqual(request.host, "nas.local")
        XCTAssertEqual(request.username, "alice")
        XCTAssertEqual(request.password, "secret")
        XCTAssertTrue(request.mountPoint.contains("action-\(volume.uuid)"), request.mountPoint)
        XCTAssertTrue(mounter.unmounts.isEmpty)

        backend.close()
        XCTAssertEqual(mounter.unmounts, [sharedRoot.path])
    }

    func testFactoryRejectsMissingSMBCredentialsAndMountFailure() throws {
        let mounter = RecordingSMBMounter()
        let credentials = InMemoryCredentialStore()
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: mounter)
        let volume = smbVolume()

        do {
            _ = try factory.makeBackend(for: volume)
            XCTFail("Expected missing credentials error")
        } catch let error as DiskShelfError {
            guard case .smb(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Missing stored credentials"), message)
        }
        XCTAssertTrue(mounter.requests.isEmpty)

        try credentials.setPassword("secret", forKey: DefaultContentHasher.key(for: volume))
        mounter.handler = { _ in throw DiskShelfError.smb("mount failed for test") }
        do {
            _ = try factory.makeBackend(for: volume)
            XCTFail("Expected mount failure")
        } catch let error as DiskShelfError {
            guard case .smb(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("mount failed for test"), message)
        }
        XCTAssertEqual(mounter.requests.count, 1)
        XCTAssertTrue(mounter.unmounts.isEmpty)
    }
}

final class SMBActionExecutorTests: XCTestCase {
    private func makeTempDir(prefix: String = "DiskShelfSMBAction") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func insertSMBVolume(store: LibraryStore, name: String = "NAS Media") async throws -> Volume {
        let share = "Media-\(UUID().uuidString.prefix(8))"
        return try await store.insertVolume(Volume(
            kind: .smb,
            name: name,
            identityKey: VolumeIdentity.smbIdentity(host: "nas.local", share: share),
            endpoint: VolumeIdentity.smbEndpoint(host: "nas.local", share: share),
            username: "alice"
        ))
    }

    private func insertLocalVolume(store: LibraryStore, root: URL, name: String = "Local") async throws -> Volume {
        try await store.insertVolume(Volume(
            kind: .folder,
            name: name,
            identityKey: "local:\(UUID().uuidString)",
            endpoint: root.path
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

    private func prepareSMB(
        root: URL,
        volume: Volume,
        credentials: InMemoryCredentialStore,
        mounter: RecordingSMBMounter,
        password: String = "secret"
    ) throws {
        try credentials.setPassword(password, forKey: DefaultContentHasher.key(for: volume))
        mounter.handler = { _ in root }
    }

    func testSMBSameVolumeDeleteMountsExecutesAndUnmounts() async throws {
        let sharedRoot = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sharedRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let target = sharedRoot.appendingPathComponent("old.txt")
        try Data("delete me".utf8).write(to: target)

        let store = try makeStore(in: dbDir)
        let volume = try await insertSMBVolume(store: store)
        let credentials = InMemoryCredentialStore()
        let mounter = RecordingSMBMounter()
        try prepareSMB(root: sharedRoot, volume: volume, credentials: credentials, mounter: mounter)
        let entry = try scanEntry(root: sharedRoot, relativePath: "old.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "old.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: mounter)
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker
        ) { volume in
            try factory.makeBackend(for: volume)
        }

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [volume.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(mounter.requests.count, 2) // availability check + execution session
        XCTAssertEqual(mounter.unmounts.count, 2)
        XCTAssertTrue(mounter.unmounts.allSatisfy { $0 == sharedRoot.path })
        XCTAssertTrue(mounter.requests.allSatisfy { $0.password == "secret" && $0.username == "alice" })
    }

    func testSMBSameVolumeMoveAutoRenamesAndUnmounts() async throws {
        let sharedRoot = try makeTempDir()
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sharedRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let inbox = sharedRoot.appendingPathComponent("Inbox", isDirectory: true)
        let archive = sharedRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let source = inbox.appendingPathComponent("report.pdf")
        let existing = archive.appendingPathComponent("report.pdf")
        try Data("new report".utf8).write(to: source)
        try Data("existing report".utf8).write(to: existing)

        let store = try makeStore(in: dbDir)
        let volume = try await insertSMBVolume(store: store)
        let credentials = InMemoryCredentialStore()
        let mounter = RecordingSMBMounter()
        try prepareSMB(root: sharedRoot, volume: volume, credentials: credentials, mounter: mounter)
        let entry = try scanEntry(root: sharedRoot, relativePath: "Inbox/report.pdf")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: volume.id,
            sourceRelativePath: "Inbox/report.pdf",
            destinationVolumeID: volume.id,
            destinationRelativePath: "Archive/report.pdf",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: mounter)
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker
        ) { volume in
            try factory.makeBackend(for: volume)
        }

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [volume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/report 2.pdf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing report".utf8))
        XCTAssertEqual(
            try Data(contentsOf: archive.appendingPathComponent("report 2.pdf")),
            Data("new report".utf8)
        )
        XCTAssertEqual(mounter.requests.count, 2)
        XCTAssertEqual(mounter.unmounts.count, 2)
    }

    func testSMBToLocalCrossVolumeMoveCopiesVerifiesDeletesAndUnmounts() async throws {
        let sharedRoot = try makeTempDir(prefix: "DiskShelfSMBBridgeSrc")
        let destRoot = try makeTempDir(prefix: "DiskShelfSMBBridgeDst")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sharedRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let docs = sharedRoot.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let sourceFile = docs.appendingPathComponent("file.txt")
        try Data("smb to local".utf8).write(to: sourceFile)
        let archive = destRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let store = try makeStore(in: dbDir)
        let smbVolume = try await insertSMBVolume(store: store)
        let localVolume = try await insertLocalVolume(store: store, root: destRoot)
        let credentials = InMemoryCredentialStore()
        let mounter = RecordingSMBMounter()
        try prepareSMB(root: sharedRoot, volume: smbVolume, credentials: credentials, mounter: mounter)
        let entry = try scanEntry(root: sharedRoot, relativePath: "docs/file.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: smbVolume.id,
            sourceRelativePath: "docs/file.txt",
            destinationVolumeID: localVolume.id,
            destinationRelativePath: "Archive/file.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: mounter)
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker
        ) { volume in
            try factory.makeBackend(for: volume)
        }

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [smbVolume.id, localVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/file.txt")
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertEqual(
            try Data(contentsOf: archive.appendingPathComponent("file.txt")),
            Data("smb to local".utf8)
        )
        XCTAssertEqual(hiddenPartialNames(in: archive), [])
        XCTAssertEqual(mounter.requests.count, 2)
        XCTAssertEqual(mounter.unmounts.count, 2)
    }

    func testLocalToSMBCrossVolumeMoveCopiesVerifiesDeletesAndUnmounts() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSMBBridgeSrc")
        let sharedRoot = try makeTempDir(prefix: "DiskShelfSMBBridgeDst")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: sharedRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("file.txt")
        try Data("local to smb".utf8).write(to: sourceFile)
        let archive = sharedRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let store = try makeStore(in: dbDir)
        let localVolume = try await insertLocalVolume(store: store, root: srcRoot)
        let smbVolume = try await insertSMBVolume(store: store)
        let credentials = InMemoryCredentialStore()
        let mounter = RecordingSMBMounter()
        try prepareSMB(root: sharedRoot, volume: smbVolume, credentials: credentials, mounter: mounter)
        let entry = try scanEntry(root: srcRoot, relativePath: "file.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: localVolume.id,
            sourceRelativePath: "file.txt",
            destinationVolumeID: smbVolume.id,
            destinationRelativePath: "Archive/file.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: mounter)
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker
        ) { volume in
            try factory.makeBackend(for: volume)
        }

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [localVolume.id, smbVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/file.txt")
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertEqual(
            try Data(contentsOf: archive.appendingPathComponent("file.txt")),
            Data("local to smb".utf8)
        )
        XCTAssertEqual(hiddenPartialNames(in: archive), [])
        XCTAssertEqual(mounter.requests.count, 2)
        XCTAssertEqual(mounter.unmounts.count, 2)
    }

    func testLocalToSMBVerificationFailureRollsBackTempAndUnmounts() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSMBFailSrc")
        let sharedRoot = try makeTempDir(prefix: "DiskShelfSMBFailDst")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: sharedRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("file.txt")
        try Data("local to smb failure".utf8).write(to: sourceFile)
        let archive = sharedRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let store = try makeStore(in: dbDir)
        let localVolume = try await insertLocalVolume(store: store, root: srcRoot)
        let smbVolume = try await insertSMBVolume(store: store)
        let credentials = InMemoryCredentialStore()
        let mounter = RecordingSMBMounter()
        try prepareSMB(root: sharedRoot, volume: smbVolume, credentials: credentials, mounter: mounter)
        let entry = try scanEntry(root: srcRoot, relativePath: "file.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: localVolume.id,
            sourceRelativePath: "file.txt",
            destinationVolumeID: smbVolume.id,
            destinationRelativePath: "Archive/file.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let checker = VolumeAvailabilityChecker(mountedVolumes: { [] }, credentialStore: credentials, mounter: mounter)
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: mounter)
        let corruptingFactory: ScheduledActionExecutor.BackendFactory = { volume in
            let backend = try factory.makeBackend(for: volume)
            if volume.kind == .smb {
                return CorruptingSMBImportBackend(inner: backend, rootURL: sharedRoot)
            }
            return backend
        }
        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: corruptingFactory
        )

        XCTAssertEqual(execution.action.status, .failed)
        XCTAssertEqual(execution.affectedVolumeIDs, [localVolume.id, smbVolume.id])
        XCTAssertTrue(execution.action.errorMessage?.contains("SHA-256 mismatch") == true)
        XCTAssertNil(execution.action.resolvedDestinationPath)
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertEqual(try Data(contentsOf: sourceFile), Data("local to smb failure".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.appendingPathComponent("file.txt").path))
        XCTAssertEqual(hiddenPartialNames(in: archive), [])
        // Availability check mount + execution mount, both unmounted.
        XCTAssertEqual(mounter.requests.count, 2)
        XCTAssertEqual(mounter.unmounts.count, 2)
    }
}

private final class CorruptingSMBImportBackend: FileOperationBackend, @unchecked Sendable {
    let inner: any FileOperationBackend
    let rootURL: URL

    init(inner: any FileOperationBackend, rootURL: URL) {
        self.inner = inner
        self.rootURL = rootURL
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
        let destination = rootURL.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: destination)
        try Data(data.reversed()).write(to: destination)
    }
    func hashFile(at relativePath: String) throws -> String {
        try inner.hashFile(at: relativePath)
    }
    func close() {
        inner.close()
    }
}
