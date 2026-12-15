import XCTest
@testable import RoomyCore

/// Daily disk usage history: the store, pruning and renames, trends, alerts, the demo data and the `history` command.
final class UsageHistoryTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000
    private let total: Int64 = 1_000_000_000_000
    private let base = Date(timeIntervalSince1970: 1_765_000_000)
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private var directory: URL?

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
        try super.tearDownWithError()
    }

    // MARK: Helpers

    private var storeURL: URL {
        (directory ?? FileManager.default.temporaryDirectory).appendingPathComponent("usage-history.json")
    }

    private func store() -> UsageHistoryStore {
        UsageHistoryStore(fileURL: storeURL, calendar: calendar)
    }

    /// The moment `offset` days after the base date (a fixed time of day, so the day key is stable).
    private func day(_ offset: Int) -> Date {
        base.addingTimeInterval(86_400 * Double(offset))
    }

    private func key(_ offset: Int) -> String {
        UsageTrend.dayKey(day(offset), calendar: calendar)
    }

    /// A sample of a 1000 GB disk with `used` in use, on the day `offset` days after the base date.
    private func sample(_ offset: Int, used: Int64) -> UsageSample {
        UsageSample(day: key(offset), date: day(offset), total: total, free: total - used)
    }

    private func reading(_ id: String = "A", name: String = "Macintosh HD", path: String = "/", startup: Bool = true,
                         used: Int64 = 500_000_000_000) -> VolumeUsageReading {
        VolumeUsageReading(id: id, name: name, path: path, isStartup: startup, total: 1_000_000_000_000,
                           free: 1_000_000_000_000 - used)
    }

    private func history(id: String = "V", name: String = "Volume", startup: Bool = false,
                         samples: [UsageSample]) -> UsageHistory {
        UsageHistory(volumes: [VolumeUsageHistory(id: id, name: name, path: "/Volumes/\(name)", isStartup: startup,
                                                  lastSeen: samples.last?.date ?? base, samples: samples)])
    }

    private func alertSettings(jump: Bool = true, full: Bool = true, days: Int = 30) -> UsageAlertSettings {
        UsageAlertSettings(jumpEnabled: jump, jumpBytes: 10_000_000_000, jumpPercent: 5,
                           fullEnabled: full, fullWithinDays: days)
    }

    private func evaluate(_ history: UsageHistory, settings: UsageAlertSettings? = nil,
                          lastAlerts: [String: Date] = [:], volumes: Set<String>? = nil,
                          now: Date) -> [UsageAlertEvent] {
        UsageAlert.evaluate(history, settings: settings ?? alertSettings(), lastAlerts: lastAlerts,
                            volumes: volumes, now: now, calendar: calendar)
    }

    /// Ten daily samples on a disk that grows by `step` a day from `start` in use.
    private func linear(start: Int64, step: Int64, count: Int = 10) -> [UsageSample] {
        (0..<count).map { sample($0, used: start + Int64($0) * step) }
    }

    private func runCommand(_ options: UsageHistoryCommand.Options, readings: [VolumeUsageReading] = [],
                            now: Date) -> (status: Int32, lines: [String]) {
        var lines: [String] = []
        let readings = readings.isEmpty ? [reading()] : readings
        let command = UsageHistoryCommand(options: options, store: store(), source: FixedVolumeUsageSource(readings), now: now)
        let status = command.run(output: { lines.append($0) })
        return (status, lines)
    }

    // MARK: Store

    func testAnUnreadableFileIsMovedAsideNotOverwritten() throws {
        try Data("{ not json".utf8).write(to: storeURL)
        let result = try store().record([reading()], now: day(0))
        XCTAssertEqual(result.added, ["A"])
        let names = try FileManager.default.contentsOfDirectory(atPath: storeURL.deletingLastPathComponent().path)
        let aside = try XCTUnwrap(names.first { $0.hasPrefix("usage-history.unreadable-") })
        let kept = try String(contentsOf: storeURL.deletingLastPathComponent().appendingPathComponent(aside), encoding: .utf8)
        XCTAssertEqual(kept, "{ not json")
        XCTAssertEqual(store().load().volume("A")?.samples.count, 1)
    }

    func testAFileFromANewerVersionIsNotOverwritten() throws {
        var newer = UsageHistory(volumes: [VolumeUsageHistory(id: "Z", name: "Z", path: "/", isStartup: true,
                                                              lastSeen: day(0), samples: [sample(0, used: 1)])])
        newer.version = UsageHistory.currentVersion + 1
        try store().save(newer)
        try store().record([reading()], now: day(1))
        let names = try FileManager.default.contentsOfDirectory(atPath: storeURL.deletingLastPathComponent().path)
        XCTAssertTrue(names.contains { $0.hasPrefix("usage-history.unreadable-") })
        XCTAssertNil(store().load().volume("Z"))
    }

    // MARK: Since yesterday

    /// A live reading of the 1000 GB disk with `used` in use as Finder counts it, and `purgeable` more counted as free.
    private func live(used: Int64, purgeable: Int64 = 0, total: Int64? = nil) -> DiskSpace {
        let total = total ?? self.total
        return DiskSpace(total: total, available: total - used - purgeable, availableForImportantUsage: total - used,
                         scanned: 0)
    }

    func testChangeSinceYesterdayDoesNotCountPurgeableSpaceAsGrowth() {
        let yesterday = UsageSample(day: key(0), date: day(0), total: total, free: total - 520 * gb,
                                    important: total - 500 * gb)
        let change = UsageTrend.changeSinceYesterday([yesterday], live: live(used: 500 * gb, purgeable: 20 * gb),
                                                     now: day(1), calendar: calendar)
        XCTAssertEqual(change, 0)
        XCTAssertEqual(UsageTrend.changeSinceYesterday([yesterday], live: live(used: 503 * gb, purgeable: 15 * gb),
                                                       now: day(1), calendar: calendar), 3 * gb)
    }

    func testChangeSinceYesterdayNeedsARecordFromYesterdayOfTheSameDisk() {
        let samples = [sample(0, used: 500 * gb)]
        XCTAssertNil(UsageTrend.changeSinceYesterday(samples, live: live(used: 510 * gb), now: day(2), calendar: calendar))
        XCTAssertNil(UsageTrend.changeSinceYesterday(samples, live: live(used: 510 * gb), now: day(0), calendar: calendar))
        XCTAssertNil(UsageTrend.changeSinceYesterday(samples, live: live(used: 510 * gb, total: 2 * total),
                                                     now: day(1), calendar: calendar))
        XCTAssertEqual(UsageTrend.changeSinceYesterday(samples, live: live(used: 510 * gb), now: day(1),
                                                       calendar: calendar), 10 * gb)
    }

    func testLoadingForShowLeavesAnUnreadableOrNewerFileInPlace() throws {
        let folder = storeURL.deletingLastPathComponent().path
        try Data("{ not json".utf8).write(to: storeURL)
        XCTAssertTrue(store().load().isEmpty)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder)
            .contains { $0.hasPrefix("usage-history.unreadable-") })
        XCTAssertEqual(try String(contentsOf: storeURL, encoding: .utf8), "{ not json")

        var newer = UsageHistory(volumes: [VolumeUsageHistory(id: "Z", name: "Z", path: "/", isStartup: true,
                                                              lastSeen: day(0), samples: [sample(0, used: 1)])])
        newer.version = UsageHistory.currentVersion + 1
        try store().save(newer)
        XCTAssertTrue(store().load().isEmpty)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder)
            .contains { $0.hasPrefix("usage-history.unreadable-") })
    }

    func testAFileThatCannotBeReadIsNotSavedOver() throws {
        try store().record([reading()], now: day(0))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: storeURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storeURL.path) }
        XCTAssertThrowsError(try store().record([reading()], now: day(1)))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storeURL.path)
        XCTAssertEqual(store().load().volume("A")?.samples.count, 1)
    }

    func testAlertTimesOfVolumesNoLongerInTheHistoryAreDropped() {
        let history = history(id: "V", samples: [sample(0, used: 1)])
        let alerts: [String: Date] = ["any:V": base, "jump:V": base, "any:gone": base, "full:gone": base, "junk": base]
        XCTAssertEqual(Set(UsageAlert.pruned(alerts, keeping: history).keys), ["any:V", "jump:V"])
    }

    func testEnoughHistoryNeedsThreeSamplesOverTwoDaysInTheWindow() {
        XCTAssertFalse(UsageTrend.hasEnoughHistory([sample(0, used: 1), sample(1, used: 2)], now: day(1)))
        XCTAssertTrue(UsageTrend.hasEnoughHistory(linear(start: 1, step: 0, count: 3), now: day(2)))
        // Old samples outside the last 30 days do not count.
        XCTAssertFalse(UsageTrend.hasEnoughHistory(linear(start: 1, step: 0, count: 3), now: day(60)))
    }

    func testIsYesterdayComparesCalendarDays() {
        XCTAssertTrue(UsageTrend.isYesterday(sample(0, used: 1), now: day(1), calendar: calendar))
        XCTAssertFalse(UsageTrend.isYesterday(sample(0, used: 1), now: day(3), calendar: calendar))
        XCTAssertFalse(UsageTrend.isYesterday(sample(1, used: 1), now: day(1), calendar: calendar))
    }

    func testRecordingTwiceOnTheSameDayKeepsOneSample() throws {
        let first = try store().record([reading()], now: day(0))
        XCTAssertEqual(first.added, ["A"])

        let second = try store().record([reading(used: 510_000_000_000)], now: day(0).addingTimeInterval(3_600))
        XCTAssertEqual(second.added, [])

        let volume = try XCTUnwrap(store().load().volume("A"))
        XCTAssertEqual(volume.samples.count, 1)
        XCTAssertEqual(volume.samples.first?.used, 500 * gb)
    }

    func testRecordingOnTheNextDayAddsASecondSample() throws {
        try store().record([reading()], now: day(0))
        let result = try store().record([reading(used: 520 * gb)], now: day(1))

        XCTAssertEqual(result.added, ["A"])
        let samples = try XCTUnwrap(store().load().volume("A")).samples
        XCTAssertEqual(samples.map(\.day), [key(0), key(1)])
    }

    func testANewVolumeGetsItsOwnSeries() throws {
        try store().record([reading("A")], now: day(0))
        try store().record([reading("A"),
                            reading("B", name: "Backup", path: "/Volumes/Backup", startup: false, used: 100 * gb)],
                           now: day(1))

        let loaded = store().load()
        XCTAssertEqual(loaded.volume("A")?.samples.count, 2)
        XCTAssertEqual(loaded.volume("B")?.samples.count, 1)
        XCTAssertEqual(loaded.volume("B")?.samples.first?.used, 100 * gb)
    }

    func testLoadOfAMissingOrCorruptFileIsEmpty() throws {
        XCTAssertTrue(store().load().volumes.isEmpty)
        XCTAssertTrue(store().load().isEmpty)

        try Data("this is not json".utf8).write(to: storeURL)
        XCTAssertTrue(store().load().volumes.isEmpty)
    }

    func testSaveAndLoadRoundTripWithCompactKeys() throws {
        let original = UsageHistory(volumes: [
            VolumeUsageHistory(id: "A", name: "Macintosh HD", path: "/", isStartup: true, lastSeen: day(2),
                               samples: [sample(1, used: 400 * gb), sample(2, used: 410 * gb)]),
        ])
        try store().save(original)

        XCTAssertEqual(store().load(), original)
        let json = try String(contentsOf: storeURL, encoding: .utf8)
        XCTAssertTrue(json.contains("\"t\":"))
        XCTAssertFalse(json.contains("\"total\""))
    }

    func testClearRemovesTheFile() throws {
        try store().record([reading()], now: day(0))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path))

        try store().clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path))
        XCTAssertTrue(store().load().volumes.isEmpty)
    }

    // MARK: Pruning

    func testRecordingDropsSamplesOlderThanTheRetention() throws {
        try store().save(history(id: "A", samples: [sample(-800, used: 300 * gb), sample(-1, used: 490 * gb)]))

        try store().record([reading()], now: day(0))

        let samples = try XCTUnwrap(store().load().volume("A")).samples
        XCTAssertEqual(samples.map(\.day), [key(-1), key(0)])
    }

    func testRecordingUsesTheGivenRetention() {
        let input = history(id: "A", samples: [sample(-20, used: 300 * gb), sample(-5, used: 480 * gb)])
        let (result, added) = UsageHistoryStore.recording([reading()], into: input, now: day(0), calendar: calendar,
                                                          retentionDays: 10)

        XCTAssertEqual(added, ["A"])
        XCTAssertEqual(result.volume("A")?.samples.map(\.day), [key(-5), key(0)])
    }

    func testAVolumeLeftWithNoSamplesIsRemoved() throws {
        let old = VolumeUsageHistory(id: "OLD", name: "Old Disk", path: "/Volumes/Old", isStartup: false,
                                     lastSeen: day(-800), samples: [sample(-800, used: 1 * gb)])
        try store().save(UsageHistory(volumes: [old]))

        try store().record([reading()], now: day(0))

        XCTAssertNil(store().load().volume("OLD"))
        XCTAssertNotNil(store().load().volume("A"))
    }

    func testPrunedDropsOldSamplesAndEmptyVolumes() {
        let input = UsageHistory(volumes: [
            VolumeUsageHistory(id: "A", name: "Alpha", path: "/Volumes/Alpha", isStartup: false, lastSeen: day(0),
                               samples: [sample(-10, used: 100 * gb), sample(-3, used: 110 * gb), sample(0, used: 120 * gb)]),
            VolumeUsageHistory(id: "B", name: "Beta", path: "/Volumes/Beta", isStartup: false, lastSeen: day(-30),
                               samples: [sample(-30, used: 100 * gb)]),
        ])

        let pruned = UsageHistoryStore.pruned(input, now: day(0), retentionDays: 5)

        XCTAssertEqual(pruned.volumes.map(\.id), ["A"])
        XCTAssertEqual(pruned.volume("A")?.samples.map(\.day), [key(-3), key(0)])
    }

    // MARK: Renames, removals, startup disk, order

    func testRenamedVolumeKeepsItsSamplesAndUpdatesNameAndPath() throws {
        try store().record([reading("A", name: "Old Name", path: "/Volumes/Old Name", startup: false)], now: day(0))
        try store().record([reading("A", name: "New Name", path: "/Volumes/New Name", startup: false, used: 510 * gb)],
                           now: day(1))

        let volume = try XCTUnwrap(store().load().volume("A"))
        XCTAssertEqual(volume.name, "New Name")
        XCTAssertEqual(volume.path, "/Volumes/New Name")
        XCTAssertEqual(volume.samples.count, 2)
    }

    func testAVolumeMissingFromTheReadingsKeepsItsSamples() throws {
        try store().record([reading("A"), reading("B", name: "Backup", path: "/Volumes/Backup", startup: false)], now: day(0))
        let lastSeen = try XCTUnwrap(store().load().volume("B")).lastSeen

        try store().record([reading("A")], now: day(1))

        let volume = try XCTUnwrap(store().load().volume("B"))
        XCTAssertEqual(volume.samples.count, 1)
        XCTAssertEqual(volume.lastSeen, lastSeen)
    }

    func testOnlyOneVolumeStaysTheStartupDisk() throws {
        try store().record([reading("A", startup: true)], now: day(0))
        try store().record([reading("B", name: "Data", path: "/Volumes/Data", startup: true)], now: day(1))

        let loaded = store().load()
        XCTAssertEqual(loaded.volume("A")?.isStartup, false)
        XCTAssertEqual(loaded.volume("B")?.isStartup, true)
        XCTAssertEqual(loaded.volumes.filter(\.isStartup).count, 1)
    }

    func testTheStartupDiskSortsFirstThenByName() throws {
        try store().record([reading("Z", name: "Zeta", path: "/Volumes/Zeta", startup: false),
                            reading("Y", name: "Alpha", path: "/Volumes/Alpha", startup: false),
                            reading("M", name: "Macintosh HD", path: "/", startup: true)],
                           now: day(0))

        XCTAssertEqual(store().load().volumes.map(\.name), ["Macintosh HD", "Alpha", "Zeta"])
    }

    // MARK: Samples

    func testUsedIsTotalMinusWhatIsAvailable() {
        let plain = UsageSample(day: key(0), date: day(0), total: 100, free: 20)
        XCTAssertEqual(plain.used, 80)

        let important = UsageSample(day: key(0), date: day(0), total: 100, free: 20, important: 50)
        XCTAssertEqual(important.used, 50)
        XCTAssertEqual(important.purgeable, 30)
    }

    func testFreeAndImportantAreClamped() {
        let overfull = UsageSample(day: key(0), date: day(0), total: 100, free: 150)
        XCTAssertEqual(overfull.free, 100)
        XCTAssertEqual(overfull.used, 0)

        let lowImportant = UsageSample(day: key(0), date: day(0), total: 100, free: 20, important: 5)
        XCTAssertEqual(lowImportant.important, 20)

        let highImportant = UsageSample(day: key(0), date: day(0), total: 100, free: 20, important: 150)
        XCTAssertEqual(highImportant.important, 100)

        let negative = UsageSample(day: key(0), date: day(0), total: -5, free: -3)
        XCTAssertEqual(negative.total, 0)
        XCTAssertEqual(negative.free, 0)
    }

    // MARK: Trends

    func testChangeOverSevenDays() {
        // Used 800 GB rising 10 GB a day: the last week (days 2 to 9) went from 820 GB to 890 GB.
        let samples = linear(start: 800 * gb, step: 10 * gb)
        XCTAssertEqual(UsageTrend.change(samples, overDays: 7, now: day(9)), 70 * gb)
        XCTAssertNil(UsageTrend.change([sample(0, used: 500 * gb)], overDays: 7, now: day(0)))
    }

    func testDailyGrowthOfALinearSeriesIsItsSlope() throws {
        let samples = linear(start: 800 * gb, step: 10 * gb)
        let growth = try XCTUnwrap(UsageTrend.dailyGrowth(samples, overDays: 30, now: day(9)))
        XCTAssertEqual(growth, Double(10 * gb), accuracy: 1)
    }

    func testFlatAndShrinkingSeriesAreNotFillingUp() {
        let flat = linear(start: 800 * gb, step: 0)
        XCTAssertNil(UsageTrend.daysUntilFull(flat, now: day(9)))
        XCTAssertEqual(UsageTrend.dailyGrowth(flat, overDays: 30, now: day(9)), 0)

        let shrinking = linear(start: 900 * gb, step: -10 * gb)
        XCTAssertNil(UsageTrend.daysUntilFull(shrinking, now: day(9)))
        XCTAssertNil(UsageTrend.projectedFullDate(shrinking, now: day(9)))
    }

    func testDaysUntilFullForLinearGrowth() throws {
        // Used 810 GB rising 10 GB a day: on the last of ten days 900 GB is used and 100 GB is left, 10 days at that pace.
        let samples = linear(start: 810 * gb, step: 10 * gb)
        let days = try XCTUnwrap(UsageTrend.daysUntilFull(samples, now: day(9)))
        XCTAssertEqual(days, 10, accuracy: 0.01)

        let date = try XCTUnwrap(UsageTrend.projectedFullDate(samples, now: day(9)))
        XCTAssertEqual(date.timeIntervalSince(day(9)), 10 * 86_400, accuracy: 3_600)
    }

    func testFewerThanThreeSamplesGiveNoProjection() {
        let two = linear(start: 800 * gb, step: 10 * gb, count: 2)
        XCTAssertNil(UsageTrend.daysUntilFull(two, now: day(1)))
        XCTAssertNil(UsageTrend.projectedFullDate(two, now: day(1)))
    }

    func testBiggestJumpsAreSortedLargestFirstAndIgnoreFalls() {
        // Changes of +5, -20, +30, +1 and +12 GB.
        let used: [Int64] = [100, 105, 85, 115, 116, 128]
        let samples = used.enumerated().map { sample($0.offset, used: $0.element * gb) }

        let jumps = UsageTrend.biggestJumps(samples, limit: 3)
        XCTAssertEqual(jumps.map(\.delta), [30 * gb, 12 * gb, 5 * gb])
        XCTAssertEqual(jumps.first?.day, key(3))
        XCTAssertEqual(UsageTrend.biggestJumps(samples, limit: 1).count, 1)
        XCTAssertEqual(UsageTrend.biggestJumps(samples, limit: 10).count, 4)
    }

    func testLastDayChangeOnlyWhenThePreviousSampleIsFromTheDayBefore() {
        let consecutive = [sample(0, used: 500 * gb), sample(1, used: 520 * gb)]
        XCTAssertEqual(UsageTrend.lastDayChange(consecutive, calendar: calendar), 20 * gb)

        let gap = [sample(0, used: 500 * gb), sample(2, used: 520 * gb)]
        XCTAssertNil(UsageTrend.lastDayChange(gap, calendar: calendar))

        let sameDay = [sample(0, used: 500 * gb),
                       UsageSample(day: key(0), date: day(0).addingTimeInterval(3_600), total: total, free: total - 520 * gb)]
        XCTAssertNil(UsageTrend.lastDayChange(sameDay, calendar: calendar))

        XCTAssertNil(UsageTrend.lastDayChange([sample(0, used: 500 * gb)], calendar: calendar))
    }

    func testBaselineIsTheLatestSampleBeforeToday() {
        let samples = [sample(0, used: 500 * gb), sample(1, used: 520 * gb), sample(2, used: 530 * gb)]

        XCTAssertEqual(UsageTrend.baseline(samples, now: day(2), calendar: calendar), samples[1])
        XCTAssertEqual(UsageTrend.baseline(samples, now: day(5), calendar: calendar), samples[2])
        XCTAssertNil(UsageTrend.baseline(samples, now: day(0), calendar: calendar))
    }

    // MARK: Alerts

    func testAJumpOverTheThresholdAlerts() {
        // Threshold for a 1000 GB disk is the smaller of 10 GB and 5% (50 GB): 10 GB. A 15 GB day alerts.
        let h = history(samples: [sample(0, used: 500 * gb), sample(1, used: 515 * gb)])
        let events = evaluate(h, settings: alertSettings(full: false), now: day(1))

        XCTAssertEqual(events, [UsageAlertEvent(volumeID: "V", volumeName: "Volume", kind: .jump(delta: 15 * gb))])
    }

    func testAJumpUnderTheThresholdDoesNotAlert() {
        let h = history(samples: [sample(0, used: 500 * gb), sample(1, used: 505 * gb)])
        XCTAssertTrue(evaluate(h, settings: alertSettings(full: false), now: day(1)).isEmpty)
    }

    func testThresholdIsTheSmallerOfBytesAndPercentOfTheDisk() {
        XCTAssertEqual(UsageAlertSettings(jumpBytes: 10 * gb, jumpPercent: 5).jumpThreshold(total: 1_000 * gb), 10 * gb)
        XCTAssertEqual(UsageAlertSettings(jumpBytes: 50 * gb, jumpPercent: 1).jumpThreshold(total: 1_000 * gb), 10 * gb)
        XCTAssertEqual(UsageAlertSettings(jumpBytes: 0, jumpPercent: 2).jumpThreshold(total: 1_000 * gb), 20 * gb)
        XCTAssertEqual(UsageAlertSettings(jumpBytes: 3 * gb, jumpPercent: 0).jumpThreshold(total: 1_000 * gb), 3 * gb)
    }

    func testAJumpAlertsAtThePercentThresholdWhenThatIsSmaller() {
        // 12 GB is over 1% of 1000 GB (10 GB), though under the 50 GB byte limit, so it alerts.
        let h = history(samples: [sample(0, used: 500 * gb), sample(1, used: 512 * gb)])
        let settings = UsageAlertSettings(jumpEnabled: true, jumpBytes: 50 * gb, jumpPercent: 1,
                                          fullEnabled: false, fullWithinDays: 30)
        XCTAssertEqual(evaluate(h, settings: settings, now: day(1)).map(\.kind), [.jump(delta: 12 * gb)])
    }

    func testNoJumpAlertWhenJumpsAreTurnedOff() {
        let h = history(samples: [sample(0, used: 500 * gb), sample(1, used: 530 * gb)])
        XCTAssertTrue(evaluate(h, settings: alertSettings(jump: false, full: false), now: day(1)).isEmpty)
    }

    func testAtMostOneAlertPerVolumePerDay() {
        let h = history(samples: [sample(0, used: 500 * gb), sample(1, used: 515 * gb)])
        let first = evaluate(h, settings: alertSettings(full: false), now: day(1))
        XCTAssertEqual(first.count, 1)

        let lastAlerts = UsageAlert.noting(first, in: [:], at: day(1))
        XCTAssertTrue(evaluate(h, settings: alertSettings(full: false), lastAlerts: lastAlerts,
                               now: day(1).addingTimeInterval(3_600)).isEmpty)
    }

    func testAJumpIsReportedBeforeFillingUp() {
        // Used 800 GB rising 15 GB a day: a 15 GB jump today, and full in about four days.
        let samples = (0..<10).map { sample($0, used: (800 + 15 * Int64($0)) * gb) }
        let events = evaluate(history(samples: samples), now: day(9))

        XCTAssertEqual(events.map(\.kind), [.jump(delta: 15 * gb)])
    }

    func testFillingUpAlertsOnlyWithinTheDays() throws {
        // Used 700 GB rising 5 GB a day: 255 GB left on the last of ten days, about 51 days at this pace.
        let samples = (0..<10).map { sample($0, used: (700 + 5 * Int64($0)) * gb) }
        let h = history(samples: samples)

        XCTAssertTrue(evaluate(h, settings: alertSettings(days: 30), now: day(9)).isEmpty)

        let events = evaluate(h, settings: alertSettings(days: 60), now: day(9))
        XCTAssertEqual(events.count, 1)
        guard case .fillingUp(let days) = events.first?.kind else {
            return XCTFail("expected a filling-up alert")
        }
        XCTAssertTrue((50...51).contains(days))
    }

    func testFillingUpRepeatsAtMostOnceAWeek() {
        let samples = (0..<10).map { sample($0, used: (700 + 5 * Int64($0)) * gb) }
        let h = history(samples: samples)
        let settings = alertSettings(days: 60)
        let first = evaluate(h, settings: settings, now: day(9))
        XCTAssertEqual(first.map(\.kind.key), ["full"])

        // Alerted three days ago: held back.
        let threeDaysAgo = UsageAlert.noting(first, in: [:], at: day(6))
        XCTAssertTrue(evaluate(h, settings: settings, lastAlerts: threeDaysAgo, now: day(9)).isEmpty)

        // Alerted six days ago: still held back.
        let sixDaysAgo = UsageAlert.noting(first, in: [:], at: day(3))
        XCTAssertTrue(evaluate(h, settings: settings, lastAlerts: sixDaysAgo, now: day(9)).isEmpty)

        // Alerted seven days ago: alerts again.
        let sevenDaysAgo = UsageAlert.noting(first, in: [:], at: day(2))
        XCTAssertEqual(evaluate(h, settings: settings, lastAlerts: sevenDaysAgo, now: day(9)).map(\.kind.key), ["full"])
    }

    func testOnlyTheGivenVolumesAreChecked() {
        let jumpSamples = [sample(0, used: 500 * gb), sample(1, used: 520 * gb)]
        let h = UsageHistory(volumes: [
            VolumeUsageHistory(id: "A", name: "Alpha", path: "/Volumes/Alpha", isStartup: false, lastSeen: day(1), samples: jumpSamples),
            VolumeUsageHistory(id: "B", name: "Beta", path: "/Volumes/Beta", isStartup: false, lastSeen: day(1), samples: jumpSamples),
        ])

        let events = evaluate(h, settings: alertSettings(full: false), volumes: ["B"], now: day(1))
        XCTAssertEqual(events.map(\.volumeID), ["B"])
    }

    func testAVolumeWhoseLatestSampleIsNotTodayDoesNotAlert() {
        // The last sample is from yesterday, so a disk that is not connected today does not alert about it.
        let h = history(samples: [sample(0, used: 500 * gb), sample(1, used: 520 * gb)])
        XCTAssertTrue(evaluate(h, settings: alertSettings(full: false), now: day(2)).isEmpty)
    }

    func testAnAlertNotedInTheFutureDoesNotBlock() {
        let h = history(samples: [sample(0, used: 500 * gb), sample(1, used: 515 * gb)])
        let future = day(1).addingTimeInterval(3_600)

        let jumpEvents = evaluate(h, settings: alertSettings(full: false), lastAlerts: ["any:V": future], now: day(1))
        XCTAssertEqual(jumpEvents.count, 1)

        let fill = (0..<10).map { sample($0, used: (700 + 5 * Int64($0)) * gb) }
        let fillEvents = evaluate(history(samples: fill), settings: alertSettings(days: 60),
                                  lastAlerts: ["full:V": future], now: day(9))
        XCTAssertEqual(fillEvents.map(\.kind.key), ["full"])
    }

    // MARK: Demo data

    func testDemoHasTwoVolumesWithTheStartupDiskFirstAndSortedSamples() {
        let demo = UsageHistoryDemo.history(now: day(0), days: 400, calendar: calendar)

        XCTAssertEqual(demo.volumes.count, 2)
        XCTAssertEqual(demo.volumes.first?.isStartup, true)
        for volume in demo.volumes {
            XCTAssertFalse(volume.samples.isEmpty)
            XCTAssertTrue(zip(volume.samples, volume.samples.dropFirst()).allSatisfy { $0.date < $1.date })
        }
    }

    // MARK: Command options

    func testOptionsParseEachFlag() throws {
        XCTAssertEqual(try UsageHistoryCommand.options([]), UsageHistoryCommand.Options())
        XCTAssertEqual(try UsageHistoryCommand.options(["--days", "7"]).days, 7)

        let all = try UsageHistoryCommand.options(["--days", "7", "--volume", "Backup", "--json", "--record"])
        XCTAssertEqual(all, UsageHistoryCommand.Options(days: 7, volume: "Backup", json: true, record: true))
    }

    func testBadOptionsThrow() {
        XCTAssertThrowsError(try UsageHistoryCommand.options(["--days"]))
        XCTAssertThrowsError(try UsageHistoryCommand.options(["--days", "0"]))
        XCTAssertThrowsError(try UsageHistoryCommand.options(["--days", "many"]))
        XCTAssertThrowsError(try UsageHistoryCommand.options(["--volume"]))
        XCTAssertThrowsError(try UsageHistoryCommand.options(["--bogus"]))
    }

    // MARK: Command run

    func testRecordWritesTodaysSampleAndPrintsATable() {
        let (status, lines) = runCommand(UsageHistoryCommand.Options(record: true), now: day(0))

        XCTAssertEqual(status, 0)
        let output = lines.joined(separator: "\n")
        XCTAssertTrue(output.contains("Macintosh HD"))
        XCTAssertTrue(output.contains(key(0)))
        XCTAssertEqual(store().load().volume("A")?.samples.count, 1)
    }

    func testJsonOutputParses() throws {
        try store().record([reading()], now: day(0))

        let (status, lines) = runCommand(UsageHistoryCommand.Options(json: true), now: day(0))

        XCTAssertEqual(status, 0)
        let object = try JSONSerialization.jsonObject(with: Data(lines.joined(separator: "\n").utf8))
        let volumes = try XCTUnwrap(object as? [[String: Any]])
        XCTAssertEqual(volumes.first?["name"] as? String, "Macintosh HD")
    }

    func testAnUnknownVolumeReturnsOne() throws {
        try store().record([reading()], now: day(0))

        let (status, lines) = runCommand(UsageHistoryCommand.Options(volume: "Nope"), now: day(0))

        XCTAssertEqual(status, 1)
        XCTAssertTrue(lines.joined().contains("Nope"))
    }

    func testAnEmptyStorePrintsNothingRecordedAndReturnsZero() {
        let (status, lines) = runCommand(UsageHistoryCommand.Options(), now: day(0))

        XCTAssertEqual(status, 0)
        XCTAssertTrue(lines.joined().contains("No disk usage recorded"))
    }
}
