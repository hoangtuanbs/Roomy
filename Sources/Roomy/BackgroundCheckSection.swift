import RoomyCore
import ServiceManagement
import SwiftUI

/// The Background checks section of the Watched Folders tab: the toggle, how often, the system's status for the
/// launch agent, when the last check ran, and how much history it keeps.
struct BackgroundCheckSection: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Mirrors whether the launch agent is on, as last read from the system.
    @AppStorage(BackgroundCheckSettings.enabledKey, store: AppEnvironment.defaults) private var enabled = false
    @AppStorage(BackgroundCheckSettings.frequencyKey, store: AppEnvironment.defaults) private var frequencyName = BackgroundCheckFrequency.daily.rawValue
    @AppStorage(BackgroundCheckSettings.lastCheckKey, store: AppEnvironment.defaults) private var lastCheck = 0.0
    @State private var status: SMAppService.Status = BackgroundCheckAgent.status
    @State private var problem: String?
    @State private var historyBytes: Int64 = 0

    /// The launch agent is on when the system says it is, or when it waits for approval in Login Items.
    private var isOn: Bool { status == .enabled || status == .requiresApproval }

    private var frequency: Binding<BackgroundCheckFrequency> {
        Binding(get: { BackgroundCheckFrequency(rawValue: frequencyName) ?? .daily },
                set: { frequencyName = $0.rawValue })
    }

    var body: some View {
        Section {
            Toggle("Check in the background", isOn: Binding(get: { isOn }, set: { apply($0) }))
                .accessibilityHint(Text("Checks the last folder you scanned now and then, with low priority, and sends the alerts you set."))
            if isOn {
                Picker("How often", selection: frequency) {
                    Text("Every day").tag(BackgroundCheckFrequency.daily)
                    Text("Every week").tag(BackgroundCheckFrequency.weekly)
                }
                .transition(.opacity)
                if status == .requiresApproval {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                        .transition(.opacity)
                }
            }
            Text(Self.statusText(status))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
            LabeledContent("Last background check") {
                Text(lastCheckText)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("History kept") {
                Text(ByteFormat.string(historyBytes))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Background checks")
        } footer: {
            Text("RoomyDisk can check the last folder you scanned while you are away, so growth alerts arrive without opening the app. It runs with low priority and removes nothing. You can also turn it off in System Settings, under General, then Login Items.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .animation(Motion.spring.unless(reduceMotion), value: enabled)
        .animation(Motion.quick.unless(reduceMotion), value: problem)
        .onAppear {
            refreshStatus()
            loadHistorySize()
        }
        // The person may have changed Login Items in System Settings; read the state again when RoomyDisk comes forward.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatus()
        }
    }

    private var lastCheckText: String {
        guard lastCheck > 0 else { return String(localized: "Not yet") }
        return Date(timeIntervalSince1970: lastCheck).formatted(.relative(presentation: .named))
    }

    /// Turns the launch agent on or off, and shows what the system answered. The toggle then follows the system's
    /// status, so it never shows on when the agent did not register.
    private func apply(_ on: Bool) {
        problem = nil
        do {
            try BackgroundCheckAgent.setEnabled(on)
        } catch {
            problem = String(format: String(localized: "RoomyDisk could not change background checks: %@"),
                             error.localizedDescription)
        }
        refreshStatus()
    }

    /// Reads the launch agent's status from the system and mirrors it in the settings.
    private func refreshStatus() {
        status = BackgroundCheckAgent.status
        enabled = isOn
    }

    private func loadHistorySize() {
        let store = AppEnvironment.scanHistory
        Task {
            historyBytes = await Task.detached(priority: .utility) { store.storedBytes() }.value
        }
    }

    /// A friendly line for the launch agent's status.
    static func statusText(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled:
            return String(localized: "The background check is on. It is listed under Login Items in System Settings.")
        case .requiresApproval:
            return String(localized: "Allow the background check under Login Items in System Settings to finish turning it on.")
        case .notFound:
            return String(localized: "This copy of RoomyDisk has no background check to turn on. Install RoomyDisk again and try once more.")
        default:
            return String(localized: "The background check is off.")
        }
    }
}
