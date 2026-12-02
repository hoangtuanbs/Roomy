import Foundation
import XCTest
@testable import RoomyCore

/// Folder limits: the plan each strategy makes, the rules that protect items, the checks made again before each item
/// moves, the saved rules, the cleanup history and the command line. Every folder is a temporary one, and the Trash
/// is a folder of the test.
final class FolderLimitTests: XCTestCase {
    private var base = ""
    private var home = ""
    private var folder = ""
    private let fm = FileManager.default
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let mib: Int64 = 1_048_576

    override func setUpWithError() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("RoomyFolderLimit-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        base = DiskScanner.standardize(root.path)
        home = base + "/home"
        folder = base + "/watch"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: base)
    }

    private var policy: SafetyPolicy { SafetyPolicy(homePath: home) }
    private var planner: FolderLimitPlanner { FolderLimitPlanner(policy: policy, now: now) }

    /// A date at noon UTC on the given day.
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    /// A file of `bytes` inside the test folder, with its modification date set.
    private func file(_ relative: String, bytes: Int64 = 1_048_576, modified: Date) throws {
        let path = folder + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: Int(bytes)).write(to: URL(fileURLWithPath: path))
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: path)
    }

    private func total() throws -> Int64 {
        try planner.measure(folder)
    }

    private func makePlan(_ strategy: FolderCleaningStrategy, limit: Int64, keepDays: Int = 0, percent: Int = 100) throws -> FolderLimitPlan {
        try planner.plan(for: FolderLimitRule(folderPath: folder, limitBytes: limit, strategy: strategy,
                                              keepNewerThanDays: keepDays, cleanDownToPercent: percent))
    }

    /// The picked paths, relative to the test folder.
    private func picked(_ plan: FolderLimitPlan) -> [String] {
        plan.picked.map { String($0.path.dropFirst(folder.count + 1)) }
    }

    private func cleaner(_ trasher: Trasher) -> FolderLimitCleaner {
        FolderLimitCleaner(policy: policy, trasher: trasher, history: nil, now: now)
    }

    // MARK: Strategies

    /// old.bin (2019); mid holds 2020 and 2023; stale holds 2018 and 2024; new.bin (2025).
    private func makeMixedFolder() throws {
        try file("old.bin", modified: date(2019, 3, 1))
        try file("mid/a.bin", modified: date(2020, 1, 1))
        try file("mid/b.bin", modified: date(2023, 5, 1))
        try file("stale/a.bin", modified: date(2018, 1, 1))
        try file("stale/b.bin", modified: date(2024, 2, 1))
        try file("new.bin", modified: date(2025, 9, 1))
    }

    func testMeasureCountsEverythingInside() async throws {
        try file("a.bin", modified: date(2020, 1, 1))
        try file("sub/b.bin", modified: date(2020, 1, 1))
        let measured = try total()
        XCTAssertGreaterThanOrEqual(measured, 2 * mib)
        XCTAssertLessThan(measured, 2 * mib + 65_536)
    }

    func testOldestTopLevelFirstUsesTheNewestDateInsideEachFolder() async throws {
        try makeMixedFolder()
        let plan = try makePlan(.oldestTopLevelFirst, limit: try total() - mib * 3 / 2)
        // Order by date: old.bin (2019), mid (2023, its newest), stale (2024), new.bin (2025).
        XCTAssertEqual(picked(plan), ["old.bin", "mid"])
        XCTAssertEqual(plan.overBy, mib * 3 / 2)
        XCTAssertEqual(plan.bytesToFree, mib * 3 / 2)
        XCTAssertEqual(plan.shortfall, 0)
        XCTAssertTrue(plan.picked[1].isDirectory)
        XCTAssertFalse(plan.picked[0].isDirectory)
    }

    func testOldestFilesFirstPicksFilesAcrossFolders() async throws {
        try makeMixedFolder()
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 5 / 2)
        // Order by date: stale/a (2018), old (2019), mid/a (2020), mid/b (2023), stale/b (2024), new (2025).
        XCTAssertEqual(picked(plan), ["stale/a.bin", "old.bin", "mid/a.bin"])
        XCTAssertEqual(plan.shortfall, 0)
    }

    func testLargestFilesFirstPicksBiggestFiles() async throws {
        try file("big.bin", bytes: 3 * mib, modified: date(2025, 1, 1))
        try file("mid/a.bin", bytes: mib, modified: date(2019, 1, 1))
        try file("mid/b.bin", bytes: 2 * mib, modified: date(2022, 1, 1))
        try file("small.bin", bytes: mib, modified: date(2018, 1, 1))
        let plan = try makePlan(.largestFilesFirst, limit: try total() - 4 * mib)
        XCTAssertEqual(picked(plan), ["big.bin", "mid/b.bin"])
        XCTAssertEqual(plan.shortfall, 0)
    }

    func testLargestTopLevelFirstPicksWholeBiggestItems() async throws {
        try file("big.bin", bytes: 3 * mib, modified: date(2025, 1, 1))
        try file("mid/a.bin", bytes: mib, modified: date(2019, 1, 1))
        try file("mid/b.bin", bytes: mib, modified: date(2019, 1, 1))
        try file("small.bin", bytes: mib, modified: date(2018, 1, 1))
        let plan = try makePlan(.largestTopLevelFirst, limit: try total() - 4 * mib)
        XCTAssertEqual(picked(plan), ["big.bin", "mid"])
        XCTAssertEqual(plan.shortfall, 0)
    }

    func testPackageCountsAsOneFile() async throws {
        try file("Tool.app/Contents/a.bin", modified: date(2019, 1, 1))
        try file("Tool.app/Contents/b.bin", modified: date(2019, 1, 1))
        try file("plain.bin", modified: date(2021, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 3 / 2)
        XCTAssertEqual(picked(plan), ["Tool.app"])
        XCTAssertFalse(plan.picked[0].isDirectory)
        XCTAssertGreaterThanOrEqual(plan.picked[0].bytes, 2 * mib)
    }

    func testKeepNewerThanDaysProtectsRecentItems() async throws {
        try file("old1.bin", modified: date(2019, 1, 1))
        try file("old2.bin", modified: date(2020, 1, 1))
        try file("recent.bin", modified: now.addingTimeInterval(-2 * 86_400))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 5 / 2, keepDays: 30)
        XCTAssertEqual(picked(plan), ["old1.bin", "old2.bin"])
        XCTAssertEqual(plan.skippedProtected, 1)
        XCTAssertEqual(plan.shortfall, mib / 2)
    }

    func testCleanDownToPercentLeavesHeadroom() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        try file("c.bin", modified: date(2021, 1, 1))
        try file("d.bin", modified: date(2022, 1, 1))
        let limit = 2 * mib
        let withHeadroom = try makePlan(.oldestFilesFirst, limit: limit, percent: 90)
        // 90% of 2 MiB is 1,887,436 bytes, so 4 MiB less that leaves 2,306,868 to free: three files.
        XCTAssertEqual(withHeadroom.targetBytes, 1_887_436)
        XCTAssertEqual(withHeadroom.bytesToFree, 4 * mib - 1_887_436)
        XCTAssertEqual(withHeadroom.picked.count, 3)

        let exact = try makePlan(.oldestFilesFirst, limit: limit, percent: 100)
        XCTAssertEqual(exact.picked.count, 2)
    }

    func testShortfallWhenEverythingIsProtected() async throws {
        try file("a.bin", modified: now.addingTimeInterval(-86_400))
        try file("b.bin", modified: now.addingTimeInterval(-86_400))
        let limit = try total() - mib * 3 / 2
        let plan = try makePlan(.oldestTopLevelFirst, limit: limit, keepDays: 365)
        XCTAssertTrue(plan.picked.isEmpty)
        XCTAssertEqual(plan.skippedProtected, 2)
        XCTAssertEqual(plan.bytesToFree, mib * 3 / 2)
        XCTAssertEqual(plan.shortfall, plan.bytesToFree)
    }

    func testNothingPlannedWhenWithinTheLimit() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() + 1)
        XCTAssertFalse(plan.isOverLimit)
        XCTAssertTrue(plan.picked.isEmpty)
        XCTAssertEqual(plan.bytesToFree, 0)
    }

    func testBlockedItemsAreSkipped() async throws {
        // A Photos library's contents are never moved, so the library is left alone even though it is oldest.
        try file("Old.photoslibrary/originals/a.jpg", modified: date(2019, 1, 1))
        try file("plain.bin", modified: date(2021, 1, 1))
        let plan = try makePlan(.oldestTopLevelFirst, limit: try total() - mib / 2)
        XCTAssertEqual(picked(plan), ["plain.bin"])
        XCTAssertEqual(plan.skippedBlocked, 1)
        XCTAssertEqual(plan.shortfall, 0)
    }

    func testPlanRefusesFoldersThatCannotHaveALimit() async {
        XCTAssertThrowsError(try planner.plan(for: FolderLimitRule(folderPath: home, limitBytes: mib)))
        XCTAssertThrowsError(try planner.plan(for: FolderLimitRule(folderPath: "/", limitBytes: mib)))
        XCTAssertThrowsError(try planner.plan(for: FolderLimitRule(folderPath: folder, limitBytes: 0))) { error in
            XCTAssertEqual(error as? FolderLimitError, .invalidLimit)
        }
    }

    // MARK: Checks before moving

    func testCleanerMovesThePlannedItemsAndTagsTheReport() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 3 / 2)
        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(plan)
        XCTAssertEqual(report.tool, .folderLimits)
        XCTAssertEqual(report.failed.count, 0)
        XCTAssertEqual(report.freedBytes, plan.pickedBytes)
        XCTAssertEqual(trasher.moved, [folder + "/a.bin", folder + "/b.bin"])
    }

    func testCleanerSkipsItemDeletedAfterPlanning() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 3 / 2)
        try fm.removeItem(atPath: folder + "/a.bin")
        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(plan)
        XCTAssertEqual(report.results.count, 2)
        XCTAssertNotNil(report.results[0].error)
        XCTAssertTrue(report.results[1].succeeded)
        XCTAssertEqual(trasher.moved, [folder + "/b.bin"])
    }

    func testCleanerSkipsFileReplacedByLinkOutside() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 3 / 2)
        let outside = base + "/outside.bin"
        try Data(repeating: 1, count: Int(mib)).write(to: URL(fileURLWithPath: outside))
        try fm.removeItem(atPath: folder + "/a.bin")
        try fm.createSymbolicLink(atPath: folder + "/a.bin", withDestinationPath: outside)
        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(plan)
        XCTAssertNotNil(report.results[0].error)
        XCTAssertEqual(trasher.moved, [folder + "/b.bin"])
        XCTAssertTrue(fm.fileExists(atPath: outside))
    }

    func testCleanerSkipsItemWhoseFolderIsNowALinkOutside() async throws {
        try file("sub/x.bin", modified: date(2019, 1, 1))
        try file("other.bin", modified: date(2020, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 3 / 2)
        XCTAssertEqual(picked(plan), ["sub/x.bin", "other.bin"])

        // The folder "sub" is swapped for a link to a folder outside the limited folder.
        let outsideFolder = base + "/outside"
        try fm.createDirectory(atPath: outsideFolder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: Int(mib)).write(to: URL(fileURLWithPath: outsideFolder + "/x.bin"))
        try fm.removeItem(atPath: folder + "/sub")
        try fm.createSymbolicLink(atPath: folder + "/sub", withDestinationPath: outsideFolder)

        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(plan)
        XCTAssertNotNil(report.results[0].error)
        XCTAssertTrue(report.results[1].succeeded)
        XCTAssertEqual(trasher.moved, [folder + "/other.bin"])
        XCTAssertTrue(fm.fileExists(atPath: outsideFolder + "/x.bin"))
    }

    /// A plan item in a sibling folder whose name starts with the folder's name (watch-old next to watch) is not
    /// inside the folder, and is never moved.
    func testCleanerRefusesItemInSiblingFolderWithTheSamePrefix() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: mib / 2)
        let sibling = folder + "-old/a.bin"
        try fm.createDirectory(atPath: folder + "-old", withIntermediateDirectories: true)
        try Data(repeating: 7, count: Int(mib)).write(to: URL(fileURLWithPath: sibling))
        try fm.setAttributes([.modificationDate: date(2019, 1, 1)], ofItemAtPath: sibling)
        let original = plan.picked[0]
        let moved = FolderLimitCandidate(path: sibling, bytes: original.bytes, date: original.date,
                                         isDirectory: false, isLink: false, verdict: .allowed)
        let tampered = FolderLimitPlan(rule: plan.rule, totalBytes: plan.totalBytes, targetBytes: plan.targetBytes,
                                       overBy: plan.overBy, bytesToFree: plan.bytesToFree, picked: [moved],
                                       shortfall: 0, skippedBlocked: 0, skippedProtected: 0)
        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(tampered)
        XCTAssertNotNil(report.results[0].error)
        XCTAssertEqual(trasher.moved, [])
        XCTAssertTrue(fm.fileExists(atPath: sibling))
    }

    /// A link inside the folder counts as the link, not what it points to, and only the link moves.
    func testLinkToABigFileOutsideCountsAsTheLink() async throws {
        let outside = base + "/big-outside.bin"
        try Data(repeating: 1, count: Int(mib * 8)).write(to: URL(fileURLWithPath: outside))
        try fm.createSymbolicLink(atPath: folder + "/link.bin", withDestinationPath: outside)
        try file("a.bin", modified: date(2019, 1, 1))
        XCTAssertLessThan(try total(), mib * 2, "the link's target was counted")
        let plan = try makePlan(.largestFilesFirst, limit: 1)
        // A link may take no space of its own, and then it is not worth picking.
        for link in plan.picked where link.path == folder + "/link.bin" {
            XCTAssertTrue(link.isLink)
            XCTAssertLessThan(link.bytes, mib)
        }
        let trasher = TestTrasher(folder: base + "/trash")
        _ = await cleaner(trasher).clean(plan)
        XCTAssertTrue(fm.fileExists(atPath: outside), "the link's target was moved")
    }

    /// The sheet offers caution items with their message; the automatic clean takes only items allowed outright, and
    /// its cleaner leaves a caution item in place even when a plan lists it.
    func testAutomaticCleanTakesOnlyAllowedItems() async throws {
        try file("repo/.git/objects/pack.bin", bytes: mib * 2, modified: date(2018, 1, 1))
        try file("plain.bin", modified: date(2019, 1, 1))
        try file("keep.bin", modified: date(2025, 1, 1))
        // `repo/.git` is caution ("a Git repository's history"), so `repo` is caution as a whole.
        let rule = FolderLimitRule(folderPath: folder, limitBytes: try total() - mib / 2, strategy: .oldestTopLevelFirst)

        let manual = try planner.plan(for: rule)
        XCTAssertEqual(picked(manual), ["repo"])
        XCTAssertNotNil(manual.picked[0].verdict.message, "the caution message is shown in the sheet")
        XCTAssertFalse(manual.picked[0].verdict.isBlocked)
        XCTAssertEqual(manual.skippedCaution, 0)

        let automatic = try planner.plan(for: rule, onlyAllowed: true)
        XCTAssertEqual(picked(automatic), ["plain.bin"])
        XCTAssertEqual(automatic.skippedCaution, 1)
        XCTAssertTrue(automatic.picked.allSatisfy { $0.verdict == .allowed })

        // Even with a plan that lists it, the automatic cleaner does not move the caution item.
        let trasher = TestTrasher(folder: base + "/trash")
        let auto = FolderLimitCleaner(policy: policy, trasher: trasher, history: nil, now: now, onlyAllowed: true)
        let report = await auto.clean(manual)
        XCTAssertNotNil(report.results[0].error)
        XCTAssertEqual(trasher.moved, [])
        XCTAssertTrue(fm.fileExists(atPath: folder + "/repo/.git/objects/pack.bin"))

        // The sheet's cleaner, after the user confirmed, does move it.
        let sheet = await cleaner(trasher).clean(manual)
        XCTAssertTrue(sheet.results[0].succeeded)
    }

    /// A file opened or changed after the plan was made is left where it is.
    func testCleanerSkipsItemChangedAfterPlanning() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        let plan = try makePlan(.oldestFilesFirst, limit: try total() - mib * 3 / 2)
        try fm.setAttributes([.modificationDate: date(2025, 1, 1)], ofItemAtPath: folder + "/a.bin")
        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(plan)
        XCTAssertNotNil(report.results[0].error)
        XCTAssertEqual(trasher.moved, [folder + "/b.bin"])
    }

    /// Allowing standard home folders as limit folders did not loosen the rules every other tool uses.
    func testStandardHomeFoldersAreStillBlockedForEveryOtherTool() async throws {
        for name in ["Downloads", "Desktop", "Documents", "Library", "Pictures", "Movies", "Music", "Applications", "Public"] {
            let path = home + "/" + name
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            XCTAssertTrue(policy.verdict(for: path).isBlocked, "\(name) can be moved")
            XCTAssertFalse(policy.verdict(for: path + "/file.bin").isBlocked, "inside \(name)")
        }
        XCTAssertTrue(policy.folderVerdict(for: home).isBlocked)
        XCTAssertTrue(policy.folderVerdict(for: home + "/Library/Keychains").isBlocked)
        XCTAssertTrue(policy.folderVerdict(for: "/System").isBlocked)
    }

    // MARK: Rules

    func testValidateRefusesAnotherUsersHomeFolder() async {
        XCTAssertEqual(FolderLimitRule.validate(folder: "/Users/someone-else", policy: policy),
                       String(localized: "This is another user's home folder."))
        XCTAssertNotEqual(FolderLimitRule.validate(folder: "/Users/Shared", policy: policy),
                          String(localized: "This is another user's home folder."))
    }

    func testValidateRefusesTheWholeDiskTheHomeFolderAndSystemFolders() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        XCTAssertNotNil(FolderLimitRule.validate(folder: "/", policy: policy))
        XCTAssertNotNil(FolderLimitRule.validate(folder: home, policy: policy))
        XCTAssertNotNil(FolderLimitRule.validate(folder: base, policy: policy), "a folder that holds the home folder")
        XCTAssertNotNil(FolderLimitRule.validate(folder: "/System/Library", policy: policy))
        XCTAssertNotNil(FolderLimitRule.validate(folder: base + "/missing", policy: policy))
        XCTAssertNotNil(FolderLimitRule.validate(folder: folder + "/a.bin", policy: policy), "a file")
        XCTAssertNil(FolderLimitRule.validate(folder: folder, policy: policy))
    }

    /// A Downloads-like folder under the home folder can have a limit: its own folder is never moved, only what is
    /// inside it. Library itself cannot, though folders inside it can.
    func testValidateAllowsStandardHomeFoldersAndRefusesLibraryItself() async throws {
        for name in ["Downloads", "Desktop", "Documents", "Movies", "Pictures", "Music"] {
            let path = home + "/" + name
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            XCTAssertNil(FolderLimitRule.validate(folder: path, policy: policy), "\(name) should be allowed")
        }
        try fm.createDirectory(atPath: home + "/Library/Caches/app", withIntermediateDirectories: true)
        XCTAssertNotNil(FolderLimitRule.validate(folder: home + "/Library", policy: policy), "Library itself")
        XCTAssertNil(FolderLimitRule.validate(folder: home + "/Library/Caches/app", policy: policy))
        XCTAssertNotNil(FolderLimitRule.validate(folder: home + "/Library/Keychains", policy: policy))
        XCTAssertNotNil(FolderLimitRule.validate(folder: home, policy: policy), "the home folder itself")
    }

    /// The background check: off or within the limit does nothing, over the limit tells once, and auto clean moves.
    func testBackgroundActionTellsOnceAndCleansWhenAsked() async {
        XCTAssertEqual(FolderLimitAlerts.action(enabled: false, overBy: 5, autoClean: true, wasNotified: false), .none)
        XCTAssertEqual(FolderLimitAlerts.action(enabled: true, overBy: 0, autoClean: false, wasNotified: false), .none)
        XCTAssertEqual(FolderLimitAlerts.action(enabled: true, overBy: 5, autoClean: false, wasNotified: false), .notify)
        XCTAssertEqual(FolderLimitAlerts.action(enabled: true, overBy: 5, autoClean: false, wasNotified: true), .quiet)
        XCTAssertEqual(FolderLimitAlerts.action(enabled: true, overBy: 5, autoClean: true, wasNotified: true), .clean)

        let id = UUID()
        var notified: Set<UUID> = []
        notified = FolderLimitAlerts.notifiedAfter(notified, id: id, action: .notify)
        XCTAssertTrue(notified.contains(id))
        notified = FolderLimitAlerts.notifiedAfter(notified, id: id, action: .quiet)
        XCTAssertTrue(notified.contains(id), "still over: no second notice")
        notified = FolderLimitAlerts.notifiedAfter(notified, id: id, action: .none)
        XCTAssertFalse(notified.contains(id), "back under: it may notify again later")
    }

    /// An automatic clean that moved nothing is told about once, not after every check.
    func testAutoCleanThatMovedNothingTellsOnce() async {
        XCTAssertEqual(FolderLimitAlerts.afterClean(moved: 2, wasNotified: true), .clean)
        XCTAssertEqual(FolderLimitAlerts.afterClean(moved: 0, wasNotified: false), .notify)
        XCTAssertEqual(FolderLimitAlerts.afterClean(moved: 0, wasNotified: true), .quiet)
        let id = UUID()
        let told = FolderLimitAlerts.notifiedAfter([], id: id, action: FolderLimitAlerts.afterClean(moved: 0, wasNotified: false))
        XCTAssertTrue(told.contains(id))
    }

    func testStoreRoundTripsRules() async throws {
        let url = URL(fileURLWithPath: base + "/state/folder-limits.json")
        let store = FolderLimitStore(fileURL: url)
        XCTAssertEqual(store.load(), [])
        let rules = [
            FolderLimitRule(folderPath: folder, limitBytes: 20_000_000_000, strategy: .largestFilesFirst,
                            dateBasis: .lastOpened, keepNewerThanDays: 7, cleanDownToPercent: 90, autoClean: true),
            FolderLimitRule(folderPath: home + "/Movies/Captures", limitBytes: mib),
        ]
        try store.save(rules)
        XCTAssertEqual(store.load(), rules)
    }

    func testOldRulesDecodeWithDefaultsAndBadOnesAreLeftOut() async throws {
        let json = """
        [
          {"folderPath": "/Users/someone/Movies/Captures", "limitBytes": 5000000000},
          {"limitBytes": 1},
          {"folderPath": "/Users/someone/Other", "limitBytes": "many"},
          {"folderPath": "/Users/someone/Later", "limitBytes": 1, "strategy": "someFutureStrategy"}
        ]
        """
        let url = URL(fileURLWithPath: base + "/folder-limits.json")
        try Data(json.utf8).write(to: url)
        let rules = FolderLimitStore(fileURL: url).load()
        XCTAssertEqual(rules.count, 2)
        let first = rules[0]
        XCTAssertEqual(first.folderPath, "/Users/someone/Movies/Captures")
        XCTAssertEqual(first.limitBytes, 5_000_000_000)
        XCTAssertEqual(first.strategy, .oldestTopLevelFirst)
        XCTAssertEqual(first.dateBasis, .modified)
        XCTAssertEqual(first.keepNewerThanDays, 0)
        XCTAssertEqual(first.cleanDownToPercent, 100)
        XCTAssertFalse(first.autoClean)
        XCTAssertTrue(first.enabled)
        XCTAssertEqual(rules[1].strategy, .oldestTopLevelFirst)
    }

    // MARK: History

    func testFolderLimitsReportRoundTripsAndOldReportsStillDecode() async throws {
        XCTAssertTrue(CleanupTool.allCases.contains(.folderLimits))
        let report = CleanupReport(date: now, results: [CleanupResult(path: "/a", bytes: 5, trashedTo: "/t", error: nil)],
                                   tool: .folderLimits)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(CleanupReport.self, from: encoder.encode(report))
        XCTAssertEqual(decoded, report)
        XCTAssertEqual(decoded.tool, .folderLimits)

        let old = Data(#"{"date":"2025-01-02T03:04:05Z","results":[]}"#.utf8)
        XCTAssertNil(try decoder.decode(CleanupReport.self, from: old).tool)
        let unknown = Data(#"{"date":"2025-01-02T03:04:05Z","results":[],"tool":"someFutureTool"}"#.utf8)
        XCTAssertNil(try decoder.decode(CleanupReport.self, from: unknown).tool)
    }

    // MARK: Command line

    func testCommandReadsItsOptions() async throws {
        let options = try FolderLimitCommand.options(["~/Downloads", "--max", "20GB", "--strategy", "largest-top",
                                                      "--keep-days", "7", "--apply"])
        XCTAssertEqual(options, FolderLimitCommand.Options(folder: "~/Downloads", limitBytes: 20_000_000_000,
                                                           strategy: .largestTopLevelFirst, keepNewerThanDays: 7, apply: true))
        let defaults = try FolderLimitCommand.options(["/x", "--max", "500 MB"])
        XCTAssertEqual(defaults.limitBytes, 500_000_000)
        XCTAssertEqual(defaults.strategy, .oldestTopLevelFirst)
        XCTAssertFalse(defaults.apply)
    }

    func testCommandReportsBadArguments() async {
        func parseError(_ arguments: [String]) -> FolderLimitCommand.ParseError? {
            do {
                _ = try FolderLimitCommand.options(arguments)
                return nil
            } catch {
                return error as? FolderLimitCommand.ParseError
            }
        }
        XCTAssertEqual(parseError([]), .missingFolder)
        XCTAssertEqual(parseError(["/x"]), .missingMax)
        XCTAssertEqual(parseError(["/x", "--max", "lots"]), .invalidSize("lots"))
        XCTAssertEqual(parseError(["/x", "--max", "1GB", "--strategy", "biggest"]), .unknownStrategy("biggest"))
        XCTAssertEqual(parseError(["/x", "--max", "1GB", "--keep-days", "-2"]), .invalidDays("-2"))
        XCTAssertEqual(parseError(["/x", "--max"]), .missingValue("--max"))
        XCTAssertEqual(parseError(["/x", "--max", "1GB", "--bogus"]), .unexpected("--bogus"))
    }

    func testCommandDryRunMovesNothingAndApplyTrashes() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        let limit = try total() - mib * 3 / 2
        let trasher = TestTrasher(folder: base + "/trash")
        var lines: [String] = []

        var options = FolderLimitCommand.Options(folder: folder, limitBytes: limit)
        var command = FolderLimitCommand(options: options, planner: planner, cleaner: cleaner(trasher))
        command.write = { lines.append($0) }
        let dryStatus = await command.run()
        XCTAssertEqual(dryStatus, 0)
        XCTAssertTrue(lines.contains { $0.hasPrefix("Dry run") })
        XCTAssertTrue(trasher.moved.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: folder + "/a.bin"))

        lines = []
        options.apply = true
        command = FolderLimitCommand(options: options, planner: planner, cleaner: cleaner(trasher))
        command.write = { lines.append($0) }
        let applyStatus = await command.run()
        XCTAssertEqual(applyStatus, 0)
        XCTAssertEqual(trasher.moved, [folder + "/a.bin", folder + "/b.bin"])
        XCTAssertTrue(lines.contains { $0.hasPrefix("Moved 2 of 2") })
    }

    // MARK: Actions: delete and compress

    /// A plan for the test folder under `action`, with the oldest files picked first.
    private func actionPlan(_ action: FolderLimitAction, limit: Int64, deleteOriginal: Bool = false,
                            keepDays: Int = 0) throws -> FolderLimitPlan {
        try planner.plan(for: FolderLimitRule(folderPath: folder, limitBytes: limit, strategy: .oldestFilesFirst,
                                              keepNewerThanDays: keepDays, action: action,
                                              compressThenDeleteOriginal: deleteOriginal))
    }

    func testDeletePermanentlyRemovesThePlannedItemsOnly() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        try file("keep.bin", modified: date(2025, 1, 1))
        let plan = try actionPlan(.deletePermanently, limit: try total() - mib * 3 / 2)
        XCTAssertEqual(picked(plan), ["a.bin", "b.bin"])

        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(plan)

        XCTAssertEqual(report.succeeded.count, 2)
        XCTAssertTrue(report.failed.isEmpty)
        XCTAssertTrue(report.results.allSatisfy { $0.trashedTo == nil })
        XCTAssertEqual(report.tool, .folderLimits)
        XCTAssertTrue(trasher.moved.isEmpty, "Delete never uses the Trash")
        XCTAssertFalse(fm.fileExists(atPath: folder + "/a.bin"))
        XCTAssertFalse(fm.fileExists(atPath: folder + "/b.bin"))
        XCTAssertTrue(fm.fileExists(atPath: folder + "/keep.bin"))
    }

    /// A link inside the folder that points outside is refused, as it is for the Trash: the target is never touched.
    func testDeleteNeverFollowsALinkOut() async throws {
        let outside = base + "/outside.bin"
        try Data(repeating: 1, count: Int(mib)).write(to: URL(fileURLWithPath: outside))
        let link = folder + "/link.bin"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: outside)
        let candidate = FolderLimitCandidate(path: link, bytes: 10, date: date(2019, 1, 1), isDirectory: false,
                                             isLink: true, verdict: .allowed)
        let plan = FolderLimitPlan(rule: FolderLimitRule(folderPath: folder, limitBytes: 1, action: .deletePermanently),
                                   totalBytes: 10, targetBytes: 1, overBy: 9, bytesToFree: 9, picked: [candidate],
                                   shortfall: 0, skippedBlocked: 0, skippedProtected: 0)

        let report = await cleaner(TestTrasher(folder: base + "/trash")).clean(plan)

        XCTAssertEqual(report.failed.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: outside), "The file a link points to is never deleted")
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: link), "The link is left in place")
    }

    /// The checks made before each trash apply to a delete too: a file that is gone or was used since the plan stays.
    func testDeleteRechecksEachItemBeforeRemovingIt() async throws {
        try file("gone.bin", modified: date(2019, 1, 1))
        try file("used.bin", modified: date(2019, 1, 2))
        try file("other.bin", modified: date(2019, 1, 3))
        let plan = try actionPlan(.deletePermanently, limit: try total() - mib * 3 / 2)
        XCTAssertEqual(picked(plan), ["gone.bin", "used.bin"])
        try fm.removeItem(atPath: folder + "/gone.bin")
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: folder + "/used.bin")

        let report = await cleaner(TestTrasher(folder: base + "/trash")).clean(plan)

        XCTAssertEqual(report.failed.count, 2)
        XCTAssertEqual(report.succeeded.count, 0)
        XCTAssertTrue(fm.fileExists(atPath: folder + "/used.bin"), "A file used since the plan is kept")
        XCTAssertTrue(fm.fileExists(atPath: folder + "/other.bin"))
    }

    /// A folder holding something the size leaves out (here a folder that cannot be read; cloud-only files and other
    /// volumes count the same) is only ever trashed: deleting or zipping it would reach past what was measured.
    func testFoldersWithContentLeftOutAreOnlyTrashed() async throws {
        try file("Project/a.bin", modified: date(2019, 1, 1))
        try file("Project/Locked/b.bin", bytes: 1_000, modified: date(2019, 1, 1))
        try file("later.bin", modified: date(2024, 1, 1))
        let locked = folder + "/Project/Locked"
        try fm.setAttributes([.modificationDate: date(2019, 1, 1)], ofItemAtPath: locked)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        let limit = try total() - mib / 2
        func plan(_ action: FolderLimitAction) throws -> FolderLimitPlan {
            try planner.plan(for: FolderLimitRule(folderPath: folder, limitBytes: limit, strategy: .oldestTopLevelFirst,
                                                  action: action, compressThenDeleteOriginal: true))
        }

        XCTAssertEqual(picked(try plan(.trash)), ["Project"])
        XCTAssertEqual(picked(try plan(.deletePermanently)), ["later.bin"])
        XCTAssertEqual(picked(try plan(.compress)), ["later.bin"])

        // A delete planned while the folder could be read is refused at the recheck once it cannot.
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked)
        let readable = try plan(.deletePermanently)
        XCTAssertEqual(picked(readable), ["Project"])
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
        let report = await cleaner(TestTrasher(folder: base + "/trash")).clean(readable)
        XCTAssertEqual(report.succeeded.count, 0)
        XCTAssertTrue(fm.fileExists(atPath: folder + "/Project/a.bin"), "Nothing in the folder was deleted")
    }

    func testRuleActionDecodesAndOldRulesMeanTrash() throws {
        let decoder = JSONDecoder()
        let old = try decoder.decode(FolderLimitRule.self, from: Data(#"{"folderPath":"/Users/someone/Movies","limitBytes":5}"#.utf8))
        XCTAssertEqual(old.action, .trash)
        XCTAssertFalse(old.compressThenDeleteOriginal)
        XCTAssertFalse(old.removesForGood)

        let future = try decoder.decode(FolderLimitRule.self, from: Data(#"{"folderPath":"/Users/someone/A","limitBytes":5,"action":"shred"}"#.utf8))
        XCTAssertEqual(future.action, .trash, "An action this version does not know takes the default")

        let compress = try decoder.decode(FolderLimitRule.self, from: Data(#"{"folderPath":"/Users/someone/B","limitBytes":5,"action":"compress","compressThenDeleteOriginal":true}"#.utf8))
        XCTAssertEqual(compress.action, .compress)
        XCTAssertTrue(compress.removesForGood)

        let encoded = try JSONEncoder().encode(compress)
        XCTAssertEqual(try decoder.decode(FolderLimitRule.self, from: encoded), compress)
        XCTAssertTrue(FolderLimitRule(folderPath: "/x", limitBytes: 1, action: .deletePermanently).removesForGood)
        XCTAssertFalse(FolderLimitRule(folderPath: "/x", limitBytes: 1, action: .compress).removesForGood)
    }

    func testCompressionEstimateKnowsCompressedFilesAndSavesHalfOfTheRest() {
        for name in ["a.zip", "a.GZ", "movie.mov", "photo.HEIC", "scan.pdf", "disk.dmg", "song.m4a"] {
            XCTAssertTrue(CompressionEstimate.isAlreadyCompressed("/x/" + name), name)
        }
        for name in ["notes.txt", "data.json", "Project", "log"] {
            XCTAssertFalse(CompressionEstimate.isAlreadyCompressed("/x/" + name), name)
        }
        XCTAssertEqual(CompressionEstimate.savedBytes(bytes: 1_000_000), 500_000)
        XCTAssertEqual(CompressionEstimate.savedBytes(bytes: 0), 0)
    }

    func testCompressPlanSkipsCompressedFilesAndPlansByEstimatedSaving() throws {
        try file("photo.jpg", modified: date(2019, 1, 1))
        try file("old.zip", modified: date(2019, 1, 2))
        try file("clip.mp4", modified: date(2019, 1, 3))
        try file("notes.txt", modified: date(2020, 1, 1))
        // The text file alone is 1 MiB; half of that is the estimated saving, which covers the 400 KB needed.
        let plan = try actionPlan(.compress, limit: try total() - 400_000)

        XCTAssertEqual(picked(plan), ["notes.txt"])
        XCTAssertEqual(plan.skippedAlreadyCompressed, 3)
        XCTAssertEqual(plan.estimatedFreedBytes, CompressionEstimate.savedBytes(bytes: plan.picked[0].bytes))
        XCTAssertEqual(plan.shortfall, 0)
        XCTAssertEqual(plan.pickedBytes, mib, "The picked bytes are the original size")
    }

    func testCompressPlanReportsTheShortfallInEstimatedSavings() throws {
        try file("notes.txt", modified: date(2020, 1, 1))
        try file("photo.jpg", modified: date(2019, 1, 1))
        // Only 1 MiB of text is allowed, saving about 512 KB: a limit 900 KB under the folder cannot be reached.
        let plan = try actionPlan(.compress, limit: try total() - 900_000)

        XCTAssertEqual(picked(plan), ["notes.txt"])
        XCTAssertGreaterThan(plan.shortfall, 0)
        XCTAssertEqual(plan.skippedAlreadyCompressed, 1)
    }

    #if os(macOS)
    /// Zipping and deleting the originals of a compress plan: the archive is verified and sits next to the item, and
    /// it is never picked again.
    func testCompressDeletesOriginalsAndNeverRecompressesArchives() async throws {
        try file("Logs/server.log", bytes: 2_000_000, modified: date(2019, 1, 1))
        let plan = try actionPlan(.compress, limit: try total() - 1_000_000, deleteOriginal: true)
        XCTAssertEqual(picked(plan), ["Logs/server.log"])

        let trasher = TestTrasher(folder: base + "/trash")
        let report = await cleaner(trasher).clean(plan)

        XCTAssertEqual(report.succeeded.count, 1, "\(report.failed.map(\.error))")
        XCTAssertTrue(trasher.moved.isEmpty, "The original is deleted, not trashed")
        XCTAssertFalse(fm.fileExists(atPath: folder + "/Logs/server.log"))
        let archive = folder + "/Logs/server.log.zip"
        XCTAssertTrue(fm.fileExists(atPath: archive))
        XCTAssertEqual(try unzipStatus(["-tqq", archive]), 0, "The archive reads back")
        XCTAssertGreaterThan(report.freedBytes, 1_000_000)

        let again = try planner.plan(for: FolderLimitRule(folderPath: folder, limitBytes: 1, strategy: .oldestFilesFirst, action: .compress))
        XCTAssertTrue(again.picked.isEmpty, "The archive is never compressed again")
        XCTAssertEqual(again.skippedAlreadyCompressed, 1)
    }

    /// With the original kept, it goes to the Trash where Put Back restores it.
    func testCompressTrashesTheOriginalWhenNotDeleting() async throws {
        try file("Logs/server.log", bytes: 2_000_000, modified: date(2019, 1, 1))
        let plan = try actionPlan(.compress, limit: try total() - 1_000_000)
        let trasher = TestTrasher(folder: base + "/trash")

        let report = await cleaner(trasher).clean(plan)

        XCTAssertEqual(report.succeeded.count, 1, "\(report.failed.map(\.error))")
        XCTAssertEqual(trasher.moved, [folder + "/Logs/server.log"])
        XCTAssertNotNil(report.results.first?.trashedTo)
        XCTAssertTrue(fm.fileExists(atPath: folder + "/Logs/server.log.zip"))
        XCTAssertEqual(try unzipStatus(["-tqq", folder + "/Logs/server.log.zip"]), 0)
    }

    private func unzipStatus(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    #endif

    // MARK: Command line: actions

    func testCommandReadsTheActionOptions() throws {
        let delete = try FolderLimitCommand.options(["/x", "--max", "1GB", "--action", "delete"])
        XCTAssertEqual(delete.action, .deletePermanently)
        XCTAssertFalse(delete.deleteOriginal)
        let compress = try FolderLimitCommand.options(["/x", "--max", "1GB", "--action", "compress", "--delete-original"])
        XCTAssertEqual(compress.action, .compress)
        XCTAssertTrue(compress.deleteOriginal)
        XCTAssertEqual(try FolderLimitCommand.options(["/x", "--max", "1GB"]).action, .trash)
    }

    func testCommandReportsBadActionArguments() {
        func parseError(_ arguments: [String]) -> FolderLimitCommand.ParseError? {
            do {
                _ = try FolderLimitCommand.options(arguments)
                return nil
            } catch {
                return error as? FolderLimitCommand.ParseError
            }
        }
        XCTAssertEqual(parseError(["/x", "--max", "1GB", "--action", "shred"]), .unknownAction("shred"))
        XCTAssertEqual(parseError(["/x", "--max", "1GB", "--delete-original"]), .deleteOriginalNeedsCompress)
        XCTAssertEqual(parseError(["/x", "--max", "1GB", "--action", "delete", "--delete-original"]), .deleteOriginalNeedsCompress)
    }

    func testCommandDeleteAppliesWithoutTheTrash() async throws {
        try file("a.bin", modified: date(2019, 1, 1))
        try file("b.bin", modified: date(2020, 1, 1))
        let trasher = TestTrasher(folder: base + "/trash")
        var lines: [String] = []
        let options = FolderLimitCommand.Options(folder: folder, limitBytes: try total() - mib * 3 / 2, apply: true,
                                                 action: .deletePermanently)
        var command = FolderLimitCommand(options: options, planner: planner, cleaner: cleaner(trasher))
        command.write = { lines.append($0) }

        let status = await command.run()

        XCTAssertEqual(status, 0)
        XCTAssertTrue(trasher.moved.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: folder + "/a.bin"))
        XCTAssertTrue(lines.contains { $0.hasPrefix("Deleted 2 of 2") }, "\(lines)")
    }
}
