import AppKit
import Observation
import RoomyCore
import SwiftUI

extension LinearGradient {
    /// Teal to indigo, for Usage History.
    static let usageHistory = LinearGradient(
        colors: [Color(red: 0.18, green: 0.78, blue: 0.80), Color(red: 0.36, green: 0.40, blue: 0.93)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

/// State for Usage History: the saved daily samples, the volume and range on show, and what they say.
@MainActor
@Observable
final class UsageHistoryModel {
    private(set) var history = UsageHistory()
    /// The hourly readings of the last week, kept beside the daily file. Read and shown only with Premium.
    private(set) var hourlyHistory = UsageHistory()
    /// Whether the hourly ranges are unlocked. Read from the saved flag and launch options on each load; the screen
    /// tour sets it directly.
    var isPremium = UsageMonitor.entitlements.isPremium
    private(set) var loaded = false
    private(set) var isLoading = false
    /// A load was asked for while one ran; it runs again when that one finishes, so a new record is not missed.
    private var reloadWhenDone = false
    /// Counts the clears. A load started before a clear drops what it read, so the old history does not come back.
    private var generation = 0
    /// The volume on show; nil means the first one (the startup disk).
    var selectedVolumeID: String?
    var range: UsageTrend.Range = .month
    /// The mount points of the volumes connected now, so "Find what grew" is only offered for those.
    private(set) var connectedPaths: Set<String> = []
    /// The clock, so the screen tour and the flow test can pin it.
    var now: () -> Date = { Date() }

    /// Reads the history file again, off the main thread.
    func load() {
        isPremium = UsageMonitor.entitlements.isPremium
        guard !isLoading else {
            reloadWhenDone = true
            return
        }
        isLoading = true
        reloadWhenDone = false
        let store = AppEnvironment.usageHistoryStore
        let readsHourly = isPremium
        let generation = generation
        Task.detached {
            let history = store.load()
            let hourly = readsHourly ? store.hourly.load() : UsageHistory()
            // The file is shown at once; which disks are connected (a share that does not answer can take seconds)
            // follows.
            guard await self.generation == generation else { return }
            await self.finish(history, hourly: hourly, connected: nil)
            let connected = Set(await AppEnvironment.volumeLister.list().filter(\.isResponding).map(\.path))
            await self.finishConnected(connected, generation: generation)
        }
    }

    /// Shows this history instead of the file. The screen tour and the flow test use it with made-up history.
    func show(_ history: UsageHistory, hourly: UsageHistory = UsageHistory(), connected: Set<String>? = nil) {
        finish(history, hourly: hourly, connected: connected ?? Set(history.volumes.map(\.path)))
    }

    private func finish(_ history: UsageHistory, hourly: UsageHistory, connected: Set<String>?) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(Motion.smooth.unless(reduceMotion)) {
            self.history = history
            self.hourlyHistory = hourly
            if let connected { connectedPaths = connected }
            if let id = selectedVolumeID, history.volume(id) == nil { selectedVolumeID = nil }
            loaded = true
        }
        if connected != nil { isLoading = false }
    }

    private func finishConnected(_ connected: Set<String>, generation: Int) {
        guard generation == self.generation else { return }
        connectedPaths = connected
        isLoading = false
        if reloadWhenDone { load() }
    }

    /// The volume on show: the chosen one, or the first.
    var volume: VolumeUsageHistory? {
        if let selectedVolumeID, let chosen = history.volume(selectedVolumeID) { return chosen }
        return history.volumes.first
    }

    /// The samples of the volume on show inside the chosen range, oldest first. The hourly ranges read the hourly
    /// readings, and only with Premium; without it they are empty.
    var samples: [UsageSample] {
        guard let volume else { return [] }
        if range.isHourly {
            guard isPremium, let hourly = hourlyHistory.volume(volume.id) else { return [] }
            return UsageTrend.samples(hourly.samples, lastDays: range.days, now: now())
        }
        return UsageTrend.samples(volume.samples, lastDays: range.days, now: now())
    }

    /// True when the range on show is an hourly one and Premium is not on, so the chart is replaced by the upgrade card.
    var isLocked: Bool { range.isHourly && !isPremium }

    /// True when the volume on show is connected now, so it can be scanned.
    var isConnected: Bool {
        guard let volume else { return false }
        return connectedPaths.contains(volume.path)
    }

    var weekChange: Int64? { volume.flatMap { UsageTrend.change($0.samples, overDays: 7, now: now()) } }
    var monthChange: Int64? { volume.flatMap { UsageTrend.change($0.samples, overDays: 30, now: now()) } }
    /// Average growth per day over the last 30 days.
    var dailyGrowth: Double? { volume.flatMap { UsageTrend.dailyGrowth($0.samples, overDays: 30, now: now()) } }
    var daysUntilFull: Double? { volume.flatMap { UsageTrend.daysUntilFull($0.samples, now: now()) } }
    var projectedFullDate: Date? { volume.flatMap { UsageTrend.projectedFullDate($0.samples, now: now()) } }
    /// The biggest rises from one day to the next inside the chosen range.
    var jumps: [UsageTrend.Jump] { UsageTrend.biggestJumps(samples, limit: 5) }

    /// Empties the history file and the screen.
    func clear() {
        try? AppEnvironment.usageHistoryStore.clear()
        try? AppEnvironment.usageHistoryStore.hourly.clear()
        AppEnvironment.defaults.removeObject(forKey: UsageMonitor.lastAlertsKey)
        // A load that read the file before it was removed would bring it back on screen: it is dropped, and a load
        // that was asked for meanwhile runs now, reading the emptied file.
        generation += 1
        let reload = reloadWhenDone
        reloadWhenDone = false
        finish(UsageHistory(), hourly: UsageHistory(), connected: connectedPaths)
        if reload { load() }
    }
}
