import XCTest
@testable import DiskShelfCore

final class FakeFTPActionTransport: FTPActionTransport, FTPTransport, @unchecked Sendable {
    struct Node {
        var entryType: EntryType
        var size: Int64
        var modifiedAt: Date?
        var symlinkTarget: String?
        var data: Data?
    }

    private(set) var nodes: [String: Node] = [:]
    private(set) var calls: [String] = []
    var listErrors: [String: Error] = [:]
    var renameError: Error?
    var deleteFileError: Error?
    var removeDirectoryError: Error?
    var createDirectoryError: Error?
    var hashResults: [String: String] = [:]

    private func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    private func lastComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    private func ensureAncestors(for path: String) {
        let components = path.split(separator: "/").map(String.init)
        guard components.count > 1 else { return }
        var prefix = ""
        for component in components.dropLast() {
            prefix = prefix.isEmpty ? component : prefix + "/" + component
            if nodes[prefix] == nil {
                nodes[prefix] = Node(entryType: .folder, size: 0, modifiedAt: nil, symlinkTarget: nil, data: nil)
            }
        }
    }

    func addFolder(_ path: String, modifiedAt: Date? = nil) {
        ensureAncestors(for: path)
        nodes[path] = Node(entryType: .folder, size: 0, modifiedAt: modifiedAt, symlinkTarget: nil, data: nil)
    }

    func addFile(_ path: String, data: Data = Data(), modifiedAt: Date? = nil, size: Int64? = nil) {
        ensureAncestors(for: path)
        nodes[path] = Node(
            entryType: .file,
            size: size ?? Int64(data.count),
            modifiedAt: modifiedAt,
            symlinkTarget: nil,
            data: data
        )
    }

    func addSymlink(_ path: String, target: String, modifiedAt: Date? = nil) {
        ensureAncestors(for: path)
        nodes[path] = Node(
            entryType: .symlink,
            size: Int64(target.utf8.count),
            modifiedAt: modifiedAt,
            symlinkTarget: target,
            data: nil
        )
    }

    func hasNode(_ path: String) -> Bool {
        nodes[path] != nil
    }

    func data(at path: String) -> Data? {
        nodes[path]?.data
    }

    func setListError(_ path: String, _ error: Error) {
        listErrors[path] = error
    }

