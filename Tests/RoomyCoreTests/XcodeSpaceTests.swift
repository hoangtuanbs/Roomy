import Foundation
import XCTest
@testable import RoomyCore

/// Simulator devices and runtimes through a fake `xcrun`. No real simulator is touched.
final class XcodeSpaceTests: XCTestCase {
    private let fm = FileManager.default
    private var home = ""
    private let xcrun = "/usr/bin/xcrun"

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent("RoomySim-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    /// A machine where developer tools and xcrun exist.
    private func installed(_ runner: FakeToolRunner) -> XcodeSimulatorSpace {
        let present: Set<String> = [xcrun, "/Library/Developer/CommandLineTools"]
        return XcodeSimulatorSpace(home: home, runner: runner, exists: { present.contains($0) }, linkTarget: { _ in nil })
    }

    private func simctlFound(_ extra: [String: Command.Output] = [:]) -> [String: Command.Output] {
        var replies = extra
        replies["xcrun --find simctl"] = FakeToolRunner.reply("/Applications/Xcode.app/Contents/Developer/usr/bin/simctl\n")
        return replies
    }

    private let unavailableJSON = """
        {
          "devices" : {
            "com.apple.CoreSimulator.SimRuntime.iOS-16-4" : [
              {
                "availabilityError" : "runtime profile not found",
                "dataPath" : "/Users/tester/Library/Developer/CoreSimulator/Devices/1A2B3C4D-0000-4000-8000-000000000001",
                "dataPathSize" : 2048,
                "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-14",
                "isAvailable" : false,
                "logPath" : "/Users/tester/Library/Logs/CoreSimulator/1A2B3C4D-0000-4000-8000-000000000001",
                "name" : "iPhone 14",
                "state" : "Shutdown",
                "udid" : "1A2B3C4D-0000-4000-8000-000000000001"
              }
            ]
          }
        }
        """

    private let runtimesJSON = """
        {
          "7F1D2E3A-1111-4222-8333-444455556666" : {
            "build" : "21A5248v",
            "deletable" : true,
            "identifier" : "7F1D2E3A-1111-4222-8333-444455556666",
            "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-17-5",
            "path" : "/Library/Developer/CoreSimulator/Volumes/iOS_21F79/iOS.simruntime",
            "platformIdentifier" : "com.apple.platform.iphonesimulator",
            "runtimeBundlePath" : "/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 17.5.simruntime",
            "sizeBytes" : 8123456789,
            "state" : "Ready",
            "version" : "17.5"
          },
          "9A8B7C6D-7777-4888-9999-000011112222" : {
            "build" : "22A3370",
            "deletable" : true,
            "identifier" : "9A8B7C6D-7777-4888-9999-000011112222",
            "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-18-0",
            "platformIdentifier" : "com.apple.platform.iphonesimulator",
            "sizeBytes" : 9000000000,
            "state" : "Ready",
            "version" : "18.0"
          },
          "AAAABBBB-CCCC-4DDD-8EEE-FFFF00001111" : {
            "build" : "21A100",
            "deletable" : true,
            "identifier" : "AAAABBBB-CCCC-4DDD-8EEE-FFFF00001111",
            "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-16-4",
            "platformIdentifier" : "com.apple.platform.iphonesimulator",
            "sizeBytes" : 6000000000,
            "state" : "Ready",
            "version" : "16.4"
          }
        }
        """

    private let devicesJSON = """
        {
          "devices" : {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-0" : [
              { "name" : "iPhone 16", "state" : "Booted", "lastBootedAt" : "2026-11-30T20:49:28Z", "udid" : "2B3C4D5E-0000-4000-8000-000000000002", "isAvailable" : true }
            ],
            "com.apple.CoreSimulator.SimRuntime.iOS-17-5" : []
          }
        }
        """

    func testNotInstalledRunsNothing() {
        let runner = FakeToolRunner()
        let space = XcodeSimulatorSpace(home: home, runner: runner, exists: { _ in false })
        XCTAssertFalse(space.isAvailable())
        XCTAssertEqual(space.unavailableDevices(), .notInstalled)
        XCTAssertEqual(space.runtimes(), .notInstalled)
        XCTAssertEqual(space.deleteUnavailable(), .notInstalled)
        XCTAssertEqual(space.deleteRuntime("com.apple.CoreSimulator.SimRuntime.iOS-16-4"), .notInstalled)
        XCTAssertTrue(runner.calls.isEmpty, "xcrun must not be called without developer tools")
    }

    func testXcrunWithoutSimctlIsNotAvailable() {
        let runner = FakeToolRunner(replies: ["xcrun --find simctl": FakeToolRunner.reply("", status: 1)])
        let space = installed(runner)
        XCTAssertFalse(space.isAvailable())
        XCTAssertEqual(space.unavailableDevices(), .notInstalled)
        XCTAssertFalse(runner.calls.isEmpty)
        XCTAssertTrue(runner.calls.allSatisfy { $0.key == "xcrun --find simctl" }, "only the simctl check may run")
    }

    func testUnavailableDevicesWithDataSize() throws {
        let udid = "1A2B3C4D-0000-4000-8000-000000000001"
        let dataFolder = space(home, udid)
        try fm.createDirectory(atPath: dataFolder, withIntermediateDirectories: true)
        try Data(count: 40_000).write(to: URL(fileURLWithPath: dataFolder + "/data.bin"))

        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl list devices unavailable -j": FakeToolRunner.reply(unavailableJSON),
        ]))
        guard case .ready(let devices) = installed(runner).unavailableDevices() else { return XCTFail("expected ready") }
        XCTAssertEqual(devices.count, 1)
        let device = try XCTUnwrap(devices.first)
        XCTAssertEqual(device.name, "iPhone 14")
        XCTAssertEqual(device.udid, udid)
        XCTAssertEqual(device.runtimeIdentifier, "com.apple.CoreSimulator.SimRuntime.iOS-16-4")
        XCTAssertEqual(device.dataPath, home + "/Library/Developer/CoreSimulator/Devices/" + udid)
        XCTAssertGreaterThanOrEqual(device.bytes, 40_000)
    }

    func testUnavailableDevicesWithNoDataFolderIsZeroBytes() throws {
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl list devices unavailable -j": FakeToolRunner.reply(unavailableJSON),
        ]))
        guard case .ready(let devices) = installed(runner).unavailableDevices() else { return XCTFail("expected ready") }
        XCTAssertEqual(devices.first?.bytes, 0)
    }

    func testUnavailableDevicesFailure() {
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl list devices unavailable -j": FakeToolRunner.reply("Error", status: 1),
        ]))
        XCTAssertEqual(installed(runner).unavailableDevices(), .failed)
    }

    func testDeleteUnavailableRunsSimctl() {
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl delete unavailable": FakeToolRunner.reply(""),
        ]))
        XCTAssertEqual(installed(runner).deleteUnavailable(), .succeeded)
        XCTAssertEqual(runner.calls.last?.executable, xcrun)
        XCTAssertEqual(runner.calls.last?.arguments, ["simctl", "delete", "unavailable"])
    }

    func testRuntimesMarkOldUnusedRuntime() throws {
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl runtime list -j": FakeToolRunner.reply(runtimesJSON),
            "xcrun simctl list devices -j": FakeToolRunner.reply(devicesJSON),
        ]))
        guard case .ready(let runtimes) = installed(runner).runtimes() else { return XCTFail("expected ready") }
        XCTAssertEqual(runtimes.map(\.version), ["18.0", "17.5", "16.4"])

        let ios18 = try XCTUnwrap(runtimes.first { $0.version == "18.0" })
        XCTAssertTrue(ios18.isInUse)
        XCTAssertFalse(ios18.isOld)
        XCTAssertFalse(ios18.canDelete)

        let ios175 = try XCTUnwrap(runtimes.first { $0.version == "17.5" })
        XCTAssertFalse(ios175.isInUse, "an empty device list does not count as use")
        XCTAssertTrue(ios175.isOld, "unused and older than iOS 18.0")
        XCTAssertTrue(ios175.canDelete)
        XCTAssertEqual(ios175.name, "iOS 17.5")
        XCTAssertEqual(ios175.bytes, 8_123_456_789)
        XCTAssertEqual(ios175.build, "21A5248v")

        let ios164 = try XCTUnwrap(runtimes.first { $0.version == "16.4" })
        XCTAssertTrue(ios164.isOld)
    }

    /// Xcode makes a device for every runtime. One that was never booted does not use the runtime.
    func testNeverBootedDeviceDoesNotUseRuntime() throws {
        let neverBooted = """
            {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
              {"name": "iPhone 16", "state": "Shutdown", "udid": "3C4D5E6F-0000-4000-8000-000000000003", "isAvailable": true}
            ]}}
            """
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl runtime list -j": FakeToolRunner.reply(runtimesJSON),
            "xcrun simctl list devices -j": FakeToolRunner.reply(neverBooted),
        ]))
        guard case .ready(let runtimes) = installed(runner).runtimes() else { return XCTFail("expected ready") }
        let ios175 = try XCTUnwrap(runtimes.first { $0.version == "17.5" })
        XCTAssertFalse(ios175.isInUse)
        XCTAssertTrue(ios175.canDelete)
    }

    /// A booted device does use its runtime, even when it is shut down now.
    func testDeviceThatBootedBeforeUsesRuntimeEvenWhenShutDown() throws {
        let booted = """
            {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
              {"name": "iPhone 15", "state": "Shutdown", "lastBootedAt": "2026-10-01T10:00:00Z", "udid": "4D5E6F70-0000-4000-8000-000000000004", "isAvailable": true}
            ]}}
            """
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl runtime list -j": FakeToolRunner.reply(runtimesJSON),
            "xcrun simctl list devices -j": FakeToolRunner.reply(booted),
        ]))
        guard case .ready(let runtimes) = installed(runner).runtimes() else { return XCTFail("expected ready") }
        XCTAssertTrue(try XCTUnwrap(runtimes.first { $0.version == "17.5" }).isInUse)
    }

    /// `/var/db/xcode_select_link` points at a developer folder that was removed: Xcode is not usable, so `xcrun` is
    /// never run (it would offer to install developer tools).
    func testSelectLinkToMissingFolderIsNotAvailable() {
        let runner = FakeToolRunner(replies: simctlFound())
        let present: Set<String> = [xcrun, "/Library/Developer/CommandLineTools"]
        let space = XcodeSimulatorSpace(home: home, runner: runner, exists: { present.contains($0) },
                                        linkTarget: { _ in "/Applications/Removed.app/Contents/Developer" })
        XCTAssertFalse(space.isAvailable())
        XCTAssertEqual(space.unavailableDevices(), .notInstalled)
        XCTAssertTrue(runner.calls.isEmpty, "no command may run through a missing developer folder")
    }

    func testSelectLinkToExistingFolderIsAvailable() {
        let runner = FakeToolRunner(replies: simctlFound())
        let present: Set<String> = [xcrun, "/Library/Developer/CommandLineTools"]
        let space = XcodeSimulatorSpace(home: home, runner: runner, exists: { present.contains($0) },
                                        linkTarget: { _ in "/Library/Developer/CommandLineTools" })
        XCTAssertTrue(space.isAvailable())
    }

    func testNewestRuntimeIsNeverOldEvenWhenUnused() {
        let json = """
            {"A": {"identifier": "com.apple.CoreSimulator.SimRuntime.xrOS-2-0", "version": "2.0",
                   "platformIdentifier": "com.apple.platform.xrsimulator", "deletable": true, "sizeBytes": 10}}
            """
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl runtime list -j": FakeToolRunner.reply(json),
            "xcrun simctl list devices -j": FakeToolRunner.reply(#"{"devices": {}}"#),
        ]))
        guard case .ready(let runtimes) = installed(runner).runtimes() else { return XCTFail("expected ready") }
        XCTAssertEqual(runtimes.first?.name, "visionOS 2.0")
        XCTAssertEqual(runtimes.first?.isOld, false)
        XCTAssertEqual(runtimes.first?.canDelete, false)
    }

    func testRuntimesWithUnreadableDeviceListMarkNothingOld() {
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl runtime list -j": FakeToolRunner.reply(runtimesJSON),
        ]))
        guard case .ready(let runtimes) = installed(runner).runtimes() else { return XCTFail("expected ready") }
        XCTAssertFalse(runtimes.contains { $0.isOld })
    }

    func testRuntimeSubcommandMissingGivesEmptyList() {
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl runtime list -j": FakeToolRunner.reply("error: unknown subcommand", status: 64),
        ]))
        XCTAssertEqual(installed(runner).runtimes(), .ready([]))
    }

    func testDeleteRuntimeRunsSimctlWithIdentifier() {
        let identifier = "7F1D2E3A-1111-4222-8333-444455556666"
        let runner = FakeToolRunner(replies: simctlFound([
            "xcrun simctl runtime delete \(identifier)": FakeToolRunner.reply(""),
        ]))
        XCTAssertEqual(installed(runner).deleteRuntime(identifier), .succeeded)
        XCTAssertEqual(runner.calls.last?.arguments, ["simctl", "runtime", "delete", identifier])
    }

    func testDeleteRuntimeFailureIsReported() {
        let runner = FakeToolRunner(replies: simctlFound([:]))
        XCTAssertEqual(installed(runner).deleteRuntime("com.apple.CoreSimulator.SimRuntime.iOS-1-0"), .failed)
    }

    private func space(_ home: String, _ udid: String) -> String {
        home + "/Library/Developer/CoreSimulator/Devices/" + udid
    }
}
