import SwiftUI

@main
struct DiskShelfApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("DiskShelf") {
            RootView()
                .environmentObject(model)
                .frame(minWidth: 1080, minHeight: 680)
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Scan Folder…") { model.chooseLocalFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Scan Mounted Volume…") { model.sheet = .mountedVolumes }
                Button("Add SMB Share…") { model.sheet = .addSMB }
                Button("Add FTP/FTPS Server…") { model.sheet = .addFTP }
            }
            CommandMenu("Catalog") {
                Button("Rescan Selected Volume") {
                    if let volume = model.selectedVolume { model.rescan(volume: volume) }
                }
                .disabled(model.selectedVolume == nil)
                Divider()
                Button("Find Duplicates…") { model.sheet = .duplicates }
                    .disabled(model.selectedSnapshot == nil)
                Button("Compare Snapshots…") { model.sheet = .compareSnapshots }
                    .disabled(model.selectedVolume == nil)
                Divider()
                Button("Export Snapshot as CSV…") {
                    Task { await model.exportCurrent(format: .csv, subtreeOnly: false) }
                }
                .disabled(model.selectedSnapshot == nil)
                Button("Export Snapshot as JSON…") {
                    Task { await model.exportCurrent(format: .json, subtreeOnly: false) }
                }
                .disabled(model.selectedSnapshot == nil)
            }
        }
    }
}
