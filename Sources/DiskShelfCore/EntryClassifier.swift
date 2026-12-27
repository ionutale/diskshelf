import Foundation
import UniformTypeIdentifiers

public struct FileTypeInfo: Hashable, Sendable {
    public var kind: String
    public var uti: String?
    public var mimeType: String?
    public var fileExtension: String?
}

public struct EntryClassifier: Sendable {
    private var extensionCache: [String: FileTypeInfo] = [:]

    public init() {}

    public static func fileExtension(for name: String) -> String? {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let ext = String(name[name.index(after: dot)...])
        guard !ext.isEmpty else { return nil }
        return ext.lowercased()
    }

    public static func isPackageDirectory(name: String) -> Bool {
        guard let ext = fileExtension(for: name) else { return false }
        if let type = UTType(filenameExtension: ext), type.conforms(to: .package) {
            return true
        }
        let knownPackages: Set<String> = [
            "app", "bundle", "framework", "plugin", "kext", "prefpane", "xcodeproj",
            "xcworkspace", "playground", "rtfd", "photoslibrary", "logicx", "band"
        ]
        return knownPackages.contains(ext)
    }

    public mutating func classify(name: String, entryType: EntryType, isPackage: Bool = false) -> FileTypeInfo {
        switch entryType {
        case .folder:
            if isPackage {
                let ext = Self.fileExtension(for: name)
                if let ext, let type = UTType(filenameExtension: ext) {
                    return FileTypeInfo(
                        kind: capitalized(type.localizedDescription ?? "Package"),
                        uti: type.identifier,
                        mimeType: type.preferredMIMEType,
                        fileExtension: ext
                    )
                }
                return FileTypeInfo(kind: "Package", uti: UTType.package.identifier, mimeType: "inode/directory", fileExtension: nil)
            }
            return FileTypeInfo(kind: "Folder", uti: UTType.folder.identifier, mimeType: "inode/directory", fileExtension: nil)
        case .symlink:
            return FileTypeInfo(kind: "Symlink", uti: "public.symlink", mimeType: "inode/symlink", fileExtension: Self.fileExtension(for: name))
        case .file:
            guard let ext = Self.fileExtension(for: name) else {
                return FileTypeInfo(kind: "File", uti: "public.data", mimeType: "application/octet-stream", fileExtension: nil)
            }
            if let cached = extensionCache[ext] {
                return cached
            }
            let info: FileTypeInfo
            if let type = UTType(filenameExtension: ext) {
                let kind = capitalized(type.localizedDescription ?? "\(ext.uppercased()) file")
                info = FileTypeInfo(
                    kind: kind,
                    uti: type.identifier,
                    mimeType: type.preferredMIMEType,
                    fileExtension: ext
                )
            } else {
                info = FileTypeInfo(
                    kind: "\(ext.uppercased()) file",
                    uti: nil,
                    mimeType: nil,
                    fileExtension: ext
                )
            }
            extensionCache[ext] = info
            return info
        }
    }

    private func capitalized(_ value: String) -> String {
        guard let first = value.first else { return value }
        let upper = String(first).uppercased()
        if upper == String(first) { return value }
        return upper + value.dropFirst()
    }
}
