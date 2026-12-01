import XCTest
@testable import RoomyCore

/// Watched folders: limits, growth since a week ago, one alert per folder per day, and clock changes.
final class GrowthAlertTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let downloads = "/Users/me/Downloads"

    private func record(_ sizes: [String: Int64], daysAgo: Double = 0) -> FolderSizes {
        FolderSizes(rootPath: "/Users/me", date: now.addingTimeInterval(-daysAgo * 86_400), sizes: sizes)
    }

    private func evaluate(
        _ folders: [WatchedFolder],
        current: [String: Int64],
        weekAgo: FolderSizes? = nil,
        lastAlerts: [String: Date] = [:],
        now: Date? = nil
    ) -> [GrowthAlertEvent] {
        GrowthAlert.evaluate(
            rules: GrowthAlertRules(folders: folders),
            sizeOf: { current[$0] },
            weekAgo: weekAgo,
            lastAlerts: lastAlerts,
            now: now ?? self.now)
    }

    func testOverLimitAlertsWithTheSizesAndAFriendlyMessage() {
        let events = evaluate([WatchedFolder(path: downloads, thresholdBytes: 40 * gb)],
                              current: [downloads: 42 * gb])

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.path, downloads)
        XCTAssertEqual(events.first?.kind, .overLimit(bytes: 42 * gb, limit: 40 * gb))
        XCTAssertEqual(events.first?.message, "Downloads is now \(ByteFormat.string(42 * gb)), over the \(ByteFormat.string(40 * gb)) you set.")
    }

    func testNoAlertAtOrUnderTheLimit() {
        XCTAssertTrue(evaluate([WatchedFolder(path: downloads, thresholdBytes: 40 * gb)],
                               current: [downloads: 40 * gb]).isEmpty)
        XCTAssertTrue(evaluate([WatchedFolder(path: downloads, thresholdBytes: 40 * gb)],
                               current: [downloads: 1 * gb]).isEmpty)
    }

    func testZeroLimitMeansNoSizeAlert() {
        XCTAssertTrue(evaluate([WatchedFolder(path: downloads, thresholdBytes: 0)],
                               current: [downloads: 900 * gb]).isEmpty)
    }

    func testGrowthSinceAWeekAgoAlerts() {
        let weekAgo = record([downloads: 10 * gb], daysAgo: 7)
        let events = evaluate([WatchedFolder(path: downloads, thresholdBytes: 0, growthBytes: 5 * gb)],
                              current: [downloads: 16 * gb], weekAgo: weekAgo)

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .grew(delta: 6 * gb, since: weekAgo.date))
        XCTAssertTrue(events.first?.message.hasPrefix("Downloads grew by") ?? false)
    }

    func testGrowthNeedsMoreThanTheLimitAndABaseline() {
        let weekAgo = record([downloads: 10 * gb], daysAgo: 7)
        let watch = [WatchedFolder(path: downloads, thresholdBytes: 0, growthBytes: 5 * gb)]

        XCTAssertTrue(evaluate(watch, current: [downloads: 15 * gb], weekAgo: weekAgo).isEmpty)
        XCTAssertTrue(evaluate(watch, current: [downloads: 30 * gb], weekAgo: nil).isEmpty)
        XCTAssertTrue(evaluate(watch, current: [downloads: 30 * gb], weekAgo: record([:], daysAgo: 7)).isEmpty)
    }

    func testOverLimitTakesPrecedenceOverGrowthSoOneAlertPerFolder() {
        let weekAgo = record([downloads: 10 * gb], daysAgo: 7)
        let events = evaluate([WatchedFolder(path: downloads, thresholdBytes: 12 * gb, growthBytes: 1 * gb)],
                              current: [downloads: 20 * gb], weekAgo: weekAgo)

        XCTAssertEqual(events.map(\.kind), [.overLimit(bytes: 20 * gb, limit: 12 * gb)])
    }

    func testAtMostOneAlertPerFolderPerDay() {
        let folders = [WatchedFolder(path: downloads, thresholdBytes: 40 * gb)]
        let almostADayAgo = now.addingTimeInterval(-GrowthAlert.repeatInterval + 60)
        XCTAssertTrue(evaluate(folders, current: [downloads: 50 * gb],
                               lastAlerts: [downloads: almostADayAgo]).isEmpty)

        let aDayAgo = now.addingTimeInterval(-GrowthAlert.repeatInterval)
        XCTAssertEqual(evaluate(folders, current: [downloads: 50 * gb], lastAlerts: [downloads: aDayAgo]).count, 1)
    }

    func testAnAlertLastSetInTheFutureDoesNotBlockForever() {
        let folders = [WatchedFolder(path: downloads, thresholdBytes: 40 * gb)]
        let future = now.addingTimeInterval(3 * 3600)
        XCTAssertEqual(evaluate(folders, current: [downloads: 50 * gb], lastAlerts: [downloads: future]).count, 1)
    }

    func testClockGoingBackwardsDoesNotBreakGrowthComparison() {
        // The record is dated after "now": growth is still computed from it, and nothing crashes.
        let weekAgo = record([downloads: 10 * gb], daysAgo: -2)
        let events = evaluate([WatchedFolder(path: downloads, thresholdBytes: 0, growthBytes: 1 * gb)],
                              current: [downloads: 30 * gb], weekAgo: weekAgo)
        XCTAssertEqual(events.count, 1)
    }

    func testFoldersMissingFromTheRecordAreSkipped() {
        let events = evaluate([WatchedFolder(path: "/Users/me/Gone", thresholdBytes: 1 * gb, growthBytes: 1)],
                              current: [downloads: 50 * gb], weekAgo: record([:], daysAgo: 7))

        XCTAssertTrue(events.isEmpty)
    }

    func testEachFolderIsEvaluatedSeparately() {
        let music = "/Users/me/Music"
        let events = evaluate([WatchedFolder(path: downloads, thresholdBytes: 40 * gb),
                               WatchedFolder(path: music, thresholdBytes: 40 * gb),
                               WatchedFolder(path: "/Users/me/Gone", thresholdBytes: 1)],
                              current: [downloads: 50 * gb, music: 10 * gb],
                              lastAlerts: [music: now])

        XCTAssertEqual(events.map(\.path), [downloads])
    }

    func testFolderSizesOverloadUsesTheRecord() {
        let current = record([downloads: 42 * gb, "/Users/me/Downloads/Old": 1])
        let events = GrowthAlert.evaluate(
            rules: GrowthAlertRules(folders: [WatchedFolder(path: downloads + "/", thresholdBytes: 40 * gb)]),
            current: current, weekAgo: nil, lastAlerts: [:], now: now)

        XCTAssertEqual(events.map(\.kind), [.overLimit(bytes: 42 * gb, limit: 40 * gb)])
    }

    func testRulesRoundTripThroughJSON() throws {
        let rules = GrowthAlertRules(folders: [
            WatchedFolder(path: downloads, thresholdBytes: 40 * gb, growthBytes: 5 * gb),
            WatchedFolder(path: "/Users/me/Music", thresholdBytes: 0),
        ])
        let data = try JSONEncoder().encode(rules)
        XCTAssertEqual(try JSONDecoder().decode(GrowthAlertRules.self, from: data), rules)
    }

    func testAFolderOverItsLimitAlertsOnceUntilItDropsBelow() {
        let folders = GrowthAlertRules(folders: [WatchedFolder(path: downloads, thresholdBytes: 40 * gb)])
        var over = GrowthAlert.overLimitPaths(rules: folders, sizeOf: { _ in 50 * gb }, previous: [])
        XCTAssertEqual(over, [downloads])
        let first = GrowthAlert.evaluate(rules: folders, sizeOf: { _ in 50 * gb }, weekAgo: nil, lastAlerts: [:],
                                         overLimit: [], now: now)
        XCTAssertEqual(first.count, 1, "Crossing the limit alerts")
        // Still over a day later: no second alert while the folder stays over.
        let later = now.addingTimeInterval(2 * 86_400)
        XCTAssertTrue(GrowthAlert.evaluate(rules: folders, sizeOf: { _ in 55 * gb }, weekAgo: nil, lastAlerts: [:],
                                           overLimit: over, now: later).isEmpty)
        // Back under the limit clears the flag; crossing again alerts again.
        over = GrowthAlert.overLimitPaths(rules: folders, sizeOf: { _ in 30 * gb }, previous: over)
        XCTAssertTrue(over.isEmpty)
        XCTAssertEqual(GrowthAlert.evaluate(rules: folders, sizeOf: { _ in 45 * gb }, weekAgo: nil, lastAlerts: [:],
                                            overLimit: over, now: later.addingTimeInterval(86_400)).count, 1)
    }

    func testAFolderMissingFromTheRecordKeepsItsOverLimitState() {
        let folders = GrowthAlertRules(folders: [WatchedFolder(path: downloads, thresholdBytes: 40 * gb)])
        XCTAssertEqual(GrowthAlert.overLimitPaths(rules: folders, sizeOf: { _ in nil }, previous: [downloads]), [downloads])
        XCTAssertTrue(GrowthAlert.overLimitPaths(rules: folders, sizeOf: { _ in nil }, previous: []).isEmpty)
    }

    func testAlertTimesOfUnwatchedFoldersArePruned() {
        let kept = WatchedFolder(path: downloads, thresholdBytes: gb)
        let alerts = [downloads: now, "/Users/me/Music": now]
        XCTAssertEqual(GrowthAlert.pruned(alerts, keeping: [kept]), [downloads: now])
    }
}
