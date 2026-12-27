import Foundation

public enum LibraryPaths {
    public static func applicationSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("DiskShelf", isDirectory: true)
    }

    public static func defaultLibraryURL() -> URL {
        applicationSupportDirectory().appendingPathComponent("library.sqlite", isDirectory: false)
    }

    public static func ensureApplicationSupportDirectory() throws -> URL {
        let dir = applicationSupportDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func mountsDirectory() throws -> URL {
        let dir = try ensureApplicationSupportDirectory().appendingPathComponent("Mounts", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func tempDirectory() -> URL {
        let base = FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("DiskShelf", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
