import Foundation

public enum ExportFormat: String, Sendable {
    case csv
    case json
}

public enum ExportService {
    private final class ExportNode {
        let entry: Entry
        var children: [ExportNode] = []
        init(entry: Entry) { self.entry = entry }
    }

    public static let csvHeader = "relative_path,name,parent_path,entry_type,extension,kind,uti,mime_type,logical_size,physical_size,created_at,modified_at,accessed_at,deleted_at,permissions,uid,gid,owner,group_name,flags,symlink_target,file_id,is_tombstone,tags,note"

    public static func filterSubtree(_ entries: [Entry], rootPath: String?) -> [Entry] {
        guard let rootPath, !rootPath.isEmpty else {
            return entries.sorted { $0.relativePath < $1.relativePath }
        }
        let prefix = rootPath + "/"
        return entries.filter { entry in
            entry.relativePath == rootPath || entry.relativePath.hasPrefix(prefix)
        }.sorted { $0.relativePath < $1.relativePath }
    }

    public static func write(
        entries: [Entry],
        annotations: [String: EntryAnnotation] = [:],
        format: ExportFormat,
        rootPath: String? = nil,
        to url: URL
    ) throws {
        let filtered = filterSubtree(entries, rootPath: rootPath)
        guard !filtered.isEmpty else { throw DiskShelfError.export("No entries to export") }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        switch format {
        case .csv:
            try writeCSV(entries: filtered, annotations: annotations) { chunk in
                try handle.write(contentsOf: Data(chunk.utf8))
            }
        case .json:
            try writeJSON(entries: filtered, annotations: annotations) { chunk in
                try handle.write(contentsOf: Data(chunk.utf8))
            }
        }
    }

    public static func csvString(entries: [Entry], annotations: [String: EntryAnnotation] = [:], rootPath: String? = nil) -> String {
        let filtered = filterSubtree(entries, rootPath: rootPath)
        var output = ""
        try? writeCSV(entries: filtered, annotations: annotations) { output += $0 }
        return output
    }

    public static func jsonData(entries: [Entry], annotations: [String: EntryAnnotation] = [:], rootPath: String? = nil) throws -> Data {
        let filtered = filterSubtree(entries, rootPath: rootPath)
        guard !filtered.isEmpty else { throw DiskShelfError.export("No entries to export") }
        var output = ""
        try writeJSON(entries: filtered, annotations: annotations) { output += $0 }
        return Data(output.utf8)
    }

    private static func writeCSV(
        entries: [Entry],
        annotations: [String: EntryAnnotation],
        emit: (String) throws -> Void
    ) throws {
        let formatter = isoFormatter()
        try emit(csvHeader + "\n")
        for entry in entries {
            let annotation = annotations[entry.relativePath]
            let tagString = annotation?.tags.map(\.name).sorted().joined(separator: ";") ?? ""
            let fields: [String] = [
                entry.relativePath,
                entry.name,
                entry.parentPath ?? "",
                entry.entryType.rawValue,
                entry.fileExtension ?? "",
                entry.kind,
                entry.uti ?? "",
                entry.mimeType ?? "",
                String(entry.logicalSize),
                String(entry.physicalSize),
                dateString(entry.createdAt, formatter),
                dateString(entry.modifiedAt, formatter),
                dateString(entry.accessedAt, formatter),
                dateString(entry.deletedAt, formatter),
                entry.permissions.map(String.init) ?? "",
                entry.uid.map(String.init) ?? "",
                entry.gid.map(String.init) ?? "",
                entry.owner ?? "",
                entry.groupName ?? "",
                String(entry.flags.rawValue),
                entry.symlinkTarget ?? "",
                entry.fileID.map(String.init) ?? "",
                entry.isTombstone ? "1" : "0",
                tagString,
                annotation?.note ?? ""
            ]
            try emit(fields.map(csvEscape).joined(separator: ",") + "\n")
        }
    }

