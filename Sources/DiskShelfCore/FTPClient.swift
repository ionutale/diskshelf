import Foundation
import Darwin
import CCurl
import CryptoKit

public struct FTPConfiguration: Sendable, Hashable {
    public var scheme: String
    public var host: String
    public var port: Int
    public var username: String
    public var password: String?
    public var rootPath: String

    public init(scheme: String = "ftp", host: String, port: Int = 21, username: String = "anonymous", password: String? = nil, rootPath: String = "/") {
        self.scheme = scheme.lowercased() == "ftps" ? "ftps" : "ftp"
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.rootPath = VolumeIdentity.normalizeFTPPath(rootPath)
    }

    public var useTLS: Bool { scheme == "ftps" }
    public var identityKey: String {
        VolumeIdentity.ftpIdentity(scheme: scheme, host: host, port: port, rootPath: rootPath)
    }
    public var endpoint: String {
        VolumeIdentity.ftpEndpoint(scheme: scheme, host: host, port: port, rootPath: rootPath)
    }
}

public enum FTPURLBuilder {
    public static func url(configuration: FTPConfiguration, relativePath: String, isDirectory: Bool) -> String {
        let root = VolumeIdentity.normalizeFTPPath(configuration.rootPath)
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let combined: String
        if trimmed.isEmpty {
            combined = root
        } else if root == "/" {
            combined = "/" + trimmed
        } else {
            combined = root + "/" + trimmed
        }
        let encodedPath = combined.split(separator: "/", omittingEmptySubsequences: true)
            .map { encodePathSegment(String($0)) }
            .joined(separator: "/")
        var path = "/" + encodedPath
        if isDirectory && !path.hasSuffix("/") { path += "/" }
        let host = configuration.host.contains(":") && !configuration.host.hasPrefix("[") ? "[\(configuration.host)]" : configuration.host
        let portPart = configuration.port == 21 ? "" : ":\(configuration.port)"
        return "\(configuration.scheme)://\(host)\(portPart)\(path)"
    }

    private static func encodePathSegment(_ segment: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }
}

private final class FTPDataBox {
    var data = Data()
}

private final class FTPHashBox {
    var hasher = SHA256()
    var bytesRead: Int64 = 0
}

private final class FTPProgressBox {
    let isCancelled: @Sendable () -> Bool
    init(isCancelled: @escaping @Sendable () -> Bool) {
        self.isCancelled = isCancelled
    }
}

private func ftpWriteCallback(
    _ ptr: UnsafeMutablePointer<CChar>?,
    _ size: Int,
    _ nmemb: Int,
    _ userdata: UnsafeMutableRawPointer?
) -> Int {
    guard let ptr, let userdata else { return 0 }
    let count = size * nmemb
    guard count > 0 else { return 0 }
    let data = Data(bytes: ptr, count: count)
    let box = Unmanaged<AnyObject>.fromOpaque(userdata).takeUnretainedValue()
    if let dataBox = box as? FTPDataBox {
        dataBox.data.append(data)
    } else if let hashBox = box as? FTPHashBox {
        hashBox.hasher.update(data: data)
        hashBox.bytesRead += Int64(count)
    } else {
        return 0
    }
    return count
}

private func ftpProgressCallback(
    _ clientp: UnsafeMutableRawPointer?,
    _ dltotal: Int,
    _ dlnow: Int,
    _ ultotal: Int,
    _ ulnow: Int
) -> Int32 {
    guard let clientp else { return 0 }
    let box = Unmanaged<FTPProgressBox>.fromOpaque(clientp).takeUnretainedValue()
    return box.isCancelled() ? 1 : 0
}

public struct FTPClient: Sendable {
    public let configuration: FTPConfiguration

    public init(configuration: FTPConfiguration) {
        self.configuration = configuration
    }

