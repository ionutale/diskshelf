import Foundation
import Darwin

public struct ScanOptions: Sendable {
    public var exclusions: [String]
    public var progressInterval: Int

    public init(exclusions: [String] = [], progressInterval: Int = 200) {
        self.exclusions = exclusions
        self.progressInterval = progressInterval
    }
}

public enum LocalScanner {
    public static func scan(
        rootURL: URL,
        options: ScanOptions = ScanOptions(),
        progress: (@Sendable (ScanProgress) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws -> ScanResult {
        let start = Date()
        let rootPath = rootURL.standardizedFileURL.path
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else {
            throw DiskShelfError.scan("Unable to read \(rootPath): \(String(cString: strerror(errno)))")
        }
        let rootMode = rootStat.st_mode & 0o170000
        guard rootMode == 0o040000 else {
            throw DiskShelfError.scan("Root path is not a folder: \(rootPath)")
        }

        let volumeInfo = VolumeIdentity.localVolumeInfo(for: rootURL)
        var classifier = EntryClassifier()
        var entries: [Entry] = []
        var errors: [ScanError] = []
        var userNames: [uid_t: String] = [:]
        var groupNames: [gid_t: String] = [:]
        var filesScanned = 0
        var foldersScanned = 0
        var bytesScanned: Int64 = 0
        var lastProgressCount = 0

        func checkCancelled() throws {
            if isCancelled?() == true { throw DiskShelfError.cancelled }
        }

        func emitProgress(currentPath: String, force: Bool = false) {
            guard let progress else { return }
            let count = entries.count
            if !force && count - lastProgressCount < max(1, options.progressInterval) { return }
            lastProgressCount = count
            progress(ScanProgress(
                phase: "Scanning",
                currentPath: currentPath,
                filesScanned: filesScanned,
                foldersScanned: foldersScanned,
                bytesScanned: bytesScanned,
                errors: errors.count,
                elapsed: Date().timeIntervalSince(start)
            ))
        }

        func makeEntry(
            fullPath: String,
            relativePath: String,
            parentPath: String?,
            name: String,
            depth: Int,
            st: stat
        ) -> Entry? {
            let mode = st.st_mode & 0o170000
            let isLink = mode == 0o120000
            let isDir = mode == 0o040000
            let entryType: EntryType = isLink ? .symlink : (isDir ? .folder : .file)
            let isPackage = isDir && EntryClassifier.isPackageDirectory(name: name)
            let typeInfo = classifier.classify(name: name, entryType: entryType, isPackage: isPackage)

            var flags: EntryFlags = []
            if name.hasPrefix(".") || (st.st_flags & 0x8000) != 0 {
                flags.insert(.hidden)
            }
            if isPackage { flags.insert(.package) }
            if isLink { flags.insert(.symlink) }

            var symlinkTarget: String?
            if isLink {
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let length = readlink(fullPath, &buffer, buffer.count - 1)
                if length >= 0 {
                    let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
                    symlinkTarget = String(decoding: bytes, as: UTF8.self)
                }
            }

            let created = date(from: st.st_birthtimespec)
            let modified = date(from: st.st_mtimespec)
            let accessed = date(from: st.st_atimespec)
            let uid = st.st_uid
            let gid = st.st_gid
            let owner: String? = {
                if let cached = userNames[uid] { return cached }
                let name = userName(for: uid)
                if let name { userNames[uid] = name }
                return name
            }()
            let groupName: String? = {
                if let cached = groupNames[gid] { return cached }
                let name = LocalScanner.groupName(for: gid)
                if let name { groupNames[gid] = name }
                return name
            }()

            let logicalSize: Int64 = isDir ? 0 : Int64(st.st_size)
            let physicalSize: Int64 = isDir ? 0 : Int64(st.st_blocks) * 512

            return Entry(
                relativePath: relativePath,
                parentPath: parentPath,
                name: name,
                depth: depth,
                entryType: entryType,
                fileExtension: typeInfo.fileExtension,
                kind: typeInfo.kind,
                uti: typeInfo.uti,
                mimeType: typeInfo.mimeType,
                logicalSize: logicalSize,
                physicalSize: physicalSize,
                createdAt: created,
                modifiedAt: modified,
                accessedAt: accessed,
                deletedAt: nil,
                permissions: Int(st.st_mode & 0o7777),
                uid: Int(uid),
                gid: Int(gid),
                owner: owner,
                groupName: groupName,
                flags: flags,
                symlinkTarget: symlinkTarget,
                fileID: UInt64(st.st_ino),
                isTombstone: false
            )
        }

        let rootName = rootURL.lastPathComponent.isEmpty ? rootPath : rootURL.lastPathComponent
        guard let rootEntry = makeEntry(
            fullPath: rootPath,
            relativePath: "",
            parentPath: nil,
            name: rootName,
            depth: 0,
            st: rootStat
        ) else {
            throw DiskShelfError.scan("Unable to classify root folder")
        }
        entries.append(rootEntry)
        foldersScanned = 1

        var stack: [(fullPath: String, relativePath: String, depth: Int)] = [(rootPath, "", 0)]

        while let directory = stack.popLast() {
            try checkCancelled()
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: directory.fullPath).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            } catch {
                let rel = directory.relativePath.isEmpty ? "." : directory.relativePath
                errors.append(ScanError(relativePath: rel, message: error.localizedDescription))
                emitProgress(currentPath: rel)
                continue
            }

            var childDirectories: [(fullPath: String, relativePath: String, depth: Int)] = []
            for name in names {
                try checkCancelled()
                let relativePath = directory.relativePath.isEmpty ? name : directory.relativePath + "/" + name
                if isExcluded(name: name, relativePath: relativePath, patterns: options.exclusions) {
                    continue
                }
                let fullPath = directory.fullPath + "/" + name
                var st = stat()
                guard lstat(fullPath, &st) == 0 else {
                    errors.append(ScanError(relativePath: relativePath, message: String(cString: strerror(errno))))
                    continue
                }
                guard let entry = makeEntry(
                    fullPath: fullPath,
                    relativePath: relativePath,
                    parentPath: directory.relativePath,
                    name: name,
                    depth: directory.depth + 1,
                    st: st
                ) else { continue }
                entries.append(entry)
                switch entry.entryType {
                case .folder:
                    foldersScanned += 1
                    childDirectories.append((fullPath, relativePath, directory.depth + 1))
                case .file:
                    filesScanned += 1
                    bytesScanned += entry.logicalSize
                    emitProgress(currentPath: relativePath)
                case .symlink:
                    filesScanned += 1
                    emitProgress(currentPath: relativePath)
                }
            }
            stack.append(contentsOf: childDirectories.reversed())
        }

        // Aggregate folder sizes from leaf entries.
        var folderIndices: [String: Int] = [:]
        for (index, entry) in entries.enumerated() where entry.entryType == .folder {
            folderIndices[entry.relativePath] = index
        }
        var totals: [String: (logical: Int64, physical: Int64)] = [:]
        for path in folderIndices.keys { totals[path] = (0, 0) }
        let indicesByDepth = entries.indices.sorted { entries[$0].depth > entries[$1].depth }
        for index in indicesByDepth {
            let entry = entries[index]
            if entry.entryType == .folder {
                let total = totals[entry.relativePath] ?? (0, 0)
                entries[index].logicalSize = total.logical
                entries[index].physicalSize = total.physical
                if let parent = entry.parentPath, folderIndices[parent] != nil {
                    var parentTotal = totals[parent] ?? (0, 0)
                    parentTotal.logical += total.logical
                    parentTotal.physical += total.physical
                    totals[parent] = parentTotal
                }
            } else if let parent = entry.parentPath, folderIndices[parent] != nil {
                var parentTotal = totals[parent] ?? (0, 0)
                parentTotal.logical += entry.logicalSize
                parentTotal.physical += entry.physicalSize
                totals[parent] = parentTotal
            }
        }

        let metadata = ScannedVolumeMetadata(
            label: volumeInfo.name ?? rootName,
            filesystem: volumeInfo.filesystem,
            capacityBytes: volumeInfo.capacityBytes,
            freeBytes: volumeInfo.freeBytes
        )
        let result = ScanResult(
            entries: entries,
            errors: errors,
            metadata: metadata,
            elapsed: Date().timeIntervalSince(start)
        )
        emitProgress(currentPath: "", force: true)
        if let progress {
            progress(ScanProgress(
                phase: "Complete",
                currentPath: "",
                filesScanned: filesScanned,
                foldersScanned: foldersScanned,
                bytesScanned: bytesScanned,
                errors: errors.count,
                elapsed: Date().timeIntervalSince(start)
            ))
        }
        return result
    }

    private static func date(from ts: timespec) -> Date {
        Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000)
    }

    private static func isExcluded(name: String, relativePath: String, patterns: [String]) -> Bool {
        for rawPattern in patterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }
            let candidate = pattern.contains("/") ? relativePath : name
            if fnmatch(pattern, candidate, 0) == 0 {
                return true
            }
        }
        return false
    }

    private static func userName(for uid: uid_t) -> String? {
        var pwd = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        let status = buffer.withUnsafeMutableBufferPointer { ptr in
            getpwuid_r(uid, &pwd, ptr.baseAddress, ptr.count, &result)
        }
        guard status == 0, let result else { return nil }
        return String(cString: result.pointee.pw_name)
    }

    private static func groupName(for gid: gid_t) -> String? {
        var grp = group()
        var result: UnsafeMutablePointer<group>?
        var buffer = [CChar](repeating: 0, count: 4096)
        let status = buffer.withUnsafeMutableBufferPointer { ptr in
            getgrgid_r(gid, &grp, ptr.baseAddress, ptr.count, &result)
        }
        guard status == 0, let result else { return nil }
        return String(cString: result.pointee.gr_name)
    }
}
