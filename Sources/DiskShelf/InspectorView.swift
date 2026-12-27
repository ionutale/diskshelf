import SwiftUI
import DiskShelfCore

struct InspectorView: View {
    @EnvironmentObject private var model: AppModel
    @State private var newTagName: String = ""
    @State private var selectedTagColor: String = tagColorPalette[0]

    var body: some View {
        Group {
            if let entry = model.selectedEntry, let volumeID = model.selectedEntryVolumeID {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        header(entry: entry, volumeID: volumeID)
                        Divider()
                        metadata(entry: entry)
                        Divider()
                        tagsSection(entry: entry, volumeID: volumeID)
                        Divider()
                        notesSection(entry: entry)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView {
                    Label("No Entry Selected", systemImage: "sidebar.right")
                } description: {
                    Text("Select a file or folder to inspect its metadata, tags, and notes.")
                }
            }
        }
        .onChange(of: model.selectedEntryID) { _, _ in
            newTagName = ""
        }
    }

    private func header(entry: Entry, volumeID: Int64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: entrySymbolName(entry))
                    .font(.title2)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.title3.weight(.semibold))
                        .textSelection(.enabled)
                    Text(entry.relativePath.isEmpty ? "/" : "/" + entry.relativePath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                if entry.isTombstone {
                    BadgeLabel(text: "Deleted", tint: .red)
                }
                if entry.isDirectory {
                    BadgeLabel(text: entry.isPackage ? "Package" : "Folder", tint: .blue)
                } else if entry.isSymlink {
                    BadgeLabel(text: "Symlink", tint: .purple)
                } else {
                    BadgeLabel(text: entry.kind, tint: .secondary)
                }
                if entry.isHidden {
                    BadgeLabel(text: "Hidden", tint: .gray)
                }
                if let volume = model.volume(id: volumeID) {
                    BadgeLabel(text: volume.name, tint: .green)
                }
            }
            if let volume = model.volume(id: volumeID),
               (volume.kind == .folder || volume.kind == .removable),
               !entry.relativePath.isEmpty,
               !entry.isTombstone {
                HStack(spacing: 8) {
                    Button {
                        model.presentScheduleMove(entry: entry, volumeID: volumeID)
                    } label: {
                        Label("Schedule Move…", systemImage: "arrow.right.doc.on.clipboard")
                    }
                    .controlSize(.small)
                    Button(role: .destructive) {
                        model.presentScheduleDelete(entry: entry, volumeID: volumeID)
                    } label: {
                        Label("Schedule Delete…", systemImage: "trash")
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func metadata(entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Metadata")
                .font(.headline)
            MetadataRow(label: "Kind", value: entry.kind)
            MetadataRow(label: "Type", value: entry.entryType.displayName)
            MetadataRow(label: "Extension", value: entry.fileExtension ?? "—")
            MetadataRow(label: "UTI", value: entry.uti ?? "—")
            MetadataRow(label: "MIME", value: entry.mimeType ?? "—")
            MetadataRow(label: "Logical Size", value: "\(formatBytes(entry.logicalSize)) (\(entry.logicalSize) bytes)")
            MetadataRow(label: "Physical Size", value: "\(formatBytes(entry.physicalSize)) (\(entry.physicalSize) bytes)")
            MetadataRow(label: "Created", value: formatDate(entry.createdAt))
            MetadataRow(label: "Modified", value: formatDate(entry.modifiedAt))
            MetadataRow(label: "Accessed", value: formatDate(entry.accessedAt))
            if entry.deletedAt != nil {
                MetadataRow(label: "Deleted", value: formatDate(entry.deletedAt))
            }
            MetadataRow(label: "Permissions", value: formatPermissions(entry.permissions))
            MetadataRow(label: "Owner / Group", value: ownerGroup(entry))
            MetadataRow(label: "Flags", value: entryFlagsDescription(entry.flags))
            if let target = entry.symlinkTarget {
                MetadataRow(label: "Symlink Target", value: target)
            }
            if let fileID = entry.fileID {
                MetadataRow(label: "File ID", value: String(fileID))
            }
        }
    }

    private func ownerGroup(_ entry: Entry) -> String {
        let owner = entry.owner ?? entry.uid.map(String.init) ?? "—"
        let group = entry.groupName ?? entry.gid.map(String.init) ?? "—"
        return "\(owner) / \(group)"
    }

    private func tagsSection(entry: Entry, volumeID: Int64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tags")
                .font(.headline)
            if model.selectedEntryTags.isEmpty {
                Text("No tags yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(model.selectedEntryTags) { tag in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(colorFromHex(tag.color ?? "#8E8E93"))
                                .frame(width: 10, height: 10)
                            Text(tag.name)
                                .font(.callout)
                            Spacer()
                            Button {
                                Task { await model.removeTag(tag) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Remove tag")
                        }
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("Add tag…", text: $newTagName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addTag(entry: entry) }
                Menu {
                    ForEach(tagColorPalette, id: \.self) { hex in
                        Button {
                            selectedTagColor = hex
                        } label: {
                            Label(hex, systemImage: selectedTagColor == hex ? "checkmark.circle.fill" : "circle.fill")
                        }
                    }
                } label: {
                    Circle()
                        .fill(colorFromHex(selectedTagColor))
                        .frame(width: 18, height: 18)
                        .overlay(Circle().stroke(Color.primary.opacity(0.2)))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Tag color")
                Button("Add") { addTag(entry: entry) }
                    .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func addTag(entry: Entry) {
        let name = newTagName
        newTagName = ""
        Task { await model.addTag(name: name, color: selectedTagColor) }
    }

    private func notesSection(entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Notes")
                    .font(.headline)
                Spacer()
                Button("Save") {
                    Task { await model.saveNote() }
                }
                .controlSize(.small)
            }
            TextEditor(text: $model.noteDraft)
                .font(.body)
                .frame(minHeight: 90, maxHeight: 160)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25))
                )
            Text("Shared across all Snapshots of this Volume by path.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

private struct BadgeLabel: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
            .foregroundStyle(tint)
    }
}

private struct MetadataRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 102, alignment: .leading)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
