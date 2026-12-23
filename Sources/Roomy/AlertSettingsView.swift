import AppKit
import RoomyCore
import SwiftUI

/// The Settings window, in tabs: the menu bar icon, the background junk check with the alerts, the watched folders,
/// updates, and the opt-in crash reports. Each tab has its own height, so the window fits it, and its form scrolls when a translation runs long.
struct AlertSettingsView: View {
    enum Tab: String {
        case general, checks, watch, usage, updates, privacy
    }

    /// The chosen tab, kept between openings. The screenshot tour sets it to show each tab.
    static let tabKey = "settingsTab"
    @AppStorage(tabKey, store: AppEnvironment.defaults) private var tab = Tab.general

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings()
                .frame(width: 480, height: 160)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)
            CheckSettings()
                .frame(width: 480, height: 370)
                .tabItem { Label("Checks & Alerts", systemImage: "bell.badge") }
                .tag(Tab.checks)
            WatchSettings()
                .frame(width: 480, height: 460)
                .tabItem { Label("Watched Folders", systemImage: "eye") }
                .tag(Tab.watch)
            UsageSettings()
                .frame(width: 480, height: 540)
                .tabItem { Label("Usage History", systemImage: "chart.xyaxis.line") }
                .tag(Tab.usage)
            UpdateSettings()
                .frame(width: 480, height: 160)
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
                .tag(Tab.updates)
            CrashReportSettings()
                .frame(width: 480, height: 240)
                .tabItem { Label("Privacy", systemImage: "lock.shield") }
                .tag(Tab.privacy)
        }
    }
}

/// The menu bar icon and what it shows.
private struct GeneralSettings: View {
    @AppStorage(MenuBarSettings.key, store: AppEnvironment.defaults) private var showInMenuBar = true
    @AppStorage(AutoCheckSettings.showAmountKey, store: AppEnvironment.defaults) private var showAmount = true
    @AppStorage(AutoCheckSettings.amountThresholdKey, store: AppEnvironment.defaults) private var amountThresholdGB = 1

    var body: some View {
        Form {
            Section {
                Toggle("Show in menu bar", isOn: $showInMenuBar)
                Toggle("Show what can be freed next to the icon", isOn: $showAmount)
                    .disabled(!showInMenuBar)
                Picker("Show it from", selection: $amountThresholdGB) {
                    ForEach([1, 2, 5, 10], id: \.self) { Text("\($0) GB").tag($0) }
                }
                .disabled(!showInMenuBar || !showAmount)
            }
        }
        .formStyle(.grouped)
    }
}

