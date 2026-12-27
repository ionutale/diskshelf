import Foundation

/// A Finder-style SMB server address, optionally including a share and username.
public struct SMBServerAddress: Equatable, Sendable {
    public var host: String
    public var share: String?
    public var username: String?

    public init(host: String, share: String? = nil, username: String? = nil) {
        self.host = host
        self.share = share
        self.username = username
    }

    /// Accepts `192.168.1.14`, `smb://192.168.1.14/`, `smb://host/share`, or
    /// `smb://user@host/share`. Deeper paths after the share are ignored.
    public static func parse(_ input: String) throws -> SMBServerAddress {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DiskShelfError.invalidInput("Enter a server address such as 192.168.1.14")
        }
        var candidate = trimmed
        if candidate.hasPrefix("//") {
            candidate = "smb:" + candidate
        } else if !candidate.contains("://") {
            candidate = "smb://" + candidate
        }
        guard let components = URLComponents(string: candidate),
              components.scheme?.lowercased() == "smb",
              let rawHost = components.host else {
            throw DiskShelfError.invalidInput("Enter an SMB address such as smb://192.168.1.14/")
        }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else {
            throw DiskShelfError.invalidInput("The server address needs a host name or IP address.")
        }
        if let port = components.port, port != 445 {
            throw DiskShelfError.invalidInput("Only the standard SMB port 445 is supported.")
        }
        for scalar in host.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F || scalar.value == 0x2F {
            throw DiskShelfError.invalidInput("The server address contains invalid characters.")
        }
        var share: String?
        let encodedPath = components.percentEncodedPath
        if encodedPath.hasPrefix("/") {
            let remainder = String(encodedPath.dropFirst())
            if let first = remainder.split(separator: "/", omittingEmptySubsequences: true).first {
                guard let decoded = String(first).removingPercentEncoding,
                      !decoded.isEmpty else {
                    throw DiskShelfError.invalidInput("The share name is invalid.")
                }
                // Validate the share with the same rules used for stored SMB Volumes.
                _ = try SMBTarget(host: host, share: decoded)
                share = decoded
            }
        }
        let username = components.user.flatMap { raw -> String? in
            let decoded = raw.removingPercentEncoding ?? raw
            return SMBAccount.normalizedUsername(decoded)
        }
        return SMBServerAddress(host: host, share: share, username: username)
    }
}

/// SMB share currently mounted by macOS (for example, connected in Finder).
public struct MountedSMBShare: Equatable, Sendable, Identifiable, Hashable {
    public var host: String
    public var share: String
    public var username: String?

    public var id: String { "\(host.lowercased())/\(share.lowercased())" }

    public init(host: String, share: String, username: String? = nil) {
        self.host = host
        self.share = share
        self.username = username
    }

    /// Parses values from `URLResourceValues.volumeURLForRemounting`, e.g.
    /// `smb://ionutale@192.168.1.14/AirPort%20Disk`.
    public init?(remountingURL: URL) {
        guard let components = URLComponents(url: remountingURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "smb",
              let rawHost = components.host else {
            return nil
        }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return nil }
        let encodedPath = components.percentEncodedPath
        guard encodedPath.hasPrefix("/") else { return nil }
        let encodedShare = String(encodedPath.dropFirst())
        guard !encodedShare.isEmpty,
              let share = encodedShare.removingPercentEncoding,
              !share.isEmpty else {
            return nil
        }
        let rawUser = components.user?.removingPercentEncoding
        self.init(host: host, share: share, username: SMBAccount.normalizedUsername(rawUser))
    }
}

public enum SMBMountedShares {
    /// Lists SMB shares currently mounted on this Mac, such as a Time Capsule already
    /// connected in Finder. Used to pre-fill the simple Add SMB Share flow.
    public static func current() -> [MountedSMBShare] {
        let keys: Set<URLResourceKey> = [.volumeURLForRemountingKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys),
            options: [.skipHiddenVolumes]
        ) ?? []
        var seen = Set<String>()
        var shares: [MountedSMBShare] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys),
                  let remountURL = values.volumeURLForRemounting,
                  let share = MountedSMBShare(remountingURL: remountURL) else {
                continue
            }
            if seen.insert(share.id).inserted {
                shares.append(share)
            }
        }
        return shares.sorted {
            let hostOrder = $0.host.localizedCaseInsensitiveCompare($1.host)
            if hostOrder != .orderedSame { return hostOrder == .orderedAscending }
            return $0.share.localizedCaseInsensitiveCompare($1.share) == .orderedAscending
        }
    }

    public static func matching(host: String, in shares: [MountedSMBShare]) -> [MountedSMBShare] {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return shares.filter { $0.host.caseInsensitiveCompare(normalized) == .orderedSame }
    }
}
