import XCTest
import CCurl
@testable import DiskShelfCore

final class CurlWrapperSafetyTests: IsolatedTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfCurl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testConfigureReturnsSuccessAndSetsCustomRequest() throws {
        let handle = try XCTUnwrap(ds_curl_easy_init())
        defer { ds_curl_easy_cleanup(handle) }
        let code = ds_curl_configure(handle, "ftp://example.invalid/file", "user:pass", 0, 1, 1)
        XCTAssertEqual(code, CURLE_OK)
        let requestCode = ds_curl_set_custom_request(handle, "MLSD")
        XCTAssertEqual(requestCode, CURLE_OK)
    }

    func testDownloadRefusesExistingLocalPathBeforeOpeningNetwork() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let existing = dir.appendingPathComponent("existing.txt")
        try Data("keep".utf8).write(to: existing)
        let handle = try XCTUnwrap(ds_curl_easy_init())
        defer { ds_curl_easy_cleanup(handle) }
        let code = existing.path.withCString { path in
            "ftp://example.invalid/file".withCString { url in
                "user:pass".withCString { credentials in
                    ds_curl_download_file(handle, url, credentials, 0, 1, 1, path)
                }
            }
        }
        XCTAssertEqual(code, CURLE_WRITE_ERROR)
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
    }

    func testDownloadFailureRemovesExclusivelyCreatedPartialFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("partial.bin")
        let handle = try XCTUnwrap(ds_curl_easy_init())
        defer { ds_curl_easy_cleanup(handle) }
        let code = destination.path.withCString { path in
            "invalid://example.invalid/file".withCString { url in
                "user:pass".withCString { credentials in
                    ds_curl_download_file(handle, url, credentials, 0, 1, 1, path)
                }
            }
        }
        XCTAssertNotEqual(code, CURLE_OK)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testUploadMissingLocalFileFailsBeforeNetwork() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.bin")
        let handle = try XCTUnwrap(ds_curl_easy_init())
        defer { ds_curl_easy_cleanup(handle) }
        let code = missing.path.withCString { path in
            "invalid://example.invalid/file".withCString { url in
                "user:pass".withCString { credentials in
                    ds_curl_upload_file(handle, url, credentials, 0, 1, 1, path)
                }
            }
        }
        XCTAssertEqual(code, CURLE_READ_ERROR)
    }
}

final class FTPClientSafetyTests: IsolatedTestCase {
    private func configuration() -> FTPConfiguration {
        FTPConfiguration(host: "ftp.example.invalid", port: 21, username: "alice", password: "secret", rootPath: "/pub")
    }

    func testDownloadRefusesExistingLocalTargetBeforeConnecting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfFTPClient-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("exists.txt")
        try Data("keep".utf8).write(to: destination)
        let client = FTPClient(configuration: configuration())
        XCTAssertThrowsError(try client.download(relativePath: "file.txt", to: destination)) { error in
            guard let dsError = error as? DiskShelfError, case .ftp(let message) = dsError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Refusing to overwrite"), message)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("keep".utf8))
    }

