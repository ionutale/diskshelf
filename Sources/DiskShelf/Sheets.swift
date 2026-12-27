import SwiftUI
import DiskShelfCore

struct AddSMBView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var share = ""
    @State private var username = ""
    @State private var password = ""
    @State private var name = ""
    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Add SMB Share")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }
            }
            .padding(16)
            Divider()
            Form {
                TextField("Host", text: $host, prompt: Text("nas.local or 192.168.1.10"))
                TextField("Share", text: $share, prompt: Text("Media"))
                TextField("Username", text: $username, prompt: Text("Optional (guest/registered user)"))
                SecureField("Password", text: $password, prompt: Text("Stored in macOS Keychain"))
                TextField("Display Name", text: $name, prompt: Text("Optional; defaults to share name"))
            }
            .formStyle(.grouped)
            .frame(width: 480)
            Divider()
            HStack {
                Text("DiskShelf mounts the SMB share with macOS NetFS and unmounts it after the Scan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Save & Scan") {
                    isSubmitting = true
                    Task {
                        let ok = await model.addSMBShare(host: host, share: share, username: username, password: password, name: name)
                        isSubmitting = false
                        if ok { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || share.trimmingCharacters(in: .whitespaces).isEmpty || isSubmitting)
            }
            .padding(16)
        }
    }
}

struct AddFTPView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var scheme = "ftp"
    @State private var host = ""
    @State private var port = "21"
    @State private var rootPath = "/"
    @State private var username = "anonymous"
    @State private var password = ""
    @State private var name = ""
    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Add FTP/FTPS Server")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }
            }
            .padding(16)
            Divider()
            Form {
                Picker("Protocol", selection: $scheme) {
                    Text("FTP").tag("ftp")
                    Text("FTPS (explicit TLS)").tag("ftps")
                }
                TextField("Host", text: $host, prompt: Text("ftp.example.com"))
                TextField("Port", text: $port)
                TextField("Root Path", text: $rootPath, prompt: Text("/"))
                TextField("Username", text: $username, prompt: Text("anonymous"))
                SecureField("Password", text: $password, prompt: Text("Stored in macOS Keychain"))
                TextField("Display Name", text: $name, prompt: Text("Optional; defaults to host"))
            }
            .formStyle(.grouped)
            .frame(width: 480)
            Divider()
            HStack {
                Text("FTP/FTPS is accessed directly by DiskShelf using system libcurl.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Save & Scan") {
                    isSubmitting = true
                    Task {
                        let ok = await model.addFTPServer(
                            scheme: scheme,
                            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                            port: Int(port) ?? 21,
                            rootPath: rootPath,
                            username: username,
                            password: password,
                            name: name
                        )
                        isSubmitting = false
                        if ok { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || isSubmitting)
            }
            .padding(16)
        }
    }
}

