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
    /// Part of the folder did not answer, so its sizes are short. Nothing is recorded or saved.
    case partial
}

/// The background check: brings the last scanned folder up to date (a quick rescan when the saved scan allows it,
/// otherwise a full scan), records its sizes, sends the growth and low-space alerts, saves the scan for the app, and
/// records when it ran. It removes nothing and shows no window.
enum BackgroundChecker {
    /// What the time-limited work found.
    private enum Outcome: Sendable {
        case missing
        case scanned(tree: ScanTree, quick: Bool)
        case failed
    }

    /// Checks `root`, or the last scanned folder when nil. The whole check gives up after `timeLimit` seconds.
    static func run(root: String? = nil, now: Date = Date(), timeLimit: TimeInterval = BackgroundCheckPolicy.timeLimit,
                    cache: ScanCache = AppEnvironment.scanCache,
                    history: ScanHistoryStore = AppEnvironment.scanHistory) async -> BackgroundCheckResult {
        guard let path = root ?? AppEnvironment.defaults.string(forKey: BackgroundCheckSettings.lastScanKey) else {
            return .nothingToCheck
        }
        let folder = DiskScanner.standardize(path)
        let watched = GrowthAlertSettings.watchedPaths
        // The look at the folder is part of the time-limited work too: a stalled disk can hold even that.
        let work = Task(priority: .utility) { () -> Outcome in
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
                return .missing
            }
            if let snapshot = cache.load(root: folder) {
                let saved = ScanTree(snapshot: snapshot)
                if case .patched(_)? = try? await QuickRescan.run(saved) { return .scanned(tree: saved, quick: true) }
            }
            guard let scanned = try? await DiskScanner().scan(root: folder) else { return .failed }
            return .scanned(tree: scanned, quick: false)
        }
        guard let outcome = await finish(work, within: timeLimit) else { return .gaveUp }
        switch outcome {
        case .missing:
            return .nothingToCheck
        case .failed:
            return .gaveUp
        case .scanned(let tree, let quick):
            // A partial scan is neither recorded nor saved: the app's cache keeps the last complete scan.
            guard tree.isComplete else { return .partial }
            let record = FolderSizes(tree: tree, date: now, alwaysInclude: watched)
            let alerts = await GrowthAlertChecker.record(record, in: history)
            try? cache.save(tree.snapshot(scannedAt: now))
            if let free = DiskSpace.read(forPath: "/", scanned: 0)?.availableForImportantUsage {
                await LowSpaceNotifier.checkStartupDisk(free: free)
            }
            AppEnvironment.defaults.set(now.timeIntervalSince1970, forKey: BackgroundCheckSettings.lastCheckKey)
            return .checked(quick: quick, alerts: alerts)
        }
    }

    /// Waits for `work` up to `seconds`. On the deadline the work is cancelled and nil is returned. This returns even
    /// when the work is stuck in a call that ignores cancellation, which awaiting the task itself would not.
    private static func finish(_ work: Task<Outcome, Never>, within seconds: TimeInterval) async -> Outcome? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Outcome?, Never>) in
            let once = OnceResume(continuation)
            Task { once.finish(await work.value) }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                work.cancel()
                once.finish(nil)
            }
        }
    }

    /// Resumes the waiting continuation once, whichever of the work or the deadline comes first.
    private final class OnceResume: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome?, Never>?

        init(_ continuation: CheckedContinuation<Outcome?, Never>) {
            self.continuation = continuation
        }

        func finish(_ value: Outcome?) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }
}

/// What `RoomyDisk --background-check` does when the launch agent starts it. `main.swift` calls it before any scene
/// exists, so no window, menu bar item, Dock icon or app model appears. It leaves when RoomyDisk is already open or a
/// check is not due yet, and otherwise records today's disk usage, runs one check and exits.
@MainActor
enum BackgroundCheckMode {
    /// Runs the check and never returns. A watchdog ends the process if the check hangs past its time limit, so launchd
    /// can start the next run; the check's own limit normally ends it well before that.
    static func runAndExit() -> Never {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + BackgroundCheckPolicy.timeLimit + 30) {
            print("roomy: background check did not finish in time; stopping")
            exit(3)
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let status = await check()
            exit(status)
        }
        NSApplication.shared.run()
        exit(0)
    }

    /// One check, when no RoomyDisk window is open and one is due. Returns the process status.
    private static func check() async -> Int32 {
        let bundleID = Bundle.main.bundleIdentifier ?? "io.github.hoangtuanbs.Roomy"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0 != NSRunningApplication.current }
        guard others.isEmpty else {
            print("roomy: background check left to the open RoomyDisk")
            return 0
        }
        // Usage history is recorded on every daily wake, even when the scan check is weekly.
        if UsageMonitor.isEnabled, let recorded = await UsageMonitor.record(now: Date()) {
            _ = await UsageMonitor.postAlerts(history: recorded.history, volumes: recorded.read, now: Date())
            print("roomy: usage history recorded")
        }
        let frequency = BackgroundCheckSettings.frequency
        guard BackgroundCheckPolicy.isDue(frequency, lastCheck: BackgroundCheckSettings.lastCheck, now: Date()) else {
            print("roomy: background check not due yet (\(frequency.rawValue))")
            return 0
        }
        let result = await BackgroundChecker.run()
        await FolderLimitWatch.check()
        // Auto Clean rules that came due while RoomyDisk was closed. Rules set to run when RoomyDisk opens wait for it.
        await AutoCleanWatch.check(atLaunch: false)
        // Auto Clean may have freed space while RoomyDisk was closed.
        WidgetRefresher.reload()
        // The reload is a message to WidgetKit; give it a moment to leave before the process exits.
        try? await Task.sleep(for: .seconds(1))
        print("roomy: background check finished: \(result)")
        return 0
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
