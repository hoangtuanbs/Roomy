import AppKit
import RoomyCore
import SwiftUI

/// Developer option for CI: `RoomyDisk --scan <folder> --tour <dir>` waits for the scan, then saves a PNG of each
/// main screen into <dir> (treemap, rings, Smart Clean, Duplicates, Uninstaller, Space Hunters, Cloud Space, Cloud Backup, Disk Health, Disk overview,
/// the menu bar popover with Quick Clean, Space Freed history, Usage History, each Settings tab and Crash Reports) and quits.
/// It only opens screens; nothing is ticked, moved or removed.
@MainActor
enum ScreenTour {
    static func run(model: AppModel, into directory: String) {
        watchMainThread()
        Task { @MainActor in
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            @MainActor func shot(_ name: String, wait seconds: Double = 2) async {
                try? await Task.sleep(for: .seconds(seconds))
                save(to: (directory as NSString).appendingPathComponent(name + ".png"))
            }
            @MainActor func waitWhile(_ busy: () -> Bool, limit: Double = 60) async {
                let start = Date()
                while busy() && Date().timeIntervalSince(start) < limit {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }

            try? await Task.sleep(for: .seconds(1))
            await waitWhile { model.state.isScanning || model.isRefreshing }
            NSApplication.shared.activate(ignoringOtherApps: true)

            model.mapStyle = .treemap
            await shot("1-main-treemap")
            model.mapStyle = .rings
            await shot("2-main-rings")
            model.mapStyle = .treemap

            model.openSmartClean()
            await waitWhile { model.smartClean.isBusy }
            await shot("3-smart-clean")
            model.showSmartClean = false

            try? await Task.sleep(for: .seconds(1))
            model.openDuplicates()
            await waitWhile { model.duplicates.isBusy }
            await shot("4-duplicates")
            model.showDuplicates = false

            try? await Task.sleep(for: .seconds(1))
            model.openUninstaller()
            await waitWhile { model.uninstaller.isBusy }
            await shot("5-uninstaller", wait: 3)
            model.uninstaller.section = .loginItems
            await waitWhile({ !model.loginItems.loaded }, limit: 30)
            await shot("17-login-items", wait: 2)
            model.uninstaller.section = .installers
            await waitWhile({ !model.receipts.loaded }, limit: 60)
            await shot("18-installers", wait: 2)
            model.uninstaller.section = .updates
            await shot("19-updates", wait: 2)
            model.uninstaller.section = .apps
            model.showUninstaller = false

            // Space Hunters looks in the sample folder only, so the tour never reads the real Messages, Group Containers,
            // Photos libraries or Movies folders (which would trigger macOS privacy prompts).
            try? await Task.sleep(for: .seconds(1))
            model.spaceHunters.homeOverride = model.tree?.rootPath
            model.openSpaceHunters()
            await waitWhile({ model.spaceHunters.isBusy }, limit: 40)
            await shot("7-space-hunters", wait: 2.5)
            model.showSpaceHunters = false
            model.spaceHunters.homeOverride = nil

            try? await Task.sleep(for: .seconds(1))
            model.openCloudSpace()
            await waitWhile({ model.cloudSpace.isBusy }, limit: 40)
            await shot("8-cloud-space", wait: 2)
            model.showCloudSpace = false

            // Cloud Backup on the sample folder, with the clock a year ahead and a small minimum so its sample files
            // count as big and forgotten. Only the review is shown; nothing is moved.
            try? await Task.sleep(for: .seconds(1))
            let backup = model.cloudBackup
            backup.rootsOverride = model.tree.map { [$0.rootPath] }
            backup.minimumBytesOverride = 5_000_000
            backup.now = { Date().addingTimeInterval(400 * 86_400) }
            model.openCloudBackup()
            await waitWhile({ backup.isBusy }, limit: 40)
            print("tour: cloud backup found \(backup.items.count) files in \(backup.findings.groups.count) folders")
            await shot("15-cloud-backup", wait: 2.5)
            model.showCloudBackup = false
            backup.rootsOverride = nil
            backup.minimumBytesOverride = nil
            backup.now = { Date() }

            // Folder Limits on the sample folder, with a limit a fifth under what it holds, so the bar shows it over and
            // the plan lists what would move. The rule is kept in the tour's own folder and removed after the shot.
            let limits = model.folderLimits
            for rule in limits.rules { limits.remove(rule.id) }
            if let root = model.tree?.rootPath, limits.add(folder: root), let added = limits.rules.last {
                await waitWhile({ limits.isBusy }, limit: 40)
                var rule = added
                rule.limitBytes = max(1_000_000, (limits.usage[added.id] ?? 0) * 4 / 5)
                limits.update(rule)
                await waitWhile({ limits.isBusy }, limit: 40)
                limits.reviewing = rule.id
                model.openFolderLimits()
                await waitWhile({ limits.isBusy }, limit: 40)
                await shot("25-folder-limits", wait: 2.5)
                model.showFolderLimits = false
                limits.reviewing = nil
                for rule in limits.rules { limits.remove(rule.id) }
            }

            // Auto Clean with a build artifacts rule over the sample folder, its preview open. It is never turned on, so
            // nothing moves; the rule is kept in the tour's own folder and removed after the shot.
            let auto = model.autoClean
            for rule in auto.rules { auto.remove(rule.id) }
            if let root = model.tree?.rootPath, let rule = auto.add(.buildArtifacts, folders: [root]) {
                model.openAutoClean()
                await waitWhile({ auto.isBusy }, limit: 40)
                auto.previewing = rule.id
                await shot("26-auto-clean", wait: 2.5)
                model.showAutoClean = false
                for rule in auto.rules { auto.remove(rule.id) }
            }

            // Developer Space on the same sample folder. The tools this runner may not have show as calm rows, and
            // nothing is ticked or removed.
            // The projects and virtual machines are looked for in the sample folder only, and the tools are the fakes
            // of the flow test, so the tour never reads home or runs Docker, Xcode or Homebrew.
            try? await Task.sleep(for: .seconds(1))
            let developer = model.developerSpace
            developer.rootsOverride = model.tree.map { [$0.rootPath] }
            developer.machinesOverride = model.tree?.rootPath
            model.openDeveloperSpace()
            await waitWhile({ developer.isBusy }, limit: 60)
            print("tour: developer space found \(developer.projects.count) old projects")
            await shot("24-developer-space", wait: 2.5)
            model.showDeveloperSpace = false
            developer.scanTree = nil
            developer.rootsOverride = nil
            developer.machinesOverride = nil

            try? await Task.sleep(for: .seconds(1))
            model.openDiskHealth()
            await waitWhile({ model.diskHealth.isBusy }, limit: 40)
            for report in model.diskHealth.reports {
                print("tour: disk health \(report.id) \(report.name): \(report.verdict.title), SMART \(report.smart.title), "
                      + "\(report.interconnect ?? "?"), internal \(report.isInternal.map { $0 ? "yes" : "no" } ?? "?"), volumes \(report.volumeNames)")
            }
            await shot("12-disk-health", wait: 2.5)
            model.showDiskHealth = false

            await historyShots(model: model, shot: shot)
            await usageHistoryShots(model: model, shot: shot)

            if let tree = model.tree, let dmg = tree.index(ofPath: tree.rootPath + "/Projects/app/build.dmg") {
                model.explainItem(dmg)
                await shot("22-what-is-this", wait: 1.5)
                model.showExplain = false
                try? await Task.sleep(for: .seconds(1))
            }

            // Selecting a file puts its File Info in the right panel. Nothing is moved; the selection is cleared again.
            if let tree = model.tree, let dmg = tree.index(ofPath: tree.rootPath + "/Projects/app/build.dmg") {
                model.selection = dmg
                await shot("25-file-info", wait: 2.5)
                // The question before a file goes to the Trash. It is only asked, never answered.
                model.requestTrash(dmg)
                await shot("26-trash-confirm", wait: 1.5)
                model.trashRequest = nil
                try? await Task.sleep(for: .seconds(0.5))
                model.selection = nil
                try? await Task.sleep(for: .seconds(1))
            }

            await accuracyShots(model: model, shot: shot)

            await menuBarShots(model: model, directory: directory)

            // The first-run welcome on its first page, as a new user sees it. Nothing is changed.
            model.onboarding.open(.firstRun)
            model.welcomeIsPreview = true
            model.showOnboarding = true
            await shot("23-welcome", wait: 2)
            model.showOnboarding = false

            await shot("6-main-after-sheets", wait: 1.5)
            NSApplication.shared.terminate(nil)
        }
    }

    /// The Space Freed history, by date with one clean opened and by tool. When this Mac has no history of its own
    /// it shows made-up cleans, kept in memory only.
    private static func historyShots(model: AppModel, shot: @MainActor (String, Double) async -> Void) async {
        try? await Task.sleep(for: .seconds(1))
        model.openHistory()
        let start = Date()
        while !model.history.loaded && Date().timeIntervalSince(start) < 20 {
            try? await Task.sleep(for: .milliseconds(250))
        }
        if model.history.history.entries.isEmpty { model.history.show(sampleHistory()) }
        print("tour: history has \(model.history.history.entries.count) cleans, \(model.history.history.freedBytes) bytes")
        if let first = model.history.history.entries.first { model.history.expanded = ["entry-\(first.id)"] }
        await shot("20-space-freed", 2)
        model.history.grouping = .tool
        if let top = model.history.history.tools.first { model.history.expanded = ["tool-" + top.id] }
        await shot("21-space-freed-by-tool", 1.5)
        model.history.grouping = .date
        model.history.expanded = []
        model.showHistory = false
    }

    /// Usage History with made-up daily samples written into the tour's own folder: the startup disk over a quarter,
    /// then a year, then the backup drive. The history is also what the menu bar sparkline shot shows.
    private static func usageHistoryShots(model: AppModel, shot: @MainActor (String, Double) async -> Void) async {
        try? AppEnvironment.usageHistoryStore.save(UsageHistoryDemo.history(now: Date()))
        let hourlyDemo = UsageHistoryDemo.hourly(now: Date())
        try? AppEnvironment.usageHistoryStore.hourly.save(hourlyDemo)
        model.openUsageHistory()
        let start = Date()
        while !model.usageHistory.loaded && Date().timeIntervalSince(start) < 20 {
            try? await Task.sleep(for: .milliseconds(250))
        }
        if model.usageHistory.history.isEmpty { model.usageHistory.show(UsageHistoryDemo.history(), hourly: hourlyDemo) }
        if model.usageHistory.hourlyHistory.isEmpty {
            model.usageHistory.show(model.usageHistory.history, hourly: hourlyDemo)
        }
        let volumes = model.usageHistory.history.volumes
        for volume in volumes {
            print("tour: usage history \(volume.name) has \(volume.samples.count) samples")
        }
        print("tour: usage history shows \(volumes.count) volumes")

        model.usageHistory.range = .quarter
        await shot("27-usage-history", 2.5)
        model.usageHistory.range = .year
        await shot("28-usage-history-year", 2)
        if volumes.count > 1 { model.usageHistory.selectedVolumeID = volumes[1].id }
        await shot("29-usage-history-backup", 2)

        // Hourly: the startup disk again, with Premium on, then the last day, then the same week as a free copy sees it.
        model.usageHistory.selectedVolumeID = nil
        model.usageHistory.isPremium = true
        model.usageHistory.range = .weekHourly
        print("tour: usage history hourly week has \(model.usageHistory.samples.count) samples "
              + "(\(model.usageHistory.hourlyHistory.volumes.first?.samples.count ?? 0) recorded)")
        await shot("31-usage-history-hourly", 2.5)
        model.usageHistory.range = .hours24
        print("tour: usage history last 24 hours has \(model.usageHistory.samples.count) samples")
        await shot("32-usage-history-24h", 2)
        model.usageHistory.isPremium = false
        model.usageHistory.range = .weekHourly
        print("tour: usage history locked for a free copy: \(model.usageHistory.isLocked)")
        await shot("33-usage-history-locked", 2)

        model.usageHistory.isPremium = UsageMonitor.entitlements.isPremium
        model.usageHistory.range = .month
        model.showUsageHistory = false
    }

    private static func sampleHistory() -> [CleanupReport] {
        let day: TimeInterval = 86_400
        let now = Date()
        func moved(_ path: String, _ megabytes: Double) -> CleanupResult {
            CleanupResult(path: NSHomeDirectory() + path, bytes: Int64(megabytes * 1_000_000), trashedTo: nil, error: nil)
        }
        return [
            CleanupReport(date: now.addingTimeInterval(-300 * day), results: [moved("/Library/Caches/com.example.old", 900)], tool: .smartClean),
            CleanupReport(date: now.addingTimeInterval(-200 * day), results: [moved("/Downloads/Installer.dmg", 2_400)], tool: .spaceHunters),
            CleanupReport(date: now.addingTimeInterval(-150 * day), results: [moved("/Applications/Old Editor.app", 1_300),
                                                                             moved("/Library/Application Support/Old Editor", 600)], tool: .uninstaller),
            CleanupReport(date: now.addingTimeInterval(-95 * day), results: [moved("/Library/Caches/com.example.browser", 1_800)], tool: .smartClean),
            CleanupReport(date: now.addingTimeInterval(-60 * day), results: [moved("/Movies/holiday copy.mov", 3_100)], tool: .duplicates),
            CleanupReport(date: now.addingTimeInterval(-33 * day), results: [moved("/Library/Logs/DiagnosticReports", 450)], tool: .quickClean),
            CleanupReport(date: now.addingTimeInterval(-1 * day), results: [moved("/Projects/app/build.dmg", 1_200)], tool: .review),
            CleanupReport(date: now.addingTimeInterval(-600), results: [moved("/Library/Caches/com.example.flowcache", 2_050),
                                                                       moved("/Library/Logs/FlowExample", 320),
                                                                       moved("/Library/Developer/Xcode/DerivedData", 4_700)], tool: .smartClean),
        ]
    }

    /// A clone selected in the list, with what it shares in the caption, and the disk overview after "Free Purgeable
    /// Space", run with a pretend releaser so macOS is never asked to free anything.
    private static func accuracyShots(model: AppModel, shot: @MainActor (String, Double) async -> Void) async {
        if let tree = model.tree,
           let clone = (0..<ScanTree.Index(tree.count)).first(where: { tree.flags($0).contains(.clone) && tree.clones[$0]?.carriesShared == false }) {
            if let folder = tree.parent(clone) { model.open(folder) }
            try? await Task.sleep(for: .seconds(0.5))
            model.selection = clone
            print("tour: clone \(tree.path(of: clone)): \(SpaceNotes.clone(clone, in: tree))")
            await shot("15-clone-detail", 1.5)
            model.selection = nil
            model.goUp()
        } else {
            print("tour: no clone in the scan")
            await shot("15-clone-detail", 0.5)
        }

        let disk = model.diskOverview
        disk.releaser = RehearsalReleaser()
        model.refreshDiskOverview()
        try? await Task.sleep(for: .seconds(1))
        disk.freePurgeable(scanned: model.scannedBytes)
        let start = Date()
        while !(disk.purge != .idle && !disk.purge.isRunning) && Date().timeIntervalSince(start) < 20 {
            try? await Task.sleep(for: .milliseconds(250))
        }
        print("tour: free purgeable space: \(disk.purge)")
        await shot("16-purgeable-freed", 2)
        disk.dismissPurgeResult()
        disk.releaser = TimeMachineThinner()
    }

    /// The menu bar popover after one background check and its Quick Clean confirmation, each shown in a
    /// plain window because the menu bar can't be captured, then Settings. The confirmation is only shown and then
    /// cancelled.
    private static func menuBarShots(model: AppModel, directory: String) async {
        try? await Task.sleep(for: .seconds(1))
        model.autoCheck.check()
        let start = Date()
        while model.autoCheck.isChecking && Date().timeIntervalSince(start) < 40 {
            try? await Task.sleep(for: .milliseconds(250))
        }
        print("tour: background check found \(model.autoCheck.reclaimable) bytes in \(model.autoCheck.quickCleanItems.count) items")
        func path(_ name: String) -> String { (directory as NSString).appendingPathComponent(name + ".png") }

        let popover = hostingWindow(MenuBarView().environment(model).environment(MenuBarDiskModel()), title: "RoomyDisk menu bar")
        try? await Task.sleep(for: .seconds(2))
        save(to: path("9-menu-bar"), window: popover)
        if !model.autoCheck.quickCleanItems.isEmpty {
            model.autoCheck.askToClean()
            try? await Task.sleep(for: .seconds(1.5))
            save(to: path("10-menu-bar-confirm"), window: popover)
            model.autoCheck.cancelClean()
        }
        popover.close()

        await settingsShots(path: path)
        await crashReportsShot(path: path)
    }

    /// The Crash Reports window with one made-up report, kept in the tour's temporary folder. The setting itself
    /// is left as it is.
    private static func crashReportsShot(path: (String) -> String) async {
        let payload = Data("""
            {"crashDiagnostics": [{"diagnosticMetaData": {"appVersion": "0.2.0", "appBuildVersion": "130", "exceptionType": 1,
              "signal": 11, "osVersion": "macOS 15.2 (24C101)", "platformArchitecture": "arm64",
              "terminationReason": "Namespace SIGNAL, Code 11 Segmentation fault: 11"},
              "callStackTree": {"callStacks": [{"threadAttributed": true, "callStackRootFrames": [{"binaryName": "RoomyDisk",
                "offsetIntoBinaryTextSegment": 74565, "subFrames": [{"binaryName": "SwiftUI", "offsetIntoBinaryTextSegment": 9102}]}]}]}}]}
            """.utf8)
        let store = AppEnvironment.crashReportStore
        // A fresh folder: the list of reports seen before would keep the made-up one out on a second tour.
        try? FileManager.default.removeItem(at: store.directory)
        try? store.add(CrashReportParser.reports(fromPayload: payload, receivedAt: Date(), homePath: AppEnvironment.home))
        CrashReportsModel.shared.reload()
        let window = hostingWindow(CrashReportsView().frame(width: 860, height: 560), title: "Crash Reports")
        try? await Task.sleep(for: .seconds(2))
        save(to: path("33-crash-reports"), window: window)
        window.close()
        try? FileManager.default.removeItem(at: store.directory)
        CrashReportsModel.shared.reload()
    }

    /// The real Settings window, opened through the RoomyDisk menu as a click on Settings… would, on each tab.
    private static func settingsShots(path: (String) -> String) async {
        let defaults = AppEnvironment.defaults
        let tabs: [(AlertSettingsView.Tab, String)] = [(.general, "11-settings"), (.checks, "13-settings-checks"),
                                                       (.updates, "14-settings-updates"), (.usage, "30-settings-usage"),
                                                       (.privacy, "31-settings-privacy")]
        defaults.set(AlertSettingsView.Tab.general.rawValue, forKey: AlertSettingsView.tabKey)
        let before = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        if let menu = NSApplication.shared.mainMenu?.items.first?.submenu,
           let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
            menu.performActionForItem(at: index)
        }
        try? await Task.sleep(for: .seconds(1.5))
        let windows = NSApplication.shared.windows
        print("tour: windows \(windows.map { "\($0.identifier?.rawValue ?? "-") \($0.isVisible ? "visible" : "hidden")" })")
        guard let settings = windows.first(where: {
            $0.isVisible && (!before.contains(ObjectIdentifier($0)) || $0.identifier?.rawValue.contains("Settings") == true)
        }) else {
            FileHandle.standardError.write(Data("tour: the Settings window did not open\n".utf8))
            return
        }
        for (tab, name) in tabs {
            defaults.set(tab.rawValue, forKey: AlertSettingsView.tabKey)
            try? await Task.sleep(for: .seconds(1.5))
            print("tour: settings \(tab.rawValue) is \(Int(settings.frame.width))x\(Int(settings.frame.height))")
            save(to: path(name), window: settings)
        }
        defaults.set(AlertSettingsView.Tab.general.rawValue, forKey: AlertSettingsView.tabKey)
        settings.close()
        try? await Task.sleep(for: .seconds(0.5))
    }