    private func directChildren(of directory: String) -> [FTPListEntry] {
        nodes.compactMap { path, node -> FTPListEntry? in
            guard parent(of: path) == directory else { return nil }
            return FTPListEntry(
                name: lastComponent(of: path),
                entryType: node.entryType,
                size: node.entryType == .folder ? 0 : node.size,
                modifiedAt: node.modifiedAt,
                symlinkTarget: node.symlinkTarget
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func list(relativePath: String) throws -> [FTPListEntry] {
        calls.append("LIST \(relativePath)")
        if let error = listErrors[relativePath] {
            throw error
        }
        if !relativePath.isEmpty {
            guard let node = nodes[relativePath], node.entryType == .folder else {
                throw DiskShelfError.ftp("No such directory: /\(relativePath)")
            }
        }
        return directChildren(of: relativePath)
    }

    func rename(from: String, to: String) throws {
        calls.append("RENAME \(from) -> \(to)")
        if let renameError { throw renameError }
        guard nodes[from] != nil else {
            throw DiskShelfError.ftp("RNFR failed: source not found: /\(from)")
        }
        let destinationParent = parent(of: to)
        if !destinationParent.isEmpty {
            guard let parentNode = nodes[destinationParent], parentNode.entryType == .folder else {
                throw DiskShelfError.ftp("RNTO failed: destination directory missing: /\(destinationParent)")
            }
        }
        guard nodes[to] == nil else {
            throw DiskShelfError.ftp("RNTO failed: destination already exists: /\(to)")
        }
        let prefix = from + "/"
        var moved: [(old: String, new: String, node: Node)] = []
        for (path, node) in nodes where path == from || path.hasPrefix(prefix) {
            let suffix = String(path.dropFirst(from.count))
            moved.append((old: path, new: to + suffix, node: node))
        }
        for item in moved {
            nodes[item.old] = nil
        }
        for item in moved {
            nodes[item.new] = item.node
        }
    }

    func deleteFile(relativePath: String) throws {
        calls.append("DELETE \(relativePath)")
        if let deleteFileError { throw deleteFileError }
        guard let node = nodes[relativePath], node.entryType != .folder else {
            throw DiskShelfError.ftp("DELE failed: /\(relativePath) is not a file or symlink")
        }
        nodes[relativePath] = nil
    }

    func removeDirectory(relativePath: String) throws {
        calls.append("RMD \(relativePath)")
        if let removeDirectoryError { throw removeDirectoryError }
        guard let node = nodes[relativePath], node.entryType == .folder else {
            throw DiskShelfError.ftp("RMD failed: /\(relativePath) is not a folder")
        }
        guard directChildren(of: relativePath).isEmpty else {
            throw DiskShelfError.ftp("RMD failed: directory not empty: /\(relativePath)")
        }
        nodes[relativePath] = nil
    }

    func createDirectory(relativePath: String) throws {
        calls.append("MKD \(relativePath)")
        if let createDirectoryError { throw createDirectoryError }
        guard nodes[relativePath] == nil else {
            throw DiskShelfError.ftp("MKD failed: already exists: /\(relativePath)")
        }
        let directoryParent = parent(of: relativePath)
        if !directoryParent.isEmpty {
            guard let parentNode = nodes[directoryParent], parentNode.entryType == .folder else {
                throw DiskShelfError.ftp("MKD failed: parent directory missing: /\(directoryParent)")
            }
        }
        nodes[relativePath] = Node(entryType: .folder, size: 0, modifiedAt: nil, symlinkTarget: nil, data: nil)
    }

    func download(relativePath: String, to localURL: URL) throws {
        calls.append("DOWNLOAD \(relativePath)")
        throw DiskShelfError.unsupported("Cross-Volume Move involving FTP/FTPS is not available yet.")
    }

    func upload(from localURL: URL, to relativePath: String) throws {
        calls.append("UPLOAD \(relativePath)")
        throw DiskShelfError.unsupported("Cross-Volume Move involving FTP/FTPS is not available yet.")
    }

    func sha256(relativePath: String) throws -> String {
        calls.append("SHA256 \(relativePath)")
        guard nodes[relativePath] != nil else {
            throw DiskShelfError.ftp("Remote item not found: /\(relativePath)")
        }
        return hashResults[relativePath] ?? "fake-sha256-\(relativePath)"
    }
}

final class FTPCommandBuilderTests: XCTestCase {
    private let config = FTPConfiguration(
        scheme: "ftps",
        host: "ftp.example.com",
        port: 2121,
        username: "alice",
        password: "secret",
        rootPath: "/pub/root/"
    )

    func testAbsolutePathsAndCommandConstructionPreserveRawSpacesUnicodeAndSymbols() throws {
        let path = try FTPCommandBuilder.absolutePath(
            configuration: config,
            relativePath: "dir with space/naïve #1.txt"
        )
        XCTAssertEqual(path, "/pub/root/dir with space/naïve #1.txt")

        XCTAssertEqual(
            try FTPCommandBuilder.deleteCommand(path: path),
            "DELE /pub/root/dir with space/naïve #1.txt"
        )
        XCTAssertEqual(
            try FTPCommandBuilder.renameCommands(from: "/pub/root/old name.txt", to: "/pub/root/new name.txt"),
            ["RNFR /pub/root/old name.txt", "RNTO /pub/root/new name.txt"]
        )
        XCTAssertEqual(
            try FTPCommandBuilder.makeDirectoryCommand(path: "/pub/root/New Folder"),
            "MKD /pub/root/New Folder"
        )
        XCTAssertEqual(
            try FTPCommandBuilder.removeDirectoryCommand(path: "/pub/root/Old Folder"),
            "RMD /pub/root/Old Folder"
        )

        // Root rootPath joins with a single slash.
        XCTAssertEqual(
            try FTPCommandBuilder.absolutePath(rootPath: "/", relativePath: "a/b.txt"),
            "/a/b.txt"
        )
        XCTAssertEqual(
            try FTPCommandBuilder.absolutePath(rootPath: "/pub with space/root/", relativePath: "x y.txt"),
            "/pub with space/root/x y.txt"
        )

        // URL building percent-encodes for libcurl, while quote commands use raw FTP pathnames.
        let url = FTPURLBuilder.url(
            configuration: config,
            relativePath: "dir with space/naïve #1.txt",
            isDirectory: false
        )
        XCTAssertTrue(url.contains("dir%20with%20space/na%C3%AFve%20%231.txt"), url)
    }

    func testControlCharactersAndInvalidPathsAreRejected() {
        for bad in ["bad\nname", "bad\rname", "bad\u{0}name", "bad\tname"] {
            XCTAssertThrowsError(try FTPCommandBuilder.absolutePath(rootPath: "/pub", relativePath: bad), "Should reject \(bad.debugDescription)")
            XCTAssertThrowsError(try FTPCommandBuilder.deleteCommand(path: "/pub/\(bad)"))
        }
        for bad in ["", "/absolute", "../escape", "a/../b", "a//b", "a/"] {
            XCTAssertThrowsError(
                try FTPCommandBuilder.absolutePath(configuration: config, relativePath: bad),
                "Should reject relative path \(bad.debugDescription)"
            )
        }
        XCTAssertThrowsError(try FTPCommandBuilder.renameCommands(from: "relative", to: "/absolute"))
        XCTAssertThrowsError(try FTPCommandBuilder.validateCommandPath("/bad\rpath"))
        XCTAssertThrowsError(try FTPCommandBuilder.validateCommandPath("relative"))
    }
}

final class FTPFileBackendTests: XCTestCase {
    private let referenceDate = Date(timeIntervalSince1970: 10_000)

    private func makeBackend() -> (FTPFileBackend, FakeFTPActionTransport, FTPConfiguration) {
        let fake = FakeFTPActionTransport()
        let config = FTPConfiguration(
            host: "ftp.example.com",
            port: 21,
            username: "alice",
            password: "secret",
            rootPath: "/pub"
        )
        return (FTPFileBackend(configuration: config, transport: fake), fake, config)
    }

    func testMetadataComesFromListingsWithFolderAggregatesIgnoredAndNoFileID() throws {
        let (backend, fake, _) = makeBackend()
        let folderDate = referenceDate
        let fileDate = referenceDate.addingTimeInterval(60)
        let linkDate = referenceDate.addingTimeInterval(120)
        fake.addFolder("Docs", modifiedAt: folderDate)
        fake.addFile("Docs/readme.txt", data: Data("hello".utf8), modifiedAt: fileDate)
        fake.addSymlink("latest", target: "Docs", modifiedAt: linkDate)
        fake.addFile("root.txt", data: Data("root".utf8), modifiedAt: fileDate)

        let root = try backend.metadata(at: "")
        XCTAssertEqual(root?.entryType, .folder)
        XCTAssertEqual(root?.logicalSize, 0)
        XCTAssertNil(root?.fileID)

        let folder = try backend.metadata(at: "Docs")
        XCTAssertEqual(folder?.entryType, .folder)
        XCTAssertEqual(folder?.logicalSize, 0)
        XCTAssertEqual(folder?.modifiedAt, folderDate)
        XCTAssertEqual(folder?.name, "Docs")
        XCTAssertNil(folder?.fileID)

        let file = try backend.metadata(at: "Docs/readme.txt")
        XCTAssertEqual(file?.entryType, .file)
        XCTAssertEqual(file?.logicalSize, 5)
        XCTAssertEqual(file?.modifiedAt, fileDate)
        XCTAssertEqual(file?.name, "readme.txt")
        XCTAssertNil(file?.fileID)

        let link = try backend.metadata(at: "latest")
        XCTAssertEqual(link?.entryType, .symlink)
        XCTAssertEqual(link?.symlinkTarget, "Docs")
        XCTAssertEqual(link?.modifiedAt, linkDate)
        XCTAssertNil(link?.fileID)

        XCTAssertNil(try backend.metadata(at: "missing.txt"))
        XCTAssertNil(try backend.metadata(at: "Docs/missing.txt"))

        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/", isDirectory: &isDir))
    }

    func testChildrenSortedAndRootMetadataDoesNotListRoot() throws {
        let (backend, fake, _) = makeBackend()
        fake.addFolder("Beta")
        fake.addFolder("Alpha")
        fake.addFile("Alpha/a.txt", data: Data("a".utf8))
        fake.addFile("Alpha/b.txt", data: Data("b".utf8))
        fake.addFile("z.txt", data: Data("z".utf8))

        XCTAssertEqual(try backend.children(at: ""), ["Alpha", "Beta", "z.txt"])
        XCTAssertEqual(try backend.children(at: "Alpha"), ["a.txt", "b.txt"])
        // Root metadata is a synthetic folder and should not trigger a root listing.
        let callsBefore = fake.calls.count
        _ = try backend.metadata(at: "")
        XCTAssertEqual(fake.calls.count, callsBefore)
    }

    func testOperationsMapToTransportAndCreateDirectoryRenameHash() throws {
        let (backend, fake, _) = makeBackend()
        fake.addFile("root.txt", data: Data("abc".utf8))
        fake.addFolder("Target")
        fake.hashResults["Target/renamed.txt"] = "deadbeef"

        try backend.createDirectory(at: "NewFolder")
        XCTAssertTrue(fake.hasNode("NewFolder"))
        XCTAssertEqual(fake.nodes["NewFolder"]?.entryType, .folder)

        try backend.rename(from: "root.txt", to: "Target/renamed.txt")
        XCTAssertFalse(fake.hasNode("root.txt"))
        XCTAssertEqual(fake.data(at: "Target/renamed.txt"), Data("abc".utf8))

        XCTAssertEqual(try backend.hashFile(at: "Target/renamed.txt"), "deadbeef")
        XCTAssertTrue(fake.calls.contains("RENAME root.txt -> Target/renamed.txt"))
        XCTAssertTrue(fake.calls.contains("MKD NewFolder"))
        XCTAssertTrue(fake.calls.contains("SHA256 Target/renamed.txt"))

        do {
            try backend.createSymbolicLink(at: "newlink", target: "root.txt")
            XCTFail("Expected symlink creation rejection")
        } catch let error as DiskShelfError {
            guard case .unsupported(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("cannot create symbolic links"), message)
        }
        do {
            try backend.exportFile(at: "root.txt", to: FileManager.default.temporaryDirectory.appendingPathComponent("unused"))
            XCTFail("Expected cross FTP rejection")
        } catch let error as DiskShelfError {
            guard case .unsupported(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Cross-Volume Move involving FTP"), message)
        }
        do {
            try backend.importFile(from: FileManager.default.temporaryDirectory.appendingPathComponent("unused"), to: "root.txt")
            XCTFail("Expected cross FTP rejection")
        } catch let error as DiskShelfError {
            guard case .unsupported(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Cross-Volume Move involving FTP"), message)
        }
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("DOWNLOAD") || $0.hasPrefix("UPLOAD") })
    }

    func testRecursiveDeleteRemovesChildrenThenDirectoriesWithoutFollowingSymlinks() throws {
        let (backend, fake, _) = makeBackend()
        fake.addFile("Tree/a.txt", data: Data("a".utf8))
        fake.addFile("Tree/Sub/b.txt", data: Data("bb".utf8))
        fake.addFolder("Tree/Empty")
        fake.addSymlink("Tree/link", target: "Sub")
        fake.addFile("Outside.txt", data: Data("keep".utf8))
        fake.addFolder("OutsideFolder")
        fake.addFile("OutsideFolder/keep.txt", data: Data("keep".utf8))
        fake.addSymlink("linkToOutside", target: "OutsideFolder")

        try backend.delete(at: "Tree")
        XCTAssertFalse(fake.hasNode("Tree"))
        XCTAssertFalse(fake.hasNode("Tree/a.txt"))
        XCTAssertFalse(fake.hasNode("Tree/Sub"))
        XCTAssertFalse(fake.hasNode("Tree/Sub/b.txt"))
        XCTAssertFalse(fake.hasNode("Tree/Empty"))
        XCTAssertFalse(fake.hasNode("Tree/link"))
        XCTAssertTrue(fake.hasNode("Outside.txt"))

        let treeCalls = fake.calls.filter { $0.contains("Tree") }
        XCTAssertTrue(treeCalls.contains("DELETE Tree/a.txt"))
        XCTAssertTrue(treeCalls.contains("DELETE Tree/link"))
        XCTAssertTrue(treeCalls.contains("DELETE Tree/Sub/b.txt"))
        XCTAssertTrue(treeCalls.contains("RMD Tree/Empty"))
        XCTAssertTrue(treeCalls.contains("RMD Tree/Sub"))
        // The final RMD for the root of the deleted tree happens after child removals.
        XCTAssertEqual(treeCalls.last, "RMD Tree")

        // Deleting a symlink removes only the link, never the target directory.
        try backend.delete(at: "linkToOutside")
        XCTAssertFalse(fake.hasNode("linkToOutside"))
        XCTAssertTrue(fake.hasNode("OutsideFolder"))
        XCTAssertTrue(fake.hasNode("OutsideFolder/keep.txt"))
        XCTAssertTrue(fake.calls.contains("DELETE linkToOutside"))

        XCTAssertTrue(fake.hasNode("Outside.txt"))
    }

    func testFailureStatesAndValidationPropagate() throws {
        let (backend, fake, _) = makeBackend()
        fake.addFile("a.txt", data: Data("a".utf8))
        fake.addFolder("Dir")
        fake.addFile("Dir/b.txt", data: Data("b".utf8))

        // Listing failure propagates from metadata and delete.
        fake.addFolder("Broken")
        fake.setListError("Broken", DiskShelfError.ftp("permission denied"))
        XCTAssertThrowsError(try backend.metadata(at: "Broken/item")) { error in
            XCTAssertTrue(error.localizedDescription.contains("permission denied"), error.localizedDescription)
        }
        XCTAssertThrowsError(try backend.delete(at: "Broken")) { error in
            XCTAssertTrue(error.localizedDescription.contains("permission denied"), error.localizedDescription)
        }

        // Transport failure propagates from delete/rename/create/hash.
        fake.deleteFileError = DiskShelfError.ftp("DELE denied")
        XCTAssertThrowsError(try backend.delete(at: "a.txt")) { error in
            XCTAssertTrue(error.localizedDescription.contains("DELE denied"), error.localizedDescription)
        }
        fake.deleteFileError = nil
        fake.removeDirectoryError = DiskShelfError.ftp("RMD denied")
        XCTAssertThrowsError(try backend.delete(at: "Dir")) { error in
            XCTAssertTrue(error.localizedDescription.contains("RMD denied"), error.localizedDescription)
        }
        fake.removeDirectoryError = nil
        fake.renameError = DiskShelfError.ftp("RNTO failed")
        XCTAssertThrowsError(try backend.rename(from: "a.txt", to: "b.txt")) { error in
            XCTAssertTrue(error.localizedDescription.contains("RNTO failed"), error.localizedDescription)
        }
        fake.renameError = nil
        fake.createDirectoryError = DiskShelfError.ftp("MKD denied")
        XCTAssertThrowsError(try backend.createDirectory(at: "NewDir")) { error in
            XCTAssertTrue(error.localizedDescription.contains("MKD denied"), error.localizedDescription)
        }
        fake.createDirectoryError = nil

        XCTAssertThrowsError(try backend.delete(at: "missing.txt"))
        XCTAssertThrowsError(try backend.hashFile(at: "missing.txt"))

        // Invalid paths and control characters are rejected before touching the transport.
        let callsBefore = fake.calls.count
        XCTAssertThrowsError(try backend.delete(at: "bad\nname.txt"))
        XCTAssertThrowsError(try backend.rename(from: "a.txt", to: "bad\rname.txt"))
        XCTAssertThrowsError(try backend.createDirectory(at: "../escape"))
        XCTAssertEqual(fake.calls.count, callsBefore)
    }

    func testVolumeBackendFactoryRejectsMissingFTPCredentialsAndInvalidEndpointWithoutConnecting() throws {
        let credentials = InMemoryCredentialStore()
        let factory = VolumeBackendFactory(credentialStore: credentials, mounter: RecordingSMBMounter())
        let validVolume = Volume(
            uuid: "ftp-1",
            kind: .ftp,
            name: "FTP",
            identityKey: "ftp://ftp.example.com:21/pub",
            endpoint: "ftp://ftp.example.com:21/pub",
            username: "alice"
        )
        do {
            _ = try factory.makeBackend(for: validVolume)
            XCTFail("Expected missing credentials error")
        } catch let error as DiskShelfError {
            guard case .ftp(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Missing stored credentials"), message)
        }

        try credentials.setPassword("secret", forKey: DefaultContentHasher.key(for: validVolume))
        let invalidVolume = Volume(
            uuid: "ftp-2",
            kind: .ftp,
            name: "FTP",
            identityKey: "invalid",
            endpoint: "not a valid url",
            username: "alice"
        )
        do {
            _ = try factory.makeBackend(for: invalidVolume)
            XCTFail("Expected invalid endpoint error")
        } catch let error as DiskShelfError {
            guard case .ftp(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Invalid FTP endpoint"), message)
        }
    }
}

private struct FailingFTPCredentialStore: CredentialStore {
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

final class FTPAvailabilityTests: XCTestCase {
    private final class ConfigCollector: @unchecked Sendable {
        var configs: [FTPConfiguration] = []
    }

    private func ftpVolume(kind: VolumeKind = .ftp, endpoint: String? = nil, username: String? = "alice") -> Volume {
        let defaultEndpoint = kind == .ftps
            ? "ftps://ftp.example.com:2121/pub/root"
            : "ftp://ftp.example.com:2121/pub/root"
        return Volume(
            kind: kind,
            name: "FTP Test",
            identityKey: "ftp:test:\(UUID().uuidString)",
            endpoint: endpoint ?? defaultEndpoint,
            username: username
        )
    }

    func testFTPAvailabilityUsesStoredCredentialsRootListingAndFTPSConfiguration() throws {
        let fake = FakeFTPActionTransport()
        fake.addFile("readme.txt", data: Data("x".utf8))
        let collector = ConfigCollector()
        let credentials = InMemoryCredentialStore()
        let volume = ftpVolume(kind: .ftps)
        try credentials.setPassword("secret", forKey: DefaultContentHasher.key(for: volume))
        let checker = VolumeAvailabilityChecker(
            credentialStore: credentials,
            ftpClientProvider: { config in
                collector.configs.append(config)
                return fake
            }
        )

        XCTAssertEqual(checker.check(volume), .online)
        XCTAssertEqual(collector.configs.count, 1)
        let config = try XCTUnwrap(collector.configs.first)
        XCTAssertEqual(config.scheme, "ftps")
        XCTAssertTrue(config.useTLS)
        XCTAssertEqual(config.host, "ftp.example.com")
        XCTAssertEqual(config.port, 2121)
        XCTAssertEqual(config.rootPath, "/pub/root")
        XCTAssertEqual(config.username, "alice")
        XCTAssertEqual(config.password, "secret")
        XCTAssertEqual(fake.calls, ["LIST "])
    }

    func testFTPAvailabilityOfflineReasons() throws {
        let credentials = InMemoryCredentialStore()

        // Connection/listing failure.
        let failingTransport = FakeFTPActionTransport()
        failingTransport.setListError("", DiskShelfError.ftp("530 Login incorrect"))
        let failingVolume = ftpVolume(kind: .ftp)
        try credentials.setPassword("wrong", forKey: DefaultContentHasher.key(for: failingVolume))
        let failingChecker = VolumeAvailabilityChecker(
            credentialStore: credentials,
            ftpClientProvider: { _ in failingTransport }
        )
        if case .offline(let reason) = failingChecker.check(failingVolume) {
            XCTAssertTrue(reason.contains("FTP connection failed"), reason)
            XCTAssertTrue(reason.contains("530 Login incorrect"), reason)
        } else {
            XCTFail("Expected offline for FTP listing failure")
        }

        // Credential store error.
        let credentialErrorCollector = ConfigCollector()
        let credentialErrorChecker = VolumeAvailabilityChecker(
            credentialStore: FailingFTPCredentialStore(),
            ftpClientProvider: { config in
                credentialErrorCollector.configs.append(config)
                return FakeFTPActionTransport()
            }
        )
        if case .offline(let reason) = credentialErrorChecker.check(ftpVolume(kind: .ftp)) {
            XCTAssertTrue(reason.contains("Unable to read FTP credentials"), reason)
        } else {
            XCTFail("Expected offline for credential error")
        }
        XCTAssertTrue(credentialErrorCollector.configs.isEmpty)

        // Missing password for a named user.
        let missingCredentialCollector = ConfigCollector()
        let missingCredentialChecker = VolumeAvailabilityChecker(
            credentialStore: InMemoryCredentialStore(),
            ftpClientProvider: { config in
                missingCredentialCollector.configs.append(config)
                return FakeFTPActionTransport()
            }
        )
        if case .offline(let reason) = missingCredentialChecker.check(ftpVolume(kind: .ftp, username: "alice")) {
            XCTAssertTrue(reason.contains("Missing stored credentials"), reason)
        } else {
            XCTFail("Expected offline for missing FTP credentials")
        }
        XCTAssertTrue(missingCredentialCollector.configs.isEmpty)

        // Invalid endpoint.
        let invalidTransport = FakeFTPActionTransport()
        let invalidChecker = VolumeAvailabilityChecker(
            credentialStore: InMemoryCredentialStore(),
            ftpClientProvider: { _ in invalidTransport }
        )
        if case .offline(let reason) = invalidChecker.check(
            ftpVolume(kind: .ftp, endpoint: "not a valid url", username: "alice")
        ) {
            XCTAssertTrue(reason.contains("Invalid FTP endpoint"), reason)
        } else {
            XCTFail("Expected offline for invalid FTP endpoint")
        }
        XCTAssertTrue(invalidTransport.calls.isEmpty)
    }

    func testAnonymousFTPCanBeOnlineWithoutStoredPassword() {
        let fake = FakeFTPActionTransport()
        let collector = ConfigCollector()
        let checker = VolumeAvailabilityChecker(
            credentialStore: InMemoryCredentialStore(),
            ftpClientProvider: { config in
                collector.configs.append(config)
                return fake
            }
        )
        let volume = ftpVolume(kind: .ftp, username: nil)
        XCTAssertEqual(checker.check(volume), .online)
        XCTAssertEqual(collector.configs.first?.username, "anonymous")
        XCTAssertNil(collector.configs.first?.password)
        XCTAssertEqual(fake.calls, ["LIST "])
    }
}

final class FTPActionExecutorTests: XCTestCase {
    private let referenceDate = Date(timeIntervalSince1970: 50_000)

    private func makeTempDir(prefix: String = "DiskShelfFTPAction") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) throws -> LibraryStore {
        try LibraryStore(path: dir.appendingPathComponent("library.sqlite").path)
    }

    private func insertFTPVolume(store: LibraryStore, kind: VolumeKind) async throws -> Volume {
        let endpoint = kind == .ftps
            ? "ftps://ftp.example.com:2121/pub/root"
            : "ftp://ftp.example.com:2121/pub/root"
        return try await store.insertVolume(Volume(
            kind: kind,
            name: kind == .ftps ? "FTPS Volume" : "FTP Volume",
            identityKey: "ftp:test:\(UUID().uuidString)",
            endpoint: endpoint,
            username: "alice"
        ))
    }

    private func setupEnvironment(
        store: LibraryStore,
        volume: Volume,
        transport: FakeFTPActionTransport
    ) throws -> (checker: VolumeAvailabilityChecker, factory: ScheduledActionExecutor.BackendFactory) {
        let credentials = InMemoryCredentialStore()
        try credentials.setPassword("secret", forKey: DefaultContentHasher.key(for: volume))
        let checker = VolumeAvailabilityChecker(
            credentialStore: credentials,
            ftpClientProvider: { _ in transport }
        )
        let config = try XCTUnwrap(FTPConfiguration.from(volume: volume, password: "secret"))
        let factory: ScheduledActionExecutor.BackendFactory = { _ in
            FTPFileBackend(configuration: config, transport: transport)
        }
        return (checker, factory)
    }

    func testFTPSameVolumeRecursiveDeleteCompletesAndIgnoresFolderAggregateAndFileID() async throws {
        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let fake = FakeFTPActionTransport()
        let folderDate = referenceDate
        fake.addFolder("OldFolder", modifiedAt: folderDate)
        fake.addFile("OldFolder/a.txt", data: Data("alpha".utf8), modifiedAt: referenceDate)
        fake.addSymlink("OldFolder/link", target: "a.txt", modifiedAt: referenceDate)
        fake.addFile("OldFolder/Sub/b.txt", data: Data("beta".utf8), modifiedAt: referenceDate)
        fake.addFile("Keep.txt", data: Data("keep".utf8), modifiedAt: referenceDate)

        let store = try makeStore(in: dbDir)
        let volume = try await insertFTPVolume(store: store, kind: .ftp)
        let (checker, factory) = try setupEnvironment(store: store, volume: volume, transport: fake)
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "OldFolder",
            fingerprint: ActionFingerprint(
                entryType: .folder,
                logicalSize: 123_456,
                modifiedAt: folderDate.addingTimeInterval(59),
                fileID: 99_999,
                name: "OldFolder"
            )
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [volume.id])
        XCTAssertEqual(execution.action.resultMessage, "Permanently deleted")
        XCTAssertFalse(fake.hasNode("OldFolder"))
        XCTAssertFalse(fake.hasNode("OldFolder/a.txt"))
        XCTAssertFalse(fake.hasNode("OldFolder/Sub/b.txt"))
        XCTAssertTrue(fake.hasNode("Keep.txt"))
        XCTAssertTrue(fake.calls.contains("DELETE OldFolder/a.txt"))
        XCTAssertTrue(fake.calls.contains("DELETE OldFolder/link"))
        XCTAssertTrue(fake.calls.contains("RMD OldFolder/Sub"))
        XCTAssertTrue(fake.calls.contains("RMD OldFolder"))
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("RENAME") || $0.hasPrefix("DOWNLOAD") || $0.hasPrefix("UPLOAD") })
    }

    func testFTPSameVolumeMoveAutoRenamesAndRecordsResolvedPath() async throws {
        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let fake = FakeFTPActionTransport()
        fake.addFile("Inbox/report.pdf", data: Data("new".utf8), modifiedAt: referenceDate)
        fake.addFile("Archive/report.pdf", data: Data("existing".utf8), modifiedAt: referenceDate)

        let store = try makeStore(in: dbDir)
        let volume = try await insertFTPVolume(store: store, kind: .ftps)
        let (checker, factory) = try setupEnvironment(store: store, volume: volume, transport: fake)
        let action = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: volume.id,
            sourceRelativePath: "Inbox/report.pdf",
            destinationVolumeID: volume.id,
            destinationRelativePath: "Archive/report.pdf",
            fingerprint: ActionFingerprint(
                entryType: .file,
                logicalSize: 3,
                modifiedAt: referenceDate.addingTimeInterval(45),
                fileID: 123_456,
                name: "report.pdf"
            )
        ))

        let execution = try await ScheduledActionExecutor.execute(
            actionID: action.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )

        XCTAssertEqual(execution.action.status, .completed)
        XCTAssertEqual(execution.affectedVolumeIDs, [volume.id])
        XCTAssertEqual(execution.action.resolvedDestinationPath, "Archive/report 2.pdf")
        XCTAssertTrue(execution.action.resultMessage?.contains("auto-renamed") == true)
        XCTAssertFalse(fake.hasNode("Inbox/report.pdf"))
        XCTAssertEqual(fake.data(at: "Archive/report.pdf"), Data("existing".utf8))
        XCTAssertEqual(fake.data(at: "Archive/report 2.pdf"), Data("new".utf8))
        XCTAssertTrue(fake.calls.contains("RENAME Inbox/report.pdf -> Archive/report 2.pdf"))
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("DOWNLOAD") || $0.hasPrefix("UPLOAD") })
        let storedRaw = try await store.scheduledAction(id: action.id)
        let stored = try XCTUnwrap(storedRaw)
        XCTAssertEqual(stored.status, .completed)
        XCTAssertEqual(stored.resolvedDestinationPath, "Archive/report 2.pdf")
    }

    func testFTPFingerprintAllows60SecondToleranceAndRejectsLargerDriftAndSymlinkTargetChange() async throws {
        let dbDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let fake = FakeFTPActionTransport()
        fake.addSymlink("latest", target: "Docs", modifiedAt: referenceDate)

        let store = try makeStore(in: dbDir)
        let volume = try await insertFTPVolume(store: store, kind: .ftp)
        let (checker, factory) = try setupEnvironment(store: store, volume: volume, transport: fake)
        let driftAction = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "latest",
            fingerprint: ActionFingerprint(
                entryType: .symlink,
                logicalSize: 0,
                modifiedAt: referenceDate.addingTimeInterval(59),
                symlinkTarget: "Docs",
                name: "latest"
            )
        ))
        // 59s drift is accepted for FTP.
        let accepted = try await ScheduledActionExecutor.execute(
            actionID: driftAction.id,
            store: store,
            availabilityChecker: checker,
            backendFactory: factory
        )
        XCTAssertEqual(accepted.action.status, .completed)

        let fake2 = FakeFTPActionTransport()
        fake2.addSymlink("latest", target: "Docs", modifiedAt: referenceDate)
        let (checker2, factory2) = try setupEnvironment(store: store, volume: volume, transport: fake2)
        let tooMuchDrift = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "latest",
            fingerprint: ActionFingerprint(
                entryType: .symlink,
                logicalSize: 0,
                modifiedAt: referenceDate.addingTimeInterval(61),
                symlinkTarget: "Docs",
                name: "latest"
            )
        ))
        let conflictDrift = try await ScheduledActionExecutor.execute(
            actionID: tooMuchDrift.id,
            store: store,
            availabilityChecker: checker2,
            backendFactory: factory2
        )
        XCTAssertEqual(conflictDrift.action.status, .conflict)
        XCTAssertTrue(conflictDrift.action.errorMessage?.contains("Modified time changed") == true)
        XCTAssertTrue(fake2.hasNode("latest"))

        let wrongTarget = try await store.insertScheduledAction(ScheduledAction(
            kind: .delete,
            sourceVolumeID: volume.id,
            sourceRelativePath: "latest",
            fingerprint: ActionFingerprint(
                entryType: .symlink,
                logicalSize: 0,
                modifiedAt: referenceDate,
                symlinkTarget: "OtherFolder",
                name: "latest"
            )
        ))
        let conflictTarget = try await ScheduledActionExecutor.execute(
            actionID: wrongTarget.id,
            store: store,
            availabilityChecker: checker2,
            backendFactory: factory2
        )
        XCTAssertEqual(conflictTarget.action.status, .conflict)
        XCTAssertTrue(conflictTarget.action.errorMessage?.contains("Symlink target changed") == true)
        XCTAssertTrue(fake2.hasNode("latest"))
    }

    func testCrossVolumeMovesInvolvingFTPAreRejectedBeforeTouchingBackends() async throws {
        let dbDir = try makeTempDir()
        let localRoot = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dbDir)
            try? FileManager.default.removeItem(at: localRoot)
        }
        let fake = FakeFTPActionTransport()
        fake.addFile("file.txt", data: Data("keep".utf8), modifiedAt: referenceDate)
        let store = try makeStore(in: dbDir)
        let ftpVolume = try await insertFTPVolume(store: store, kind: .ftp)
        let localVolume = try await store.insertVolume(Volume(
            kind: .folder,
            name: "Local",
            identityKey: "local:\(UUID().uuidString)",
            endpoint: localRoot.path
        ))
        let (checker, _) = try setupEnvironment(store: store, volume: ftpVolume, transport: fake)
        let factoryCalls = Counter()
        let factory: ScheduledActionExecutor.BackendFactory = { _ in
            factoryCalls.increment()
            return FTPFileBackend(configuration: FTPConfiguration(host: "ftp.example.com"), transport: fake)
        }

        let ftpToLocal = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: ftpVolume.id,
            sourceRelativePath: "file.txt",
            destinationVolumeID: localVolume.id,
            destinationRelativePath: "file.txt",
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 4, modifiedAt: referenceDate, name: "file.txt")
        ))
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: ftpToLocal.id,
                store: store,
                availabilityChecker: checker,
                backendFactory: factory
            )
            XCTFail("Expected FTP cross-volume rejection")
        } catch let error as DiskShelfError {
            guard case .unsupported(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Cross-Volume Move involving FTP/FTPS is not available yet"), message)
        }

        let localToFTP = try await store.insertScheduledAction(ScheduledAction(
            kind: .move,
            sourceVolumeID: localVolume.id,
            sourceRelativePath: "file.txt",
            destinationVolumeID: ftpVolume.id,
            destinationRelativePath: "file.txt",
            fingerprint: ActionFingerprint(entryType: .file, logicalSize: 4, modifiedAt: referenceDate, name: "file.txt")
        ))
        do {
            _ = try await ScheduledActionExecutor.execute(
                actionID: localToFTP.id,
                store: store,
                availabilityChecker: checker,
                backendFactory: factory
            )
            XCTFail("Expected FTP cross-volume rejection")
        } catch let error as DiskShelfError {
            guard case .unsupported(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Cross-Volume Move involving FTP/FTPS is not available yet"), message)
        }

        XCTAssertEqual(factoryCalls.value, 0)
        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertTrue(fake.hasNode("file.txt"))
        let firstStatus = try await store.scheduledAction(id: ftpToLocal.id)?.status
        let secondStatus = try await store.scheduledAction(id: localToFTP.id)?.status
        XCTAssertEqual(firstStatus, .pending)
        XCTAssertEqual(secondStatus, .pending)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
