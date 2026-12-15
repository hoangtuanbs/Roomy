import AppKit
import Foundation
import RoomyCore
import UserNotifications

/// Records how full each disk is once a day while RoomyDisk runs, and posts the usage alerts (a disk that grew
/// quickly, or that will be full soon). The settings live in `AppEnvironment.defaults`.
///
/// Recording is cheap and a day's sample is only added when today's is missing, so the hourly wake-ups catch the
/// day change without writing more than once a day.
@MainActor
final class UsageMonitor {
    static let shared = UsageMonitor()

    /// Notice identifiers start with this, followed by the volume id (see `AppDelegate.route(forNotification:)`).
    nonisolated static let identifierPrefix = "usage."
    /// When each volume last alerted, as `[String: Double]` (seconds since 1970) in the settings.
    static let lastAlertsKey = "usageLastAlerts"

    static let enabledKey = "usageHistoryEnabled"
    static let jumpAlertKey = "usageJumpAlertEnabled"
    static let jumpGBKey = "usageJumpThresholdGB"
    static let jumpPercentKey = "usageJumpThresholdPercent"
    static let fullAlertKey = "usageFullAlertEnabled"
    static let fullDaysKey = "usageFullWithinDays"
    /// Whether Premium also records every hour (the last week). On by default; Premium is still required.
    static let hourlyEnabledKey = "usageHourlyEnabled"

    private static let schedulerIdentifier = "io.github.hoangtuanbs.Roomy.usage-history"
    private static let gigabyte: Int64 = 1_000_000_000

    private var activity: NSBackgroundActivityScheduler?
    private var wakeObserver: NSObjectProtocol?
    private var isRecording = false

