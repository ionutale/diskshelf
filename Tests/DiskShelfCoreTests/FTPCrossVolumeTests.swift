import XCTest
@testable import DiskShelfCore

final class FTPCrossVolumeTests: XCTestCase {
    private let referenceDate = Date(timeIntervalSince1970: 70_000)

    private func makeTempDir(prefix: String = "DiskShelfFTPCross") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func scanEntry(root: URL, relativePath: String) throws -> Entry {
        let result = try LocalScanner.scan(rootURL: root)
        return try XCTUnwrap(result.entries.first { $0.relativePath == relativePath })
    }

    private func hiddenPartialKeys(in fake: FakeFTPActionTransport) -> [String] {
        fake.nodes.keys.filter { $0.contains(".diskshelf-partial-") }
    }

    private func insertFTPVolume(
        store: LibraryStore,
        kind: VolumeKind = .ftp,
        host: String = "ftp.example.com",
        port: Int = 21,
        rootPath: String = "/pub/root",
        username: String? = "alice"
    ) async throws -> Volume {
        let scheme = kind == .ftps ? "ftps" : "ftp"
        return try await store.insertVolume(Volume(
            kind: kind,
            name: "FTP \(host)",
            identityKey: VolumeIdentity.ftpIdentity(scheme: scheme, host: host, port: port, rootPath: rootPath),
            endpoint: VolumeIdentity.ftpEndpoint(scheme: scheme, host: host, port: port, rootPath: rootPath),
            username: username
        ))
    }

    private func insertLocalVolume(store: LibraryStore, root: URL, kind: VolumeKind = .folder, name: String = "Local") async throws -> Volume {
        try await store.insertVolume(Volume(
            kind: kind,
            name: name,
            identityKey: "local:\(UUID().uuidString):",
            endpoint: root.path
        ))
    }

    private func insertSMBVolume(store: LibraryStore, name: String = "SMB") async throws -> Volume {
        let share = "Share-\(UUID().uuidString.prefix(8))"
        return try await store.insertVolume(Volume(
            kind: .smb,
            name: name,
            identityKey: VolumeIdentity.smbIdentity(host: "nas.local", share: share),
            endpoint: VolumeIdentity.smbEndpoint(host: "nas.local", share: share),
            username: "alice"
        ))
    }

    private func storePassword(_ password: String = "secret", for volume: Volume, in store: InMemoryCredentialStore) throws {
        try store.setPassword(password, forKey: DefaultContentHasher.key(for: volume))
    }

    private func ftpConfigKey(for volume: Volume, credentials: InMemoryCredentialStore) throws -> String {
        let password = try credentials.password(forKey: DefaultContentHasher.key(for: volume))
        let config = try XCTUnwrap(FTPConfiguration.from(volume: volume, password: password))
        return config.identityKey
    }

    private func makeChecker(
        credentials: InMemoryCredentialStore,
        smbMounter: RecordingSMBMounter,
        ftpTransportsByKey: [String: FakeFTPActionTransport]
    ) -> VolumeAvailabilityChecker {
        VolumeAvailabilityChecker(
            mountedVolumes: { [] },
            credentialStore: credentials,
            mounter: smbMounter,
            ftpClientProvider: { config in
                guard let transport = ftpTransportsByKey[config.identityKey] else {
                    return MissingFTPTransport(identityKey: config.identityKey)
                }
                return transport
            }
        )
    }

    private func makeFactory(
        credentials: InMemoryCredentialStore,
        smbMounter: RecordingSMBMounter,
        ftpTransportsByKey: [String: FakeFTPActionTransport]
    ) -> ScheduledActionExecutor.BackendFactory {
        let baseFactory = VolumeBackendFactory(credentialStore: credentials, mounter: smbMounter)
        return { volume in
            if volume.kind == .ftp || volume.kind == .ftps {
                let password = try credentials.password(forKey: DefaultContentHasher.key(for: volume))
                guard let config = FTPConfiguration.from(volume: volume, password: password),
                      let transport = ftpTransportsByKey[config.identityKey] else {
                    throw DiskShelfError.ftp("Unexpected FTP volume: \(volume.endpoint)")
                }
                return FTPFileBackend(configuration: config, transport: transport)
            }
            return try baseFactory.makeBackend(for: volume)
        }
    }

    // MARK: - Local/removable ↔ FTP/FTPS

