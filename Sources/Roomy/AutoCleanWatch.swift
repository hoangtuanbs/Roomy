import Foundation
import RoomyCore
import UserNotifications

/// The background side of Auto Clean. At launch (after a short wait), every hour while RoomyDisk runs, and in the
/// background check, each rule that is on, confirmed and due runs: its plan is made again, each item is checked once
/// more right before it moves, and it goes to the Trash (or is deleted permanently, only in the folders the person
/// confirmed for that). A notice says what moved. A rule whose folder is
/// being scanned waits for the next check.
@MainActor
enum AutoCleanWatch {
    /// Notice identifiers start with this, followed by the log entry's id.
    nonisolated static let identifierPrefix = "autoClean:"
    /// Checks this often while RoomyDisk runs; each rule still runs only when its schedule says so.
    static let tickInterval: TimeInterval = 3_600

    /// The folders being scanned now. The app sets it; a rule looking at one of them waits.
    static var busyFolders: () -> [String] = { [] }
    /// Called after a run moved anything, so the open views can catch up.
    static var onRun: ((AutoCleanLogEntry) -> Void)?

    private static var ticker: Task<Void, Never>?
    private static var running: Task<[AutoCleanLogEntry], Never>?

    /// Starts the checks: one at launch after the settle delay (so missed runs are caught up), then one an hour.
    static func start() {
        guard ticker == nil, !AppEnvironment.isScreenTour, !AppEnvironment.isFlowTest else { return }
        ticker = Task { @MainActor in
            try? await Task.sleep(for: .seconds(AutoCheckSchedule.settleDelay))
            var atLaunch = true
            while !Task.isCancelled {
                if AutoCheckSchedule.powerAllows(AutoCheckModel.readPower()) {
                    await check(atLaunch: atLaunch)
                }
                // Only the first check after launch counts as the launch, even when the power held it back.
                atLaunch = false
                try? await Task.sleep(for: .seconds(tickInterval))
            }
        }
    }

    /// Runs every rule that is due, one check at a time. Returns the runs it made.
    @discardableResult
    static func check(atLaunch: Bool, now: Date = Date()) async -> [AutoCleanLogEntry] {
        guard !AppEnvironment.isScreenTour else { return [] }
        let previous = running
        let task = Task { @MainActor in
            _ = await previous?.value
            return await runCheck(atLaunch: atLaunch, now: now)
        }
        running = task
        return await task.value
    }

    /// True when `folder` and one of `busy` hold each other, so cleaning one would change a scan of the other.
    nonisolated static func overlaps(_ folder: String, _ busy: [String]) -> Bool {
        let folder = DiskScanner.standardize(folder)
        return busy.map(DiskScanner.standardize).contains {
            $0 == folder || DiskScanner.isInside(folder, folder: $0) || DiskScanner.isInside($0, folder: folder)
        }
    }

    private static func runCheck(atLaunch: Bool, now: Date) async -> [AutoCleanLogEntry] {
        let store = AppEnvironment.autoCleanStore
        let log = AppEnvironment.autoCleanLog
        // Read off the main thread: the log can hold up to a thousand runs.
        let (rules, lastRuns) = await Task.detached(priority: .utility) {
            (store.load().filter(\.isActive), AutoCleanLog.lastRuns(in: log.load(), now: now))
        }.value
        guard !rules.isEmpty else { return [] }
        // The app and the background check never run rules at the same time.
        guard let lock = log.lock() else {
            print("roomy: auto clean waits: another RoomyDisk is running its rules")
            return []
        }
        var runs: [AutoCleanLogEntry] = []
        for planned in rules where planned.schedule.isDue(lastRun: lastRuns[planned.id], now: now, atLaunch: atLaunch) {
            let busy = busyFolders()
            if planned.folders.contains(where: { overlaps($0, busy) }) {
                print("roomy: auto clean \(planned.title) waits: its folder is being scanned")
                continue
            }
            let planner = AutoCleanPlanner(policy: AppEnvironment.policy, now: now)
            let runner = AutoCleanRunner(planner: planner, trasher: SystemTrasher(), history: AppEnvironment.history, log: log)
            let trigger: AutoCleanTrigger = atLaunch ? .launch : .schedule
            let id = planned.id
            let entry: AutoCleanLogEntry? = await Task.detached(priority: .utility) {
                // The rule as saved now: it may have changed or gone while earlier rules ran.
                guard let rule = store.load().first(where: { $0.id == id }), rule.isActive else { return nil }
                return runner.run(planner.plan(for: rule), trigger: trigger,
                                  currentRule: { store.load().first { $0.id == id } })
            }.value
            guard let entry else { continue }
            runs.append(entry)
        }
        // Released before the notices: asking for permission to notify can wait on the person, and Run Now must not.
        log.unlock(lock)
        for entry in runs where !entry.trashed.isEmpty {
            await postCleaned(entry)
            onRun?(entry)
        }
        return runs
    }

    /// "RoomyDisk moved 4 build folders (2.3 GB) to the Trash", after a run that moved anything.
    private static func postCleaned(_ entry: AutoCleanLogEntry) async {
        guard await LowSpaceNotifier.requestPermission() else { return }
        let content = UNMutableNotificationContent()
        let deleted = entry.deletedCount
        let trashed = entry.trashed.count - deleted
        content.title = String(format: String(localized: "Auto Clean freed %@"), ByteFormat.string(entry.freedBytes))
        if deleted == 0 {
            content.body = String(format: String(localized: "%@: moved %lld %@ to the Trash. Put Back restores them."),
                                  entry.ruleTitle, trashed, Plural.word(trashed, "item", "items"))
        } else if trashed == 0 {
            content.body = String(format: String(localized: "%@: deleted %lld %@ permanently. They are not in the Trash."),
                                  entry.ruleTitle, deleted, Plural.word(deleted, "item", "items"))
        } else {
            content.body = String(format: String(localized: "%@: deleted %lld %@ permanently and moved %lld to the Trash."),
                                  entry.ruleTitle, deleted, Plural.word(deleted, "item", "items"), trashed)
        }
        content.sound = .default
        try? await Notices.add(identifier: identifierPrefix + entry.id.uuidString, content: content)
    }
}
