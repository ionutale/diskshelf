import Foundation

public enum VolumeAvailability: Equatable, Sendable {
    case checking
    case online
    case offline(reason: String)

    public var isOnline: Bool {
        self == .online
    }

    public var offlineReason: String? {
        if case .offline(let reason) = self { return reason }
        return nil
    }
}

/// Resolves and checks whether a Volume is reachable before scheduled actions are approved or executed.
public struct VolumeAvailabilityChecker: Sendable {
    public typealias MountedVolumesProvider = @Sendable () -> [URL]
    public typealias FTPTransportProvider = @Sendable (FTPConfiguration) -> any FTPTransport

    private let mountedVolumesProvider: MountedVolumesProvider
    private let credentialStore: any CredentialStore
    private let mounter: any SMBMounting
    private let ftpClientProvider: FTPTransportProvider

    public init(
        mountedVolumes: @escaping MountedVolumesProvider = { VolumeAvailabilityChecker.systemMountedVolumes() },
        credentialStore: any CredentialStore = KeychainCredentialStore(),
        mounter: any SMBMounting = NetFSMBMounter(),
        ftpClientProvider: @escaping FTPTransportProvider = { FTPClient(configuration: $0) }
    ) {
        self.mountedVolumesProvider = mountedVolumes
        self.credentialStore = credentialStore
        self.mounter = mounter
        self.ftpClientProvider = ftpClientProvider
    }

