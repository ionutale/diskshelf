import Foundation
import CNetFS
import Darwin

public struct SMBTarget: Sendable, Hashable {
    public var host: String
    public var share: String

    public init(host: String, share: String) throws {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedShare = share.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        guard !normalizedHost.isEmpty else { throw DiskShelfError.invalidInput("SMB host cannot be empty") }
        guard !normalizedShare.isEmpty else { throw DiskShelfError.invalidInput("SMB share cannot be empty") }
        self.host = normalizedHost
        self.share = normalizedShare
    }

    public var identityKey: String {
        VolumeIdentity.smbIdentity(host: host, share: share)
    }

    public var endpoint: String {
        VolumeIdentity.smbEndpoint(host: host, share: share)
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "smb"
        components.host = host
        components.path = "/" + share
        return components.url ?? URL(string: "smb://\(host)/\(share)")!
    }

    public static func parseEndpoint(_ endpoint: String) -> SMBTarget? {
        guard let url = URL(string: endpoint), url.scheme?.lowercased() == "smb", let host = url.host else { return nil }
        let share = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return try? SMBTarget(host: host, share: share)
    }
}

public protocol SMBMounting: Sendable {
    func mount(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL
    func unmount(_ mountPoint: URL)
}

public struct NetFSMBMounter: SMBMounting {
    public init() {}

    public func mount(host: String, share: String, username: String?, password: String?, mountPoint: URL) throws -> URL {
        let target = try SMBTarget(host: host, share: share)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let status = buffer.withUnsafeMutableBufferPointer { pointer in
            ds_netfs_mount(
                target.url as CFURL,
                mountPoint as CFURL,
                username as CFString?,
                password as CFString?,
                pointer.baseAddress,
                pointer.count
            )
        }
        guard status == 0 else {
            let message = String(cString: strerror(status > 0 ? status : errno))
            throw DiskShelfError.smb("Unable to mount \(target.endpoint): \(message) (\(status))")
        }
        let resolved = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if !resolved.isEmpty {
            return URL(fileURLWithPath: resolved)
        }
        return mountPoint
    }

    public func unmount(_ mountPoint: URL) {
        _ = Darwin.unmount(mountPoint.path, 0)
    }
}