    private static func writeJSON(
        entries: [Entry],
        annotations: [String: EntryAnnotation],
        emit: (String) throws -> Void
    ) throws {
        let sorted = entries.sorted { $0.relativePath < $1.relativePath }
        var nodes: [String: ExportNode] = [:]
        var roots: [ExportNode] = []
        for entry in sorted {
            let node = ExportNode(entry: entry)
            nodes[entry.relativePath] = node
            if let parent = entry.parentPath, let parentNode = nodes[parent] {
                parentNode.children.append(node)
            } else {
                roots.append(node)
            }
        }

        let formatter = isoFormatter()
        try emit("{\"format\":\"diskshelf-export\",\"version\":1,\"entries\":")
        if roots.count == 1, let root = roots.first {
            try writeNode(root, annotations: annotations, formatter: formatter, emit: emit)
        } else {
            try emit("[")
            for (index, root) in roots.enumerated() {
                if index > 0 { try emit(",") }
                try writeNode(root, annotations: annotations, formatter: formatter, emit: emit)
            }
            try emit("]")
        }
        try emit("}\n")
    }

    private static func writeNode(
        _ node: ExportNode,
        annotations: [String: EntryAnnotation],
        formatter: ISO8601DateFormatter,
        emit: (String) throws -> Void
    ) throws {
        let entry = node.entry
        let annotation = annotations[entry.relativePath]
        try emit("{\"name\":\(jsonString(entry.name))")
        try emit(",\"path\":\(jsonString(entry.relativePath))")
        try emit(",\"parent_path\":\(jsonOptionalString(entry.parentPath))")
        try emit(",\"entry_type\":\(jsonString(entry.entryType.rawValue))")
        try emit(",\"extension\":\(jsonOptionalString(entry.fileExtension))")
        try emit(",\"kind\":\(jsonString(entry.kind))")
        try emit(",\"uti\":\(jsonOptionalString(entry.uti))")
        try emit(",\"mime_type\":\(jsonOptionalString(entry.mimeType))")
        try emit(",\"logical_size\":\(entry.logicalSize)")
        try emit(",\"physical_size\":\(entry.physicalSize)")
        try emit(",\"created_at\":\(jsonOptionalString(entry.createdAt.map { dateString($0, formatter) }))")
        try emit(",\"modified_at\":\(jsonOptionalString(entry.modifiedAt.map { dateString($0, formatter) }))")
        try emit(",\"accessed_at\":\(jsonOptionalString(entry.accessedAt.map { dateString($0, formatter) }))")
        try emit(",\"deleted_at\":\(jsonOptionalString(entry.deletedAt.map { dateString($0, formatter) }))")
        try emit(",\"permissions\":\(entry.permissions.map(String.init) ?? "null")")
        try emit(",\"uid\":\(entry.uid.map(String.init) ?? "null")")
        try emit(",\"gid\":\(entry.gid.map(String.init) ?? "null")")
        try emit(",\"owner\":\(jsonOptionalString(entry.owner))")
        try emit(",\"group_name\":\(jsonOptionalString(entry.groupName))")
        try emit(",\"flags\":\(entry.flags.rawValue)")
        try emit(",\"symlink_target\":\(jsonOptionalString(entry.symlinkTarget))")
        try emit(",\"file_id\":\(entry.fileID.map(String.init) ?? "null")")
        try emit(",\"is_tombstone\":\(entry.isTombstone ? "true" : "false")")
        let tags = annotation?.tags.map(\.name).sorted() ?? []
        try emit(",\"tags\":[")
        for (index, tag) in tags.enumerated() {
            if index > 0 { try emit(",") }
            try emit(jsonString(tag))
        }
        try emit("]")
        try emit(",\"note\":\(jsonOptionalString(annotation?.note))")
        try emit(",\"children\":[")
        for (index, child) in node.children.enumerated() {
            if index > 0 { try emit(",") }
            try writeNode(child, annotations: annotations, formatter: formatter, emit: emit)
        }
        try emit("]}")
    }

    private static func isoFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    private static func dateString(_ date: Date?, _ formatter: ISO8601DateFormatter) -> String {
        guard let date else { return "" }
        return formatter.string(from: date)
    }

    private static func csvEscape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }

    private static func jsonString(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x08: result += "\\b"
            case 0x0C: result += "\\f"
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case 0x09: result += "\\t"
            case 0..<0x20: result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }

    private static func jsonOptionalString(_ value: String?) -> String {
        guard let value else { return "null" }
        return jsonString(value)
    }
}
