import AppKit
import RoomyCore
import UniformTypeIdentifiers

/// Saves the space report of the scan as one HTML file, with the path chosen in a save panel. The file is written
/// here only; nothing is uploaded.
@MainActor
enum SpaceReportExporter {
    /// What the report is made from, gathered on the main thread.
    struct Source: Sendable {
        let tree: ScanTree
        let disk: DiskSpace?
        let diskName: String
        let scannedAt: Date?
    }

    static func save(_ source: Source) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = fileName()
        panel.message = String(localized: "Save a report of what is using space, to send to someone who can help.")
        let hideName = NSButton(checkboxWithTitle: String(localized: "Hide my user name"), target: nil, action: nil)
        hideName.state = .on
        hideName.sizeToFit()
        panel.accessoryView = hideName
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let options = options(hideUserName: hideName.state == .on)
        Task {
            do {
                try await write(source, options: options, to: url)
                confirm(url)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    /// Writes the report to `url`, off the main thread. The save panel's choice ends here; so does the flow test.
    static func write(_ source: Source, options: SpaceReport.Options, to url: URL) async throws {
        let html = await Task.detached(priority: .userInitiated) { () -> String in
            let changes = SpaceReport.latestChanges(in: AppEnvironment.scanHistory, root: source.tree.rootPath)
            return SpaceReport.html(SpaceReport.Input(
                tree: source.tree, disk: source.disk, diskName: source.diskName, scannedAt: source.scannedAt,
                changes: changes, madeAt: Date(), options: options))
        }.value
        try html.write(to: url, atomically: true, encoding: .utf8)
    }

    /// The options for this Mac: the user name in paths and the language of the page.
    static func options(hideUserName: Bool) -> SpaceReport.Options {
        SpaceReport.Options(hideUserName: hideUserName, userName: NSUserName(),
                            language: Bundle.main.preferredLocalizations.first ?? "en")
    }

    private static func confirm(_ url: URL) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Space report saved")
        alert.informativeText = String(format: String(localized: "Saved as “%@”. Send the file to whoever will help. Nothing was uploaded."),
                                       url.lastPathComponent)
        alert.addButton(withTitle: String(localized: "Show in Finder"))
        alert.addButton(withTitle: String(localized: "OK"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private static func fileName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "RoomyDisk Space Report \(formatter.string(from: Date())).html"
    }
}
