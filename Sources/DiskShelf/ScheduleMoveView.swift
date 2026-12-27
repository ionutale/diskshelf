import SwiftUI
import DiskShelfCore

struct ScheduleMoveView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: Entry
    let volumeID: Int64
    @State private var destinationVolumeID: Int64
    @State private var destinationFolder: String
    @State private var destinationFilename: String
    @State private var hasNotBefore = false
    @State private var notBeforeDate = Date().addingTimeInterval(3600)
    @State private var folderOptions: [String] = []
    @State private var isLoadingFolders = true
    @State private var isSubmitting = false

    init(entry: Entry, volumeID: Int64) {
        self.entry = entry
        self.volumeID = volumeID
        _destinationVolumeID = State(initialValue: volumeID)
        _destinationFolder = State(initialValue: entry.parentPath ?? "")
        _destinationFilename = State(initialValue: Self.defaultMoveFilename(for: entry.name))
    }

    private static func defaultMoveFilename(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Moved Item" }
        // Default to the source name auto-renamed with the standard " 2" suffix so the
        // initial same-Volume destination is valid without requiring an immediate edit.
        if let dot = trimmed.lastIndex(of: "."), dot != trimmed.startIndex {
            let base = trimmed[..<dot]
            let ext = trimmed[dot...]
            return "\(base) 2\(ext)"
        }
        return trimmed + " 2"
    }

    private var sourceVolume: Volume? {
        model.volume(id: volumeID)
    }

    private var destinationVolume: Volume? {
        model.volume(id: destinationVolumeID) ?? sourceVolume
    }

    private var destinationVolumeOptions: [Volume] {
        model.volumes.filter { model.supportsScheduledActions($0) }
    }

    private var validation: Result<String, Error> {
        do {
            guard let sourceVolume, let destinationVolume else {
                throw DiskShelfError.invalidInput("Required Volume is unavailable.")
            }
            let destination = try ScheduledActionRules.destinationPath(
                folder: destinationFolder,
                filename: destinationFilename
            )
            if destinationVolume.id == sourceVolume.id {
                let validated = try ScheduledActionRules.validateMove(
                    sourceRelativePath: entry.relativePath,
                    destinationRelativePath: destination
                )
                return .success(validated)
            }
            _ = try ScheduledActionRules.validateRelativePath(entry.relativePath)
            let sourceIsFTP = sourceVolume.kind == .ftp || sourceVolume.kind == .ftps
            let destinationIsFTP = destinationVolume.kind == .ftp || destinationVolume.kind == .ftps
            let localKinds: Set<VolumeKind> = [.folder, .removable]
            if localKinds.contains(sourceVolume.kind), localKinds.contains(destinationVolume.kind) {
                try ScheduledActionRules.validateCrossVolumeMoveEndpoints(
                    sourceEndpoint: sourceVolume.endpoint,
                    sourceRelativePath: entry.relativePath,
                    destinationEndpoint: destinationVolume.endpoint,
                    destinationRelativePath: destination
                )
            } else if sourceIsFTP, destinationIsFTP {
                try ScheduledActionRules.validateFTPVolumeOverlap(
                    sourceEndpoint: sourceVolume.endpoint,
                    sourceRelativePath: entry.relativePath,
                    destinationEndpoint: destinationVolume.endpoint,
                    destinationRelativePath: destination,
                    sourceUsername: sourceVolume.username,
                    destinationUsername: destinationVolume.username
                )
            }
            return .success(destination)
        } catch {
            return .failure(error)
        }
    }

    private var isValid: Bool {
        if case .success = validation { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Schedule Move")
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
                    LabeledContent("Volume", value: sourceVolume?.name ?? "Unavailable Volume")
                    LabeledContent("Path", value: "/" + entry.relativePath)
                    LabeledContent(
                        "Type",
                        value: entry.isDirectory ? (entry.isPackage ? "Package" : "Folder") : entry.entryType.displayName
                    )
                    LabeledContent("Size", value: "\(formatBytes(entry.logicalSize)) (\(entry.logicalSize) bytes)")
                    if let snapshot = model.findSnapshot(id: entry.snapshotID) {
                        LabeledContent("Snapshot", value: formatDateLong(snapshot.scannedAt))
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Destination")
                        .font(.headline)
                    Picker("Destination Volume", selection: $destinationVolumeID) {
                        ForEach(destinationVolumeOptions) { volume in
                            Text(volume.kind == .folder ? volume.name : "\(volume.name) (\(volume.kind.displayName))")
                                .tag(volume.id)
                        }
                    }
                    .pickerStyle(.menu)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("Relative folder (empty for root)", text: $destinationFolder)
                            Menu {
                                Button("/ (Root)") {
                                    destinationFolder = ""
                                }
                                if isLoadingFolders {
                                    Text("Loading folders…")
                                }
                                ForEach(folderOptions, id: \.self) { path in
                                    Button("/" + path) {
                                        destinationFolder = path
                                    }
                                }
                            } label: {
                                Label("Choose Folder", systemImage: "folder")
                            }
                            .fixedSize()
                            .disabled(isLoadingFolders)
                        }
                        Text("Folders come from the destination Volume's latest Snapshot; you can also type a relative path.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Filename")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Filename", text: $destinationFilename)
                    }
                    switch validation {
                    case .success(let destination):
                        LabeledContent("Destination path", value: "/" + destination)
                    case .failure(let error):
                        Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Divider()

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
                    Image(systemName: "arrow.right.doc.on.clipboard")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Nothing moves now")
                            .font(.callout.weight(.semibold))
                        Text("The action waits in Scheduled Actions until you approve it when the required Volumes are online. The live source is verified first. Cross-Volume moves copy to a temporary destination, verify size and SHA-256, and only then delete the source. Existing destinations are auto-renamed, never overwritten.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            .padding(20)
            .frame(width: 580)
            Divider()
            HStack {
                Spacer()
                Button("Create Schedule") {
                    guard let sourceVolume, let destinationVolume, case .success = validation else { return }
                    isSubmitting = true
                    Task {
                        let ok = await model.scheduleMove(
                            entry: entry,
                            sourceVolume: sourceVolume,
                            destinationVolume: destinationVolume,
                            destinationFolder: destinationFolder,
                            destinationFilename: destinationFilename,
                            notBefore: hasNotBefore ? notBeforeDate : nil
                        )
                        isSubmitting = false
                        if ok { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitting || !isValid || sourceVolume == nil || destinationVolume == nil)
            }
            .padding(16)
        }
        .task(id: destinationVolumeID) {
            isLoadingFolders = true
            let options = await model.folderOptionsForLatestSnapshot(volumeID: destinationVolumeID)
            guard !Task.isCancelled else { return }
            folderOptions = options
            isLoadingFolders = false
        }
        .onChange(of: destinationVolumeID) { oldValue, newValue in
            guard oldValue != newValue else { return }
            destinationFolder = ""
            folderOptions = []
            isLoadingFolders = true
        }
    }
}
