import Foundation
import RoomyCore
import UserNotifications

/// The watched folders and the days they last alerted, kept in the settings (`AppEnvironment.defaults`).
enum GrowthAlertSettings {
    static let rulesKey = "growthAlertRules"
    static let lastAlertsKey = "growthAlertLastAlerts"
    static let overLimitKey = "growthAlertOverLimit"
    static let gigabyte: Int64 = 1_000_000_000

    static func decode(_ data: Data) -> GrowthAlertRules {
        (try? JSONDecoder().decode(GrowthAlertRules.self, from: data)) ?? GrowthAlertRules()
    }

    static func encode(_ rules: GrowthAlertRules) -> Data {
        (try? JSONEncoder().encode(rules)) ?? Data()
    }

    /// The watched folders, as saved.
    static var rules: GrowthAlertRules {
        get { decode(AppEnvironment.defaults.data(forKey: rulesKey) ?? Data()) }
        set { AppEnvironment.defaults.set(encode(newValue), forKey: rulesKey) }
    }

    /// When each folder last alerted, by its path as written in the rules.
    static var lastAlerts: [String: Date] {
        get {
            let saved = AppEnvironment.defaults.dictionary(forKey: lastAlertsKey) as? [String: Double] ?? [:]
            return saved.mapValues { Date(timeIntervalSince1970: $0) }
        }
        set { AppEnvironment.defaults.set(newValue.mapValues { $0.timeIntervalSince1970 }, forKey: lastAlertsKey) }
    }

    /// The folders (as written in the rules) that were over their size limit at the last check. Cleared when a folder
    /// drops back under its limit, so it can alert again when it crosses the limit later.
    static var overLimit: Set<String> {
        get { Set(AppEnvironment.defaults.stringArray(forKey: overLimitKey) ?? []) }
        set { AppEnvironment.defaults.set(newValue.sorted(), forKey: overLimitKey) }
    }

    /// The paths of the watched folders, so a scan's record keeps them (see `FolderSizes`).
    static var watchedPaths: [String] { rules.folders.map(\.path) }

    static func isWatched(_ path: String) -> Bool {
        rules.folders.contains { $0.path == path }
    }

    /// Watches `path` with a size limit of twice its `size` now, at least 1 GB, rounded up to whole gigabytes.
    static func watch(_ path: String, size: Int64) {
        var current = rules
        guard !current.folders.contains(where: { $0.path == path }) else { return }
        let limit = max(gigabyte, (size * 2 + gigabyte - 1) / gigabyte * gigabyte)
        current.folders.append(WatchedFolder(path: path, thresholdBytes: limit))
        rules = current
    }

    static func unwatch(_ path: String) {
        var current = rules
        current.folders.removeAll { $0.path == path }
        rules = current
    }
}

/// Saves each finished scan to the size history, then alerts about the watched folders that are over their limit
/// or grew too much in a week. Runs off the main thread; the notices are posted on the main actor.
enum GrowthAlertChecker {
    /// Saves `record` and posts the alerts it causes. Returns how many notices were added.
    nonisolated static func record(_ record: FolderSizes, in store: ScanHistoryStore) async -> Int {
        let rules = GrowthAlertSettings.rules
        // The baseline is read before the new record is saved, so the record never compares with itself.
        let baseline = store.weekAgo(for: record.rootPath, now: record.date)
        try? store.append(record)
        // Which folders are over their limit is kept up to date even when no alert goes out, so a folder that drops
        // back under its limit can alert again when it crosses it later.
        let wasOver = GrowthAlertSettings.overLimit
        GrowthAlertSettings.overLimit = GrowthAlert.overLimitPaths(rules: rules, sizeOf: { record.bytes(at: $0) },
                                                                   previous: wasOver)
        // Alert times of folders that are no longer watched are dropped.
        GrowthAlertSettings.lastAlerts = GrowthAlert.pruned(GrowthAlertSettings.lastAlerts, keeping: rules.folders)
        guard !rules.folders.isEmpty else { return 0 }
        // Growth is only compared with a record about a week old; the oldest one there is would describe a shorter time.
        let weekAgo = baseline.flatMap { $0.isFallback ? nil : $0.record }
        let events = GrowthAlert.evaluate(rules: rules, current: record, weekAgo: weekAgo,
                                          lastAlerts: GrowthAlertSettings.lastAlerts, overLimit: wasOver, now: record.date)
        guard !events.isEmpty else { return 0 }
        let sent = await GrowthAlertNotifier.post(events)
        var alerts = GrowthAlertSettings.lastAlerts
        for path in sent { alerts[path] = record.date }
        GrowthAlertSettings.lastAlerts = GrowthAlert.pruned(alerts, keeping: rules.folders)
        return sent.count
    }
}

/// Posts one notice per alert. Clicking it opens Space Changes with that folder (see `MainWindow.Route`).
@MainActor
enum GrowthAlertNotifier {
    /// Notice identifiers start with this, followed by the watched folder's path.
    nonisolated static let identifierPrefix = "growth:"

    /// Posts the alerts and returns the paths whose notice was added.
    static func post(_ events: [GrowthAlertEvent]) async -> [String] {
        guard await LowSpaceNotifier.requestPermission() else { return [] }
        var sent: [String] = []
        for event in events {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "A watched folder changed")
            content.body = event.message
            content.sound = .default
            let identifier = identifierPrefix + event.path
            if (try? await Notices.add(identifier: identifier, content: content)) != nil {
                sent.append(event.path)
            }
        }
        return sent
    }
}
