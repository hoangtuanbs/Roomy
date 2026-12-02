import Foundation
import RoomyCore
import UserNotifications

/// The background side of Folder Limits. Each check (the background check, and the automatic check while RoomyDisk
/// runs) plans every rule. A folder over its limit gets one notice until it goes back under. A rule with "clean
/// automatically" moves its planned items to the Trash and then says what moved. Nothing else is touched.
@MainActor
enum FolderLimitWatch {
    /// Notice identifiers start with this, followed by the rule's id.
    nonisolated static let identifierPrefix = "folderLimit:"
    /// The ids of the rules told about while they stay over their limit.
    static let notifiedKey = "folderLimitsNotified"

    private static var notified: Set<UUID> {
        get {
            Set((AppEnvironment.defaults.stringArray(forKey: notifiedKey) ?? []).compactMap(UUID.init(uuidString:)))
        }
        set {
            AppEnvironment.defaults.set(newValue.map(\.uuidString).sorted(), forKey: notifiedKey)
        }
    }

    /// Checks every saved rule once, and does what each one asks for. Returns the cleans it made, so the caller can
    /// see what moved.
    @discardableResult
    static func check(now: Date = Date()) async -> [CleanupReport] {
        // The screen tour never posts notices or moves anything.
        guard !AppEnvironment.isScreenTour else { return [] }
        // One check at a time: a check of a big folder can outlast the next timer, and two at once would both read
        // the "told" list before either saves it (two notices) and clean the same plan twice.
        let previous = running
        let task = Task { @MainActor in
            _ = await previous?.value
            return await runCheck(now: now)
        }
        running = task
        return await task.value
    }

    private static var running: Task<[CleanupReport], Never>?

    private static func runCheck(now: Date) async -> [CleanupReport] {
        let store = AppEnvironment.folderLimitStore
        let rules = store.load()
        guard !rules.isEmpty else { return [] }
        let policy = AppEnvironment.policy
        var told = notified
        var cleans: [CleanupReport] = []
        for rule in rules {
            let planner = FolderLimitPlanner(policy: policy, now: now)
            // The automatic clean only takes items the safety rules allow outright; caution items wait for a review.
            let planned: FolderLimitPlan? = await Task.detached(priority: .utility) {
                try? planner.plan(for: rule, onlyAllowed: rule.autoClean)
            }.value
            guard let plan = planned else {
                // A folder that is gone (or cannot have a limit now) is not over anything.
                told = FolderLimitAlerts.notifiedAfter(told, id: rule.id, action: .none)
                continue
            }
            var action = FolderLimitAlerts.action(enabled: rule.enabled, overBy: plan.overBy, autoClean: rule.autoClean,
                                                  wasNotified: told.contains(rule.id))
            // Nothing to move but still over: say so, the same as a rule without auto clean.
            if action == .clean, plan.picked.isEmpty {
                action = told.contains(rule.id) ? .quiet : .notify
            }
            switch action {
            case .none, .quiet:
                break
            case .notify:
                await postOver(rule, plan)
            case .clean:
                let cleaner = FolderLimitCleaner(policy: policy, trasher: SystemTrasher(), history: AppEnvironment.history,
                                                 now: now, onlyAllowed: true)
                let report = await Task.detached(priority: .utility) { await cleaner.clean(plan) }.value
                cleans.append(report)
                // Measured again: a compress frees about what was estimated, not exactly that.
                let remaining = await Task.detached(priority: .utility) { cleaner.stillOver(rule) }.value
                action = FolderLimitAlerts.afterClean(moved: report.succeeded.count, wasNotified: told.contains(rule.id))
                switch action {
                case .clean: await postCleaned(rule, plan: plan, report: report, remaining: remaining)
                case .notify: await postOver(rule, plan)
                case .none, .quiet: break
                }
            }
            told = FolderLimitAlerts.notifiedAfter(told, id: rule.id, action: action)
        }
        notified = told
        return cleans
    }

    /// "Downloads is 3.2 GB over its 20 GB limit", once, until the folder is back under.
    private static func postOver(_ rule: FolderLimitRule, _ plan: FolderLimitPlan) async {
        guard await LowSpaceNotifier.requestPermission() else { return }
        let content = UNMutableNotificationContent()
        content.title = String(format: String(localized: "%@ is %@ over its %@ limit"), folderName(rule),
                               ByteFormat.string(plan.overBy), ByteFormat.string(rule.limitBytes))
        switch rule.action {
        case .trash:
            content.body = String(localized: "Click to see what would move to the Trash. Nothing moves until you choose.")
        case .deletePermanently:
            content.body = String(localized: "Click to see what would be deleted. Nothing is deleted until you choose.")
        case .compress:
            content.body = String(localized: "Click to see what would be compressed. Nothing changes until you choose.")
        }
        content.body += reviewNote(plan)
        content.sound = .default
        try? await Notices.add(identifier: identifierPrefix + rule.id.uuidString, content: content)
    }

    /// What an automatic clean did, and how much space that freed. Says "deleted" for deletes, never "moved to the Trash".
    private static func postCleaned(_ rule: FolderLimitRule, plan: FolderLimitPlan, report: CleanupReport, remaining: Int64) async {
        guard await LowSpaceNotifier.requestPermission() else { return }
        let content = UNMutableNotificationContent()
        let moved = report.succeeded.count
        content.title = String(format: String(localized: "RoomyDisk cleaned %@"), folderName(rule))
        var body: String
        switch rule.action {
        case .trash:
            body = String(format: String(localized: "Moved %lld %@ (%@) to the Trash to get under its %@ limit. Put Back in the Trash restores them."),
                          moved, Plural.word(moved, "item", "items"), ByteFormat.string(report.freedBytes),
                          ByteFormat.string(rule.limitBytes))
        case .deletePermanently:
            body = String(format: String(localized: "Deleted %lld %@ (%@) to get under its %@ limit. Deleted items can't be put back."),
                          moved, Plural.word(moved, "item", "items"), ByteFormat.string(report.freedBytes),
                          ByteFormat.string(rule.limitBytes))
        case .compress:
            if rule.compressThenDeleteOriginal {
                body = String(format: String(localized: "Compressed %lld %@ (saved %@) to get under its %@ limit. The originals were deleted."),
                              moved, Plural.word(moved, "item", "items"), ByteFormat.string(report.freedBytes),
                              ByteFormat.string(rule.limitBytes))
            } else {
                body = String(format: String(localized: "Compressed %lld %@ (saved %@) to get under its %@ limit. The originals are in the Trash, where Put Back restores them."),
                              moved, Plural.word(moved, "item", "items"), ByteFormat.string(report.freedBytes),
                              ByteFormat.string(rule.limitBytes))
            }
        }
        if remaining > 0 {
            body += " " + String(format: String(localized: "Still %@ over: the items allowed were not enough."),
                                 ByteFormat.string(remaining))
        }
        content.body = body + reviewNote(plan)
        content.sound = .default
        try? await Notices.add(identifier: identifierPrefix + rule.id.uuidString, content: content)
    }

    /// " Some items need your review…" when the automatic clean left caution items in place, or "".
    nonisolated static func reviewNote(_ plan: FolderLimitPlan) -> String {
        guard plan.skippedCaution > 0 else { return "" }
        return " " + String(localized: "Some items need your review in RoomyDisk before they can move.")
    }

    private static func folderName(_ rule: FolderLimitRule) -> String {
        (rule.folderPath as NSString).lastPathComponent
    }
}