/// The background junk check, its notice, and the low-space warning.
private struct CheckSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AutoCheckSettings.intervalKey, store: AppEnvironment.defaults) private var interval = AutoCheckInterval.sixHours
    @AppStorage(AutoCheckSettings.notifyKey, store: AppEnvironment.defaults) private var notifyReclaimable = true
    @AppStorage(AutoCheckSettings.notifyThresholdKey, store: AppEnvironment.defaults) private var notifyThresholdGB = 5
    @AppStorage(LowSpaceNotifier.enabledKey, store: AppEnvironment.defaults) private var alertEnabled = true
    @AppStorage(LowSpaceNotifier.thresholdKey, store: AppEnvironment.defaults) private var thresholdGB = 10
    @State private var permissionDenied = false

    var body: some View {
        Form {
            Section {
                Picker("Check for junk", selection: $interval) {
                    ForEach(AutoCheckInterval.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: interval) { _, _ in model.autoCheck.reschedule() }
                Toggle("Tell me when junk can be freed", isOn: $notifyReclaimable)
                    .disabled(interval == .off)
                    .onChange(of: notifyReclaimable) { _, on in
                        guard on else { return }
                        Task { permissionDenied = !(await LowSpaceNotifier.requestPermission()) }
                    }
                Picker("Tell me above", selection: $notifyThresholdGB) {
                    ForEach([2, 5, 10, 20], id: \.self) { Text("\($0) GB").tag($0) }
                }
                .disabled(interval == .off || !notifyReclaimable)
            } footer: {
                Text("RoomyDisk looks at caches and logs now and then while it runs, not on a low battery or in Low Power Mode. Nothing is removed until you press Quick Clean in the menu bar. Notices come at most every 3 days.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Warn when the startup disk is almost full", isOn: $alertEnabled)
                    .onChange(of: alertEnabled) { _, on in
                        guard on else { return }
                        Task { permissionDenied = !(await LowSpaceNotifier.requestPermission()) }
                    }
                Picker("Warn below", selection: $thresholdGB) {
                    ForEach([5, 10, 20, 50, 100], id: \.self) { Text("\($0) GB free").tag($0) }
                }
                .disabled(!alertEnabled)
                if permissionDenied {
                    Text("Notifications for RoomyDisk are off. Turn them on in System Settings, under Notifications.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
        }
        .formStyle(.grouped)
        .motion(Motion.quick, value: permissionDenied)
    }
}

/// Usage History: the daily recording, the growth and full-disk alerts, and clearing the history.
private struct UsageSettings: View {
    @AppStorage(UsageMonitor.enabledKey, store: AppEnvironment.defaults) private var recording = true
    @AppStorage(UsageMonitor.jumpAlertKey, store: AppEnvironment.defaults) private var jumpAlert = true
    @AppStorage(UsageMonitor.jumpGBKey, store: AppEnvironment.defaults) private var jumpGB = 10
    @AppStorage(UsageMonitor.jumpPercentKey, store: AppEnvironment.defaults) private var jumpPercent = 5
    @AppStorage(UsageMonitor.fullAlertKey, store: AppEnvironment.defaults) private var fullAlert = true
    @AppStorage(UsageMonitor.fullDaysKey, store: AppEnvironment.defaults) private var fullDays = 30
    @AppStorage(UsageMonitor.hourlyEnabledKey, store: AppEnvironment.defaults) private var hourlyRecording = true
    /// Read so the rows update when the saved Premium flag changes; the launch options still win (see `isPremium`).
    @AppStorage(Entitlements.premiumKey, store: AppEnvironment.defaults) private var savedPremium = false
    @State private var permissionDenied = false
    @State private var confirmingClear = false

    /// Whether Premium is on, from the saved flag or the launch option that forces it.
    private var isPremium: Bool {
        _ = savedPremium
        return UsageMonitor.entitlements.isPremium
    }

    var body: some View {
        Form {
            Section {
                Toggle("Record disk usage every day", isOn: $recording)
                    .onChange(of: recording) { _, on in
                        if on { UsageMonitor.shared.start() } else { UsageMonitor.shared.stop() }
                    }
                if isPremium {
                    Toggle("Also record every hour (last 7 days)", isOn: $hourlyRecording)
                        .disabled(!recording)
                        // The first hourly reading is taken at once, not at the next scheduled hour.
                        .onChange(of: hourlyRecording) { _, on in
                            if on { Task { await UsageMonitor.shared.recordNow() } }
                        }
                } else {
                    HStack {
                        Label("Hourly tracking", systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Premium")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(LinearGradient.usageHistory))
                            .foregroundStyle(.white)
                    }
                    .help("Hourly readings of the last week are part of RoomyDisk Premium.")
                }
            } footer: {
                Text("RoomyDisk notes how full each disk is once a day while it runs, and in the background check. The history stays on this Mac for two years.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle("Alert when a disk grows quickly", isOn: $jumpAlert)
                    .disabled(!recording)
                    .onChange(of: jumpAlert) { _, on in
                        guard on else { return }
                        Task { permissionDenied = !(await LowSpaceNotifier.requestPermission()) }
                    }
                Picker("Grows by more than", selection: $jumpGB) {
                    ForEach([5, 10, 20, 50], id: \.self) { Text("\($0) GB").tag($0) }
                }
                .disabled(!recording || !jumpAlert)
                Picker("Or more than", selection: $jumpPercent) {
                    ForEach([2, 5, 10, 20], id: \.self) { Text("\($0)% of the disk").tag($0) }
                }
                .disabled(!recording || !jumpAlert)
            }
            Section {
                Toggle("Warn when a disk will be full soon", isOn: $fullAlert)
                    .disabled(!recording)
                    .onChange(of: fullAlert) { _, on in
                        guard on else { return }
                        Task { permissionDenied = !(await LowSpaceNotifier.requestPermission()) }
                    }
                Picker("Warn when full within", selection: $fullDays) {
                    ForEach([7, 14, 30, 60, 90], id: \.self) { Text("\($0) days").tag($0) }
                }
                .disabled(!recording || !fullAlert)
                if permissionDenied {
                    Text("Notifications for RoomyDisk are off. Turn them on in System Settings, under Notifications.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
            Section {
                if MainWindow.model != nil {
                    Button("Show Usage History") {
                        MainWindow.model?.openUsageHistory()
                        MainWindow.bringForward()
                    }
                }
                Button("Clear History…", role: .destructive) { confirmingClear = true }
            }
        }
        .formStyle(.grouped)
        .motion(Motion.quick, value: permissionDenied)
        .confirmationDialog("Clear the usage history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { clearHistory() }
        } message: {
            Text("The daily records of every disk are removed. This cannot be undone.")
        }
    }

    /// Empties the history: through the open screen's model when there is one, otherwise the file itself.
    private func clearHistory() {
        if let model = MainWindow.model {
            model.usageHistory.clear()
        } else {
            try? AppEnvironment.usageHistoryStore.clear()
            try? AppEnvironment.usageHistoryStore.hourly.clear()
            UsageMonitor.clearAlertRecord()
        }
    }
}

/// Automatic updates, which only a signed release build has.
private struct UpdateSettings: View {
    @ObservedObject private var updater = AppUpdater.shared

    var body: some View {
        Form {
            if updater.isAvailable {
                Section {
                    Toggle("Check for updates automatically", isOn: $updater.automaticallyChecks)
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheck)
                } footer: {
                    Text("Updates are signed and checked before they are installed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    Text("This copy of RoomyDisk doesn't look for updates. New versions are on GitHub.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("RoomyDisk on GitHub") { NSWorkspace.shared.open(About.projectURL) }
                }
            }
        }
        .formStyle(.grouped)
    }
}
