import XCTest
@testable import RoomyCore

/// Hourly disk usage for Premium: the gate, hourly recording and its seven-day pruning, the history ranges, the
/// entitlement flags and the hourly demo data.
final class HourlyUsageTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000
    private let total: Int64 = 1_000_000_000_000
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private var directory: URL?
    private var defaults: UserDefaults?
    private var defaultsSuite: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
        if let defaultsSuite {
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuite)
        }
        defaults = nil
        defaultsSuite = nil
        try super.tearDownWithError()
    }

    // MARK: Helpers

    private var storeURL: URL {
        (directory ?? FileManager.default.temporaryDirectory).appendingPathComponent("usage-history.json")
    }

    private func store() -> UsageHistoryStore {
        UsageHistoryStore(fileURL: storeURL, calendar: calendar)
    }

    /// A fixed UTC moment: `day` of December 2026 at `hour`:`minute`.
    private func utc(_ day: Int, hour: Int = 0, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func reading(_ id: String = "A", name: String = "Macintosh HD", path: String = "/", startup: Bool = true,
                         used: Int64 = 500_000_000_000) -> VolumeUsageReading {
        VolumeUsageReading(id: id, name: name, path: path, isStartup: startup, total: 1_000_000_000_000,
                           free: 1_000_000_000_000 - used)
    }

    private func sample(day: Date, used: Int64) -> UsageSample {
        UsageSample(day: UsageTrend.dayKey(day, calendar: calendar), date: day, total: total, free: total - used)
    }

    /// A fresh, empty defaults suite, removed again in tearDown.
    private func isolatedDefaults() -> UserDefaults {
        let suite = UUID().uuidString
        defaultsSuite = suite
        let defaults = UserDefaults(suiteName: suite)!
        self.defaults = defaults
        return defaults
    }

    // MARK: Premium gate

    func testFreeEntitlementRecordsNothingHourly() throws {
        try store().record([reading()], now: utc(1, hour: 8))
        let dailyBefore = try Data(contentsOf: storeURL)

        let added = try store().recordHourly([reading()], now: utc(1, hour: 9), entitlements: .free)

        XCTAssertEqual(added, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store().hourly.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: storeURL), dailyBefore)
    }

    func testPremiumEntitlementRecordsHourly() throws {
        let added = try store().recordHourly([reading()], now: utc(1, hour: 9), entitlements: .premium)

        XCTAssertEqual(added, ["A"])
        XCTAssertEqual(store().hourly.load().volume("A")?.samples.count, 1)
    }

    // MARK: Hourly recording

    func testRecordingTwiceInTheSameHourKeepsOneSample() throws {
        let first = try store().recordHourly([reading()], now: utc(1, hour: 9, minute: 5), entitlements: .premium)
        let second = try store().recordHourly([reading(used: 510 * gb)], now: utc(1, hour: 9, minute: 55),
                                              entitlements: .premium)

        XCTAssertEqual(first, ["A"])
        XCTAssertEqual(second, [])
        let samples = try XCTUnwrap(store().hourly.load().volume("A")).samples
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.used, 500 * gb)
    }

    func testTheNextHourAddsASecondSample() throws {
        try store().recordHourly([reading()], now: utc(1, hour: 9, minute: 5), entitlements: .premium)
        let next = try store().recordHourly([reading(used: 505 * gb)], now: utc(1, hour: 10, minute: 5),
                                            entitlements: .premium)

        XCTAssertEqual(next, ["A"])
        let samples = try XCTUnwrap(store().hourly.load().volume("A")).samples
        XCTAssertEqual(samples.map(\.day), ["2026-12-01T09", "2026-12-01T10"])
    }

    func testHourKeyIsUTCYearMonthDayAndHour() {
        XCTAssertEqual(UsageTrend.hourKey(utc(1, hour: 9, minute: 42), calendar: calendar), "2026-12-01T09")
        XCTAssertEqual(UsageTrend.hourKey(utc(31, hour: 23, minute: 59), calendar: calendar), "2026-12-31T23")
    }

    func testTheHourlyFileSitsBesideTheDailyOne() {
        let hourly = store().hourly
        XCTAssertEqual(hourly.fileURL.lastPathComponent, "usage-history-hourly.json")
        XCTAssertEqual(hourly.fileURL.deletingLastPathComponent(), storeURL.deletingLastPathComponent())
        XCTAssertEqual(hourly.granularity, .hourly)
        XCTAssertEqual(hourly.retention, UsageHistoryStore.hourlyRetentionDays)
    }

    func testRecordingHourlyOnTheHourlyStoreItselfWorks() throws {
        let hourly = store().hourly
        let added = try hourly.recordHourly([reading()], now: utc(1, hour: 9), entitlements: .premium)

        XCTAssertEqual(added, ["A"])
        XCTAssertEqual(hourly.load().volume("A")?.samples.map(\.day), ["2026-12-01T09"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path))
    }

    func testHourlyRecordingLeavesTheDailyHistoryUnchanged() throws {
        try store().record([reading()], now: utc(1, hour: 8))
        let dailyBefore = store().load()

        try store().recordHourly([reading(used: 520 * gb)], now: utc(1, hour: 9), entitlements: .premium)

        XCTAssertEqual(store().load(), dailyBefore)
        XCTAssertEqual(store().load().volume("A")?.samples.count, 1)
        XCTAssertEqual(store().hourly.load().volume("A")?.samples.count, 1)
    }

    // MARK: Pruning

    func testHourlySamplesOlderThanSevenDaysAreDropped() throws {
        try store().hourly.recordHourly([reading()], now: utc(1, hour: 0), entitlements: .premium)

        try store().recordHourly([reading()], now: utc(9, hour: 0), entitlements: .premium)

        let samples = try XCTUnwrap(store().hourly.load().volume("A")).samples
        XCTAssertEqual(samples.map(\.day), ["2026-12-09T00"])
    }

    func testAHourlyVolumeLeftWithNoSamplesIsRemoved() throws {
        let old = VolumeUsageHistory(id: "OLD", name: "Old Disk", path: "/Volumes/Old", isStartup: false,
                                     lastSeen: utc(1), samples: [sample(day: utc(1), used: 1 * gb)])
        try store().hourly.save(UsageHistory(volumes: [old]))

        try store().recordHourly([reading()], now: utc(9), entitlements: .premium)

        let hourly = store().hourly.load()
        XCTAssertNil(hourly.volume("OLD"))
        XCTAssertNotNil(hourly.volume("A"))
    }

    func testHourlyRetentionIsSevenDaysNotTheDailyRetention() {
        let samples = [sample(day: utc(1), used: 300 * gb), sample(day: utc(1, hour: 1), used: 301 * gb)]
        let pruned = UsageHistoryStore.recording([reading()], into: UsageHistory(volumes: [
            VolumeUsageHistory(id: "A", name: "Macintosh HD", path: "/", isStartup: true, lastSeen: utc(1), samples: samples),
        ]), now: utc(9, hour: 1), calendar: calendar, retentionDays: UsageHistoryStore.hourlyRetentionDays).0

        XCTAssertEqual(pruned.volume("A")?.samples.map(\.date), [utc(9, hour: 1)])
    }

    func testDailyRetentionIsUnaffectedByHourlyPruning() throws {
        // A daily sample 30 days old is kept by the daily store, which keeps about two years.
        let old = sample(day: utc(1), used: 300 * gb)
        try store().save(UsageHistory(volumes: [
            VolumeUsageHistory(id: "A", name: "Macintosh HD", path: "/", isStartup: true, lastSeen: old.date, samples: [old]),
        ]))

        try store().record([reading()], now: utc(31, hour: 8))

        XCTAssertEqual(store().load().volume("A")?.samples.map(\.date), [old.date, utc(31, hour: 8)])
        XCTAssertEqual(store().retention, UsageHistoryStore.retentionDays)
    }

    // MARK: Ranges

    func testRangeOrderStartsWithTheHourlyRanges() {
        XCTAssertEqual(Array(UsageTrend.Range.allCases.prefix(2)), [.hours24, .weekHourly])
    }

    func testRangeDays() {
        XCTAssertEqual(UsageTrend.Range.hours24.days, 1)
        XCTAssertEqual(UsageTrend.Range.weekHourly.days, 7)
        XCTAssertEqual(UsageTrend.Range.week.days, 7)
        XCTAssertEqual(UsageTrend.Range.month.days, 30)
        XCTAssertEqual(UsageTrend.Range.quarter.days, 90)
        XCTAssertEqual(UsageTrend.Range.year.days, 365)
    }

    func testOnlyTheTwoShortRangesAreHourly() {
        for range in UsageTrend.Range.allCases {
            XCTAssertEqual(range.isHourly, range == .hours24 || range == .weekHourly, "\(range)")
        }
    }

    func testRangeRawValuesAreUnique() {
        let raws = UsageTrend.Range.allCases.map(\.rawValue)
        XCTAssertEqual(Set(raws).count, raws.count)
        XCTAssertEqual(UsageTrend.Range.allCases.map(\.id), raws)
    }

    // MARK: Entitlements

    func testEntitlementsAreFreeByDefault() {
        let defaults = isolatedDefaults()
        XCTAssertEqual(Entitlements.current(defaults: defaults, arguments: []), .free)
    }

    func testTheSavedFlagUnlocksPremium() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: Entitlements.premiumKey)
        XCTAssertEqual(Entitlements.current(defaults: defaults, arguments: []), .premium)
    }

    func testFreeOverridesASavedPremium() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: Entitlements.premiumKey)
        XCTAssertEqual(Entitlements.current(defaults: defaults, arguments: ["--free"]), .free)
    }

    func testPremiumOverridesASavedFree() {
        let defaults = isolatedDefaults()
        defaults.set(false, forKey: Entitlements.premiumKey)
        XCTAssertEqual(Entitlements.current(defaults: defaults, arguments: ["--premium"]), .premium)
    }

    func testTheLastFlagWins() {
        let defaults = isolatedDefaults()
        XCTAssertEqual(Entitlements.current(defaults: defaults, arguments: ["--premium", "--free"]), .free)
        XCTAssertEqual(Entitlements.current(defaults: defaults, arguments: ["--free", "--premium"]), .premium)
        XCTAssertEqual(Entitlements.current(defaults: defaults, arguments: ["--free", "--other", "--premium", "--free"]),
                       .free)
    }

    func testAllowsHourlyUsageMatchesPremium() {
        XCTAssertFalse(Entitlements.free.allows(.hourlyUsage))
        XCTAssertTrue(Entitlements.premium.allows(.hourlyUsage))
        for feature in PremiumFeature.allCases {
            XCTAssertEqual(Entitlements.free.allows(feature), Entitlements.free.isPremium)
            XCTAssertEqual(Entitlements.premium.allows(feature), Entitlements.premium.isPremium)
        }
    }

    // MARK: Demo

    func testHourlyDemoHasOneVolumeOfHourlySamples() {
        let demo = UsageHistoryDemo.hourly(now: utc(9, hour: 12), calendar: calendar)

        XCTAssertEqual(demo.volumes.count, 1)
        let samples = demo.volumes.first?.samples ?? []
        XCTAssertEqual(samples.count, 7 * 24 + 1)
        XCTAssertEqual(Set(samples.map(\.day)).count, samples.count)
        XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { $0.date < $1.date })
    }
}
