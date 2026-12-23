import AppKit
import SwiftUI
import UserNotifications

/// The app. `main.swift` starts it, unless the background check runs instead.
struct RoomyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @State private var menuDisks = MenuBarDiskModel()
    @AppStorage(MenuBarSettings.key, store: AppEnvironment.defaults) private var showInMenuBar = true

    var body: some Scene {
        WindowGroup("RoomyDisk", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 960, minHeight: 600)
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About RoomyDisk") { About.show() }
                CheckForUpdatesButton()
            }
            HelpCommands(model: model)
            CommandGroup(after: .newItem) {
                Button("Choose Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o")
                Button("Rescan") { model.rescan() }
                    .keyboardShortcut("r")
                    .disabled(model.tree == nil)
                Button("Export as CSV…") { model.exportCSV(depth: 1) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.tree == nil)
                Button("Save Space Report…") { model.exportSpaceReport() }
                    .disabled(model.tree == nil)
                Divider()
                // Like Finder: ⌘⌫ asks to move the selected item to the Trash.
                Button("Move to Trash") { model.trashSelection() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!model.canTrashSelection)
                Divider()
                Button("Smart Clean…") { model.openSmartClean() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Find Duplicates…") { model.openDuplicates() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Uninstall Apps…") { model.openUninstaller(section: .apps) }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                Button("Login Items…") { model.openUninstaller(section: .loginItems) }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                Button("Space Hunters…") { model.openSpaceHunters() }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Button("Free Up Cloud Space…") { model.openCloudSpace() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Back Up Old Files to the Cloud…") { model.openCloudBackup() }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                Button("Folder Limits…") { model.openFolderLimits() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Auto Clean…") { model.openAutoClean() }
                Button("Developer Space…") { model.openDeveloperSpace() }
                    .keyboardShortcut("y", modifiers: [.command, .shift])
                Button("Disk Health…") { model.openDiskHealth() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Space Changes…") { model.openSpaceChanges() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Usage History…") { model.openUsageHistory() }
                Button("Space Freed History…") { model.openHistory() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
            }
            CommandGroup(after: .toolbar) {
                Button("Enclosing Folder") { model.goUp() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                Button("Quick Look") { model.toggleQuickLook() }
                    .keyboardShortcut("y")
                    .disabled(model.selection == nil)
                Button("What Is This?") { if let node = model.selection { model.explainItem(node) } }
                    .keyboardShortcut("i")
                    .disabled(model.selection == nil)
                Divider()
                Picker("Map", selection: Binding(get: { model.mapStyle }, set: { model.mapStyle = $0 })) {
                    ForEach(MapStyle.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
            }
        }

        Window("Donate", id: "donate") {
            DonateView()
        }
        .windowResizability(.contentSize)

        Window("Crash Reports", id: CrashReportsModel.windowID) {
            CrashReportsView()
        }
        .defaultSize(width: 860, height: 560)

        MenuBarExtra(isInserted: AppEnvironment.isBackgroundCheck ? .constant(false) : $showInMenuBar) {
            MenuBarView()
                .environment(model)
                .environment(menuDisks)
        } label: {
            MenuBarLabel()
                .environment(model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            AlertSettingsView()
                .environment(model)
        }
    }
}

struct HelpCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Lets a notification click open the main window when no window or menu bar icon is around.
        let _ = MainWindow.openAction = openWindow
        CommandGroup(replacing: .help) {
            Button("What's New in RoomyDisk") { model.openWhatsNew() }
            Divider()
            Button("Email Us…") { About.emailSupport() }
            Button("Donate…") { openWindow(id: "donate") }
            Button("Crash Reports…") { openWindow(id: CrashReportsModel.windowID) }
            Divider()
            Button("RoomyDisk on GitHub") { NSWorkspace.shared.open(About.projectURL) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        MainActor.assumeIsolated { _ = AppUpdater.shared }
        UNUserNotificationCenter.current().delegate = self
        MainActor.assumeIsolated { UninstallService.register() }
        MainActor.assumeIsolated { CrashReportsModel.shared.start() }
    }

    /// Quitting while Shrink Videos works asks first, then stops it and waits until the current video is cleaned up,
    /// so no unfinished file is left and an original is never left half replaced.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let shrink = MainWindow.model?.shrinkVideos else { return .terminateNow }
            // A quit already under way answers once, when it is done; asking again would reply twice.
            guard shrink.quitGate.begin() else { return .terminateLater }
            guard shrink.isWorking else {
                shrink.quitGate.cancel()
                return .terminateNow
            }
            let alert = NSAlert()
            alert.messageText = String(localized: "Stop shrinking videos and quit?")
            alert.informativeText = String(localized: "The video being shrunk now is left as it was. Videos already shrunk stay shrunk.")
            alert.addButton(withTitle: String(localized: "Stop and Quit"))
            alert.addButton(withTitle: String(localized: "Keep Shrinking"))
            guard alert.runModal() == .alertFirstButtonReturn else {
                shrink.quitGate.cancel()
                return .terminateCancel
            }
            // It may have finished while the alert was open.
            guard shrink.isWorking else { return .terminateNow }
            let gate = shrink.quitGate
            shrink.stop(quitting: true) { gate.reply { NSApp.reply(toApplicationShouldTerminate: true) } }
            return .terminateLater
        }
    }

    // Keep running with the menu bar icon after the last window closes.
    // The flow test closes the window on purpose, to check a notification click opens a new one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !MenuBarSettings.isShown && !AppEnvironment.isFlowTest
    }

    /// A click on the low-space notification brings RoomyDisk forward; one on the "can free" notice opens Smart Clean,
    /// and one on the failing disk notice opens Disk Health. This works with the menu bar icon hidden too.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        // A new crash report opens its own window rather than a sheet of the main one.
        if response.notification.request.identifier == CrashReportsModel.noticeIdentifier {
            Task { @MainActor in
                NSApp.activate(ignoringOtherApps: true)
                MainWindow.openAction?(id: CrashReportsModel.windowID)
            }
            completionHandler()
            return
        }
        let route = Self.route(forNotification: response.notification.request.identifier)
        Task { @MainActor in MainWindow.show(route) }
        completionHandler()
    }

    /// Where a click on the notification with this identifier leads.
    static func route(forNotification identifier: String) -> MainWindow.Route {
        let growthPrefix = GrowthAlertNotifier.identifierPrefix
        if identifier.hasPrefix(growthPrefix) {
            return .watchedFolder(String(identifier.dropFirst(growthPrefix.count)))
        }
        if identifier.hasPrefix(FolderLimitWatch.identifierPrefix) { return .folderLimits }
        if identifier.hasPrefix(UsageMonitor.identifierPrefix) {
            return .usageHistory(String(identifier.dropFirst(UsageMonitor.identifierPrefix.count)))
        }
        if identifier.hasPrefix(AutoCleanWatch.identifierPrefix) { return .autoClean }
        switch identifier {
        case LowSpaceNotifier.reclaimableIdentifier: return .smartClean
        case DiskHealthNotifier.identifier: return .diskHealth
        default: return .main
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
