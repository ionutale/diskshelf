import Foundation
import Darwin

public final class MountedFileBackend: FileOperationBackend, @unchecked Sendable {
    public let rootURL: URL
    private let rootPath: String
    private let onClose: (@Sendable () -> Void)?

    public init(rootURL: URL, onClose: (@Sendable () -> Void)? = nil) {
        let standardized = rootURL.standardizedFileURL
        self.rootURL = standardized
        self.rootPath = standardized.path
        self.onClose = onClose
    }

    public func close() {
        onClose?()
    }

    private func resolve(_ relativePath: String, allowRoot: Bool = false) throws -> String {
        let normalized = try ScheduledActionRules.validateRelativePath(relativePath, allowRoot: allowRoot)
        if normalized.isEmpty {
            return rootPath
        }
        return rootPath == "/" ? "/" + normalized : rootPath + "/" + normalized
    }

    public func metadata(at relativePath: String) throws -> BackendMetadata? {
        let fullPath = try resolve(relativePath, allowRoot: true)
        var st = stat()
        guard lstat(fullPath, &st) == 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                return nil
            }
            throw DiskShelfError.fileOperation("Unable to inspect \(relativePath): \(String(cString: strerror(errno)))")
        }
        return metadata(from: st, fullPath: fullPath)
    }

    private func metadata(from st: stat, fullPath: String) -> BackendMetadata {
        let mode = st.st_mode & 0o170000
        let entryType: EntryType
        if mode == 0o120000 {
            entryType = .symlink
        } else if mode == 0o040000 {
            entryType = .folder
        } else {
            entryType = .file
        }
        var symlinkTarget: String?
        if entryType == .symlink {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlink(fullPath, &buffer, buffer.count - 1)
            if length >= 0 {
                let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
                symlinkTarget = String(decoding: bytes, as: UTF8.self)
            }
        }
        let modifiedAt = Date(
            timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        let logicalSize: Int64 = entryType == .folder ? 0 : Int64(st.st_size)
        let physicalSize: Int64 = entryType == .folder ? 0 : Int64(st.st_blocks) * 512
        return BackendMetadata(
            entryType: entryType,
            logicalSize: logicalSize,
            physicalSize: physicalSize,
            modifiedAt: modifiedAt,
            fileID: UInt64(st.st_ino),
            symlinkTarget: symlinkTarget,
            name: URL(fileURLWithPath: fullPath).lastPathComponent
        )
    }

    public func children(at relativePath: String) throws -> [String] {
        let fullPath = try resolve(relativePath, allowRoot: true)
        do {
            return try FileManager.default.contentsOfDirectory(atPath: fullPath).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
        } catch {
            throw DiskShelfError.fileOperation("Unable to list \(relativePath): \(error.localizedDescription)")
        }
    }

    public func rename(from: String, to: String) throws {
        let source = try resolve(from)
        let destination = try resolve(to)
        do {
            try FileManager.default.moveItem(atPath: source, toPath: destination)
        } catch {
            throw DiskShelfError.fileOperation("Unable to move \(from) to \(to): \(error.localizedDescription)")
        }
    }

    public func delete(at relativePath: String) throws {
        let fullPath = try resolve(relativePath)
        do {
            try FileManager.default.removeItem(atPath: fullPath)
        } catch {
            throw DiskShelfError.fileOperation("Unable to delete \(relativePath): \(error.localizedDescription)")
        }
    }

    public func createDirectory(at relativePath: String) throws {
        let fullPath = try resolve(relativePath)
        do {
            try FileManager.default.createDirectory(atPath: fullPath, withIntermediateDirectories: false)
        } catch {
            throw DiskShelfError.fileOperation("Unable to create directory \(relativePath): \(error.localizedDescription)")
        }
    }

    public func createSymbolicLink(at relativePath: String, target: String) throws {
        let fullPath = try resolve(relativePath)
        do {
            try FileManager.default.createSymbolicLink(atPath: fullPath, withDestinationPath: target)
        } catch {
            throw DiskShelfError.fileOperation("Unable to create symlink \(relativePath): \(error.localizedDescription)")
        }
    }

    public func exportFile(at relativePath: String, to localURL: URL) throws {
        let source = try resolve(relativePath)
        do {
            try FileManager.default.copyItem(atPath: source, toPath: localURL.path)
        } catch {
            throw DiskShelfError.fileOperation("Unable to read \(relativePath): \(error.localizedDescription)")
        }
    }

    public func importFile(from localURL: URL, to relativePath: String) throws {
        let destination = try resolve(relativePath)
        do {
            try FileManager.default.copyItem(atPath: localURL.path, toPath: destination)
        } catch {
            throw DiskShelfError.fileOperation("Unable to write \(relativePath): \(error.localizedDescription)")
        }
    }

    public func hashFile(at relativePath: String) throws -> String {
        let fullPath = try resolve(relativePath)
        guard let digest = try FileHasher.sha256(url: URL(fileURLWithPath: fullPath)) else {
            throw DiskShelfError.fileOperation("Unable to hash \(relativePath)")
        }
        return digest
    }
}