    /// Whether the history is recorded at all. On by default.
    static var isEnabled: Bool {
        AppEnvironment.defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    /// What this copy of RoomyDisk may use: the saved Premium flag, or the launch option that forces it.
    static var entitlements: Entitlements { Entitlements.current(defaults: AppEnvironment.defaults) }

    /// The entitlements hourly readings are recorded under: Premium when hourly recording is on in Settings, otherwise
    /// free, so nothing hourly is read or written.
    static var recordingEntitlements: Entitlements {
        let current = entitlements
        let hourlyOn = AppEnvironment.defaults.object(forKey: hourlyEnabledKey) as? Bool ?? true
        return hourlyOn ? current : .free
    }

    /// The alert rules as set in Settings.
    static var alertSettings: UsageAlertSettings {
        let defaults = AppEnvironment.defaults
        return UsageAlertSettings(
            jumpEnabled: defaults.object(forKey: jumpAlertKey) as? Bool ?? true,
            jumpBytes: Int64(defaults.object(forKey: jumpGBKey) as? Int ?? 10) * gigabyte,
            jumpPercent: Double(defaults.object(forKey: jumpPercentKey) as? Int ?? 5),
            fullEnabled: defaults.object(forKey: fullAlertKey) as? Bool ?? true,
            fullWithinDays: defaults.object(forKey: fullDaysKey) as? Int ?? 30
        )
    }

    /// When each volume last alerted, by the keys `UsageAlert` uses.
    private static var lastAlerts: [String: Date] {
        get {
            let saved = AppEnvironment.defaults.dictionary(forKey: lastAlertsKey) as? [String: Double] ?? [:]
            return saved.mapValues { Date(timeIntervalSince1970: $0) }
        }
        set { AppEnvironment.defaults.set(newValue.mapValues { $0.timeIntervalSince1970 }, forKey: lastAlertsKey) }
    }

    // MARK: Schedule

    /// Records today's usage now and then every hour while RoomyDisk runs, and again after each wake from sleep (the
    /// hours slept through are not filled in). Does nothing in the flow test, the screen tour, the background check, or
    /// when recording is off.
    func start() {
        guard !AppEnvironment.isFlowTest, !AppEnvironment.isScreenTour, !AppEnvironment.isBackgroundCheck,
              Self.isEnabled else { return }
        Task { await recordNow() }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in await self.recordNow() }
            }
        }
        guard activity == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: Self.schedulerIdentifier)
        scheduler.repeats = true
        scheduler.interval = 60 * 60
        scheduler.tolerance = 10 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { completion in
            Task { @MainActor in
                await UsageMonitor.shared.recordNow()
                completion(.finished)
            }
        }
        activity = scheduler
    }

    /// Stops the hourly recording. The next `start()` schedules it again.
    func stop() {
        activity?.invalidate()
        activity = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    // MARK: Recording

    /// Records the usage of every recorded volume, posts the alerts for them, and refreshes an open Usage History.
    /// Returns how many alerts were posted. Does nothing when recording is off or a recording is already running.
    @discardableResult
    func recordNow(now: Date = Date()) async -> Int {
        guard Self.isEnabled, !isRecording else { return 0 }
        isRecording = true
        defer { isRecording = false }
        guard let recorded = await Self.record(now: now, entitlements: Self.recordingEntitlements) else { return 0 }
        let posted = await Self.postAlerts(history: recorded.history, volumes: recorded.read, now: now)
        if MainWindow.model?.usageHistory.loaded == true {
            MainWindow.model?.usageHistory.load()
        }
        return posted
    }

    /// Reads every recorded volume and saves today's sample of each that has none, and with `entitlements` that allow
    /// hourly tracking (Premium) this hour's sample too. Runs off the main thread. Returns the daily history as saved
    /// and the ids of the volumes read, or nil when the daily save fails.
    nonisolated static func record(source: any VolumeUsageSource = AppEnvironment.usageSource,
                                   store: UsageHistoryStore = AppEnvironment.usageHistoryStore,
                                   now: Date,
                                   entitlements: Entitlements = .free) async -> (history: UsageHistory, read: Set<String>)? {
        await Task.detached(priority: .utility) { () -> (history: UsageHistory, read: Set<String>)? in
            let readings = source.read()
            guard let result = try? store.record(readings, now: now) else { return nil }
            if entitlements.allows(.hourlyUsage) {
                _ = try? store.recordHourly(readings, now: now, entitlements: entitlements)
            }
            return (result.history, Set(readings.map(\.id)))
        }.value
    }

    // MARK: Alerts

    /// Evaluates the alert rules for the volumes just read, posts a notice for each alert, and notes the alert time
    /// once its notice is added. Returns how many notices were added.
    static func postAlerts(history: UsageHistory, volumes: Set<String>, now: Date) async -> Int {
        var alerts = UsageAlert.pruned(lastAlerts, keeping: history)
        let events = UsageAlert.evaluate(history, settings: alertSettings, lastAlerts: alerts,
                                         volumes: volumes, now: now)
        guard !events.isEmpty, await LowSpaceNotifier.requestPermission() else { return 0 }
        var posted = 0
        for event in events {
            let content = UNMutableNotificationContent()
            switch event.kind {
            case .jump(let delta):
                content.title = String(format: String(localized: "%@ grew by %@ today"),
                                       event.volumeName, ByteFormat.string(delta))
                content.body = String(localized: "That is more than usual. Open Usage History to see when it happened, then find what grew.")
            case .fillingUp(let days):
                if days <= 1 {
                    content.title = String(format: String(localized: "%@ is almost full"), event.volumeName)
                } else {
                    content.title = String(format: String(localized: "%@ could be full in %lld days"),
                                           event.volumeName, Int64(days))
                }
                content.body = String(localized: "At the pace of the last 30 days. Open Usage History to see the trend and free up space.")
            }
            content.sound = .default
            do {
                try await Notices.add(identifier: identifierPrefix + event.volumeID, content: content)
                alerts = UsageAlert.noting([event], in: alerts, at: now)
                lastAlerts = alerts
                posted += 1
            } catch {
                // The next recording tries again.
            }
        }
        return posted
    }

    /// Forgets when each volume last alerted, so the next alerts are posted at once. Used when the history is cleared.
    static func clearAlertRecord() {
        AppEnvironment.defaults.removeObject(forKey: lastAlertsKey)
    }
}
