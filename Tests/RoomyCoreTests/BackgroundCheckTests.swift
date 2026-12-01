import XCTest
@testable import RoomyCore

/// When a background check runs, and the size the history takes on disk.
final class BackgroundCheckTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400
    private var folder = ""

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("RoomyBackgroundTests-\(UUID().uuidString)").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: folder)
    }

    func testDailyChecksAlwaysRun() {
        XCTAssertTrue(BackgroundCheckPolicy.isDue(.daily, lastCheck: nil, now: now))
        XCTAssertTrue(BackgroundCheckPolicy.isDue(.daily, lastCheck: now.addingTimeInterval(-2 * 3600), now: now))
    }

    func testWeeklyChecksWaitAWeek() {
        XCTAssertTrue(BackgroundCheckPolicy.isDue(.weekly, lastCheck: nil, now: now))
        XCTAssertFalse(BackgroundCheckPolicy.isDue(.weekly, lastCheck: now.addingTimeInterval(-3 * day), now: now))
        XCTAssertFalse(BackgroundCheckPolicy.isDue(.weekly, lastCheck: now.addingTimeInterval(-7 * day + 60), now: now))
        XCTAssertTrue(BackgroundCheckPolicy.isDue(.weekly, lastCheck: now.addingTimeInterval(-7 * day), now: now))
        XCTAssertTrue(BackgroundCheckPolicy.isDue(.weekly, lastCheck: now.addingTimeInterval(day), now: now),
                      "a check dated in the future must not hold the weekly check back")
    }

    func testStoredBytesAddsUpTheHistoryFiles() throws {
        let store = ScanHistoryStore(directory: folder)
        XCTAssertEqual(store.storedBytes(), 0)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data(count: 1_000).write(to: URL(fileURLWithPath: folder + "/a.roomyhistory"))
        try Data(count: 234).write(to: URL(fileURLWithPath: folder + "/b.roomyhistory"))
        try Data(count: 5_000).write(to: URL(fileURLWithPath: folder + "/notes.txt"))
        XCTAssertEqual(store.storedBytes(), 1_234)
    }
}