public struct VolumeBackendFactory: Sendable {
    public let credentialStore: any CredentialStore
    public let mounter: any SMBMounting
    private let checker: VolumeAvailabilityChecker

    public init(
        credentialStore: any CredentialStore,
        mounter: any SMBMounting,
        mountedVolumes: @escaping VolumeAvailabilityChecker.MountedVolumesProvider = { VolumeAvailabilityChecker.systemMountedVolumes() }
    ) {
        self.credentialStore = credentialStore
        self.mounter = mounter
        self.checker = VolumeAvailabilityChecker(
            mountedVolumes: mountedVolumes,
            credentialStore: credentialStore,
            mounter: mounter
        )
    }

    public func makeBackend(for volume: Volume) throws -> any FileOperationBackend {
        switch volume.kind {
        case .folder, .removable:
            let availability = checker.check(volume)
            guard availability == .online, let rootURL = checker.resolveLocalRoot(for: volume) else {
                throw DiskShelfError.unavailable(availability.offlineReason ?? "Volume is offline")
            }
            return MountedFileBackend(rootURL: rootURL)

        case .smb:
            guard let target = SMBTarget.parseEndpoint(volume.endpoint) else {
                throw DiskShelfError.smb("Invalid SMB endpoint: \(volume.endpoint)")
            }
            let password = try credentialStore.password(forKey: DefaultContentHasher.key(for: volume))
            if let username = volume.username?.trimmingCharacters(in: .whitespacesAndNewlines),
               !username.isEmpty,
               password == nil {
                throw DiskShelfError.smb("Missing stored credentials for SMB user “\(username)”")
            }
            let mountPoint = try LibraryPaths.mountsDirectory()
                .appendingPathComponent("action-\(volume.uuid)-\(UUID().uuidString.lowercased())", isDirectory: true)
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
                throw error
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: mountedURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                mounter.unmount(mountedURL)
                try? FileManager.default.removeItem(at: mountPoint)
                throw DiskShelfError.smb("Mounted SMB share is not accessible.")
            }
            let cleanup: @Sendable () -> Void = {
                mounter.unmount(mountedURL)
                try? FileManager.default.removeItem(at: mountPoint)
            }
            return MountedFileBackend(rootURL: mountedURL, onClose: cleanup)

        case .ftp, .ftps:
            guard let url = URL(string: volume.endpoint), let host = url.host, !host.isEmpty else {
                throw DiskShelfError.ftp("Invalid FTP endpoint: \(volume.endpoint)")
            }
            let password = try credentialStore.password(forKey: DefaultContentHasher.key(for: volume))
            if let username = volume.username?.trimmingCharacters(in: .whitespacesAndNewlines),
               !username.isEmpty,
               username.lowercased() != "anonymous",
               password == nil {
                throw DiskShelfError.ftp("Missing stored credentials for FTP user “\(username)”")
            }
            guard let configuration = FTPConfiguration.from(volume: volume, password: password) else {
                throw DiskShelfError.ftp("Invalid FTP endpoint: \(volume.endpoint)")
            }
            return FTPFileBackend(configuration: configuration)
        }
    }
}