    public static func systemMountedVolumes() -> [URL] {
        FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeUUIDStringKey],
            options: [.skipHiddenVolumes]
        ) ?? []
    }

    /// Parses a local identity key of the form `local:<uuid>:<relative-path>`.
    public static func parseLocalIdentity(_ identityKey: String) -> (uuid: String, relativePath: String)? {
        let prefix = "local:"
        guard identityKey.hasPrefix(prefix) else { return nil }
        let rest = identityKey.dropFirst(prefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let uuid = String(rest[..<colon]).lowercased()
        guard !uuid.isEmpty else { return nil }
        let relative = String(rest[rest.index(after: colon)...])
        return (uuid, relative)
    }

    /// Returns the live root URL for a local/removable Volume, if it is currently reachable.
    /// For removable Volumes whose stored endpoint is missing, locates a mounted Volume with the same UUID
    /// and reconstructs the recorded relative root.
    public func resolveLocalRoot(for volume: Volume) -> URL? {
        resolveLocal(volume).url
    }

    public func check(_ volume: Volume) -> VolumeAvailability {
        switch volume.kind {
        case .folder, .removable:
            let resolved = resolveLocal(volume)
            if resolved.url != nil {
                return .online
            }
            return .offline(reason: resolved.reason)
        case .smb:
            return checkSMB(volume)
        case .ftp, .ftps:
            return checkFTP(volume)
        }
    }

    public func checkAll(_ volumes: [Volume]) async -> [Int64: VolumeAvailability] {
        await withTaskGroup(of: (Int64, VolumeAvailability).self) { group in
            for volume in volumes {
                group.addTask {
                    (volume.id, self.check(volume))
                }
            }
            var results: [Int64: VolumeAvailability] = [:]
            for await (id, availability) in group {
                results[id] = availability
            }
            return results
        }
    }



    private func checkFTP(_ volume: Volume) -> VolumeAvailability {
        guard let url = URL(string: volume.endpoint), let host = url.host, !host.isEmpty else {
            return .offline(reason: "Invalid FTP endpoint: \(volume.endpoint)")
        }
        let password: String?
        do {
            password = try credentialStore.password(forKey: DefaultContentHasher.key(for: volume))
        } catch {
            return .offline(reason: "Unable to read FTP credentials: \(error.localizedDescription)")
        }
        if let username = volume.username?.trimmingCharacters(in: .whitespacesAndNewlines),
           !username.isEmpty,
           username.lowercased() != "anonymous",
           password == nil {
            return .offline(reason: "Missing stored credentials for FTP user “\(username)”")
        }
        guard let configuration = FTPConfiguration.from(volume: volume, password: password) else {
            return .offline(reason: "Invalid FTP endpoint: \(volume.endpoint)")
        }
        do {
            let client = ftpClientProvider(configuration)
            _ = try client.list(relativePath: "")
            return .online
        } catch {
            return .offline(reason: "FTP connection failed: \(error.localizedDescription)")
        }
    }

    private func checkSMB(_ volume: Volume) -> VolumeAvailability {
        guard let target = SMBTarget.parseEndpoint(volume.endpoint) else {
            return .offline(reason: "Invalid SMB endpoint: \(volume.endpoint)")
        }
        let password: String?
        do {
            password = try credentialStore.password(forKey: DefaultContentHasher.key(for: volume))
        } catch {
            return .offline(reason: "Unable to read SMB credentials: \(error.localizedDescription)")
        }
        if let username = volume.username?.trimmingCharacters(in: .whitespacesAndNewlines),
           !username.isEmpty,
           password == nil {
            return .offline(reason: "Missing stored credentials for SMB user “\(username)”")
        }
        let mountPoint: URL
        do {
            mountPoint = try LibraryPaths.mountsDirectory()
                .appendingPathComponent("check-\(volume.uuid)-\(UUID().uuidString.lowercased())", isDirectory: true)
        } catch {
            return .offline(reason: "Unable to prepare SMB mount point: \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: mountPoint)
        let mountedURL: URL
        do {
            mountedURL = try mounter.mount(
                host: target.host,
                share: target.share,
                username: volume.username,
                password: password,
                mountPoint: mountPoint
            )
        } catch {
            try? FileManager.default.removeItem(at: mountPoint)
            return .offline(reason: "SMB mount failed: \(error.localizedDescription)")
        }
        defer {
            mounter.unmount(mountedURL)
            try? FileManager.default.removeItem(at: mountPoint)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mountedURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .offline(reason: "Mounted SMB share is not accessible.")
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: mountedURL.path)
        } catch {
            return .offline(reason: "Unable to list mounted SMB share: \(error.localizedDescription)")
        }
        return .online
    }

    private func resolveLocal(_ volume: Volume) -> (url: URL?, reason: String) {
        switch volume.kind {
        case .folder:
            return resolveFolder(at: volume.endpoint, volumeName: volume.name, description: "Folder")
        case .removable:
            let endpointURL = URL(fileURLWithPath: volume.endpoint).standardizedFileURL
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: endpointURL.path, isDirectory: &isDirectory)
            if exists {
                guard isDirectory.boolValue else {
                    return (nil, "Removable Volume path is not a folder: \(endpointURL.path)")
                }
                guard FileManager.default.isReadableFile(atPath: endpointURL.path) else {
                    return (nil, "Removable Volume “\(volume.name)” is not readable at \(endpointURL.path)")
                }
                return (endpointURL, "")
            }
            return resolveRemovableFallback(volume)
        default:
            return (nil, "Unsupported local Volume kind: \(volume.kind.rawValue)")
        }
    }

    private func resolveFolder(at endpoint: String, volumeName: String, description: String) -> (url: URL?, reason: String) {
        let url = URL(fileURLWithPath: endpoint).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return (nil, "\(description) “\(volumeName)” does not exist at \(url.path)")
        }
        guard isDirectory.boolValue else {
            return (nil, "\(description) “\(volumeName)” path is not a folder: \(url.path)")
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return (nil, "\(description) “\(volumeName)” is not readable at \(url.path)")
        }
        return (url, "")
    }

    private func resolveRemovableFallback(_ volume: Volume) -> (url: URL?, reason: String) {
        guard let identity = Self.parseLocalIdentity(volume.identityKey),
              !identity.uuid.isEmpty,
              identity.uuid != "unknown" else {
            return (nil, "Removable Volume “\(volume.name)” is not mounted (expected at \(volume.endpoint))")
        }

        let matchingMounts = mountedVolumesProvider().filter { candidate in
            mountedVolumeUUID(candidate)?.lowercased() == identity.uuid
        }
        guard let mount = matchingMounts.first else {
            return (nil, "Removable Volume “\(volume.name)” is not mounted (UUID \(identity.uuid) not found)")
        }

        let mountURL = mount.standardizedFileURL
        let rootURL: URL
        if identity.relativePath.isEmpty {
            rootURL = mountURL
        } else {
            rootURL = mountURL.appendingPathComponent(identity.relativePath, isDirectory: true).standardizedFileURL
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            let relative = identity.relativePath.isEmpty ? "/" : identity.relativePath
            return (nil, "Folder \(relative) was not found on mounted Volume “\(volume.name)”")
        }
        guard FileManager.default.isReadableFile(atPath: rootURL.path) else {
            let relative = identity.relativePath.isEmpty ? "/" : identity.relativePath
            return (nil, "Folder \(relative) is not readable on mounted Volume “\(volume.name)”")
        }
        return (rootURL, "")
    }

    private func mountedVolumeUUID(_ url: URL) -> String? {
        if let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]),
           let uuid = values.volumeUUIDString,
           !uuid.isEmpty {
            return uuid.lowercased()
        }
        if let parsed = Self.parseLocalIdentity(VolumeIdentity.localVolumeInfo(for: url).identityKey) {
            return parsed.uuid
        }
        return nil
    }
}