    func testLocalFolderToFTPCreatesDirectoriesUploadsAndAutoRenames() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfLocalToFTP")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let tree = srcRoot.appendingPathComponent("Tree", isDirectory: true)
        let sub = tree.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: tree.appendingPathComponent("a.txt"))
        try Data("beta".utf8).write(to: sub.appendingPathComponent("b.txt"))

        let fake = FakeFTPActionTransport()
        fake.addFolder("Archive")
        fake.addFolder("Archive/Tree")
        fake.addFile("Archive/Tree/old.txt", data: Data("old".utf8))

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        let localVolume = try await insertLocalVolume(store: store, root: srcRoot, kind: .folder)
        let ftpVolume = try await insertFTPVolume(store: store)
        try storePassword(for: ftpVolume, in: credentials)
        let key = try ftpConfigKey(for: ftpVolume, credentials: credentials)
        let map = [key: fake]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let entry = try scanEntry(root: srcRoot, relativePath: "Tree")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: localVolume.id,
            sourceRelativePath: "Tree",
            destinationVolumeID: ftpVolume.id,
            destinationRelativePath: "Archive/Tree",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [localVolume.id, ftpVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/Tree 2")
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertTrue(execution.action.resultMessage?.contains("auto-renamed") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))

        XCTAssertEqual(fake.data(at: "Archive/Tree/old.txt"), Data("old".utf8))
        XCTAssertEqual(fake.data(at: "Archive/Tree 2/a.txt"), Data("alpha".utf8))
        XCTAssertEqual(fake.data(at: "Archive/Tree 2/Sub/b.txt"), Data("beta".utf8))
        XCTAssertEqual(hiddenPartialKeys(in: fake), [])
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("MKD Archive/.diskshelf-partial-") })
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("MKD Archive/.diskshelf-partial-") && $0.hasSuffix("/Sub") })
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("UPLOAD Archive/.diskshelf-partial-") })
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("RENAME Archive/.diskshelf-partial-") && $0.hasSuffix(" -> Archive/Tree 2") })
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("DOWNLOAD") })

        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .completed)
        XCTAssertEqual(stored.resolvedDestinationPath, "Archive/Tree 2")
    }

    func testFTPFolderToRemovableCopiesTreeAndSymlinkVerifiesAndDeletesSource() async throws {
        let destRoot = try makeTempDir(prefix: "DiskShelfFTPToRemovable")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try FileManager.default.createDirectory(at: destRoot.appendingPathComponent("Archive"), withIntermediateDirectories: true)

        let fake = FakeFTPActionTransport()
        fake.addFolder("Project", modifiedAt: referenceDate)
        fake.addFile("Project/a.txt", data: Data("from ftp".utf8), modifiedAt: referenceDate)
        fake.addFile("Project/Sub/b.txt", data: Data("nested".utf8), modifiedAt: referenceDate)
        fake.addSymlink("Project/link", target: "a.txt", modifiedAt: referenceDate)

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        let ftpVolume = try await insertFTPVolume(store: store)
        let removableVolume = try await insertLocalVolume(store: store, root: destRoot, kind: .removable, name: "USB")
        try storePassword(for: ftpVolume, in: credentials)
        let key = try ftpConfigKey(for: ftpVolume, credentials: credentials)
        let map = [key: fake]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: ftpVolume.id,
            sourceRelativePath: "Project",
            destinationVolumeID: removableVolume.id,
            destinationRelativePath: "Archive/Project",
            fingerprint: ActionFingerprint(
                entryType: .folder,
                logicalSize: 999,
                modifiedAt: referenceDate.addingTimeInterval(50),
                fileID: 777,
                name: "Project"
            )
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [ftpVolume.id, removableVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/Project")
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertFalse(fake.hasNode("Project"))
        XCTAssertFalse(fake.hasNode("Project/a.txt"))
        XCTAssertFalse(fake.hasNode("Project/link"))

        let moved = destRoot.appendingPathComponent("Archive/Project")
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("a.txt")), Data("from ftp".utf8))
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("Sub/b.txt")), Data("nested".utf8))
        let link = moved.appendingPathComponent("link")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "a.txt")
        XCTAssertTrue(fake.calls.contains("DOWNLOAD Project/a.txt"))
        XCTAssertTrue(fake.calls.contains("DOWNLOAD Project/Sub/b.txt"))
        XCTAssertTrue(fake.calls.contains("DELETE Project/a.txt"))
        XCTAssertTrue(fake.calls.contains("DELETE Project/link"))
        XCTAssertTrue(fake.calls.contains("DELETE Project/Sub/b.txt"))
        XCTAssertTrue(fake.calls.contains("RMD Project/Sub"))
        XCTAssertEqual(fake.calls.last, "RMD Project")
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("UPLOAD") })
    }

    func testLocalFolderWithSymlinkToFTPFailsClearlyAndCleansTemp() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfSymlinkToFTP")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let folder = srcRoot.appendingPathComponent("LinkFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("link").path,
            withDestinationPath: "a.txt"
        )

        let fake = FakeFTPActionTransport()
        fake.addFolder("Archive")

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        let localVolume = try await insertLocalVolume(store: store, root: srcRoot)
        let ftpVolume = try await insertFTPVolume(store: store)
        try storePassword(for: ftpVolume, in: credentials)
        let key = try ftpConfigKey(for: ftpVolume, credentials: credentials)
        let map = [key: fake]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let entry = try scanEntry(root: srcRoot, relativePath: "LinkFolder")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: localVolume.id,
            sourceRelativePath: "LinkFolder",
            destinationVolumeID: ftpVolume.id,
            destinationRelativePath: "Archive/LinkFolder",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .failed)
        XCTAssertEqual(execution.affectedVolumeIDs, [localVolume.id, ftpVolume.id])
        XCTAssertTrue(execution.action.errorMessage?.contains("cannot create symbolic links") == true)
        XCTAssertNil(execution.action.resolvedDestinationPath)
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.txt").path))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("link").path),
            "a.txt"
        )
        XCTAssertFalse(fake.hasNode("Archive/LinkFolder"))
        XCTAssertEqual(hiddenPartialKeys(in: fake), [])
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("MKD Archive/.diskshelf-partial-") })
    }

    func testLocalToFTPVerificationMismatchCleansTempAndLeavesSourceIntact() async throws {
        let srcRoot = try makeTempDir(prefix: "DiskShelfFTPVerifyFail")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: srcRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = srcRoot.appendingPathComponent("file.txt")
        try Data("verify me".utf8).write(to: sourceFile)

        let fake = FakeFTPActionTransport()
        fake.addFolder("Archive")
        fake.uploadTransform = { data in Data(data.reversed()) }

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        let localVolume = try await insertLocalVolume(store: store, root: srcRoot)
        let ftpVolume = try await insertFTPVolume(store: store)
        try storePassword(for: ftpVolume, in: credentials)
        let key = try ftpConfigKey(for: ftpVolume, credentials: credentials)
        let map = [key: fake]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let entry = try scanEntry(root: srcRoot, relativePath: "file.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: localVolume.id,
            sourceRelativePath: "file.txt",
            destinationVolumeID: ftpVolume.id,
            destinationRelativePath: "Archive/file.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .failed)
        XCTAssertEqual(execution.affectedVolumeIDs, [localVolume.id, ftpVolume.id])
        XCTAssertTrue(execution.action.errorMessage?.contains("SHA-256 mismatch") == true)
        XCTAssertNil(execution.action.resolvedDestinationPath)
        XCTAssertNil(execution.action.workingTempPath)
        XCTAssertEqual(try Data(contentsOf: sourceFile), Data("verify me".utf8))
        XCTAssertFalse(fake.hasNode("Archive/file.txt"))
        XCTAssertEqual(hiddenPartialKeys(in: fake), [])
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("UPLOAD Archive/.diskshelf-partial-") })
    }

    // MARK: - SMB ↔ FTP

    func testSMBToFTPCrossVolumeMoveCopiesVerifiesDeletesAndUnmounts() async throws {
        let smbRoot = try makeTempDir(prefix: "DiskShelfSMBToFTP")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: smbRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        let sourceFile = smbRoot.appendingPathComponent("Share/file.txt")
        try FileManager.default.createDirectory(at: sourceFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("smb to ftp".utf8).write(to: sourceFile)

        let fake = FakeFTPActionTransport()
        fake.addFolder("Archive")

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        smbMounter.handler = { _ in smbRoot }
        let smbVolume = try await insertSMBVolume(store: store)
        let ftpVolume = try await insertFTPVolume(store: store)
        try storePassword(for: smbVolume, in: credentials)
        try storePassword(for: ftpVolume, in: credentials)
        let key = try ftpConfigKey(for: ftpVolume, credentials: credentials)
        let map = [key: fake]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let entry = try scanEntry(root: smbRoot, relativePath: "Share/file.txt")
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: smbVolume.id,
            sourceRelativePath: "Share/file.txt",
            destinationVolumeID: ftpVolume.id,
            destinationRelativePath: "Archive/file.txt",
            fingerprint: ActionFingerprint(entry: entry)
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [smbVolume.id, ftpVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/file.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertEqual(fake.data(at: "Archive/file.txt"), Data("smb to ftp".utf8))
        XCTAssertEqual(hiddenPartialKeys(in: fake), [])
        XCTAssertEqual(smbMounter.requests.count, 2)
        XCTAssertEqual(smbMounter.unmounts.count, 2)
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("UPLOAD Archive/.diskshelf-partial-") })
        XCTAssertTrue(fake.calls.contains { $0.hasPrefix("RENAME Archive/.diskshelf-partial-") && $0.hasSuffix(" -> Archive/file.txt") })
    }

    func testFTPToSMBCrossVolumeMoveCopiesVerifiesDeletesAndUnmounts() async throws {
        let smbRoot = try makeTempDir(prefix: "DiskShelfFTPToSMB")
        let dbDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: smbRoot)
            try? FileManager.default.removeItem(at: dbDir)
        }
        try FileManager.default.createDirectory(at: smbRoot.appendingPathComponent("Archive"), withIntermediateDirectories: true)

        let fake = FakeFTPActionTransport()
        fake.addFile("Inbox/file.txt", data: Data("ftp to smb".utf8), modifiedAt: referenceDate)

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        smbMounter.handler = { _ in smbRoot }
        let ftpVolume = try await insertFTPVolume(store: store)
        let smbVolume = try await insertSMBVolume(store: store)
        try storePassword(for: ftpVolume, in: credentials)
        try storePassword(for: smbVolume, in: credentials)
        let key = try ftpConfigKey(for: ftpVolume, credentials: credentials)
        let map = [key: fake]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: ftpVolume.id,
            sourceRelativePath: "Inbox/file.txt",
            destinationVolumeID: smbVolume.id,
            destinationRelativePath: "Archive/file.txt",
            fingerprint: ActionFingerprint(
                entryType: .file,
                logicalSize: 10,
                modifiedAt: referenceDate,
                name: "file.txt"
            )
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [ftpVolume.id, smbVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/file.txt")
        XCTAssertFalse(fake.hasNode("Inbox/file.txt"))
        XCTAssertEqual(
            try Data(contentsOf: smbRoot.appendingPathComponent("Archive/file.txt")),
            Data("ftp to smb".utf8)
        )
        XCTAssertEqual(smbMounter.requests.count, 2)
        XCTAssertEqual(smbMounter.unmounts.count, 2)
        XCTAssertTrue(fake.calls.contains("DOWNLOAD Inbox/file.txt"))
        XCTAssertTrue(fake.calls.contains("DELETE Inbox/file.txt"))
    }

    // MARK: - FTP ↔ FTPS

    func testFTPToFTPSDifferentVolumesCrossVolumeMoveAndAutoRename() async throws {
        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let fakeSource = FakeFTPActionTransport()
        fakeSource.addFile("Inbox/file.txt", data: Data("cross ftp".utf8), modifiedAt: referenceDate)
        let fakeDest = FakeFTPActionTransport()
        fakeDest.addFolder("Archive")
        fakeDest.addFile("Archive/file.txt", data: Data("existing".utf8))

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        let sourceVolume = try await insertFTPVolume(
            store: store,
            kind: .ftp,
            host: "ftp-one.example",
            port: 21,
            rootPath: "/pub/source"
        )
        let destVolume = try await insertFTPVolume(
            store: store,
            kind: .ftps,
            host: "ftps-two.example",
            port: 2121,
            rootPath: "/pub/destination"
        )
        try storePassword(for: sourceVolume, in: credentials)
        try storePassword(for: destVolume, in: credentials)
        let sourceKey = try ftpConfigKey(for: sourceVolume, credentials: credentials)
        let destKey = try ftpConfigKey(for: destVolume, credentials: credentials)
        let map = [sourceKey: fakeSource, destKey: fakeDest]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: sourceVolume.id,
            sourceRelativePath: "Inbox/file.txt",
            destinationVolumeID: destVolume.id,
            destinationRelativePath: "Archive/file.txt",
            fingerprint: ActionFingerprint(
                entryType: .file,
                logicalSize: 9,
                modifiedAt: referenceDate,
                name: "file.txt"
            )
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [sourceVolume.id, destVolume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/file 2.txt")
        XCTAssertTrue(execution.action.resultMessage?.contains("auto-renamed") == true)
        XCTAssertFalse(fakeSource.hasNode("Inbox/file.txt"))
        XCTAssertEqual(fakeSource.nodes.keys.filter { $0.hasPrefix("Inbox/") }, [])
        XCTAssertEqual(fakeDest.data(at: "Archive/file.txt"), Data("existing".utf8))
        XCTAssertEqual(fakeDest.data(at: "Archive/file 2.txt"), Data("cross ftp".utf8))
        XCTAssertEqual(hiddenPartialKeys(in: fakeDest), [])
        XCTAssertTrue(fakeSource.calls.contains("DOWNLOAD Inbox/file.txt"))
        XCTAssertTrue(fakeSource.calls.contains("DELETE Inbox/file.txt"))
        XCTAssertTrue(fakeDest.calls.contains { $0.hasPrefix("UPLOAD Archive/.diskshelf-partial-") })
        XCTAssertTrue(fakeDest.calls.contains { $0.hasPrefix("RENAME Archive/.diskshelf-partial-") && $0.hasSuffix(" -> Archive/file 2.txt") })
    }

    func testFTPVolumesOnSameServerRejectOverlappingDestination() async throws {
        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let fakeSource = FakeFTPActionTransport()
        fakeSource.addFolder("Projects", modifiedAt: referenceDate)
        fakeSource.addFile("Projects/a.txt", data: Data("a".utf8), modifiedAt: referenceDate)
        let fakeDest = FakeFTPActionTransport()
        fakeDest.addFolder("Projects/NestedVolume")

        let store = try makeStore(in: dbDir)
        let credentials = InMemoryCredentialStore()
        let smbMounter = RecordingSMBMounter()
        let sourceVolume = try await insertFTPVolume(
            store: store,
            kind: .ftp,
            host: "same.example",
            port: 21,
            rootPath: "/data"
        )
        // Destination volume root overlaps inside the source folder ("/data/Projects").
        let destVolume = try await insertFTPVolume(
            store: store,
            kind: .ftp,
            host: "same.example",
            port: 21,
            rootPath: "/data/Projects/NestedVolume"
        )
        try storePassword(for: sourceVolume, in: credentials)
        try storePassword(for: destVolume, in: credentials)
        let sourceKey = try ftpConfigKey(for: sourceVolume, credentials: credentials)
        let destKey = try ftpConfigKey(for: destVolume, credentials: credentials)
        let map = [sourceKey: fakeSource, destKey: fakeDest]
        let checker = makeChecker(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)
        let factory = makeFactory(credentials: credentials, smbMounter: smbMounter, ftpTransportsByKey: map)

        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: sourceVolume.id,
            sourceRelativePath: "Projects",
            destinationVolumeID: destVolume.id,
            destinationRelativePath: "MovedProjects",
            fingerprint: ActionFingerprint(entryType: .folder, logicalSize: 0, modifiedAt: referenceDate, name: "Projects")
        ))

        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: action.id,
                store: store,
                availabilityChecker: checker,
                backendFactory: factory
            )
            XCTFail("Expected FTP overlap rejection")
        } catch let error as DiskShelfError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("overlaps the source tree"), message)
        }
        XCTAssertTrue(fakeSource.hasNode("Projects/a.txt"))
        XCTAssertTrue(fakeSource.calls.isEmpty)
        XCTAssertTrue(fakeDest.calls.isEmpty)
        let status = try await store.scheduledAction(id: action.id)?.status
        XCTAssertEqual(status, .pending)
    }
}

private struct MissingFTPTransport: FTPTransport, Sendable {
    let identityKey: String
    func list(relativePath: String) throws -> [FTPListEntry] {
        throw DiskShelfError.ftp("No fake FTP transport for \(identityKey)")
    }
}
