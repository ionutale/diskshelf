import Foundation
import Darwin

public struct LocalVolumeInfo: Sendable, Hashable {
    public var identityKey: String
    public var volumeUUID: String?
    public var name: String?
    public var filesystem: String?
    public var capacityBytes: Int64?
    public var freeBytes: Int64?
    public var isRemovable: Bool
}

public enum VolumeIdentity {
    public static func localIdentity(for url: URL) -> String {
        localVolumeInfo(for: url).identityKey
    }

    public static func localVolumeInfo(for url: URL) -> LocalVolumeInfo {
        let standardized = url.standardizedFileURL
        let path = standardized.path
        let resourceValues = try? standardized.resourceValues(forKeys: [
            .volumeUUIDStringKey,
            .volumeNameKey,
            .volumeLocalizedFormatDescriptionKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey
        ])

        var fs = statfs()
        var fsidString: String?
        var mountPoint: String?
        var filesystemFromStat: String?
        var capacityFromStat: Int64?
        var freeFromStat: Int64?
        if statfs(path, &fs) == 0 {
            fsidString = String(format: "%08x%08x", UInt32(bitPattern: fs.f_fsid.val.0), UInt32(bitPattern: fs.f_fsid.val.1))
            mountPoint = tupleString(&fs.f_mntonname)
            filesystemFromStat = tupleString(&fs.f_fstypename)
            let blockSize = Int64(fs.f_bsize)
            capacityFromStat = Int64(fs.f_blocks) * blockSize
            freeFromStat = Int64(fs.f_bavail) * blockSize
        }

        let uuid = (resourceValues?.volumeUUIDString ?? fsidString ?? "unknown").lowercased()
        let canonicalMount: String
        if let mountPoint {
            canonicalMount = URL(fileURLWithPath: mountPoint).standardizedFileURL.path
        } else {
            canonicalMount = "/"
        }

        let relative: String
        if path == canonicalMount {
            relative = ""
        } else if canonicalMount == "/" {
            relative = String(path.drop(while: { $0 == "/" }))
        } else if path.hasPrefix(canonicalMount + "/") {
            relative = String(path.dropFirst(canonicalMount.count + 1))
        } else {
            relative = path
        }

        let identity: String
        if relative.isEmpty {
            identity = "local:\(uuid):"
        } else {
            identity = "local:\(uuid):\(relative)"
        }

        let isRemovable = (resourceValues?.volumeIsRemovable ?? false)
            || (resourceValues?.volumeIsEjectable ?? false)
            || canonicalMount.hasPrefix("/Volumes/")

        return LocalVolumeInfo(
            identityKey: identity,
            volumeUUID: resourceValues?.volumeUUIDString ?? fsidString,
            name: resourceValues?.volumeName ?? standardized.lastPathComponent,
            filesystem: resourceValues?.volumeLocalizedFormatDescription ?? filesystemFromStat,
            capacityBytes: resourceValues?.volumeTotalCapacity.map { Int64($0) } ?? capacityFromStat,
            freeBytes: resourceValues?.volumeAvailableCapacity.map { Int64($0) } ?? freeFromStat,
            isRemovable: isRemovable
        )
    }

    public static func smbIdentity(host: String, share: String) -> String {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedShare = share.trimmingCharacters(in: CharacterSet(charactersIn: " /")).lowercased()
        return "smb:\(normalizedHost)/\(normalizedShare)"
    }

    public static func smbEndpoint(host: String, share: String) -> String {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedShare = share.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encodedShare = normalizedShare.addingPercentEncoding(withAllowedCharacters: allowed) ?? normalizedShare
        let hostPart = normalizedHost.contains(":") && !normalizedHost.hasPrefix("[") ? "[\(normalizedHost)]" : normalizedHost
        return "smb://\(hostPart)/\(encodedShare)"
    }

    private static func bracketedHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") && !trimmed.hasPrefix("[") && !trimmed.hasSuffix("]") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    private static func encodedFTPPath(_ path: String) -> String {
        let normalized = normalizeFTPPath(path)
        if normalized == "/" { return "/" }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let encoded = segments.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
        return "/" + encoded.joined(separator: "/")
    }

    /// Parses both current percent-encoded FTP endpoints and legacy unencoded endpoints
    /// (where raw '?'/'#' became URL query/fragment components).
    public static func parseFTPEndpoint(_ endpoint: String) -> (scheme: String, host: String, port: Int, rootPath: String)? {
        guard let components = URLComponents(string: endpoint),
              let scheme = components.scheme?.lowercased(),
              scheme == "ftp" || scheme == "ftps",
              let rawHost = components.host else {
            return nil
        }
        let host = bracketedHost(rawHost).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return nil }
        var path = components.path.isEmpty ? "/" : components.path
        if let query = components.query, !query.isEmpty {
            path += "?" + query
        }
        if let fragment = components.fragment, !fragment.isEmpty {
            path += "#" + fragment
        }
        return (scheme, host, components.port ?? 21, normalizeFTPPath(path))
    }

    public static func ftpIdentity(scheme: String, host: String, port: Int, rootPath: String) -> String {
        let normalizedScheme = scheme.lowercased()
        let normalizedHost = bracketedHost(host).lowercased()
        let normalizedPath = encodedFTPPath(rootPath)
        return "\(normalizedScheme)://\(normalizedHost):\(port)\(normalizedPath)"
    }

    public static func ftpEndpoint(scheme: String, host: String, port: Int, rootPath: String) -> String {
        let normalizedScheme = scheme.lowercased()
        let normalizedHost = bracketedHost(host)
        let normalizedPath = encodedFTPPath(rootPath)
        return "\(normalizedScheme)://\(normalizedHost):\(port)\(normalizedPath)"
    }

    public static func normalizeFTPPath(_ path: String) -> String {
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = value.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if segments.isEmpty { return "/" }
        return "/" + segments.joined(separator: "/")
    }

    private static func tupleString<T>(_ tuple: inout T) -> String {
        withUnsafePointer(to: &tuple) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { cString in
                String(cString: cString)
            }
        }
    }
}