    public func list(relativePath: String = "") throws -> [FTPListEntry] {
        let url = FTPURLBuilder.url(configuration: configuration, relativePath: relativePath, isDirectory: true)
        let box = FTPDataBox()
        let code = try perform(url: url, writeBox: box, progress: nil)
        guard code.rawValue == 0 else {
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(code)))
        }
        let text = String(decoding: box.data, as: UTF8.self)
        return FTPListingParser.parse(text)
    }

    public func hashFile(relativePath: String, isCancelled: @Sendable () -> Bool = { false }) throws -> String? {
        try withoutActuallyEscaping(isCancelled) { escapingCancel in
            if isCancelled() { throw DiskShelfError.cancelled }
            let url = FTPURLBuilder.url(configuration: configuration, relativePath: relativePath, isDirectory: false)
            let box = FTPHashBox()
            let progress = FTPProgressBox(isCancelled: escapingCancel)
            let code = try perform(url: url, writeBox: box, progress: progress)
            if code.rawValue == 0 {
                return box.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
            if isCancelled() { throw DiskShelfError.cancelled }
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(code)))
        }
    }

    private var effectiveCredentials: String {
        let user = configuration.username.isEmpty ? "anonymous" : configuration.username
        let password = configuration.password ?? (configuration.username.isEmpty || configuration.username == "anonymous" ? "anonymous@" : "")
        return "\(user):\(password)"
    }

    private func transportURL(for url: String) -> String {
        if configuration.useTLS, url.hasPrefix("ftps://") {
            // libcurl performs explicit FTPS (STARTTLS) on ftp:// with CURLUSESSL_ALL.
            return "ftp://" + url.dropFirst("ftps://".count)
        }
        return url
    }

    public func download(relativePath: String, to localURL: URL) throws {
        guard let handle = ds_curl_easy_init() else {
            throw DiskShelfError.ftp("Unable to initialize libcurl")
        }
        defer { ds_curl_easy_cleanup(handle) }
        let url = transportURL(for: FTPURLBuilder.url(configuration: configuration, relativePath: relativePath, isDirectory: false))
        let credentials = effectiveCredentials
        let code = url.withCString { urlPointer in
            credentials.withCString { credentialsPointer in
                localURL.path.withCString { pathPointer in
                    ds_curl_download_file(
                        handle,
                        urlPointer,
                        credentialsPointer,
                        configuration.useTLS ? 1 : 0,
                        30,
                        0,
                        pathPointer
                    )
                }
            }
        }
        if code.rawValue != 0 {
            try? FileManager.default.removeItem(at: localURL)
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(code)))
        }
    }

    public func upload(from localURL: URL, to relativePath: String) throws {
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            throw DiskShelfError.ftp("Local file does not exist for upload: \(localURL.path)")
        }
        guard let handle = ds_curl_easy_init() else {
            throw DiskShelfError.ftp("Unable to initialize libcurl")
        }
        defer { ds_curl_easy_cleanup(handle) }
        let url = transportURL(for: FTPURLBuilder.url(configuration: configuration, relativePath: relativePath, isDirectory: false))
        let credentials = effectiveCredentials
        let code = url.withCString { urlPointer in
            credentials.withCString { credentialsPointer in
                localURL.path.withCString { pathPointer in
                    ds_curl_upload_file(
                        handle,
                        urlPointer,
                        credentialsPointer,
                        configuration.useTLS ? 1 : 0,
                        30,
                        0,
                        pathPointer
                    )
                }
            }
        }
        if code.rawValue != 0 {
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(code)))
        }
    }

    func performQuote(commands: [String]) throws {
        guard !commands.isEmpty else { return }
        guard let handle = ds_curl_easy_init() else {
            throw DiskShelfError.ftp("Unable to initialize libcurl")
        }
        defer { ds_curl_easy_cleanup(handle) }

        let user = configuration.username.isEmpty ? "anonymous" : configuration.username
        let password = configuration.password ?? (configuration.username.isEmpty || configuration.username == "anonymous" ? "anonymous@" : "")
        let credentials = "\(user):\(password)"
        let rootURL = FTPURLBuilder.url(configuration: configuration, relativePath: "", isDirectory: true)
        let transportURL: String
        if configuration.useTLS, rootURL.hasPrefix("ftps://") {
            transportURL = "ftp://" + rootURL.dropFirst("ftps://".count)
        } else {
            transportURL = rootURL
        }
        let cStrings: [UnsafeMutablePointer<CChar>?] = commands.map { strdup($0) }
        defer {
            for pointer in cStrings {
                if let pointer {
                    free(UnsafeMutableRawPointer(pointer))
                }
            }
        }
        let pointers: [UnsafePointer<CChar>?] = cStrings.map { pointer in
            pointer.map { UnsafePointer($0) }
        }
        let count = commands.count
        let code = transportURL.withCString { urlPointer in
            credentials.withCString { credentialsPointer in
                pointers.withUnsafeBufferPointer { buffer in
                    ds_curl_perform_quote(
                        handle,
                        urlPointer,
                        credentialsPointer,
                        configuration.useTLS ? 1 : 0,
                        30,
                        0,
                        buffer.baseAddress,
                        Int32(count)
                    )
                }
            }
        }
        if code.rawValue != 0 {
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(code)))
        }
    }

    private func perform(url: String, writeBox: AnyObject, progress: FTPProgressBox?) throws -> CURLcode {
        guard let handle = ds_curl_easy_init() else {
            throw DiskShelfError.ftp("Unable to initialize libcurl")
        }
        defer { ds_curl_easy_cleanup(handle) }

        let user = configuration.username.isEmpty ? "anonymous" : configuration.username
        let password = configuration.password ?? (configuration.username.isEmpty || configuration.username == "anonymous" ? "anonymous@" : "")
        let credentials = "\(user):\(password)"
        let transportURL: String
        if configuration.useTLS, url.hasPrefix("ftps://") {
            // libcurl performs explicit FTPS (STARTTLS) on ftp:// with CURLUSESSL_ALL.
            transportURL = "ftp://" + url.dropFirst("ftps://".count)
        } else {
            transportURL = url
        }
        transportURL.withCString { urlPointer in
            credentials.withCString { credentialsPointer in
                ds_curl_configure(handle, urlPointer, credentialsPointer, configuration.useTLS ? 1 : 0, 30, 0)
            }
        }
        let writePointer = Unmanaged.passUnretained(writeBox).toOpaque()
        ds_curl_set_write_callback(handle, ftpWriteCallback, writePointer)
        if let progress {
            let progressPointer = Unmanaged.passUnretained(progress).toOpaque()
            ds_curl_set_xferinfo_callback(handle, ftpProgressCallback, progressPointer)
        }
        let code = ds_curl_perform(handle)
        if progress?.isCancelled() == true {
            throw DiskShelfError.cancelled
        }
        return code
    }
}

