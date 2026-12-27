import XCTest
@testable import DiskShelfCore

/// Base class that isolates LibraryPaths filesystem locations to a per-class temp root.
class IsolatedTestCase: XCTestCase {
    private nonisolated(unsafe) static var root: URL?

    override class func setUp() {
        super.setUp()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskShelfTests-\(UUID().uuidString)", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let temp = root.appendingPathComponent("Temp", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        self.root = root
        LibraryPaths.setApplicationSupportDirectoryOverride(support)
        LibraryPaths.setTemporaryDirectoryOverride(temp)
    }

    override class func tearDown() {
        LibraryPaths.setApplicationSupportDirectoryOverride(nil)
        LibraryPaths.setTemporaryDirectoryOverride(nil)
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        super.tearDown()
    }
}
