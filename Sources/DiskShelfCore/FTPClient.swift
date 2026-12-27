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
        let requests: [String?] = ["MLSD", "LIST -a", nil]
        var lastError: Error = DiskShelfError.ftp("Unable to list /" + relativePath)
        for request in requests {
            let box = FTPDataBox()
            let code = try perform(url: url, writeBox: box, progress: nil, customRequest: request, timeout: 30)
            if code.rawValue == 0 {
                let text = String(decoding: box.data, as: UTF8.self)
                do {
                    return try FTPListingParser.parseStrict(text)
                } catch {
                    lastError = error
                    continue
                }
            }
            let message = String(cString: ds_curl_strerror(code))
            lastError = (code.rawValue == 19 || code.rawValue == 78)
                ? DiskShelfError.ftpNotFound(message)
                : DiskShelfError.ftp(message)
        }
        throw lastError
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
        guard !FileManager.default.fileExists(atPath: localURL.path) else {
            throw DiskShelfError.ftp("Refusing to overwrite existing local file: \(localURL.path)")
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
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(code)))
        }
    }

    /// Returns a hidden temporary remote path next to the desired destination.
    public static func uploadTemporaryPath(near desiredRelativePath: String) throws -> String {
        let normalized = try ScheduledActionRules.validateRelativePath(desiredRelativePath)
        let parent = ScheduledActionRules.parentFolder(of: normalized)
        let tempName = ".diskshelf-partial-\(UUID().uuidString.lowercased())"
        return parent.isEmpty ? tempName : parent + "/" + tempName
    }

    public func upload(from localURL: URL, to relativePath: String) throws {
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            throw DiskShelfError.ftp("Local file does not exist for upload: \(localURL.path)")
        }
        let normalized = try ScheduledActionRules.validateRelativePath(relativePath)
        let tempRelative = try Self.uploadTemporaryPath(near: normalized)
        do {
            try uploadDirect(from: localURL, to: tempRelative)
        } catch {
            try? deleteFile(relativePath: tempRelative)
            throw error
        }
        do {
            // Re-check just before renaming so an upload never overwrites a destination
            // that appeared while the temporary upload was in progress.
            let parent = ScheduledActionRules.parentFolder(of: normalized)
            let name = normalized.split(separator: "/").last.map(String.init) ?? normalized
            let entries = try list(relativePath: parent)
            if entries.contains(where: { $0.name == name || FTPListingParser.namesCollide($0.name, name) }) {
                try? deleteFile(relativePath: tempRelative)
                throw DiskShelfError.ftp("Destination already exists: /\(normalized)")
            }
            try rename(from: tempRelative, to: normalized)
        } catch {
            try? deleteFile(relativePath: tempRelative)
            throw error
        }
    }

    private func uploadDirect(from localURL: URL, to relativePath: String) throws {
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
                        30,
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

    private func perform(
        url: String,
        writeBox: AnyObject,
        progress: FTPProgressBox?,
        customRequest: String? = nil,
        timeout: Int = 0
    ) throws -> CURLcode {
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
        let configureCode = transportURL.withCString { urlPointer in
            credentials.withCString { credentialsPointer in
                ds_curl_configure(handle, urlPointer, credentialsPointer, configuration.useTLS ? 1 : 0, 30, timeout)
            }
        }
        guard configureCode == CURLE_OK else {
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(configureCode)))
        }
        if let customRequest {
            let requestCode = customRequest.withCString { pointer in
                ds_curl_set_custom_request(handle, pointer)
            }
            guard requestCode == CURLE_OK else {
                throw DiskShelfError.ftp(String(cString: ds_curl_strerror(requestCode)))
            }
        }
        let writePointer = Unmanaged.passUnretained(writeBox).toOpaque()
        let writeCode = ds_curl_set_write_callback(handle, ftpWriteCallback, writePointer)
        guard writeCode == CURLE_OK else {
            throw DiskShelfError.ftp(String(cString: ds_curl_strerror(writeCode)))
        }
        if let progress {
            let progressPointer = Unmanaged.passUnretained(progress).toOpaque()
            let progressCallbackCode = ds_curl_set_xferinfo_callback(handle, ftpProgressCallback, progressPointer)
            guard progressCallbackCode == CURLE_OK else {
                throw DiskShelfError.ftp(String(cString: ds_curl_strerror(progressCallbackCode)))
            }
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
            guard let parsed = VolumeIdentity.parseFTPEndpoint(volume.endpoint) else { return nil }
            let password = try credentialStore.password(forKey: Self.key(for: volume))
            let config = FTPConfiguration(
                scheme: parsed.scheme,
                host: parsed.host,
                port: parsed.port,
                username: volume.username ?? "anonymous",
                password: password,
                rootPath: parsed.rootPath
            )
            let client = FTPClient(configuration: config)
            return try client.hashFile(relativePath: entry.relativePath, isCancelled: isCancelled)
        case .smb:
            guard let smbMounter,
                  let target = SMBTarget.parseEndpoint(volume.endpoint),
                  entry.entryType == .file else { return nil }
            let username = SMBAccount.normalizedUsername(volume.username)
            let password = username == nil ? nil : try credentialStore.password(forKey: Self.key(for: volume))
            let mountPoint = try LibraryPaths.mountsDirectory()
                .appendingPathComponent("hash-\(volume.uuid)-\(UUID().uuidString.lowercased())", isDirectory: true)
            let mounted = try smbMounter.mount(
                host: target.host,
                share: target.share,
                username: username,
                password: password,
                mountPoint: mountPoint
            )
            let backend = MountedFileBackend(rootURL: mounted) {
                SMBMountCleanup.unmountAndCleanup(mounter: smbMounter, mountedURL: mounted, mountPoint: mountPoint)
            }
            defer { backend.close() }
            guard try backend.metadata(at: entry.relativePath) != nil else { return nil }
            return try backend.hashFile(at: entry.relativePath)
        }
    }

    public static func key(for volume: Volume) -> String {
        "volume:\(volume.uuid):password"
    }
}

extension FTPConfiguration {
    public static func from(volume: Volume, password: String?) -> FTPConfiguration? {
        guard let parsed = VolumeIdentity.parseFTPEndpoint(volume.endpoint) else { return nil }
        return FTPConfiguration(
            scheme: parsed.scheme,
            host: parsed.host,
            port: parsed.port,
            username: volume.username ?? "anonymous",
            password: password,
            rootPath: parsed.rootPath
        )
    }
}
