import AppKit
import Foundation
import RoomyCore
import ServiceManagement

/// The settings and the record of the background check, kept in `AppEnvironment.defaults`.
enum BackgroundCheckSettings {
    static let enabledKey = "backgroundCheckEnabled"
    static let frequencyKey = "backgroundCheckFrequency"
    static let lastCheckKey = "backgroundLastCheck"
    /// The folder the app last scanned; the background check looks at it.
    static let lastScanKey = "lastScanPath"

    static var frequency: BackgroundCheckFrequency {
        AppEnvironment.defaults.string(forKey: frequencyKey).flatMap(BackgroundCheckFrequency.init(rawValue:)) ?? .daily
    }

    /// When the last background check finished, or nil when none has.
    static var lastCheck: Date? {
        (AppEnvironment.defaults.object(forKey: lastCheckKey) as? Double).map { Date(timeIntervalSince1970: $0) }
    }
}

/// What one background check did.
enum BackgroundCheckResult: Equatable {
    /// No folder has been scanned yet, or it is gone.
    case nothingToCheck
    /// The folder was checked. `quick` is false when it needed a full scan; `alerts` notices went out.
    case checked(quick: Bool, alerts: Int)
    /// The check did not finish in time, or the scan failed. Nothing is recorded, so the next wake tries again.
    case gaveUp
}

/// The background check: brings the last scanned folder up to date (a quick rescan when the saved scan allows it,
/// otherwise a full scan), records its sizes, sends the growth and low-space alerts, saves the scan for the app, and
/// records when it ran. It removes nothing and shows no window.
enum BackgroundChecker {
    /// Checks `root`, or the last scanned folder when nil. The whole check gives up after `timeLimit` seconds.
    static func run(root: String? = nil, now: Date = Date(), timeLimit: TimeInterval = BackgroundCheckPolicy.timeLimit,
                    cache: ScanCache = AppEnvironment.scanCache,
                    history: ScanHistoryStore = AppEnvironment.scanHistory) async -> BackgroundCheckResult {
        guard let path = root ?? AppEnvironment.defaults.string(forKey: BackgroundCheckSettings.lastScanKey) else {
            return .nothingToCheck
        }
        let folder = DiskScanner.standardize(path)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            return .nothingToCheck
        }

        // Background priority: the check yields to whatever the person is doing.
        let work = Task(priority: .utility) { () -> (tree: ScanTree, quick: Bool)? in
            if let snapshot = cache.load(root: folder) {
                let saved = ScanTree(snapshot: snapshot)
                if case .patched(_)? = try? await QuickRescan.run(saved) { return (saved, true) }
            }
            guard let scanned = try? await DiskScanner().scan(root: folder) else { return nil }
            return (scanned, false)
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(timeLimit))
            work.cancel()
        }
        let outcome = await work.value
        deadline.cancel()
        guard let outcome, !work.isCancelled else { return .gaveUp }
        let tree = outcome.tree

        // A partial scan is neither recorded nor saved: the app's cache keeps the last complete scan.
        guard tree.isComplete else { return .gaveUp }
        let alerts = await GrowthAlertChecker.record(FolderSizes(tree: tree, date: now), in: history)
        try? cache.save(tree.snapshot(scannedAt: now))
        if let free = DiskSpace.read(forPath: "/", scanned: 0)?.availableForImportantUsage {
            await MainActor.run { LowSpaceNotifier.checkStartupDisk(free: free) }
        }
        AppEnvironment.defaults.set(now.timeIntervalSince1970, forKey: BackgroundCheckSettings.lastCheckKey)
        return .checked(quick: outcome.quick, alerts: alerts)
    }
}

/// What `RoomyDisk --background-check` does when the launch agent starts it: it leaves when RoomyDisk is already open
/// or a weekly check is not due yet, and otherwise runs one check and quits. It never shows a window or a Dock icon.
@MainActor
enum BackgroundCheckMode {
    /// Keeps the process out of the Dock, before any window could appear.
    static func prepare() {
        NSApp.setActivationPolicy(.prohibited)
    }

    static func run() {
        NSApp.windows.forEach { $0.orderOut(nil) }
        let bundleID = Bundle.main.bundleIdentifier ?? "io.github.hoangtuanbs.Roomy"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0 != NSRunningApplication.current }
        guard others.isEmpty else {
            print("roomy: background check left to the open RoomyDisk")
            NSApp.terminate(nil)
            return
        }
        let frequency = BackgroundCheckSettings.frequency
        guard BackgroundCheckPolicy.isDue(frequency, lastCheck: BackgroundCheckSettings.lastCheck, now: Date()) else {
            print("roomy: background check not due yet (\(frequency.rawValue))")
            NSApp.terminate(nil)
            return
        }
        Task {
            let result = await BackgroundChecker.run()
            print("roomy: background check finished: \(result)")
            NSApp.terminate(nil)
        }
    }
}

/// Registers the background check's launch agent with the system, so it appears under System Settings › General ›
/// Login Items, where it can be turned off. The flow test never registers anything; it only logs what it would do.
@MainActor
enum BackgroundCheckAgent {
    static let plistName = "io.github.hoangtuanbs.Roomy.background.plist"

    static var status: SMAppService.Status {
        AppEnvironment.isFlowTest ? .notRegistered : SMAppService.agent(plistName: plistName).status
    }

    /// Registers or unregisters the launch agent. Throws what the system reports when it cannot.
    static func setEnabled(_ on: Bool) throws {
        guard !AppEnvironment.isFlowTest else {
            print("flow: note background check: would \(on ? "register" : "unregister") \(plistName), not in the flow test")
            return
        }
        let service = SMAppService.agent(plistName: plistName)
        if on {
            try service.register()
        } else if service.status != .notRegistered {
            try service.unregister()
        }
    }
}
