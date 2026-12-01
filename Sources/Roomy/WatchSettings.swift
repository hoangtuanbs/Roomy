import AppKit
import RoomyCore
import SwiftUI

/// The Watched Folders tab: the folders RoomyDisk keeps an eye on, and when to alert about them.
struct WatchSettings: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(GrowthAlertSettings.rulesKey, store: AppEnvironment.defaults) private var rulesData = Data()

    private var rules: GrowthAlertRules { GrowthAlertSettings.decode(rulesData) }

    var body: some View {
        Form {
            Section {
                if rules.folders.isEmpty {
                    Text("No folders are watched yet. Add one to hear when it gets big or grows fast.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
                ForEach(rules.folders) { folder in
                    WatchedFolderRow(folder: folder,
                                     update: { save(replacing: folder.path, with: $0) },
                                     remove: { remove(folder.path) })
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                Button("Add Folder…") { addFolder() }
            } header: {
                Text("Watched folders")
            } footer: {
                Text("RoomyDisk checks each watched folder after a scan. It tells you when a folder is larger than the limit you set, or has grown by more than the amount you set in a week. Nothing is removed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            BackgroundCheckSection()
        }
        .formStyle(.grouped)
    }

    private func save(_ rules: GrowthAlertRules) {
        withAnimation(Motion.spring.unless(reduceMotion)) {
            rulesData = GrowthAlertSettings.encode(rules)
        }
    }

    private func save(replacing path: String, with folder: WatchedFolder) {
        var updated = rules
        if let i = updated.folders.firstIndex(where: { $0.path == path }) { updated.folders[i] = folder }
        save(updated)
    }

    private func remove(_ path: String) {
        var updated = rules
        updated.folders.removeAll { $0.path == path }
        save(updated)
    }

    /// Asks for a folder with the standard panel, and watches it with a 10 GB limit to start with.
    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a folder to watch.")
        panel.prompt = String(localized: "Watch")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var updated = rules
        guard !updated.folders.contains(where: { $0.path == url.path }) else { return }
        updated.folders.append(WatchedFolder(path: url.path, thresholdBytes: 10 * GrowthAlertSettings.gigabyte))
        save(updated)
    }
}

/// One watched folder: its limit, and the optional weekly growth alert.
private struct WatchedFolderRow: View {
    let folder: WatchedFolder
    let update: (WatchedFolder) -> Void
    let remove: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var name: String {
        let last = (folder.path as NSString).lastPathComponent
        return last.isEmpty ? folder.path : last
    }

    var body: some View {
        let gigabyte = GrowthAlertSettings.gigabyte
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).fontWeight(.medium)
                    Text(folder.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button {
                    remove()
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Stop watching this folder"))
                .accessibilityLabel(Text("Stop watching \(name)"))
            }
            Stepper(value: Binding(
                get: { Int(folder.thresholdBytes / gigabyte) },
                set: { gb in
                    var changed = folder
                    changed.thresholdBytes = Int64(gb) * gigabyte
                    update(changed)
                }), in: 1...1000) {
                Text("Alert when larger than \(Int(folder.thresholdBytes / gigabyte)) GB")
            }
            .accessibilityHint(Text("Sets the size that makes RoomyDisk alert about \(name)"))
            Toggle("Also alert when it grows", isOn: Binding(
                get: { folder.growthBytes != nil },
                set: { on in
                    var changed = folder
                    changed.growthBytes = on ? 5 * gigabyte : nil
                    withAnimation(Motion.spring.unless(reduceMotion)) { update(changed) }
                }))
            if let growth = folder.growthBytes {
                Stepper(value: Binding(
                    get: { Int(growth / gigabyte) },
                    set: { gb in
                        var changed = folder
                        changed.growthBytes = Int64(gb) * gigabyte
                        update(changed)
                    }), in: 1...500) {
                    Text("Grows by more than \(Int(growth / gigabyte)) GB in a week")
                }
                .transition(.opacity)
            }
        }
        .padding(.vertical, 2)
    }
}
