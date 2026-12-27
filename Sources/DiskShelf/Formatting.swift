import SwiftUI
import Foundation
import DiskShelfCore

func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func formatDate(_ date: Date?) -> String {
    guard let date else { return "—" }
    return date.formatted(date: .abbreviated, time: .shortened)
}

func formatDateLong(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
}

func formatPermissions(_ permissions: Int?) -> String {
    guard let permissions else { return "—" }
    return String(format: "%04o", permissions)
}

func colorFromHex(_ hex: String?) -> Color {
    guard var value = hex?.trimmingCharacters(in: .whitespacesAndNewlines) else { return .gray }
    if value.hasPrefix("#") { value.removeFirst() }
    guard value.count == 6 || value.count == 8, let number = UInt64(value, radix: 16) else { return .gray }
    let r, g, b, a: Double
    if value.count == 6 {
        r = Double((number >> 16) & 0xFF) / 255.0
        g = Double((number >> 8) & 0xFF) / 255.0
        b = Double(number & 0xFF) / 255.0
        a = 1.0
    } else {
        r = Double((number >> 24) & 0xFF) / 255.0
        g = Double((number >> 16) & 0xFF) / 255.0
        b = Double((number >> 8) & 0xFF) / 255.0
        a = Double(number & 0xFF) / 255.0
    }
    return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
}

let tagColorPalette: [String] = [
    "#E15759", "#F28E2B", "#EDC948", "#59A14F", "#4E79A7", "#B07AA1", "#76B7B2", "#9C755F", "#BAB0AC"
]

func entrySymbolName(_ entry: Entry) -> String {
    if entry.isPackage { return "shippingbox" }
    switch entry.entryType {
    case .folder: return "folder.fill"
    case .symlink: return "link"
    case .file:
        let kind = entry.kind.lowercased()
        if kind.contains("image") || kind.contains("jpeg") || kind.contains("png") || kind.contains("heif") { return "photo" }
        if kind.contains("audio") || kind.contains("mp3") || kind.contains("wave") { return "music.note" }
        if kind.contains("movie") || kind.contains("video") || kind.contains("mpeg") { return "film" }
        if kind.contains("pdf") { return "doc.richtext" }
        if kind.contains("zip") || kind.contains("archive") { return "archivebox" }
        if kind.contains("source") || kind.contains("script") || kind.contains("code") || kind.contains("json") { return "chevron.left.forwardslash.chevron.right" }
        return "doc"
    }
}

func entryFlagsDescription(_ flags: EntryFlags) -> String {
    var parts: [String] = []
    if flags.contains(.hidden) { parts.append("Hidden") }
    if flags.contains(.package) { parts.append("Package") }
    if flags.contains(.symlink) { parts.append("Symlink") }
    if flags.contains(.alias) { parts.append("Alias") }
    if flags.contains(.hardlinkDuplicate) { parts.append("Hardlink duplicate") }
    return parts.isEmpty ? "—" : parts.joined(separator: ", ")
}

func volumeSymbolName(_ kind: VolumeKind) -> String {
    switch kind {
    case .folder: return "folder"
    case .removable: return "externaldrive"
    case .smb: return "network"
    case .ftp, .ftps: return "globe"
    }
}

func copyToPasteboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
}