    private static func hostingWindow<Content: View>(_ view: Content, title: String) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.isReleasedWhenClosed = false
        window.styleMask.remove(.resizable)
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// Logs when the main thread stops answering for 5 seconds, so a hang on a build machine shows in the log.
    private static func watchMainThread() {
        let thread = Thread {
            while true {
                Thread.sleep(forTimeInterval: 10)
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + 5) == .timedOut {
                    FileHandle.standardError.write(Data("tour: the main thread has not answered for 5 seconds\n".utf8))
                }
            }
        }
        thread.start()
    }

    /// Captures the main window by its window number (no screen recording permission is needed for the app's own
    /// windows), and draws an attached sheet on top of it where it sits on screen.
    private static func save(to path: String, window chosen: NSWindow? = nil) {
        guard let window = chosen ?? NSApplication.shared.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let base = capture(window) else {
            FileHandle.standardError.write(Data("tour: could not capture \(path)\n".utf8))
            return
        }
        var image = base
        if let sheet = window.attachedSheet, let sheetImage = capture(sheet) {
            let scale = CGFloat(base.width) / window.frame.width
            let size = CGSize(width: base.width, height: base.height)
            if let context = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.draw(base, in: CGRect(origin: .zero, size: size))
                let x = (sheet.frame.minX - window.frame.minX) * scale
                let y = (sheet.frame.minY - window.frame.minY) * scale
                context.draw(sheetImage, in: CGRect(x: x, y: y, width: CGFloat(sheetImage.width), height: CGFloat(sheetImage.height)))
                if let combined = context.makeImage() { image = combined }
            }
        }
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("tour: saved \(path) (\(image.width)x\(image.height)\(window.attachedSheet == nil ? "" : ", with sheet"))")
    }

    /// Draws the window's views into a bitmap. This doesn't go through the window server, so it works on
    /// build machines where screen capture returns blank images.
    private static func capture(_ window: NSWindow) -> CGImage? {
        guard let frameView = window.contentView?.superview,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return nil }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        return rep.cgImage
    }
}
