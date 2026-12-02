import XCTest
@testable import RoomyCore

/// FolderSizes, ScanHistoryStore and SizeTrend on hand-made trees and records.
final class ScanHistoryTests: XCTestCase {
    private let mb: Int64 = 1_000_000
    private var folder = ""
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private let day: TimeInterval = 86_400
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("RoomyHistoryTests-\(UUID().uuidString)").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// /scan with Downloads (movie 600 MB, Old/Deep/Deeper/Deepest/huge 300 MB, and a tiny 1 MB folder under Old),
    /// plus a 2 MB folder directly in the root.
    private func sampleTree() -> ScanTree {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 0)
        let downloads = tree.append(name: "Downloads", parent: ScanTree.root, kind: .directory, size: 0, modified: 0, flags: [])
        tree.append(name: "movie.mov", parent: downloads, kind: .file, size: 600 * mb, modified: 0, flags: [])
        let old = tree.append(name: "Old", parent: downloads, kind: .directory, size: 0, modified: 0, flags: [])
        var parent = old
        for name in ["Deep", "Deeper", "Deepest"] {
            parent = tree.append(name: name, parent: parent, kind: .directory, size: 0, modified: 0, flags: [])
        }
        tree.append(name: "huge.bin", parent: parent, kind: .file, size: 300 * mb, modified: 0, flags: [])
        tree.append(name: "tiny.txt", parent: old, kind: .file, size: mb, modified: 0, flags: [])
        let tiny = tree.append(name: "Tiny", parent: ScanTree.root, kind: .directory, size: 0, modified: 0, flags: [])
        tree.append(name: "note.txt", parent: tiny, kind: .file, size: 2 * mb, modified: 0, flags: [])
        tree.finalize()
        return tree
    }

    private func record(_ root: String, daysAgo: Double, sizes: [String: Int64] = [:]) -> FolderSizes {
        FolderSizes(rootPath: root, date: now.addingTimeInterval(-daysAgo * day), sizes: sizes)
    }

    private func store(keep: Int = ScanHistoryStore.defaultKeepCount) -> ScanHistoryStore {
        ScanHistoryStore(directory: folder + "/History", keepCount: keep)
    }

    // MARK: FolderSizes

    func testKeepsRootDirectChildrenAndBigFoldersWithinDepth() {
        let sizes = FolderSizes(tree: sampleTree(), maxDepth: 4, minimumBytes: 50 * mb, date: now)

        XCTAssertEqual(sizes.rootPath, "/scan")
        XCTAssertEqual(sizes.rootBytes, sampleTree().size(ScanTree.root))
        XCTAssertEqual(sizes.bytes(at: "/scan/Downloads"), 600 * mb + 300 * mb + mb)
        XCTAssertEqual(sizes.bytes(at: "/scan/Downloads/Old"), 300 * mb + mb)
        XCTAssertEqual(sizes.bytes(at: "/scan/Downloads/Old/Deep"), 300 * mb)
        XCTAssertEqual(sizes.bytes(at: "/scan/Downloads/Old/Deep/Deeper"), 300 * mb)
        // Direct children of the root are always kept, even when small.
        XCTAssertEqual(sizes.bytes(at: "/scan/Tiny"), 2 * mb)
    }

    func testSmallAndTooDeepFoldersAreLeftOut() {
        let sizes = FolderSizes(tree: sampleTree(), maxDepth: 3, minimumBytes: 50 * mb, date: now)

        // Deepest is level 5 below the root, so it is not kept at depth 3.
        XCTAssertNil(sizes.bytes(at: "/scan/Downloads/Old/Deep/Deeper/Deepest"))
        XCTAssertNil(sizes.bytes(at: "/scan/Downloads/Old/Deep/Deeper"))
        XCTAssertNotNil(sizes.bytes(at: "/scan/Downloads/Old/Deep"))
    }

    func testFoldersBelowTheMinimumHaveNoKeptChildren() {
        let sizes = FolderSizes(tree: sampleTree(), maxDepth: 10, minimumBytes: 400 * mb, date: now)

        XCTAssertNotNil(sizes.bytes(at: "/scan/Downloads"))
        XCTAssertNil(sizes.bytes(at: "/scan/Downloads/Old"))
        XCTAssertEqual(sizes.sizes.keys.sorted(), ["/scan", "/scan/Downloads", "/scan/Tiny"])
    }

    func testFolderSizesRoundTripThroughJSON() throws {
        let original = FolderSizes(rootPath: "/scan", date: now, volumeID: "disk3", sizes: ["/scan": 5, "/scan/A": 2])
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(FolderSizes.self, from: data), original)
    }

    // MARK: Store

    func testRecordsAreSavedNewestFirstAndPerRoot() throws {
        let history = store()
        try history.append(record("/scan", daysAgo: 3), calendar: calendar)
        try history.append(record("/scan", daysAgo: 1), calendar: calendar)
        try history.append(record("/other", daysAgo: 2), calendar: calendar)

        XCTAssertEqual(history.records(for: "/scan").map(\.date), [now.addingTimeInterval(-day), now.addingTimeInterval(-3 * day)])
        XCTAssertEqual(history.records(for: "/other").count, 1)
        XCTAssertEqual(history.records(for: "/nothing"), [])
    }

    func testOneRecordPerCalendarDayNewerReplacesOlder() throws {
        let history = store()
        let morning = now.addingTimeInterval(-2 * day)
        try history.append(FolderSizes(rootPath: "/scan", date: morning, sizes: ["/scan": 1]), calendar: calendar)
        try history.append(FolderSizes(rootPath: "/scan", date: morning.addingTimeInterval(3600), sizes: ["/scan": 2]), calendar: calendar)

        let saved = history.records(for: "/scan")
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.rootBytes, 2)
    }

    func testOnlyTheNewestRecordsAreKept() throws {
        let history = store(keep: 3)
        for days in 1...5 {
            try history.append(record("/scan", daysAgo: Double(days), sizes: ["/scan": Int64(days)]), calendar: calendar)
        }

        let saved = history.records(for: "/scan")
        XCTAssertEqual(saved.compactMap(\.rootBytes), [1, 2, 3])
    }

    func testCorruptFileIsTreatedAsEmptyAndReplaced() throws {
        let history = store()
        let path = history.filePath(forRoot: "/scan")
        try FileManager.default.createDirectory(atPath: history.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: URL(fileURLWithPath: path))

        XCTAssertEqual(history.records(for: "/scan"), [])
        try history.append(record("/scan", daysAgo: 1), calendar: calendar)
        XCTAssertEqual(history.records(for: "/scan").count, 1)
    }

    func testRecordClosestToDate() throws {
        let history = store()
        try history.append(record("/scan", daysAgo: 10, sizes: ["/scan": 10]), calendar: calendar)
        try history.append(record("/scan", daysAgo: 6, sizes: ["/scan": 6]), calendar: calendar)
        try history.append(record("/scan", daysAgo: 1, sizes: ["/scan": 1]), calendar: calendar)

        XCTAssertEqual(history.record(for: "/scan", closestTo: now.addingTimeInterval(-5.5 * day))?.rootBytes, 6)
        XCTAssertEqual(history.record(for: "/scan", closestTo: now)?.rootBytes, 1)
        XCTAssertNil(history.record(for: "/empty", closestTo: now))
    }

    func testWeekAgoIsTheNewestRecordAtLeastSixDaysOld() throws {
        let history = store()
        try history.append(record("/scan", daysAgo: 20, sizes: ["/scan": 20]), calendar: calendar)
        try history.append(record("/scan", daysAgo: 8, sizes: ["/scan": 8]), calendar: calendar)
        try history.append(record("/scan", daysAgo: 6.5, sizes: ["/scan": 7]), calendar: calendar)
        try history.append(record("/scan", daysAgo: 2, sizes: ["/scan": 2]), calendar: calendar)

        let baseline = try XCTUnwrap(history.weekAgo(for: "/scan", now: now))
        XCTAssertFalse(baseline.isFallback)
        XCTAssertEqual(baseline.record.rootBytes, 7)
    }

    func testWeekAgoFallsBackToTheOldestFlagged() throws {
        let history = store()
        try history.append(record("/scan", daysAgo: 3, sizes: ["/scan": 3]), calendar: calendar)
        try history.append(record("/scan", daysAgo: 1, sizes: ["/scan": 1]), calendar: calendar)

        let baseline = try XCTUnwrap(history.weekAgo(for: "/scan", now: now))
        XCTAssertTrue(baseline.isFallback)
        XCTAssertEqual(baseline.record.rootBytes, 3)
        XCTAssertNil(history.weekAgo(for: "/empty", now: now))
    }

    func testRecordsDatedInTheFutureDoNotCountAsAWeekOld() throws {
        let history = store()
        try history.append(record("/scan", daysAgo: -10, sizes: ["/scan": 9]), calendar: calendar)

        let baseline = try XCTUnwrap(history.weekAgo(for: "/scan", now: now))
        XCTAssertTrue(baseline.isFallback)
    }

    func testRemoveDeletesTheHistory() throws {
        let history = store()
        try history.append(record("/scan", daysAgo: 1), calendar: calendar)
        history.remove(root: "/scan")
        XCTAssertEqual(history.records(for: "/scan"), [])
    }

    // MARK: SizeTrend

    func testTrendIsOldestFirstAndSkipsRecordsWithoutTheFolder() {
        let records = [
            record("/scan", daysAgo: 1, sizes: ["/scan/Downloads": 30]),
            record("/scan", daysAgo: 9, sizes: ["/scan/Other": 1]),
            record("/scan", daysAgo: 5, sizes: ["/scan/Downloads": 10]),
        ]

        let trend = SizeTrend(path: "/scan/Downloads", records: records)
        XCTAssertEqual(trend.points.map(\.bytes), [10, 30])
        XCTAssertFalse(trend.isEmpty)
        XCTAssertTrue(SizeTrend(path: "/scan/Missing", records: records).isEmpty)
    }

    // MARK: Watched folders, pruning, and the history of a folder

    func testWatchedFoldersAreKeptWhateverTheirDepthOrSize() {
        let tree = sampleTree()
        // With a depth limit of 1, Deeper (under Old/Deep) is not recorded.
        let plain = FolderSizes(tree: tree, maxDepth: 1, minimumBytes: 50 * mb, date: now)
        XCTAssertNil(plain.bytes(at: "/scan/Downloads/Old/Deep/Deeper"))
        XCTAssertNil(plain.bytes(at: "/scan/Downloads/Old"))

        let watched = FolderSizes(tree: tree, maxDepth: 1, minimumBytes: 50 * mb, date: now,
                                  alwaysInclude: ["/scan/Downloads/Old/Deep/Deeper"])
        XCTAssertEqual(watched.bytes(at: "/scan/Downloads/Old/Deep/Deeper"), 300 * mb)
        XCTAssertEqual(watched.bytes(at: "/scan/Downloads/Old/Deep"), 300 * mb, "The folders above it are kept too")
        XCTAssertEqual(watched.bytes(at: "/scan/Downloads/Old"), 301 * mb)
        XCTAssertEqual(watched.minimumBytes, 50 * mb)
    }

    func testAFolderOlderThanNinetyDaysIsRemovedWhenAnotherIsSaved() throws {
        let store = ScanHistoryStore(directory: folder + "/History")
        try store.append(record("/old/root", daysAgo: 100))
        XCTAssertEqual(store.roots(), ["/old/root"])

        try store.append(record("/new/root", daysAgo: 0))
        XCTAssertEqual(store.roots(), ["/new/root"], "The folder with no record in 90 days is pruned")
        XCTAssertTrue(store.records(for: "/old/root").isEmpty)
    }

    func testOnlyTheNewestFoldersAreKeptBeyondTheCap() throws {
        let store = ScanHistoryStore(directory: folder + "/History", maxRoots: 3)
        for (i, daysAgo) in [5.0, 4.0, 3.0, 2.0, 1.0].enumerated() {
            try store.append(record("/root\(i)", daysAgo: daysAgo))
        }
        XCTAssertEqual(Set(store.roots()), ["/root2", "/root3", "/root4"], "The oldest folders go first")
    }

    func testARootIsFoundByTheMostSpecificFolderThatHoldsIt() {
        let roots = ["/Users/me", "/Users/me/Downloads", "/Users/me/Downloads2"]
        XCTAssertEqual(ScanHistoryStore.root(containing: "/Users/me/Downloads/a.zip", in: roots), "/Users/me/Downloads")
        XCTAssertEqual(ScanHistoryStore.root(containing: "/Users/me/Downloads2", in: roots), "/Users/me/Downloads2")
        XCTAssertEqual(ScanHistoryStore.root(containing: "/Users/me/Music", in: roots), "/Users/me")
        XCTAssertNil(ScanHistoryStore.root(containing: "/elsewhere", in: roots))
        XCTAssertFalse(DiskScanner.isInside("/Users/me/Downloads2", folder: "/Users/me/Downloads"))
    }
}
