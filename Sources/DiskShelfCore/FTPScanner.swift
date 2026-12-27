import Foundation
import Darwin

public protocol FTPTransport: Sendable {
    func list(relativePath: String) throws -> [FTPListEntry]
}

extension FTPClient: FTPTransport {}

public enum FTPScanner {
    public static func scan(
        transport: any FTPTransport,
        rootName: String,
        options: ScanOptions = ScanOptions(),
        progress: (@Sendable (ScanProgress) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws -> ScanResult {
        let start = Date()
        var classifier = EntryClassifier()
        var entries: [Entry] = []
        var errors: [ScanError] = []
        var filesScanned = 0
        var foldersScanned = 1
        var bytesScanned: Int64 = 0

        func checkCancelled() throws {
            if isCancelled?() == true { throw DiskShelfError.cancelled }
        }

        let rootEntry = Entry(
            relativePath: "",
            parentPath: nil,
            name: rootName.isEmpty ? "FTP" : rootName,
            depth: 0,
            entryType: .folder,
            kind: "Folder",
            logicalSize: 0,
            physicalSize: 0,
            flags: [],
            isTombstone: false
        )
        entries.append(rootEntry)

        func emitProgress(_ path: String, force: Bool = false) {
            guard let progress else { return }
            if !force && entries.count % max(1, options.progressInterval) != 0 { return }
            progress(ScanProgress(
                phase: force ? "Complete" : "Scanning",
                currentPath: path,
                filesScanned: filesScanned,
                foldersScanned: foldersScanned,
                bytesScanned: bytesScanned,
                errors: errors.count,
                elapsed: Date().timeIntervalSince(start)
            ))
        }

        var stack: [(relativePath: String, depth: Int)] = [("", 0)]
        while let directory = stack.popLast() {
            try checkCancelled()
            let listing: [FTPListEntry]
            do {
                listing = try transport.list(relativePath: directory.relativePath)
            } catch DiskShelfError.cancelled {
                throw DiskShelfError.cancelled
            } catch {
                if directory.relativePath.isEmpty {
                    throw error
                }
                errors.append(ScanError(relativePath: directory.relativePath, message: error.localizedDescription))
                continue
            }
            var childDirectories: [(relativePath: String, depth: Int)] = []
            for item in listing {
                try checkCancelled()
                if item.name == "." || item.name == ".." { continue }
                guard FTPListingParser.isValidEntryName(item.name) else {
                    errors.append(ScanError(relativePath: directory.relativePath.isEmpty ? item.name : directory.relativePath + "/" + item.name, message: "Invalid remote entry name"))
                    continue
                }
                let relativePath = directory.relativePath.isEmpty ? item.name : directory.relativePath + "/" + item.name
                if isExcluded(name: item.name, relativePath: relativePath, patterns: options.exclusions) { continue }
                let typeInfo = classifier.classify(
                    name: item.name,
                    entryType: item.entryType,
                    isPackage: item.entryType == .folder && EntryClassifier.isPackageDirectory(name: item.name)
                )
                var flags: EntryFlags = []
                if item.name.hasPrefix(".") { flags.insert(.hidden) }
                if typeInfo.kind == "Package" || (item.entryType == .folder && EntryClassifier.isPackageDirectory(name: item.name)) {
                    flags.insert(.package)
                }
                if item.entryType == .symlink { flags.insert(.symlink) }
                let isDir = item.entryType == .folder
                let entry = Entry(
                    relativePath: relativePath,
                    parentPath: directory.relativePath,
                    name: item.name,
                    depth: directory.depth + 1,
                    entryType: item.entryType,
                    fileExtension: typeInfo.fileExtension,
                    kind: typeInfo.kind,
                    uti: typeInfo.uti,
                    mimeType: typeInfo.mimeType,
                    logicalSize: isDir ? 0 : item.size,
                    physicalSize: isDir ? 0 : item.size,
                    createdAt: nil,
                    modifiedAt: item.modifiedAt,
                    accessedAt: nil,
                    deletedAt: nil,
                    permissions: item.permissions,
                    uid: nil,
                    gid: nil,
                    owner: item.owner,
                    groupName: item.group,
                    flags: flags,
                    symlinkTarget: item.symlinkTarget,
                    fileID: nil,
                    isTombstone: false
                )
                entries.append(entry)
                if item.entryType == .folder {
                    foldersScanned += 1
                    childDirectories.append((relativePath, directory.depth + 1))
                } else if item.entryType == .file {
                    filesScanned += 1
                    bytesScanned += item.size
                    emitProgress(relativePath)
                } else {
                    filesScanned += 1
                    emitProgress(relativePath)
                }
            }
            stack.append(contentsOf: childDirectories.reversed())
        }

        // Aggregate folder sizes from children.
        var totals: [String: (logical: Int64, physical: Int64)] = [:]
        var folderIndices: [String: Int] = [:]
        for (index, entry) in entries.enumerated() where entry.entryType == .folder {
            totals[entry.relativePath] = (0, 0)
            folderIndices[entry.relativePath] = index
        }
        for index in entries.indices.sorted(by: { entries[$0].depth > entries[$1].depth }) {
            let entry = entries[index]
            if entry.entryType == .folder {
                let total = totals[entry.relativePath] ?? (0, 0)
                entries[index].logicalSize = total.logical
                entries[index].physicalSize = total.physical
                if let parent = entry.parentPath, folderIndices[parent] != nil {
                    var pt = totals[parent] ?? (0, 0)
                    pt.logical += total.logical
                    pt.physical += total.physical
                    totals[parent] = pt
                }
            } else if let parent = entry.parentPath, folderIndices[parent] != nil {
                var pt = totals[parent] ?? (0, 0)
                pt.logical += entry.logicalSize
                pt.physical += entry.physicalSize
                totals[parent] = pt
            }
        }

        emitProgress("", force: true)
        return ScanResult(
            entries: entries,
            errors: errors,
            metadata: ScannedVolumeMetadata(label: rootName, filesystem: "FTP", capacityBytes: nil, freeBytes: nil),
            elapsed: Date().timeIntervalSince(start)
        )
    }

    private static func isExcluded(name: String, relativePath: String, patterns: [String]) -> Bool {
        for rawPattern in patterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }
            let candidate = pattern.contains("/") ? relativePath : name
            if fnmatch(pattern, candidate, 0) == 0 { return true }
        }
        return false
    }
}