public struct DefaultContentHasher: ContentHasher {
    public let credentialStore: any CredentialStore
    public let smbMounter: (any SMBMounting)?

    public init(credentialStore: any CredentialStore, smbMounter: (any SMBMounting)? = nil) {
        self.credentialStore = credentialStore
        self.smbMounter = smbMounter
    }

    public func hash(entry: Entry, volume: Volume, isCancelled: @Sendable () -> Bool) async throws -> String? {
        switch volume.kind {
        case .folder, .removable:
            return try await LocalContentHasher().hash(entry: entry, volume: volume, isCancelled: isCancelled)
        case .ftp, .ftps:
            guard let url = URL(string: volume.endpoint), let host = url.host else { return nil }
            let scheme = volume.kind == .ftps ? "ftps" : "ftp"
            let port = url.port ?? 21
            let rootPath = url.path.isEmpty ? "/" : url.path
            let password = try credentialStore.password(forKey: Self.key(for: volume))
            let config = FTPConfiguration(
                scheme: scheme,
                host: host,
                port: port,
                username: volume.username ?? "anonymous",
                password: password,
                rootPath: rootPath
            )
            let client = FTPClient(configuration: config)
            return try client.hashFile(relativePath: entry.relativePath, isCancelled: isCancelled)
        case .smb:
            guard let smbMounter,
                  let target = SMBTarget.parseEndpoint(volume.endpoint) else { return nil }
            let password = try credentialStore.password(forKey: Self.key(for: volume))
            let mountPoint = try LibraryPaths.mountsDirectory().appendingPathComponent("hash-" + volume.uuid, isDirectory: true)
            try? FileManager.default.removeItem(at: mountPoint)
            let mounted = try smbMounter.mount(
                host: target.host,
                share: target.share,
                username: volume.username,
                password: password,
                mountPoint: mountPoint
            )
            defer { smbMounter.unmount(mounted) }
            let fileURL = entry.relativePath.isEmpty ? mounted : mounted.appendingPathComponent(entry.relativePath)
            return try FileHasher.sha256(url: fileURL, isCancelled: isCancelled)
        }
    }

    public static func key(for volume: Volume) -> String {
        "volume:\(volume.uuid):password"
    }
}

extension FTPConfiguration {
    public static func from(volume: Volume, password: String?) -> FTPConfiguration? {
        guard let url = URL(string: volume.endpoint), let host = url.host else { return nil }
        let scheme = volume.kind == .ftps ? "ftps" : "ftp"
        let port = url.port ?? 21
        let rootPath = url.path.isEmpty ? "/" : url.path
        return FTPConfiguration(
            scheme: scheme,
            host: host,
            port: port,
            username: volume.username ?? "anonymous",
            password: password,
            rootPath: rootPath
        )
    }
}
