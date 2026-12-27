import Foundation
import Security
import CNetFS
import Darwin

public struct SMBTarget: Sendable, Hashable {
    public var host: String
    public var share: String

    public init(host: String, share: String) throws {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        var normalizedShare = share.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        if normalizedShare.hasPrefix("/") { normalizedShare.removeFirst() }
        guard !normalizedHost.isEmpty else { throw DiskShelfError.invalidInput("SMB host cannot be empty") }
        guard !normalizedShare.isEmpty else { throw DiskShelfError.invalidInput("SMB share cannot be empty") }
        guard normalizedShare != "." && normalizedShare != ".." && !normalizedShare.contains("/") else {
            throw DiskShelfError.invalidInput("SMB share is invalid: \(share)")
        }
        for scalar in (normalizedHost + normalizedShare).unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            throw DiskShelfError.invalidInput("SMB target contains control characters")
        }
        self.host = normalizedHost
        self.share = normalizedShare
    }

    public var identityKey: String {
        VolumeIdentity.smbIdentity(host: host, share: share)
    }

    public var endpoint: String {
        VolumeIdentity.smbEndpoint(host: host, share: share)
    }

    public func makeURL() throws -> URL {
        var components = URLComponents()
        components.scheme = "smb"
        let rawHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if rawHost.contains(":") {
            components.percentEncodedHost = "[\(rawHost)]"
        } else {
            components.percentEncodedHost = rawHost
        }
        components.path = "/" + share
        guard let url = components.url else {
            throw DiskShelfError.invalidInput("Invalid SMB URL for \(host)/\(share)")
        }
        return url
    }

    public static func parseEndpoint(_ endpoint: String) -> SMBTarget? {
        guard let components = URLComponents(string: endpoint),
              components.scheme?.lowercased() == "smb",
              let rawHost = components.host,
              !rawHost.isEmpty else {
            return nil
        }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else {
            return nil
        }
        let rawPath = components.percentEncodedPath
        guard rawPath.hasPrefix("/") else { return nil }
        let encodedShare = String(rawPath.dropFirst())
        guard !encodedShare.contains("/"),
              var decodedShare = encodedShare.removingPercentEncoding,
              !decodedShare.isEmpty else {
            return nil
        }
        // Legacy v1 endpoints embedded raw '?' / '#' characters that URLComponents split off.
        if let query = components.query, !query.isEmpty {
            decodedShare += "?" + query
        }
        if let fragment = components.fragment, !fragment.isEmpty {
            decodedShare += "#" + fragment
        }
        return try? SMBTarget(host: host, share: decodedShare)
    }
}

/// Normalizes SMB usernames: blank/whitespace usernames mean guest access.
public enum SMBAccount {
    public static func normalizedUsername(_ username: String?) -> String? {
        guard let username else { return nil }
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "guest" {
            return nil
        }
        return trimmed
    }

    public static func isGuest(_ username: String?) -> Bool {
        normalizedUsername(username) == nil
    }
}

public protocol SMBMounting: Sendable {
    func mount(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL
    func mountForAvailability(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL
    @discardableResult
    func unmount(_ mountPoint: URL) -> Bool
}

public extension SMBMounting {
    func mountForAvailability(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        try mount(host: host, share: share, username: username, password: password, mountPoint: mountPoint)
    }
}

public enum SMBMountCleanup {
    public static func removeEmptyDirectory(_ url: URL) {
        let result = rmdir(url.path)
        if result != 0 && errno != ENOENT {
            // Non-empty or still-mounted directory is intentionally left in place.
        }
    }

    @discardableResult
    public static func unmountAndCleanup(
        mounter: any SMBMounting,
        mountedURL: URL,
        mountPoint: URL
    ) -> Bool {
        let unmounted = mounter.unmount(mountedURL)
        if unmounted {
            removeEmptyDirectory(mountPoint)
        }
        return unmounted
    }

    /// Best-effort cleanup of stale DiskShelf-owned mountpoints from previous runs.
    public static func sweepStaleMountPoints(mounter: any SMBMounting) {
        guard let directory = try? LibraryPaths.mountsDirectory() else { return }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let prefixes = ["check-", "action-", "hash-", "scan-"]
        for name in names where prefixes.contains(where: { name.hasPrefix($0) }) {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            let unmounted = mounter.unmount(url)
            if unmounted {
                removeEmptyDirectory(url)
            }
        }
    }
}

public struct NetFSMBMounter: SMBMounting {
    private static let errorLock = NSLock()

    public init() {}

    public func mount(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        try mountInternal(host: host, share: share, username: username, password: password, mountPoint: mountPoint, readOnly: false)
    }

    public func mountForAvailability(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        try mountInternal(host: host, share: share, username: username, password: password, mountPoint: mountPoint, readOnly: true)
    }

    private func mountInternal(
        host: String,
        share: String,
        username: String?,
        password: String?,
        mountPoint: URL,
        readOnly: Bool
    ) throws -> URL {
        let target = try SMBTarget(host: host, share: share)
        let targetURL = try target.makeURL()
        let normalizedUser = SMBAccount.normalizedUsername(username)
        let isGuest = normalizedUser == nil
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let status = buffer.withUnsafeMutableBufferPointer { pointer in
            ds_netfs_mount(
                targetURL as CFURL,
                mountPoint as CFURL,
                normalizedUser as CFString?,
                isGuest ? nil : password as CFString?,
                isGuest ? 1 : 0,
                readOnly ? 1 : 0,
                pointer.baseAddress,
                pointer.count
            )
        }
        guard status == 0 else {
            SMBMountCleanup.removeEmptyDirectory(mountPoint)
            throw DiskShelfError.smb("Unable to mount \(target.endpoint): \(Self.errorMessage(for: status)) (\(status))")
        }
        let resolvedBytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let resolved = resolvedBytes.isEmpty ? mountPoint.path : String(decoding: resolvedBytes, as: UTF8.self)
        guard !resolved.isEmpty else {
            SMBMountCleanup.unmountAndCleanup(mounter: self, mountedURL: mountPoint, mountPoint: mountPoint)
            throw DiskShelfError.smb("Unable to mount \(target.endpoint): NetFS did not return a mount path")
        }
        return URL(fileURLWithPath: resolved)
    }

    static func errorMessage(for status: Int32) -> String {
        if status < 0 {
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return message
            }
            return "NetFS error \(status)"
        }
        errorLock.lock()
        defer { errorLock.unlock() }
        return String(cString: strerror(status))
    }

    @discardableResult
    public func unmount(_ mountPoint: URL) -> Bool {
        let result = Darwin.unmount(mountPoint.path, 0)
        if result == 0 { return true }
        return errno == EINVAL || errno == ENOENT
    }
}
