import Foundation
import Darwin

public enum LibraryPaths {
    private static let overrideLock = NSLock()
    nonisolated(unsafe) private static var applicationSupportOverride: URL?
    nonisolated(unsafe) private static var temporaryOverride: URL?

    /// Test-only hooks so unit tests never touch the user's real Application Support or temp folders.
    public static func setApplicationSupportDirectoryOverride(_ url: URL?) {
        overrideLock.lock()
        applicationSupportOverride = url
        overrideLock.unlock()
    }

    public static func setTemporaryDirectoryOverride(_ url: URL?) {
        overrideLock.lock()
        temporaryOverride = url
        overrideLock.unlock()
    }

    public static func applicationSupportDirectory() -> URL {
        overrideLock.lock()
        let override = applicationSupportOverride
        overrideLock.unlock()
        if let override { return override }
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

    /// NetFS refuses SMB mount points inside `~/Library/Application Support` (EPERM),
    /// and also requires canonical paths (no `/var`/`/tmp` symlink prefixes). Keep
    /// transient DiskShelf mount directories in the user's canonical temporary folder.
    public static func mountsDirectory() throws -> URL {
        let dir = tempDirectory().appendingPathComponent("Mounts", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return canonicalURL(dir)
    }

    public static func tempDirectory() -> URL {
        overrideLock.lock()
        let override = temporaryOverride
        overrideLock.unlock()
        let base = override ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("DiskShelf", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return canonicalURL(dir)
    }

    private static func canonicalURL(_ url: URL) -> URL {
        // Foundation's resolvingSymlinksInPath does not resolve the `/var` firmlink
        // on macOS, while NetFS rejects non-canonical mount paths with ELOOP.
        if let resolved = realpath(url.path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        }
        return url.standardizedFileURL
    }
}