    func testUploadRefusesMissingLocalSourceBeforeConnecting() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("DiskShelfFTPMissing-\(UUID().uuidString)")
        let client = FTPClient(configuration: configuration())
        XCTAssertThrowsError(try client.upload(from: missing, to: "target.txt")) { error in
            guard let dsError = error as? DiskShelfError, case .ftp(let message) = dsError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("Local file does not exist"), message)
        }
    }

    func testDefaultContentHasherFTPHonorsCancellationBeforeNetwork() async throws {
        let volume = Volume(
            kind: .ftp,
            name: "Legacy FTP",
            identityKey: "legacy-ftp",
            endpoint: "ftp://host:2121/pub #1?",
            username: "anonymous"
        )
        let entry = Entry(
            relativePath: "file.txt",
            parentPath: "",
            name: "file.txt",
            depth: 1,
            entryType: .file,
            kind: "File",
            logicalSize: 1
        )
        let hasher = DefaultContentHasher(credentialStore: InMemoryCredentialStore())
        do {
            _ = try await hasher.hash(entry: entry, volume: volume, isCancelled: { true })
            XCTFail("Expected cancellation")
        } catch let error as DiskShelfError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testListReportsRealLibcurlFailureForMalformedEndpoint() throws {
        let client = FTPClient(configuration: FTPConfiguration(scheme: "ftp", host: "", port: 21, rootPath: "/"))
        XCTAssertThrowsError(try client.list()) { error in
            guard let dsError = error as? DiskShelfError, case .ftp(let message) = dsError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testHashHonorsCancellationBeforeOpeningNetwork() throws {
        let client = FTPClient(configuration: configuration())
        do {
            _ = try client.hashFile(relativePath: "file.txt", isCancelled: { true })
            XCTFail("Expected cancellation")
        } catch let error as DiskShelfError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testUploadTemporaryPathIsHiddenSiblingAndValidated() throws {
        let topLevel = try FTPClient.uploadTemporaryPath(near: "report.pdf")
        XCTAssertTrue(topLevel.hasPrefix(".diskshelf-partial-"), topLevel)
        XCTAssertFalse(topLevel.contains("/"))

        let nested = try FTPClient.uploadTemporaryPath(near: "Archive/2026/report.pdf")
        XCTAssertTrue(nested.hasPrefix("Archive/2026/.diskshelf-partial-"), nested)

        XCTAssertThrowsError(try FTPClient.uploadTemporaryPath(near: "../escape.pdf"))
        XCTAssertThrowsError(try FTPClient.uploadTemporaryPath(near: "/absolute.pdf"))
    }
}

final class FTPListingAndRulesHardeningTests: IsolatedTestCase {
    func testStrictParserSkipsMLSDControlEntriesAndRejectsMalformedLines() throws {
        let mlsd = """
        type=cdir;modify=20240102030405; .
        type=pdir;modify=20240102030405; ..
        type=file;size=5;modify=20240102030405; hello.txt
        type=OS.unix=slink:/Some/Target With Space;modify=20240102030405; latest -> /Some/Target With Space
        """
        let entries = try FTPListingParser.parseStrict(mlsd)
        XCTAssertEqual(entries.map(\.name), ["hello.txt", "latest"])
        let link = try XCTUnwrap(entries.first { $0.name == "latest" })
        XCTAssertEqual(link.entryType, .symlink)
        XCTAssertEqual(link.symlinkTarget, "/Some/Target With Space")
        XCTAssertEqual(try FTPListingParser.parseStrict("type=file;size=1; name with spaces.txt").map(\.name), ["name with spaces.txt"])

        XCTAssertThrowsError(try FTPListingParser.parseStrict("this is not a listing line")) { error in
            XCTAssertEqual(error as? DiskShelfError, DiskShelfError.ftp("Unparseable FTP listing line: this is not a listing line"))
        }
        XCTAssertThrowsError(try FTPListingParser.parseStrict("-rw-r--r-- 1 alice staff 1 Jan 2 2023 bad/name.txt"))
        XCTAssertThrowsError(try FTPListingParser.parseStrict("-rw-r--r-- 1 alice staff 1 Jan 2 2023 bad\nname"))
        XCTAssertThrowsError(try FTPListingParser.parseStrict("type=file;size=1; ../escape"))
    }

    func testDOSParserAMPMDirectoryFileSymlinkAndJunction() throws {
        let listing = """
        02-03-24  03:04PM       <DIR>          Photos
        02-03-24  03:04PM             1234 report.txt
        02-03-24  12:00AM       <SYMLINK>      latest [Docs]
        02-03-24  11:05PM       <JUNCTION>     joined [Other]
        """
        let entries = try FTPListingParser.parseStrict(listing)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        XCTAssertEqual(byName["Photos"]?.entryType, .folder)
        XCTAssertEqual(byName["report.txt"]?.entryType, .file)
        XCTAssertEqual(byName["report.txt"]?.size, 1234)
        XCTAssertEqual(byName["latest"]?.entryType, .symlink)
        XCTAssertEqual(byName["latest"]?.symlinkTarget, "Docs")
        XCTAssertEqual(byName["joined"]?.entryType, .symlink)
        XCTAssertEqual(byName["joined"]?.symlinkTarget, "Other")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let folderDate = try XCTUnwrap(byName["Photos"]?.modifiedAt)
        let folderParts = calendar.dateComponents([.year, .hour, .minute], from: folderDate)
        XCTAssertEqual(folderParts.year, 2024)
        XCTAssertEqual(folderParts.hour, 15)
        XCTAssertEqual(folderParts.minute, 4)
        let symlinkDate = try XCTUnwrap(byName["latest"]?.modifiedAt)
        XCTAssertEqual(calendar.component(.hour, from: symlinkDate), 0)
    }

    func testUnixParserYearRolloverAndTimezoneIndependence() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T12:00:00Z"))
        let listing = """
        -rw-r--r-- 1 alice staff 5 Dec 31 23:00 old.txt
        -rw-r--r-- 1 alice staff 5 Jan 2 2023 oldyear.txt
        lrwxrwxrwx 1 alice staff 7 Mar 4 2022 link -> Target File
        """
        let entries = try FTPListingParser.parseStrict(listing, now: now)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        let calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        let oldParts = calendar.dateComponents(in: utc, from: try XCTUnwrap(byName["old.txt"]?.modifiedAt))
        XCTAssertEqual(oldParts.year, 2025)
        XCTAssertEqual(oldParts.month, 12)
        XCTAssertEqual(oldParts.day, 31)
        XCTAssertEqual(oldParts.hour, 23)
        let oldYearParts = calendar.dateComponents(in: utc, from: try XCTUnwrap(byName["oldyear.txt"]?.modifiedAt))
        XCTAssertEqual(oldYearParts.year, 2023)
        XCTAssertEqual(oldYearParts.month, 1)
        XCTAssertEqual(oldYearParts.day, 2)
        XCTAssertEqual(byName["link"]?.symlinkTarget, "Target File")
    }

    func testFTPNameCollisionIsCaseInsensitiveAndUnicodeNormalizingButNotDiacriticFolding() throws {
        XCTAssertTrue(FTPListingParser.namesCollide("Report.TXT", "report.txt"))
        XCTAssertTrue(FTPListingParser.namesCollide("Café.txt", "Cafe\u{301}.txt"))
        XCTAssertFalse(FTPListingParser.namesCollide("Café.txt", "Cafe.txt"))
        XCTAssertFalse(FTPListingParser.namesCollide("report.txt", "report 2.txt"))

        let (backend, fake, _) = makeFTPBackend()
        fake.addFolder("Docs")
        fake.addFile("Docs/Report.TXT", data: Data("x".utf8))
        let found = try backend.metadata(at: "Docs/report.txt")
        XCTAssertEqual(found?.name, "Report.TXT")
        let resolved = try ScheduledActionRules.uniqueDestinationPath(for: "Docs/report.txt") { candidate in
            try backend.metadata(at: candidate) != nil
        }
        XCTAssertEqual(resolved, "Docs/report 2.txt")
    }

    private func makeFTPBackend() -> (FTPFileBackend, FakeFTPActionTransport, FTPConfiguration) {
        let fake = FakeFTPActionTransport()
        let config = FTPConfiguration(host: "ftp.example.com", port: 21, username: "alice", password: "secret", rootPath: "/pub")
        return (FTPFileBackend(configuration: config, transport: fake), fake, config)
    }

    func testFTPFileBackendMapsNotFoundAndCleansHiddenPartials() throws {
        let (backend, fake, _) = makeFTPBackend()
        fake.setListError("MissingParent", DiskShelfError.ftpNotFound("550 no such directory"))
        XCTAssertNil(try backend.metadata(at: "MissingParent/file.txt"))

        fake.addFolder("Archive/.diskshelf-partial-tree")
        fake.addFile("Archive/.diskshelf-partial-tree/.diskshelf-partial-child", data: Data("partial".utf8))
        fake.addFile("Archive/.diskshelf-partial-tree/visible.txt", data: Data("visible".utf8))
        let partial = "Archive/.diskshelf-partial-tree"
        XCTAssertEqual(try backend.children(at: partial).sorted(), [".diskshelf-partial-child", "visible.txt"])
        XCTAssertTrue(TransferEngine.cleanupPartial(destination: backend, at: partial))
        XCTAssertNil(try backend.metadata(at: partial))
        XCTAssertTrue(fake.nodes.keys.filter { $0.contains(".diskshelf-partial-") }.isEmpty)
    }

    func testFTPScannerRootListingFailureThrowsWhileSubdirectoryFailureIsRecorded() throws {
        struct RootFailingTransport: FTPTransport {
            func list(relativePath: String) throws -> [FTPListEntry] {
                throw DiskShelfError.ftp("530 Login incorrect")
            }
        }
        XCTAssertThrowsError(try FTPScanner.scan(transport: RootFailingTransport(), rootName: "FTP")) { error in
            XCTAssertEqual(error as? DiskShelfError, .ftp("530 Login incorrect"))
        }
        struct SubdirFailingTransport: FTPTransport {
            func list(relativePath: String) throws -> [FTPListEntry] {
                if relativePath.isEmpty {
                    return [FTPListEntry(name: "Blocked", entryType: .folder)]
                }
                throw DiskShelfError.ftp("permission denied")
            }
        }
        let result = try FTPScanner.scan(transport: SubdirFailingTransport(), rootName: "FTP")
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertEqual(result.errors.first?.relativePath, "Blocked")
    }

    func testFTPConfigurationEncodesIPv6AndReservedCharactersAndRoundTrips() throws {
        let config = FTPConfiguration(scheme: "ftp", host: "::1", port: 2121, rootPath: "/pub #1?/sub")
        XCTAssertEqual(config.endpoint, "ftp://[::1]:2121/pub%20%231%3F/sub")
        XCTAssertEqual(config.identityKey, "ftp://[::1]:2121/pub%20%231%3F/sub")
        XCTAssertEqual(
            FTPURLBuilder.url(configuration: config, relativePath: "naïve #1?.txt", isDirectory: false),
            "ftp://[::1]:2121/pub%20%231%3F/sub/na%C3%AFve%20%231%3F.txt"
        )
        let volume = Volume(
            kind: .ftp,
            name: "Encoded",
            identityKey: config.identityKey,
            endpoint: config.endpoint,
            username: "alice"
        )
        let parsed = try XCTUnwrap(FTPConfiguration.from(volume: volume, password: nil))
        XCTAssertEqual(parsed.host, "::1")
        XCTAssertEqual(parsed.port, 2121)
        XCTAssertEqual(parsed.rootPath, "/pub #1?/sub")
        XCTAssertEqual(parsed.endpoint, config.endpoint)
        XCTAssertEqual(parsed.identityKey, config.identityKey)
    }

    func testFTPOverlapIncludesUsernameIgnoresSchemeAndPortIPv6AndFailsClosed() throws {
        XCTAssertThrowsError(try ScheduledActionRules.validateFTPVolumeOverlap(
            sourceEndpoint: "ftp://host:21/pub",
            sourceRelativePath: "Projects",
            destinationEndpoint: "ftps://host:2121/pub",
            destinationRelativePath: "Projects/Moved"
        ))
        XCTAssertThrowsError(try ScheduledActionRules.validateFTPVolumeOverlap(
            sourceEndpoint: "ftp://[::1]:21/pub",
            sourceRelativePath: "Projects",
            destinationEndpoint: "ftps://[::1]:2121/pub",
            destinationRelativePath: "Projects"
        ))
        XCTAssertNoThrow(try ScheduledActionRules.validateFTPVolumeOverlap(
            sourceEndpoint: "ftp://host/pub",
            sourceRelativePath: "Projects",
            destinationEndpoint: "ftp://host/pub",
            destinationRelativePath: "Projects/Moved",
            sourceUsername: "alice",
            destinationUsername: "bob"
        ))
        XCTAssertNoThrow(try ScheduledActionRules.validateFTPVolumeOverlap(
            sourceEndpoint: "ftp://host/other",
            sourceRelativePath: "Projects",
            destinationEndpoint: "ftp://host/pub",
            destinationRelativePath: "Projects/Moved"
        ))
        for bad in ["not a url", "http://host/pub", "ftp:///pub"] {
            XCTAssertThrowsError(try ScheduledActionRules.validateFTPVolumeOverlap(
                sourceEndpoint: bad,
                sourceRelativePath: "a",
                destinationEndpoint: "ftp://host/pub",
                destinationRelativePath: "b"
            ), "Expected fail-closed validation for \(bad)")
        }
    }
}

final class LegacyEndpointParsingTests: IsolatedTestCase {
    func testLegacyFTPEndpointWithRawReservedCharactersRoundTrips() throws {
        for (endpoint, expectedRoot, expectedEndpoint) in [
            ("ftp://host:2121/pub #1?/sub", "/pub #1?/sub", "ftp://host:2121/pub%20%231%3F/sub"),
            ("ftp://host:2121/pub?query#frag", "/pub?query#frag", "ftp://host:2121/pub%3Fquery%23frag"),
            ("ftp://host:2121/pub#frag", "/pub#frag", "ftp://host:2121/pub%23frag"),
            ("ftps://[::1]:21/root", "/root", "ftps://[::1]:21/root")
        ] {
            let parsed = try XCTUnwrap(VolumeIdentity.parseFTPEndpoint(endpoint), endpoint)
            XCTAssertEqual(parsed.rootPath, expectedRoot, endpoint)
            let volume = Volume(kind: parsed.scheme == "ftps" ? .ftps : .ftp, name: "Legacy", identityKey: "legacy", endpoint: endpoint, username: "anonymous")
            let config = try XCTUnwrap(FTPConfiguration.from(volume: volume, password: nil), endpoint)
            XCTAssertEqual(config.rootPath, expectedRoot)
            XCTAssertEqual(config.port, endpoint.contains("2121") ? 2121 : 21)
            XCTAssertEqual(config.host, endpoint.contains("[::1]") ? "::1" : "host")
            XCTAssertEqual(config.endpoint, expectedEndpoint)
        }
        XCTAssertNil(VolumeIdentity.parseFTPEndpoint("not a url"))
        XCTAssertNil(VolumeIdentity.parseFTPEndpoint("http://host/root"))
        XCTAssertNil(VolumeIdentity.parseFTPEndpoint("ftp:///root"))
    }

    func testLegacySMBEndpointWithRawReservedCharactersRoundTrips() throws {
        let legacy = try XCTUnwrap(SMBTarget.parseEndpoint("smb://NAS/Media #1?x"))
        XCTAssertEqual(legacy.host, "NAS")
        XCTAssertEqual(legacy.share, "Media #1?x")
        XCTAssertEqual(legacy.endpoint, "smb://NAS/Media%20%231%3Fx")
        let parsed = try XCTUnwrap(SMBTarget.parseEndpoint(legacy.endpoint))
        XCTAssertEqual(parsed.share, legacy.share)
    }
}
