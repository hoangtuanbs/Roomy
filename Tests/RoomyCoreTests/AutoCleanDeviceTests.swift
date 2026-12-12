import Foundation
import XCTest
@testable import RoomyCore

/// The Xcode simulators and Android emulators presets: only simulators Xcode can no longer use, never a running or
/// in-use device, nothing while Xcode or Simulator is open, and an emulator's .ini goes with its .avd folder.
final class AutoCleanDeviceTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default
    private let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 400 * 86_400).rounded())
    private let goneUDID = "11111111-1111-1111-1111-111111111111"
    private let bootedGoneUDID = "22222222-2222-2222-2222-222222222222"
    private let usableUDID = "33333333-3333-3333-3333-333333333333"

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyAutoCleanDevices-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(SafetyPolicy.realPath(base.path) ?? base.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    private func file(_ relative: String, bytes: Int = 20_000) throws {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    private func age(_ relative: String, days: Double) throws {
        let date = now.addingTimeInterval(-days * 86_400)
        let root = home + "/" + relative
        var paths = [root]
        if let walker = fm.enumerator(atPath: root) {
            while let sub = walker.nextObject() as? String { paths.append(root + "/" + sub) }
        }
        for path in paths.reversed() { try fm.setAttributes([.modificationDate: date], ofItemAtPath: path) }
    }

    private var devices: String { home + "/Library/Developer/CoreSimulator/Devices" }
    private var avd: String { home + "/.android/avd" }

    private func planner(processes: [String]? = ["/sbin/launchd"], status: SimulatorStatus?) -> AutoCleanPlanner {
        var planner = AutoCleanPlanner(policy: SafetyPolicy(homePath: home), now: now)
        planner.processes = { processes }
        planner.simulatorStatus = { status }
        return planner
    }

    private func names(_ plan: AutoCleanPlan) -> [String] {
        plan.candidates.map { ($0.path as NSString).lastPathComponent }.sorted()
    }

    private func makeSimulators() throws {
        for udid in [goneUDID, bootedGoneUDID, usableUDID] {
            try file("Library/Developer/CoreSimulator/Devices/\(udid)/data/app.db")
            try file("Library/Developer/CoreSimulator/Devices/\(udid)/device.plist", bytes: 500)
        }
        try age("Library/Developer/CoreSimulator", days: 60)
    }

    private var simulatorRule: AutoCleanRule { AutoCleanRule(preset: .xcodeSimulators, folders: [devices]) }
    private var status: SimulatorStatus {
        SimulatorStatus(unavailable: [goneUDID, bootedGoneUDID], booted: [bootedGoneUDID, "44444444-4444-4444-4444-444444444444"])
    }

    // MARK: Simulators

    func testNewDeviceRulesAreOffWithTheirOwnFolders() throws {
        try fm.createDirectory(atPath: devices, withIntermediateDirectories: true)
        let simulators = AutoCleanRule.make(.xcodeSimulators, home: home)
        XCTAssertFalse(simulators.enabled)
        XCTAssertNil(simulators.confirmedAt)
        XCTAssertFalse(simulators.isActive)
        XCTAssertEqual(simulators.action, .trash)
        XCTAssertEqual(simulators.folders, [devices])
        let android = AutoCleanRule.make(.androidEmulators, home: home)
        XCTAssertFalse(android.isActive)
        XCTAssertEqual(android.action, .trash)
        XCTAssertEqual(android.folders, [avd])
        XCTAssertEqual(AutoCleanPreset.named("simulators"), .xcodeSimulators)
        XCTAssertEqual(AutoCleanPreset.named("android"), .androidEmulators)
    }

    func testOnlyUnavailableSimulatorsThatAreNotRunningAreTaken() throws {
        try makeSimulators()
        let plan = planner(status: status).plan(for: simulatorRule)
        XCTAssertEqual(names(plan), [goneUDID])
        // The running one is named; the one Xcode can still use is not offered at all.
        XCTAssertEqual(plan.skipped.map { ($0.path as NSString).lastPathComponent }, [bootedGoneUDID])
        XCTAssertFalse(plan.skipped.contains { $0.path.hasSuffix(usableUDID) })
    }

    func testNothingIsTakenWhileXcodeOrSimulatorIsOpen() throws {
        try makeSimulators()
        for app in ["/Applications/Xcode.app/Contents/MacOS/Xcode", "/Applications/Xcode-beta.app/Contents/MacOS/Xcode -psn",
                    "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator"] {
            let plan = planner(processes: ["/sbin/launchd", app], status: status).plan(for: simulatorRule)
            XCTAssertTrue(plan.candidates.isEmpty, app)
            XCTAssertTrue(plan.skipped.contains { $0.reason.contains("Xcode or Simulator is open") }, app)
        }
        // Without a process list or a simctl answer, nothing either.
        XCTAssertTrue(planner(processes: nil, status: status).plan(for: simulatorRule).candidates.isEmpty)
        XCTAssertTrue(planner(status: nil).plan(for: simulatorRule).candidates.isEmpty)
    }

    func testASimulatorBootedAfterThePlanIsNotMoved() throws {
        try makeSimulators()
        let plan = planner(status: status).plan(for: simulatorRule)
        XCTAssertEqual(names(plan), [goneUDID])
        var later = status
        later.booted.insert(goneUDID)
        let trash = TestTrasher(folder: home + "/.TestTrash")
        let entry = AutoCleanRunner(planner: planner(status: later), trasher: trash, history: nil, log: nil)
            .run(plan, trigger: .manual)
        XCTAssertTrue(trash.moved.isEmpty)
        XCTAssertEqual(entry.skipped.last?.reason, "This simulator is running.")
        // Opened Xcode in between: the same.
        let xcode = AutoCleanRunner(planner: planner(processes: ["/Applications/Xcode.app/Contents/MacOS/Xcode"], status: status),
                                    trasher: trash, history: nil, log: nil).run(plan, trigger: .manual)
        XCTAssertTrue(xcode.trashed.isEmpty)
        XCTAssertTrue(trash.moved.isEmpty)
        // Still unused: it goes to the Trash.
        let done = AutoCleanRunner(planner: planner(status: status), trasher: trash, history: nil, log: nil).run(plan, trigger: .manual)
        XCTAssertEqual(trash.moved, [devices + "/" + goneUDID])
        XCTAssertFalse(done.trashed.first?.deletedPermanently ?? true)
    }

    func testSimulatorCachesWaitWhileAnySimulatorRuns() throws {
        try file("Library/Developer/CoreSimulator/Caches/dyld/cache.bin")
        try age("Library/Developer/CoreSimulator/Caches", days: 60)
        let caches = home + "/Library/Developer/CoreSimulator/Caches"
        let rule = AutoCleanRule(preset: .xcodeSimulators, folders: [caches])
        let quiet = SimulatorStatus(unavailable: [], booted: [])
        XCTAssertEqual(names(planner(status: quiet).plan(for: rule)), ["dyld"])
        // Booted by simctl, CI or Flutter, without Xcode open.
        XCTAssertTrue(planner(status: status).plan(for: rule).candidates.isEmpty)
        XCTAssertTrue(planner(processes: ["/Library/Developer/CoreSimulator/.../launchd_sim /x/launchd_bootstrap.plist"], status: quiet)
            .plan(for: rule).candidates.isEmpty)
        XCTAssertTrue(planner(status: nil).plan(for: rule).candidates.isEmpty)
    }

    func testAppsInPathsWithSpacesAreSeen() {
        XCTAssertTrue(RunningProcesses.xcodeOrSimulatorRunning(["/Applications/Xcode 16.app/Contents/MacOS/Xcode"]))
        XCTAssertTrue(RunningProcesses.xcodeOrSimulatorRunning(
            ["/Applications/Xcode 16.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator -psn_0"]))
        XCTAssertFalse(RunningProcesses.xcodeOrSimulatorRunning(["/Applications/XcodeHelper.app/Contents/MacOS/XcodeHelper"]))
        XCTAssertEqual(RunningProcesses.emulatorCommands([
            "/Volumes/Dev Disk/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless -avd Pixel",
            "/Volumes/Dev Disk/sdk/emulator/emulator -avd Pixel",
            "/usr/bin/vim notes.txt",
        ]).count, 2)
    }

    func testARuntimeThatIsStillInstalledKeepsItsSimulators() {
        let xcrun = "/usr/bin/xcrun"
        let devicesJSON = #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-17-0":[{"udid":"\#(goneUDID)","state":"Shutdown","isAvailable":false}],"com.apple.CoreSimulator.SimRuntime.iOS-18-3":[{"udid":"\#(usableUDID)","state":"Shutdown","isAvailable":false}]}}"#
        let runner = FakeToolRunner(replies: [
            "xcrun --find simctl": FakeToolRunner.reply("/x/simctl\n"),
            "xcrun simctl list devices -j": FakeToolRunner.reply(devicesJSON),
            "xcrun simctl list runtimes -j": FakeToolRunner.reply(#"{"runtimes":[]}"#),
            // The iOS 18.3 image is installed but not mounted right now.
            "xcrun simctl runtime list -j": FakeToolRunner.reply(#"{"A":{"runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-3","state":"Unusable"}}"#),
        ])
        let space = XcodeSimulatorSpace(home: home, runner: runner, exists: { [xcrun, "/Library/Developer/CommandLineTools"].contains($0) },
                                        linkTarget: { _ in nil })
        let found = SimulatorStatus.query(space)
        XCTAssertEqual(found?.unavailable, [goneUDID])
        // Without the runtime list, no answer at all.
        runner.setReply(nil, executable: xcrun, ["simctl", "list", "runtimes", "-j"])
        XCTAssertNil(SimulatorStatus.query(space))
    }

    func testTheIniPathDecidesOverTheRelativePath() throws {
        try makeAVD("Foo")
        // The device actually used lives elsewhere; the folder here is a leftover.
        try "path=/Volumes/Ext/Foo.avd\npath.rel=avd/Foo.avd\n".write(toFile: avd + "/Foo.ini", atomically: true, encoding: .utf8)
        XCTAssertNil(DeviceGuard.iniPath(forAVD: avd + "/Foo.avd", root: avd))
        XCTAssertTrue(planner(status: nil).plan(for: androidRule).candidates.isEmpty)
        try "path.rel=avd/Foo.avd\n".write(toFile: avd + "/Foo.ini", atomically: true, encoding: .utf8)
        XCTAssertEqual(DeviceGuard.iniPath(forAVD: avd + "/Foo.avd", root: avd), avd + "/Foo.ini")
    }

    func testOnlyTheSimulatorFoldersAreAccepted() {
        let policy = SafetyPolicy(homePath: home)
        XCTAssertNotNil(AutoCleanRule.validate(folder: home + "/Library/Developer/CoreSimulator", preset: .xcodeSimulators, policy: policy))
        XCTAssertNotNil(AutoCleanRule.validate(folder: home + "/Library", preset: .xcodeSimulators, policy: policy))
        XCTAssertNotNil(AutoCleanRule.validate(folder: avd, preset: .xcodeSimulators, policy: policy))
        XCTAssertNotNil(AutoCleanRule.validate(folder: devices, preset: .androidEmulators, policy: policy))
        XCTAssertNotNil(AutoCleanRule.validate(folder: devices, preset: .xcodeSimulators, policy: policy), "a missing folder")
    }

    // MARK: Android

    private func makeAVD(_ name: String, days: Double = 60) throws {
        try file(".android/avd/\(name).avd/userdata-qemu.img", bytes: 100_000)
        try file(".android/avd/\(name).avd/config.ini", bytes: 300)
        try "avd.ini.encoding=UTF-8\npath=\(avd)/\(name).avd\npath.rel=avd/\(name).avd\ntarget=android-34\n"
            .write(toFile: avd + "/\(name).ini", atomically: true, encoding: .utf8)
        try age(".android/avd/\(name).avd", days: days)
    }

    private var androidRule: AutoCleanRule { AutoCleanRule(preset: .androidEmulators, folders: [avd]) }

    func testAnOldEmulatorGoesWithItsIniFile() throws {
        try makeAVD("Pixel_old")
        try makeAVD("Pixel_new", days: 2)
        let plan = planner(status: nil).plan(for: androidRule)
        XCTAssertEqual(names(plan), ["Pixel_old.avd"])
        XCTAssertEqual(plan.candidates.first?.companions, [avd + "/Pixel_old.ini"])
        let trash = TestTrasher(folder: home + "/.TestTrash")
        let entry = AutoCleanRunner(planner: planner(status: nil), trasher: trash, history: nil, log: nil).run(plan, trigger: .manual)
        XCTAssertEqual(entry.trashed.map(\.path), [avd + "/Pixel_old.avd"])
        XCTAssertEqual(Set(trash.moved), [avd + "/Pixel_old.avd", avd + "/Pixel_old.ini"])
        XCTAssertTrue(fm.fileExists(atPath: avd + "/Pixel_new.ini"))
    }

    func testARunningEmulatorIsNotTaken() throws {
        try makeAVD("Pixel_old")
        try makeAVD("Tablet_old")
        let running = ["/Users/x/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64 -avd Pixel_old -no-window"]
        let plan = planner(processes: running, status: nil).plan(for: androidRule)
        XCTAssertEqual(names(plan), ["Tablet_old.avd"])
        XCTAssertEqual(plan.skipped.first { $0.path.hasSuffix("Pixel_old.avd") }?.reason, "This emulator is running.")
        // An emulator that does not say which device it runs could be running any of them.
        let unnamed = planner(processes: ["/Users/x/Library/Android/sdk/emulator/emulator -list-avds"], status: nil).plan(for: androidRule)
        XCTAssertTrue(unnamed.candidates.isEmpty)
        // Started between the plan and the run: not moved.
        let trash = TestTrasher(folder: home + "/.TestTrash")
        let plain = planner(status: nil).plan(for: androidRule)
        _ = AutoCleanRunner(planner: planner(processes: ["/sdk/emulator/emulator @Tablet_old", "/sdk/emulator/emulator -avd Pixel_old"], status: nil),
                            trasher: trash, history: nil, log: nil).run(plain, trigger: .manual)
        XCTAssertTrue(trash.moved.isEmpty)
    }

    func testAnEmulatorInUseIsNotTaken() throws {
        try makeAVD("Pixel_old")
        try makeAVD("Locked_old")
        // While it runs, the emulator leaves lock files inside, and holds multiinstance.lock.
        try file(".android/avd/Locked_old.avd/hardware-qemu.ini.lock", bytes: 10)
        try age(".android/avd/Locked_old.avd", days: 60)
        try file(".android/avd/Pixel_old.avd/multiinstance.lock", bytes: 0)
        try age(".android/avd/Pixel_old.avd", days: 60)
        var plan = planner(status: nil).plan(for: androidRule)
        XCTAssertEqual(names(plan), ["Pixel_old.avd"], "a multiinstance.lock nobody holds is left over, not in use")
        XCTAssertEqual(plan.skipped.first { $0.path.hasSuffix("Locked_old.avd") }?.reason, "This emulator is in use.")

        let fd = open(avd + "/Pixel_old.avd/multiinstance.lock", O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        defer { flock(fd, LOCK_UN); close(fd) }
        plan = planner(status: nil).plan(for: androidRule)
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testAnEmulatorWithoutItsIniIsLeftAlone() throws {
        try makeAVD("Orphan")
        try fm.removeItem(atPath: avd + "/Orphan.ini")
        try makeAVD("Elsewhere")
        try "path=/somewhere/else/Elsewhere.avd\n".write(toFile: avd + "/Elsewhere.ini", atomically: true, encoding: .utf8)
        let plan = planner(status: nil).plan(for: androidRule)
        XCTAssertTrue(plan.candidates.isEmpty)
        XCTAssertEqual(plan.skipped.count, 2)
    }
}