struct MountedVolumesView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var volumes: [MountedVolumeInfo] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Scan Mounted Volume")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    volumes = model.mountedVolumes()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                Button("Close") { dismiss() }
            }
            .padding(16)
            Divider()
            if volumes.isEmpty {
                ContentUnavailableView {
                    Label("No Mounted Volumes", systemImage: "externaldrive")
                } description: {
                    Text("Connect a USB disk or mount a Share in Finder, then Refresh. You can also scan any folder with File → Scan Folder…")
                }
                .frame(width: 520, height: 300)
            } else {
                List(volumes) { info in
                    HStack(spacing: 10) {
                        Image(systemName: info.isRemovable ? "externaldrive.fill" : "externaldrive")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(info.name)
                                .font(.headline)
                            Text(info.url.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if let capacity = info.capacityBytes {
                            Text(formatBytes(capacity))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button("Scan") {
                            let selected = info
                            Task {
                                await model.addMountedVolume(selected)
                                dismiss()
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(width: 580, height: 340)
            }
            Divider()
            HStack {
                Spacer()
                Button("Scan Folder…") {
                    dismiss()
                    DispatchQueue.main.async { model.chooseLocalFolder() }
                }
            }
            .padding(14)
        }
        .onAppear {
            volumes = model.mountedVolumes()
        }
    }
}

struct EditVolumeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var volume: Volume
    @State private var exclusionsText: String
    @State private var isSaving = false

    init(volume: Volume) {
        _volume = State(initialValue: volume)
        _exclusionsText = State(initialValue: volume.exclusions.joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Edit Volume")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }
            }
            .padding(16)
            Divider()
            Form {
                TextField("Name", text: $volume.name)
                LabeledContent("Kind", value: volume.kind.displayName)
                LabeledContent("Identity", value: volume.identityKey)
                LabeledContent("Endpoint", value: volume.endpoint)
                if let username = volume.username {
                    LabeledContent("Username", value: username)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Exclusions (one glob pattern per line)")
                    TextEditor(text: $exclusionsText)
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 90)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.25)))
                    Text("Patterns match entry names (e.g. *.tmp) or relative paths (e.g. Library/Caches).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 560)
            Divider()
            HStack {
                Spacer()
                Button("Save") {
                    isSaving = true
                    volume.name = volume.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    volume.exclusions = exclusionsText
                        .split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    Task {
                        await model.updateVolume(volume)
                        isSaving = false
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(volume.name.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
            }
            .padding(16)
        }
    }
}

struct DuplicateFinderView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var scope: DuplicateScope = .currentSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Duplicate Finder")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Close") { dismiss() }
            }
            .padding(16)
            Divider()
            HStack(spacing: 12) {
                Picker("Scope", selection: $scope) {
                    ForEach(DuplicateScope.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .frame(width: 240)
                .disabled(model.isFindingDuplicates)

                if model.isFindingDuplicates {
                    if let progress = model.duplicateProgress {
                        ProgressView(value: Double(progress.processed), total: Double(max(progress.total, 1)))
                            .frame(width: 180)
                        Text("\(progress.processed) / \(progress.total)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button("Cancel") {
                        model.cancelDuplicateFinder()
                    }
                } else {
                    Button("Find Duplicates") {
                        model.startDuplicateFinder(scope: scope)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.selectedSnapshot == nil)
                }
                Spacer()
            }
            .padding(14)
            Divider()

            if let report = model.duplicateReport {
                HStack {
                    Text("\(report.totalGroups) duplicate groups · \(formatBytes(report.totalReclaimableBytes)) reclaimable · \(report.filesConsidered) files checked · \(report.hashedFiles) hashed")
                        .font(.callout)
                    Spacer()
                    Button("Export CSV…") {
                        model.exportDuplicateReport(report)
                    }
                    Button("Find Again") {
                        model.clearDuplicateReport()
                        model.startDuplicateFinder(scope: scope)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                if report.groups.isEmpty {
                    ContentUnavailableView {
                        Label("No Duplicates", systemImage: "checkmark.circle")
                    } description: {
                        Text("No files with identical content were found in the selected scope.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(report.groups) { group in
                            Section {
                                ForEach(group.entries) { entry in
                                    HStack(spacing: 8) {
                                        Image(systemName: "doc")
                                            .foregroundStyle(.secondary)
                                        Text(entry.relativePath)
                                            .lineLimit(1)
                                            .help(entry.relativePath)
                                        Spacer()
                                        Text("Snapshot \(entry.snapshotID)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Button("Copy Path") {
                                            copyToPasteboard(entry.relativePath)
                                        }
                                        .controlSize(.small)
                                        Button("Reveal") {
                                            reveal(entry)
                                        }
                                        .controlSize(.small)
                                        .disabled(!canReveal(entry))
                                    }
                                }
                            } header: {
                                HStack {
                                    Text("\(formatBytes(group.logicalSize)) × \(group.entries.count) copies")
                                    Spacer()
                                    Text("\(formatBytes(group.reclaimableBytes)) reclaimable")
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
            } else if !model.isFindingDuplicates {
                ContentUnavailableView {
                    Label("Find Duplicate Files", systemImage: "doc.on.doc")
                } description: {
                    Text("Groups files by size, then computes SHA-256 content hashes only for same-size candidates. Results are report-only; nothing is deleted.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .onDisappear {
            if !model.isFindingDuplicates {
                model.clearDuplicateReport()
            }
        }
    }

    private func canReveal(_ entry: Entry) -> Bool {
        guard let volume = model.selectedVolume, volume.kind == .folder || volume.kind == .removable else { return false }
        let url = URL(fileURLWithPath: volume.endpoint).appendingPathComponent(entry.relativePath)
        return FileManager.default.fileExists(atPath: url.path)
    }

    private func reveal(_ entry: Entry) {
        guard let volume = model.selectedVolume, volume.kind == .folder || volume.kind == .removable else { return }
        let url = URL(fileURLWithPath: volume.endpoint).appendingPathComponent(entry.relativePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

struct CompareSnapshotsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var baseID: Int64?
    @State private var candidateID: Int64?
    @State private var filterKind: DiffKind?

    private var snapshots: [Snapshot] {
        guard let volumeID = model.selectedVolumeID else { return [] }
        return model.snapshotsByVolume[volumeID] ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Compare Snapshots")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Close") { dismiss() }
            }
            .padding(16)
            Divider()

            if snapshots.count < 2 {
                ContentUnavailableView {
                    Label("Need Two Snapshots", systemImage: "arrow.left.arrow.right")
                } description: {
                    Text("Scan the selected Volume again to create another Snapshot to compare.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 12) {
                    Picker("Base", selection: $baseID) {
                        ForEach(snapshots) { snapshot in
                            Text("\(formatDateLong(snapshot.scannedAt)) · \(snapshot.entryCount) entries")
                                .tag(Optional(snapshot.id))
                        }
                    }
                    .frame(width: 250)
                    Picker("Candidate", selection: $candidateID) {
                        ForEach(snapshots) { snapshot in
                            Text("\(formatDateLong(snapshot.scannedAt)) · \(snapshot.entryCount) entries")
                                .tag(Optional(snapshot.id))
                        }
                    }
                    .frame(width: 250)
                    Button("Compare") {
                        guard let base = snapshots.first(where: { $0.id == baseID }),
                              let candidate = snapshots.first(where: { $0.id == candidateID }) else { return }
                        model.startDiff(base: base, candidate: candidate)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(baseID == nil || candidateID == nil || baseID == candidateID || model.isDiffing)
                    if model.isDiffing {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Spacer()
                }
                .padding(14)
                Divider()

                if let diff = model.diffResult {
                    HStack(spacing: 10) {
                        ForEach(DiffKind.allCases, id: \.self) { kind in
                            Button {
                                filterKind = (filterKind == kind) ? nil : kind
                            } label: {
                                HStack(spacing: 4) {
                                    DiffKindBadge(kind: kind)
                                    Text("\(diff.count(kind))")
                                        .monospacedDigit()
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(filterKind == kind ? Color.accentColor.opacity(0.18) : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                        if filterKind != nil {
                            Button("Show All") { self.filterKind = nil }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    let rows = diff.entries.filter { filterKind == nil || $0.kind == filterKind }
                    if rows.isEmpty {
                        ContentUnavailableView {
                            Label("No Differences", systemImage: "checkmark.circle")
                        } description: {
                            Text("The selected Snapshots have no changes for this filter.")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List(rows) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                DiffKindBadge(kind: entry.kind)
                                    .frame(width: 70, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    if entry.kind == .moved, let old = entry.oldEntry, let new = entry.newEntry {
                                        Text(old.relativePath)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Text("→ \(new.relativePath)")
                                            .lineLimit(1)
                                    } else {
                                        Text(entry.displayPath.isEmpty ? "/" : entry.displayPath)
                                            .lineLimit(1)
                                    }
                                    if !entry.reasons.isEmpty {
                                        Text(entry.reasons.joined(separator: ", "))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if entry.kind == .removed, let deletedAt = entry.oldEntry?.deletedAt {
                                    Text("deleted \(formatDate(deletedAt))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else if !model.isDiffing {
                    ContentUnavailableView {
                        Label("Choose Two Snapshots", systemImage: "arrow.left.arrow.right")
                    } description: {
                        Text("Select a Base and Candidate Snapshot, then click Compare.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Spacer()
                }
            }
        }
        .frame(minWidth: 780, minHeight: 540)
        .onAppear {
            if baseID == nil, snapshots.count >= 2 {
                baseID = snapshots[1].id
                candidateID = snapshots[0].id
            }
        }
        .onDisappear {
            model.clearDiff()
        }
    }
}

private struct DiffKindBadge: View {
    let kind: DiffKind

    var body: some View {
        Text(kind.rawValue.capitalized)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
            .foregroundStyle(tint)
    }

    private var tint: Color {
        switch kind {
        case .added: return .green
        case .removed: return .red
        case .changed: return .orange
        case .moved: return .blue
        }
    }
}

struct ScheduleDeleteView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: Entry
    let volumeID: Int64
    @State private var isSubmitting = false
    @State private var hasNotBefore = false
    @State private var notBeforeDate = Date().addingTimeInterval(3600)

    private var volume: Volume? {
        model.volume(id: volumeID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Schedule Delete")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Source")
                        .font(.headline)
                    LabeledContent("Volume", value: volume?.name ?? "Unavailable Volume")
                    LabeledContent("Path", value: entry.relativePath.isEmpty ? "/" : "/" + entry.relativePath)
                    LabeledContent("Type", value: entry.isDirectory ? (entry.isPackage ? "Package" : "Folder") : entry.entryType.displayName)
                    LabeledContent("Kind", value: entry.kind)
                    LabeledContent("Size", value: "\(formatBytes(entry.logicalSize)) (\(entry.logicalSize) bytes)")
                    if let snapshot = model.findSnapshot(id: entry.snapshotID) {
                        LabeledContent("Snapshot", value: formatDateLong(snapshot.scannedAt))
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $hasNotBefore) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Not before")
                                .font(.headline)
                            Text("Optional. Approval stays disabled until this date and time has passed. It never runs automatically.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if hasNotBefore {
                        DatePicker(
                            "Date and time",
                            selection: $notBeforeDate,
                            in: Date()...,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        .datePickerStyle(.compact)
                    }
                }

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Permanent delete — no Trash, no undo")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.red)
                        Text("This will permanently delete “\(entry.name)” and, for folders, everything inside it. Nothing is deleted now; the action waits in Scheduled Actions until you approve it when the Volume is online, then verifies the live item before deleting.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            .padding(20)
            .frame(width: 540)
            Divider()
            HStack {
                Spacer()
                Button("Create Schedule") {
                    guard let volume else { return }
                    isSubmitting = true
                    Task {
                        let ok = await model.scheduleDelete(
                            entry: entry,
                            volume: volume,
                            notBefore: hasNotBefore ? notBeforeDate : nil
                        )
                        isSubmitting = false
                        if ok { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitting || volume == nil)
            }
            .padding(16)
        }
    }
}
