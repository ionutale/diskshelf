import XCTest
@testable import DiskShelfCore

final class FTPScannerTests: IsolatedTestCase {
    private struct FakeTransport: FTPTransport {
        let listings: [String: [FTPListEntry]]
        func list(relativePath: String) throws -> [FTPListEntry] {
            if relativePath == "unreadable" {
                throw DiskShelfError.ftp("permission denied")
            }
            return listings[relativePath] ?? []
        }
    }

    func testFTPScannerBuildsEntriesFoldersSymlinksExclusionsAndErrors() throws {
        let transport = FakeTransport(listings: [
            "": [
                FTPListEntry(name: "docs", entryType: .folder, modifiedAt: Date(timeIntervalSince1970: 100)),
                FTPListEntry(name: "readme.txt", entryType: .file, size: 100, modifiedAt: Date(timeIntervalSince1970: 200), permissions: 0o644),
                FTPListEntry(name: "latest", entryType: .symlink, size: 6, symlinkTarget: "docs"),
                FTPListEntry(name: ".hidden", entryType: .file, size: 5),
                FTPListEntry(name: "skip.tmp", entryType: .file, size: 7),
                FTPListEntry(name: "unreadable", entryType: .folder)
            ],
            "docs": [
                FTPListEntry(name: "a.pdf", entryType: .file, size: 300),
                FTPListEntry(name: "nested", entryType: .folder)
            ],
            "docs/nested": [
                FTPListEntry(name: "b.bin", entryType: .file, size: 50)
            ]
        ])

        let result = try FTPScanner.scan(transport: transport, rootName: "Remote", options: ScanOptions(exclusions: ["*.tmp"]))
        let byPath = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.relativePath, $0) })

        XCTAssertEqual(byPath[""]?.entryType, .folder)
        XCTAssertEqual(byPath[""]?.name, "Remote")
        XCTAssertEqual(byPath[""]?.logicalSize, 461)
        XCTAssertEqual(byPath["docs"]?.logicalSize, 350)
        XCTAssertEqual(byPath["docs/nested"]?.logicalSize, 50)
        let readme = try XCTUnwrap(byPath["readme.txt"])
        XCTAssertEqual(readme.logicalSize, 100)
        XCTAssertEqual(readme.physicalSize, 100)
        XCTAssertEqual(readme.fileExtension, "txt")
        XCTAssertEqual(readme.permissions, 0o644)
        XCTAssertEqual(readme.mimeType, "text/plain")
        let link = try XCTUnwrap(byPath["latest"])
        XCTAssertEqual(link.entryType, .symlink)
        XCTAssertTrue(link.flags.contains(.symlink))
        XCTAssertEqual(link.symlinkTarget, "docs")
        XCTAssertEqual(byPath[".hidden"]?.flags.contains(.hidden), true)
        XCTAssertNil(byPath["skip.tmp"])
        XCTAssertNil(byPath["docs/nested/b.bin/child"])
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertEqual(result.errors.first?.relativePath, "unreadable")
        XCTAssertNotNil(byPath["docs/nested/b.bin"])
        XCTAssertEqual(result.metadata.label, "Remote")
    }

    func testFTPScannerCancellation() {
        final class Flag: @unchecked Sendable { var cancelled = false }
        let flag = Flag()
        let transport = FakeTransport(listings: [
            "": [FTPListEntry(name: "a", entryType: .file, size: 1), FTPListEntry(name: "b", entryType: .file, size: 1)]
        ])
        XCTAssertThrowsError(try FTPScanner.scan(transport: transport, rootName: "Remote", options: ScanOptions(progressInterval: 1), progress: { _ in
            flag.cancelled = true
        }, isCancelled: { flag.cancelled })) { error in
            XCTAssertEqual(error as? DiskShelfError, .cancelled)
        }
    }
}
