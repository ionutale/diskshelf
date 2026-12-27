import Foundation

/// Copies and verifies items between two operation backends using a temporary destination path.
public enum TransferEngine {
    public static func temporaryPath(near desiredDestinationPath: String, uuid: String = UUID().uuidString.lowercased()) -> String {
        let parent = ScheduledActionRules.parentFolder(of: desiredDestinationPath)
        let name = ".diskshelf-partial-\(uuid)"
        return parent.isEmpty ? name : parent + "/" + name
    }

    /// Recursively copies files, folders, and symlinks to destinationPath.
    /// Symlinks are copied as links and never followed.
    public static func copyTree(
        sourcePath: String,
        source: any FileOperationBackend,
        destinationPath: String,
        destination: any FileOperationBackend
    ) throws {
        guard let sourceMeta = try source.metadata(at: sourcePath) else {
            throw DiskShelfError.fileOperation("Source no longer exists: /\(sourcePath)")
        }
        switch sourceMeta.entryType {
        case .file:
            let stagingURL = LibraryPaths.tempDirectory().appendingPathComponent("transfer-\(UUID().uuidString.lowercased())")
            defer { try? FileManager.default.removeItem(at: stagingURL) }
            try source.exportFile(at: sourcePath, to: stagingURL)
            try destination.importFile(from: stagingURL, to: destinationPath)

        case .folder:
            try destination.createDirectory(at: destinationPath)
            let childNames = try source.children(at: sourcePath)
            for childName in childNames {
                try copyTree(
                    sourcePath: join(sourcePath, childName),
                    source: source,
                    destinationPath: join(destinationPath, childName),
                    destination: destination
                )
            }

        case .symlink:
            guard let target = sourceMeta.symlinkTarget else {
                throw DiskShelfError.fileOperation("Cannot copy symlink /\(sourcePath): target is unavailable")
            }
            try destination.createSymbolicLink(at: destinationPath, target: target)
        }
    }

    /// Verifies that every copied entry exists with the same type/tree shape,
    /// files have equal byte size and SHA-256, and symlinks keep the same target.
    public static func verifyTree(
        sourcePath: String,
        source: any FileOperationBackend,
        copiedPath: String,
        copied: any FileOperationBackend
    ) throws {
        guard let sourceMeta = try source.metadata(at: sourcePath) else {
            throw DiskShelfError.fileOperation("Source disappeared during verification: /\(sourcePath)")
        }
        guard let copiedMeta = try copied.metadata(at: copiedPath) else {
            throw DiskShelfError.fileOperation("Copied item is missing: /\(copiedPath)")
        }
        guard sourceMeta.entryType == copiedMeta.entryType else {
            throw DiskShelfError.fileOperation(
                "Verification failed for /\(sourcePath): expected \(sourceMeta.entryType.rawValue), copied \(copiedMeta.entryType.rawValue)"
            )
        }

        switch sourceMeta.entryType {
        case .file:
            guard sourceMeta.logicalSize == copiedMeta.logicalSize else {
                throw DiskShelfError.fileOperation(
                    "Verification failed for /\(sourcePath): size mismatch (source \(sourceMeta.logicalSize) bytes, copied \(copiedMeta.logicalSize) bytes)"
                )
            }
            let sourceHash = try source.hashFile(at: sourcePath)
            let copiedHash = try copied.hashFile(at: copiedPath)
            guard sourceHash == copiedHash else {
                throw DiskShelfError.fileOperation("Verification failed for /\(sourcePath): SHA-256 mismatch")
            }

        case .folder:
            let sourceChildren = try source.children(at: sourcePath)
            let copiedChildren = try copied.children(at: copiedPath)
            guard Set(sourceChildren) == Set(copiedChildren) else {
                throw DiskShelfError.fileOperation(
                    "Verification failed for /\(sourcePath): folder contents differ (missing or extra entries)"
                )
            }
            for childName in sourceChildren {
                try verifyTree(
                    sourcePath: join(sourcePath, childName),
                    source: source,
                    copiedPath: join(copiedPath, childName),
                    copied: copied
                )
            }

        case .symlink:
            guard sourceMeta.symlinkTarget == copiedMeta.symlinkTarget else {
                throw DiskShelfError.fileOperation("Verification failed for /\(sourcePath): symlink target changed")
            }
        }
    }

    public static func copyAndVerify(
        sourcePath: String,
        source: any FileOperationBackend,
        destinationPath: String,
        destination: any FileOperationBackend
    ) throws {
        try copyTree(sourcePath: sourcePath, source: source, destinationPath: destinationPath, destination: destination)
        try verifyTree(sourcePath: sourcePath, source: source, copiedPath: destinationPath, copied: destination)
    }

    /// Removes a partial temporary tree and reports whether the path is confirmed absent.
    @discardableResult
    public static func cleanupPartial(destination: any FileOperationBackend, at tempPath: String) -> Bool {
        do {
            let exists = try destination.metadata(at: tempPath) != nil
            guard exists else { return true }
            try destination.delete(at: tempPath)
            return try destination.metadata(at: tempPath) == nil
        } catch {
            return false
        }
    }

    private static func join(_ parent: String, _ child: String) -> String {
        parent.isEmpty ? child : parent + "/" + child
    }
}
