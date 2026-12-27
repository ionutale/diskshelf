import Foundation
import CryptoKit

public protocol ContentHasher: Sendable {
    func hash(entry: Entry, volume: Volume, isCancelled: @Sendable () -> Bool) async throws -> String?
}

public struct LocalContentHasher: ContentHasher {
    public init() {}

    public func hash(entry: Entry, volume: Volume, isCancelled: @Sendable () -> Bool) async throws -> String? {
        guard volume.kind == .folder || volume.kind == .removable else { return nil }
        guard entry.entryType == .file else { return nil }
        let root = URL(fileURLWithPath: volume.endpoint)
        let url = entry.relativePath.isEmpty ? root : root.appendingPathComponent(entry.relativePath)
        return try FileHasher.sha256(url: url, isCancelled: isCancelled)
    }
}

public enum FileHasher {
    public static func sha256(url: URL, isCancelled: @Sendable () -> Bool = { false }) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if isCancelled() { throw DiskShelfError.cancelled }
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
