import Foundation
import XCTest
@testable import RoomyCore

/// Auto Clean: which folders count as build output (the marker gates), the age condition, the safety skips and the
/// check right before a move, the schedule, the rule store and the log trimming. Everything happens in a temporary
/// folder that stands in for the home folder, with dates set by the test and a Trash of the test's own.
final class AutoCleanTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default
    /// A year ahead, so files the test writes count as long arrived; dates are set relative to it.
    private let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 400 * 86_400).rounded())

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyAutoClean-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(SafetyPolicy.realPath(base.path) ?? base.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    @discardableResult
    private func file(_ relative: String, bytes: Int = 20_000) throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    /// Sets the modification date of an item and everything inside it to `days` before `now`.
    private func age(_ relative: String, days: Double) throws {
        let date = now.addingTimeInterval(-days * 86_400)
        let root = home + "/" + relative
        var paths = [root]
        if let walker = fm.enumerator(atPath: root) {
            while let sub = walker.nextObject() as? String { paths.append(root + "/" + sub) }
        }
        // Children first, so setting a folder's date is not undone by changes inside it.
        for path in paths.reversed() {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
    }

    private var policy: SafetyPolicy { SafetyPolicy(homePath: home) }
    private func planner(now: Date? = nil) -> AutoCleanPlanner { AutoCleanPlanner(policy: policy, now: now ?? self.now) }

    private func buildRule(days: Int = 14) -> AutoCleanRule {
        AutoCleanRule(preset: .buildArtifacts, folders: [home + "/Developer"], olderThanDays: days)
    }

    private func names(_ plan: AutoCleanPlan) -> [String] {
        plan.candidates.map { String($0.path.dropFirst(home.count + 1)) }.sorted()
    }

    // MARK: Markers

    func testBuildOutputsAreFoundOnlyWithTheirMarker() throws {
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/left-pad/index.js")
        try file("Developer/web/.next/cache/a.bin")
        try file("Developer/tool/Package.swift")
        try file("Developer/tool/.build/debug/tool")
        try file("Developer/ios/Podfile")
        try file("Developer/ios/Pods/Alamofire/a.swift")
        try file("Developer/rust/Cargo.toml")
        try file("Developer/rust/target/debug/app")
        try file("Developer/java/pom.xml")
        try file("Developer/java/target/classes/A.class")
        try file("Developer/droid/build.gradle")
        try file("Developer/droid/build/outputs/app.apk")
        try file("Developer/droid/.gradle/8.0/cache.bin")
        try file("Developer/py/pyproject.toml")
        try file("Developer/py/__pycache__/a.pyc")
        // No marker: a folder named like build output but in no project of that kind.
        try file("Developer/notes/readme.md")
        try file("Developer/notes/node_modules/x.js")
        try file("Developer/notes/target/report.pdf")
        try file("Developer/notes/build/keep.txt")
        try file("Developer/plain/Pods/keep.txt")
        try age("Developer", days: 60)

        let plan = planner().plan(for: buildRule())

        XCTAssertEqual(names(plan), [
            "Developer/droid/.gradle", "Developer/droid/build", "Developer/ios/Pods", "Developer/java/target",
            "Developer/py/__pycache__", "Developer/rust/target", "Developer/tool/.build", "Developer/web/.next",
            "Developer/web/node_modules",
        ])
        XCTAssertEqual(plan.candidates.first { $0.path.hasSuffix("web/node_modules") }?.outputKind, .nodeModules)
        XCTAssertEqual(plan.candidates.first { $0.path.hasSuffix("web/node_modules") }?.projectPath, home + "/Developer/web")
    }

    func testNodeModulesNeedsPackageJSONNextToIt() throws {
        try file("Developer/app/src/index.js")
        try file("Developer/app/node_modules/x/index.js")
        try age("Developer", days: 60)
        XCTAssertTrue(planner().plan(for: buildRule()).candidates.isEmpty)

        try file("Developer/app/package.json")
        try age("Developer", days: 60)
        XCTAssertEqual(names(planner().plan(for: buildRule())), ["Developer/app/node_modules"])
    }

    func testOutputKindsLeftOutOfTheRuleAreNotCleaned() throws {
        try file("Developer/py/pyproject.toml")
        try file("Developer/py/.venv/lib/site.py")
        try file("Developer/py/__pycache__/a.pyc")
        try age("Developer", days: 60)
        // Virtual environments are not in the default kinds.
        XCTAssertEqual(names(planner().plan(for: buildRule())), ["Developer/py/__pycache__"])

        var rule = buildRule()
        rule.outputKinds = [.virtualEnv]
        XCTAssertEqual(names(planner().plan(for: rule)), ["Developer/py/.venv"])
    }

    func testOutputsInsideOutputsAndHiddenFoldersAreNotSearched() throws {
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/dep/package.json")
        try file("Developer/web/node_modules/dep/node_modules/x.js")
        try file("Developer/.hidden/package.json")
        try file("Developer/.hidden/node_modules/x.js")
        try age("Developer", days: 60)

        XCTAssertEqual(names(planner().plan(for: buildRule())), ["Developer/web/node_modules"])
    }

    func testSearchStopsAtTheDepth() throws {
        try file("Developer/a/b/c/web/package.json")
        try file("Developer/a/b/c/web/node_modules/x.js")
        try age("Developer", days: 60)
        var rule = buildRule()
        rule.maxDepth = 3
        XCTAssertTrue(planner().plan(for: rule).candidates.isEmpty)
        rule.maxDepth = 4
        XCTAssertEqual(names(planner().plan(for: rule)), ["Developer/a/b/c/web/node_modules"])
    }

    // MARK: Age

    func testRecentlyTouchedProjectIsSkipped() throws {
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/x.js")
        try file("Developer/web/src/app.js")
        try age("Developer", days: 60)
        try age("Developer/web/src", days: 2)
        XCTAssertTrue(planner().plan(for: buildRule()).candidates.isEmpty, "a source file changed two days ago")
    }

    func testRecentlyBuiltOutputIsSkippedEvenInAnOldProject() throws {
        try file("Developer/tool/Package.swift")
        try file("Developer/tool/.build/debug/tool")
        try age("Developer", days: 60)
        try age("Developer/tool/.build/debug/tool", days: 1)
        XCTAssertTrue(planner().plan(for: buildRule()).candidates.isEmpty, "the newest file inside is a day old")
    }

    func testDaysDecideWhatIsOldEnough() throws {
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/x.js")
        try age("Developer", days: 20)
        XCTAssertEqual(planner().plan(for: buildRule(days: 14)).candidates.count, 1)
        XCTAssertEqual(planner().plan(for: buildRule(days: 30)).candidates.count, 0)
    }

    func testOldFilesUseTheNewestDateInside() throws {
        try file("Downloads/old.dmg")
        try file("Downloads/folder/a.txt")
        try file("Downloads/folder/b.txt")
        try file("Downloads/new.zip")
        try file("Downloads/.DS_Store")
        try age("Downloads", days: 60)
        try age("Downloads/folder/b.txt", days: 3)
        try age("Downloads/new.zip", days: 3)
        let rule = AutoCleanRule(preset: .oldDownloads, folders: [home + "/Downloads"])
        XCTAssertEqual(names(planner().plan(for: rule)), ["Downloads/old.dmg"])
    }

    func testMinimumBytesHoldsBackASmallRun() throws {
        try file("Downloads/old.dmg", bytes: 50_000)
        try age("Downloads", days: 60)
        var rule = AutoCleanRule(preset: .oldDownloads, folders: [home + "/Downloads"])
        rule.minimumBytes = 10_000_000
        let plan = planner().plan(for: rule)
        XCTAssertTrue(plan.isBelowMinimum)
        let trash = TestTrasher(folder: home + "/.TestTrash")
        let entry = AutoCleanRunner(planner: planner(), trasher: trash, history: nil, log: nil).run(plan, trigger: .schedule)
        XCTAssertTrue(entry.trashed.isEmpty)
        XCTAssertTrue(trash.moved.isEmpty)
    }

    // MARK: Safety

    func testFoldersThatCannotBeCleanedAreRefused() throws {
        try file("Developer/web/package.json")
        try fm.createDirectory(atPath: home + "/Library/Developer/Xcode/DerivedData", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/Library/Caches", withIntermediateDirectories: true)
        let policy = self.policy
        XCTAssertNotNil(AutoCleanRule.validate(folder: home, preset: .buildArtifacts, policy: policy), "home")
        XCTAssertNotNil(AutoCleanRule.validate(folder: home + "/Library", preset: .oldFiles, policy: policy), "Library")
        XCTAssertNotNil(AutoCleanRule.validate(folder: home + "/Library/Caches", preset: .oldFiles, policy: policy), "inside Library")
        XCTAssertNotNil(AutoCleanRule.validate(folder: "/System", preset: .oldFiles, policy: policy), "system")
        XCTAssertNotNil(AutoCleanRule.validate(folder: home + "/missing", preset: .oldFiles, policy: policy), "missing")
        XCTAssertNotNil(AutoCleanRule.validate(folder: home + "/Developer", preset: .xcodeDerivedData, policy: policy),
                        "the Xcode preset only takes DerivedData")
        XCTAssertNil(AutoCleanRule.validate(folder: home + "/Developer", preset: .buildArtifacts, policy: policy))
        XCTAssertNil(AutoCleanRule.validate(folder: AutoCleanRule.xcodeDerivedDataPath(home: home), preset: .xcodeDerivedData,
                                            policy: policy))
    }

    func testRefusedFolderIsReportedNotCleaned() throws {
        try file("Library/Caches/old.bin")
        try age("Library", days: 60)
        let rule = AutoCleanRule(preset: .oldFiles, folders: [home + "/Library/Caches"])
        let plan = planner().plan(for: rule)
        XCTAssertTrue(plan.candidates.isEmpty)
        XCTAssertEqual(plan.skipped.map(\.path), [home + "/Library/Caches"])
    }

    func testDerivedDataFoldersAreCandidatesForTheXcodePresetOnly() throws {
        try file("Library/Developer/Xcode/DerivedData/App-abc/Build/Products/app")
        try file("Library/Developer/Xcode/DerivedData/Fresh-def/Build/Products/app")
        try age("Library/Developer/Xcode/DerivedData/App-abc", days: 30)
        try age("Library/Developer/Xcode/DerivedData/Fresh-def", days: 2)
        let rule = AutoCleanRule(preset: .xcodeDerivedData, folders: [AutoCleanRule.xcodeDerivedDataPath(home: home)])
        XCTAssertEqual(names(planner().plan(for: rule)), ["Library/Developer/Xcode/DerivedData/App-abc"])
    }

    func testLinksAreNeverCleaned() throws {
        try file("Elsewhere/project/package.json")
        try file("Elsewhere/project/node_modules/x.js")
        try fm.createDirectory(atPath: home + "/Developer/web", withIntermediateDirectories: true)
        try file("Developer/web/package.json")
        try fm.createSymbolicLink(atPath: home + "/Developer/web/node_modules", withDestinationPath: home + "/Elsewhere/project/node_modules")
        try file("Downloads/real.txt")
        try fm.createSymbolicLink(atPath: home + "/Downloads/link.txt", withDestinationPath: home + "/Downloads/real.txt")
        try age("Developer", days: 60)
        try age("Elsewhere", days: 60)
        try age("Downloads", days: 60)
        XCTAssertTrue(planner().plan(for: buildRule()).candidates.isEmpty)
        let files = AutoCleanRule(preset: .oldFiles, folders: [home + "/Downloads"])
        let plan = planner().plan(for: files)
        XCTAssertEqual(names(plan), ["Downloads/real.txt"])
        XCTAssertTrue(plan.skipped.contains { $0.path.hasSuffix("link.txt") })
    }

    func testTooManyFilesIsLeftAlone() throws {
        try file("Downloads/big/a.txt")
        try file("Downloads/big/b.txt")
        try file("Downloads/big/c.txt")
        try age("Downloads", days: 60)
        var planner = self.planner()
        planner.entryCap = 2
        let plan = planner.plan(for: AutoCleanRule(preset: .oldFiles, folders: [home + "/Downloads"]))
        XCTAssertTrue(plan.candidates.isEmpty)
        XCTAssertEqual(plan.skipped.map(\.path), [home + "/Downloads/big"])
    }

    func testRunMovesOnlyToTheTrashAndLogsIt() throws {
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/x.js", bytes: 100_000)
        try file("Developer/web/src/app.js")
        try age("Developer", days: 60)
        let plan = planner().plan(for: buildRule())
        let trash = TestTrasher(folder: home + "/.TestTrash")
        let log = AutoCleanLog(fileURL: URL(fileURLWithPath: home + "/state/log.json"))
        let history = CleanupHistory(fileURL: URL(fileURLWithPath: home + "/state/history.jsonl"))
        let entry = AutoCleanRunner(planner: planner(), trasher: trash, history: history, log: log).run(plan, trigger: .schedule)

        XCTAssertEqual(entry.trashed.map(\.path), [home + "/Developer/web/node_modules"])
        XCTAssertGreaterThanOrEqual(entry.freedBytes, 100_000)
        XCTAssertFalse(fm.fileExists(atPath: home + "/Developer/web/node_modules"))
        XCTAssertTrue(fm.fileExists(atPath: home + "/Developer/web/src/app.js"))
        XCTAssertEqual(trash.moved, [home + "/Developer/web/node_modules"])
        XCTAssertEqual(log.load(), [entry])
        XCTAssertEqual(history.load().first?.tool, .autoClean)
        XCTAssertEqual(AutoCleanLog.lastRuns(in: log.load(), now: now)[plan.rule.id], now)
    }

    func testItemsAreCheckedAgainRightBeforeTheyMove() throws {
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/x.js")
        try file("Developer/api/package.json")
        try file("Developer/api/node_modules/x.js")
        try file("Developer/cli/package.json")
        try file("Developer/cli/node_modules/x.js")
        try file("Developer/gone/package.json")
        try file("Developer/gone/node_modules/x.js")
        try age("Developer", days: 60)
        let plan = planner().plan(for: buildRule())
        XCTAssertEqual(plan.candidates.count, 4)

        // Between the plan and the run: a build writes into one output, a source changes in another project, a
        // marker is removed, and an output is deleted by hand.
        try file("Developer/web/node_modules/fresh.js")
        try file("Developer/api/src/new.js")
        try fm.removeItem(atPath: home + "/Developer/cli/package.json")
        try fm.removeItem(atPath: home + "/Developer/gone/node_modules")

        let trash = TestTrasher(folder: home + "/.TestTrash")
        let entry = AutoCleanRunner(planner: planner(now: Date()), trasher: trash, history: nil, log: nil)
            .run(plan, trigger: .manual)
        XCTAssertTrue(trash.moved.isEmpty, "moved \(trash.moved)")
        XCTAssertEqual(Set(entry.skipped.map { ($0.path as NSString).deletingLastPathComponent }),
                       Set(["web", "api", "cli", "gone"].map { home + "/Developer/" + $0 }))
    }

    func testAFolderReplacedByALinkIsNotMoved() throws {
        try file("Downloads/old/a.txt")
        try file("Elsewhere/keep/a.txt")
        try age("Downloads", days: 60)
        try age("Elsewhere", days: 60)
        let rule = AutoCleanRule(preset: .oldFiles, folders: [home + "/Downloads"])
        let plan = planner().plan(for: rule)
        XCTAssertEqual(plan.candidates.count, 1)
        try fm.removeItem(atPath: home + "/Downloads/old")
        try fm.createSymbolicLink(atPath: home + "/Downloads/old", withDestinationPath: home + "/Elsewhere/keep")
        let trash = TestTrasher(folder: home + "/.TestTrash")
        _ = AutoCleanRunner(planner: planner(), trasher: trash, history: nil, log: nil).run(plan, trigger: .manual)
        XCTAssertTrue(trash.moved.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: home + "/Elsewhere/keep/a.txt"))
    }

    func testFolderHoldingProtectedContentIsNotTakenWhole() throws {
        try file("Stuff/media/Old.photoslibrary/database/Photos.sqlite")
        try file("Stuff/repo/.git/HEAD")
        try file("Stuff/repo/readme.md")
        try file("Stuff/plain/a.txt")
        try age("Stuff", days: 60)
        let plan = planner().plan(for: AutoCleanRule(preset: .oldFiles, folders: [home + "/Stuff"]))
        XCTAssertEqual(names(plan), ["Stuff/plain"])
        XCTAssertEqual(Set(plan.skipped.map { ($0.path as NSString).lastPathComponent }), ["media", "repo"])
    }

    func testJustArrivedItemsAreNotOldEvenWithAnOldModificationDate() throws {
        // As after AirDrop, unzipping or cp -p: the content is old, but it arrived today.
        try file("Downloads/airdropped.pdf")
        try age("Downloads/airdropped.pdf", days: 90)
        let rule = AutoCleanRule(preset: .oldDownloads, folders: [home + "/Downloads"])
        XCTAssertTrue(planner(now: Date()).plan(for: rule).candidates.isEmpty)
        XCTAssertEqual(planner().plan(for: rule).candidates.count, 1, "a year on it is old")
    }

    func testPackageOfAnActiveMonorepoIsLeftAlone() throws {
        try file("Developer/mono/package.json")
        try file("Developer/mono/packages/old/package.json")
        try file("Developer/mono/packages/old/node_modules/x.js")
        try file("Developer/mono/apps/web/src/app.js")
        try age("Developer", days: 60)
        try age("Developer/mono/apps/web/src/app.js", days: 1)
        // Even when the rule's folder starts inside the repository.
        let inner = AutoCleanRule(preset: .buildArtifacts, folders: [home + "/Developer/mono/packages"])
        let plan = planner().plan(for: inner)
        XCTAssertTrue(plan.candidates.isEmpty, "moved \(names(plan))")
        XCTAssertTrue(planner().plan(for: buildRule()).candidates.isEmpty)
    }

    func testFoldersGitTracksAreNotBuildOutput() throws {
        guard let git = GitTracking.installedGit else { throw XCTSkip("Git is not installed") }
        try file("Developer/ios/Podfile")
        try file("Developer/ios/Pods/Patched/a.swift")
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/x.js")
        try "node_modules/\n".write(toFile: home + "/Developer/web/.gitignore", atomically: true, encoding: .utf8)
        for project in ["ios", "web"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: git)
            process.arguments = ["-C", home + "/Developer/" + project, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                                 "init", "-q"]
            try process.run()
            process.waitUntilExit()
            let add = Process()
            add.executableURL = URL(fileURLWithPath: git)
            add.arguments = ["-C", home + "/Developer/" + project, "add", "-A"]
            try add.run()
            add.waitUntilExit()
        }
        try age("Developer", days: 60)
        let plan = planner().plan(for: buildRule())
        XCTAssertEqual(names(plan), ["Developer/web/node_modules"])
        XCTAssertTrue(plan.skipped.contains { $0.path.hasSuffix("ios/Pods") })
    }

    func testARuleChangedOrRemovedDuringARunStopsIt() throws {
        try file("Downloads/a.bin")
        try file("Downloads/b.bin")
        try age("Downloads", days: 60)
        var rule = AutoCleanRule(preset: .oldDownloads, folders: [home + "/Downloads"], enabled: true, confirmedAt: now)
        let plan = planner().plan(for: rule)
        XCTAssertEqual(plan.candidates.count, 2)
        let trash = TestTrasher(folder: home + "/.TestTrash")
        let runner = AutoCleanRunner(planner: planner(), trasher: trash, history: nil, log: nil)
        let off = runner.run(plan, trigger: .schedule, currentRule: { rule.needingConfirmation() })
        XCTAssertTrue(off.trashed.isEmpty)
        let gone = runner.run(plan, trigger: .manual, currentRule: { nil })
        XCTAssertTrue(gone.trashed.isEmpty)
        rule.olderThanDays = 90
        let changed = runner.run(plan, trigger: .schedule, currentRule: { rule })
        XCTAssertTrue(changed.trashed.isEmpty)
        XCTAssertTrue(trash.moved.isEmpty)
    }

    // MARK: Schedule

    func testScheduleDueDates() {
        let day: TimeInterval = 86_400
        XCTAssertTrue(AutoCleanSchedule.daily.isDue(lastRun: nil, now: now, atLaunch: false))
        XCTAssertFalse(AutoCleanSchedule.daily.isDue(lastRun: now.addingTimeInterval(-day / 2), now: now, atLaunch: false))
        XCTAssertTrue(AutoCleanSchedule.daily.isDue(lastRun: now.addingTimeInterval(-day), now: now, atLaunch: false))
        // A few minutes early still counts.
        XCTAssertTrue(AutoCleanSchedule.daily.isDue(lastRun: now.addingTimeInterval(-day + 600), now: now, atLaunch: false))
        // A missed run (the Mac was off for days) is caught up at once.
        XCTAssertTrue(AutoCleanSchedule.daily.isDue(lastRun: now.addingTimeInterval(-5 * day), now: now, atLaunch: true))
        XCTAssertFalse(AutoCleanSchedule.weekly.isDue(lastRun: now.addingTimeInterval(-3 * day), now: now, atLaunch: false))
        XCTAssertTrue(AutoCleanSchedule.weekly.isDue(lastRun: now.addingTimeInterval(-7 * day), now: now, atLaunch: false))
        // At launch only, and not twice within an hour.
        XCTAssertFalse(AutoCleanSchedule.onLaunch.isDue(lastRun: nil, now: now, atLaunch: false))
        XCTAssertTrue(AutoCleanSchedule.onLaunch.isDue(lastRun: nil, now: now, atLaunch: true))
        XCTAssertFalse(AutoCleanSchedule.onLaunch.isDue(lastRun: now.addingTimeInterval(-600), now: now, atLaunch: true))
        XCTAssertTrue(AutoCleanSchedule.onLaunch.isDue(lastRun: now.addingTimeInterval(-2 * 3600), now: now, atLaunch: true))
        // The clock was set back.
        XCTAssertTrue(AutoCleanSchedule.daily.isDue(lastRun: now.addingTimeInterval(day), now: now, atLaunch: false))

        XCTAssertEqual(AutoCleanSchedule.daily.nextRun(after: nil, now: now), now)
        XCTAssertEqual(AutoCleanSchedule.daily.nextRun(after: now, now: now),
                       now.addingTimeInterval(day - AutoCleanSchedule.slack))
        XCTAssertNil(AutoCleanSchedule.onLaunch.nextRun(after: now, now: now))
    }

    func testLastRunsCountOnlyRunsByThemselves() {
        let id = UUID()
        func entry(_ trigger: AutoCleanTrigger, _ offset: TimeInterval) -> AutoCleanLogEntry {
            AutoCleanLogEntry(date: now.addingTimeInterval(offset), ruleID: id, ruleTitle: "t", preset: .oldFiles,
                              trigger: trigger, trashed: [], skipped: [])
        }
        let last = AutoCleanLog.lastRuns(in: [entry(.schedule, -100), entry(.manual, -10), entry(.launch, -50)], now: now)
        XCTAssertEqual(last[id], now.addingTimeInterval(-50))
        // A run logged while the clock was ahead does not hold the rule back, nor make it due at every check.
        let skewed = AutoCleanLog.lastRuns(in: [entry(.schedule, -2 * 86_400), entry(.schedule, 30 * 86_400)], now: now)
        XCTAssertEqual(skewed[id], now.addingTimeInterval(-2 * 86_400))
        XCTAssertTrue(AutoCleanSchedule.daily.isDue(lastRun: skewed[id], now: now, atLaunch: false))
        XCTAssertFalse(AutoCleanSchedule.daily.isDue(
            lastRun: AutoCleanLog.lastRuns(in: [entry(.schedule, -600), entry(.schedule, 30 * 86_400)], now: now)[id],
            now: now, atLaunch: false))
    }

    // MARK: Rules and log

    func testNewRulesAreOffAndNeedAPreview() {
        let rule = AutoCleanRule.make(.buildArtifacts, home: home)
        XCTAssertFalse(rule.enabled)
        XCTAssertNil(rule.confirmedAt)
        XCTAssertFalse(rule.isActive)
        XCTAssertEqual(rule.olderThanDays, 14)
        XCTAssertEqual(rule.schedule, .daily)
        XCTAssertEqual(AutoCleanRule.make(.oldDownloads, home: home).olderThanDays, 30)
        XCTAssertEqual(AutoCleanRule.make(.oldDownloads, home: home).folders, [home + "/Downloads"])

        var on = rule
        on.folders = [home + "/Developer"]
        on.enabled = true
        on.confirmedAt = now
        XCTAssertTrue(on.isActive)
        XCTAssertFalse(on.needingConfirmation().isActive)
    }

    func testRulesRoundTripAndBadEntriesAreDropped() throws {
        let store = AutoCleanStore(fileURL: URL(fileURLWithPath: home + "/state/rules.json"))
        var rule = buildRule()
        rule.enabled = true
        rule.confirmedAt = now
        rule.outputKinds = [.nodeModules, .pods]
        try store.save([rule, AutoCleanRule(preset: .oldDownloads, folders: [home + "/Downloads"])])
        XCTAssertEqual(store.load().first, rule)

        let json = """
        [{"preset":"buildArtifacts","folders":["/x"],"outputKinds":["node_modules","someday"]},
         {"preset":"fromTheFuture","folders":["/y"]},
         {"folders":["/z"]}]
        """
        try json.write(to: store.fileURL, atomically: true, encoding: .utf8)
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.outputKinds, [.nodeModules])
        XCTAssertEqual(loaded.first?.enabled, false)
        XCTAssertEqual(loaded.first?.olderThanDays, 14)
    }

    func testLogKeepsNinetyDaysAndAThousandEntries() throws {
        func entry(daysAgo: Double) -> AutoCleanLogEntry {
            AutoCleanLogEntry(date: now.addingTimeInterval(-daysAgo * 86_400), ruleID: UUID(), ruleTitle: "t",
                              preset: .oldFiles, trigger: .schedule, trashed: [], skipped: [])
        }
        let old = entry(daysAgo: 91)
        let recent = entry(daysAgo: 1)
        XCTAssertEqual(AutoCleanLog.trimmed([recent, old], now: now), [recent])

        let many = (0..<1_200).map { entry(daysAgo: Double($0) / 100) }
        let trimmed = AutoCleanLog.trimmed(many, now: now)
        XCTAssertEqual(trimmed.count, 1_000)
        XCTAssertEqual(trimmed.last?.date, now, "the newest are kept")
        XCTAssertEqual(trimmed, trimmed.sorted { $0.date < $1.date })

        let log = AutoCleanLog(fileURL: URL(fileURLWithPath: home + "/state/log.json"))
        try log.append(old, now: now.addingTimeInterval(-100 * 86_400))
        try log.append(recent, now: now)
        XCTAssertEqual(log.load(), [recent])
    }

    // MARK: Command line

    func testCommandListsWithoutMoving() async throws {
        try file("Developer/web/package.json")
        try file("Developer/web/node_modules/x.js")
        try age("Developer", days: 60)
        let options = try AutoCleanCommand.options(["--dry-run", home + "/Developer", "--days", "30"])
        XCTAssertEqual(options.preset, .buildArtifacts)
        XCTAssertEqual(options.days, 30)
        var lines: [String] = []
        var command = AutoCleanCommand(options: options, planner: planner())
        command.write = { lines.append($0) }
        let status = command.run()
        XCTAssertEqual(status, 0)
        XCTAssertTrue(lines.contains { $0.contains("node_modules") }, "\(lines)")
        XCTAssertTrue(fm.fileExists(atPath: home + "/Developer/web/node_modules"))

        XCTAssertThrowsError(try AutoCleanCommand.options([home + "/Developer"]))
        XCTAssertThrowsError(try AutoCleanCommand.options(["--dry-run"]))
        XCTAssertThrowsError(try AutoCleanCommand.options(["--dry-run", "x", "--days", "0"]))
        XCTAssertThrowsError(try AutoCleanCommand.options(["--dry-run", "x", "--preset", "nope"]))
    }
}
