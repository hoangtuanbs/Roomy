import AppKit
import MetricKit
import Observation
import RoomyCore
import UserNotifications

/// Opt-in crash reports. Off by default. When the person turns them on, RoomyDisk asks macOS (MetricKit) for the
/// diagnostics of its own crashes and hangs, keeps them on this Mac, and says when a new one arrives. Nothing is ever
/// sent: the person reads a report, copies it, and posts it on GitHub themselves if they want to.
@MainActor
@Observable
final class CrashReportsModel {
    static let shared = CrashReportsModel()

    /// Whether reports are kept. Off unless the person turns it on.
    static let enabledKey = "crashReportsEnabled"
    /// The notice that a new report arrived; a click opens the Crash Reports window.
    nonisolated static let noticeIdentifier = "crash-report"
    nonisolated static let windowID = "crash-reports"

    static var isEnabled: Bool { AppEnvironment.defaults.bool(forKey: enabledKey) }

    let store = AppEnvironment.crashReportStore
    /// The kept reports, newest first.
    private(set) var reports: [CrashReport] = []
    /// The report shown in the window.
    var selectedID: String?
    /// The report just copied, for the short "Copied" tick.
    private(set) var copiedID: String?

    private let subscriber = CrashReportSubscriber()
    private var subscribed = false

    private init() {
        reload()
    }

    var selected: CrashReport? {
        reports.first { $0.id == selectedID } ?? reports.first
    }

    /// Starts listening at launch when reports are on. The flow test and the developer options never listen, so
    /// they never read the real diagnostics.
    func start() {
        guard Self.isEnabled, !AppEnvironment.usesFakeTools, !AppEnvironment.isBackgroundCheck else { return }
        subscribe()
    }

    /// Turns reports on or off. Turning them on also reads what macOS already holds for RoomyDisk; turning them off
    /// stops listening and keeps the saved reports until the person deletes them.
    func setEnabled(_ on: Bool) {
        AppEnvironment.defaults.set(on, forKey: Self.enabledKey)
        if on {
            if !AppEnvironment.usesFakeTools { subscribe() }
        } else if subscribed {
            MXMetricManager.shared.remove(subscriber)
            subscribed = false
        }
    }

    private func subscribe() {
        guard !subscribed else { return }
        subscribed = true
        MXMetricManager.shared.add(subscriber)
        let past = MXMetricManager.shared.pastDiagnosticPayloads.map { $0.jsonRepresentation() }
        // What macOS already held is kept, but announced by no notice: it may be an old crash.
        if !past.isEmpty { receive(payloads: past, notify: false) }
    }

    /// Keeps the crashes and hangs in these payloads (MetricKit's JSON), when reports are on, and posts one notice
    /// when any is new and `notify` is on. Returns the new reports.
    @discardableResult
    func receive(payloads: [Data], notify: Bool = true, now: Date = Date()) -> [CrashReport] {
        guard Self.isEnabled else { return [] }
        let found = payloads.flatMap { CrashReportParser.reports(fromPayload: $0, receivedAt: now, homePath: AppEnvironment.home) }
        guard !found.isEmpty, let added = try? store.add(found, now: now) else { return [] }
        reload()
        if notify && !added.isEmpty { Task { await self.notify(count: added.count) } }
        return added
    }

    func reload() {
        reports = store.load()
        if let selectedID, !reports.contains(where: { $0.id == selectedID }) { self.selectedID = reports.first?.id }
    }

    func copy(_ report: CrashReport) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(report.text, forType: .string)
        copiedID = report.id
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedID == report.id { copiedID = nil }
        }
    }

    /// Copies the report and opens a new GitHub issue, which carries only a title and a note to paste the report.
    func reportOnGitHub(_ report: CrashReport) {
        copy(report)
        guard !AppEnvironment.isFlowTest, let url = CrashReportLink.newIssueURL(project: About.projectURL, report: report) else { return }
        NSWorkspace.shared.open(url)
    }

    func showInFinder(_ report: CrashReport) {
        NSWorkspace.shared.activateFileViewerSelecting([store.url(for: report.id)])
    }

    func delete(_ report: CrashReport) {
        try? store.delete(id: report.id)
        reload()
    }

    func deleteAll() {
        try? store.deleteAll()
        reload()
    }

    private func notify(count: Int) async {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "RoomyDisk quit unexpectedly")
        content.body = count == 1
            ? String(localized: "A crash report is saved on this Mac. Nothing was sent. Click to read it.")
            : String(localized: "New crash reports are saved on this Mac. Nothing was sent. Click to read them.")
        try? await Notices.add(identifier: Self.noticeIdentifier, content: content)
    }
}

/// MetricKit's listener. macOS calls it on its own queue, after a launch that follows a crash or hang.
final class CrashReportSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let data = payloads.map { $0.jsonRepresentation() }
        Task { @MainActor in CrashReportsModel.shared.receive(payloads: data) }
    }
}
