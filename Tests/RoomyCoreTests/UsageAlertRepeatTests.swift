import XCTest
@testable import RoomyCore

/// The app's alert path: prune the saved alert times, evaluate, note what was posted, and evaluate again the same day.
final class UsageAlertRepeatTests: XCTestCase {
    func testAPostedJumpIsNotPostedAgainTheSameDay() {
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let total: Int64 = 500_000_000_000, base: Int64 = 200_000_000_000
        let history = UsageHistory(volumes: [
            VolumeUsageHistory(id: "FLOW-/", name: "Macintosh HD", path: "/", isStartup: true, lastSeen: now, samples: [
                UsageSample(day: UsageTrend.dayKey(yesterday), date: yesterday, total: total, free: total - base),
                UsageSample(day: UsageTrend.dayKey(now), date: now, total: total, free: total - base - 30_000_000_000),
            ]),
        ])
        var alerts = UsageAlert.pruned([:], keeping: history)
        let first = UsageAlert.evaluate(history, settings: UsageAlertSettings(), lastAlerts: alerts, volumes: ["FLOW-/"], now: now)
        XCTAssertEqual(first.count, 1)
        alerts = UsageAlert.noting(first, in: alerts, at: now)
        // As the app saves them: seconds since 1970 as Doubles.
        let saved = alerts.mapValues { Date(timeIntervalSince1970: $0.timeIntervalSince1970) }
        let second = UsageAlert.evaluate(history, settings: UsageAlertSettings(), lastAlerts: UsageAlert.pruned(saved, keeping: history),
                                         volumes: ["FLOW-/"], now: now)
        XCTAssertEqual(second, [])
    }

    func testAnAlertNotedAHairAfterNowStillCounts() {
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let total: Int64 = 500_000_000_000, base: Int64 = 200_000_000_000
        let history = UsageHistory(volumes: [
            VolumeUsageHistory(id: "v", name: "Disk", path: "/", isStartup: true, lastSeen: now, samples: [
                UsageSample(day: UsageTrend.dayKey(yesterday), date: yesterday, total: total, free: total - base),
                UsageSample(day: UsageTrend.dayKey(now), date: now, total: total, free: total - base - 30_000_000_000),
            ]),
        ])
        let late = now.addingTimeInterval(0.000_01)
        let events = UsageAlert.evaluate(history, settings: UsageAlertSettings(),
                                         lastAlerts: ["any:v": late, "jump:v": late], now: now)
        XCTAssertEqual(events, [])
    }
}
