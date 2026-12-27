import Foundation

public enum VolumeScanService {
    public static func scan(
        volume: Volume,
        credentialStore: any CredentialStore,
        mounter: any SMBMounting,
        options: ScanOptions? = nil,
        progress: (@Sendable (ScanProgress) -> Void)? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) throws -> ScanResult {
        let scanOptions = options ?? ScanOptions(exclusions: volume.exclusions)
        switch volume.kind {
        case .folder, .removable:
            let url = URL(fileURLWithPath: volume.endpoint)
            return try LocalScanner.scan(rootURL: url, options: scanOptions, progress: progress, isCancelled: isCancelled)

        case .smb:
            guard let target = SMBTarget.parseEndpoint(volume.endpoint) else {
                throw DiskShelfError.smb("Invalid SMB endpoint: \(volume.endpoint)")
            }
            let password = try credentialStore.password(forKey: DefaultContentHasher.key(for: volume))
            let mountPoint = try LibraryPaths.mountsDirectory().appendingPathComponent(volume.uuid, isDirectory: true)
            try? FileManager.default.removeItem(at: mountPoint)
            let mountedURL = try mounter.mount(
                host: target.host,
                share: target.share,
                username: volume.username,
                password: password,
                mountPoint: mountPoint
            )
            defer { mounter.unmount(mountedURL) }
            let result = try LocalScanner.scan(rootURL: mountedURL, options: scanOptions, progress: progress, isCancelled: isCancelled)
            return ScanResult(
                entries: result.entries,
                errors: result.errors,
                metadata: ScannedVolumeMetadata(
                    label: volume.name,
                    filesystem: "SMB",
                    capacityBytes: result.metadata.capacityBytes,
                    freeBytes: result.metadata.freeBytes
                ),
                elapsed: result.elapsed
            )

        case .ftp, .ftps:
            let password = try credentialStore.password(forKey: DefaultContentHasher.key(for: volume))
            guard let configuration = FTPConfiguration.from(volume: volume, password: password) else {
                throw DiskShelfError.ftp("Invalid FTP endpoint: \(volume.endpoint)")
            }
            let client = FTPClient(configuration: configuration)
            let result = try FTPScanner.scan(
                transport: client,
                rootName: volume.name,
                options: scanOptions,
                progress: progress,
                isCancelled: isCancelled
            )
            return ScanResult(
                entries: result.entries,
                errors: result.errors,
                metadata: ScannedVolumeMetadata(
                    label: volume.name,
                    filesystem: volume.kind == .ftps ? "FTPS" : "FTP",
                    capacityBytes: nil,
                    freeBytes: nil
                ),
                elapsed: result.elapsed
            )
        }
    }
}
