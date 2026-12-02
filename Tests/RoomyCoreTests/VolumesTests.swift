import Foundation
import XCTest
@testable import RoomyCore

/// VolumeLister on a fake mount table, so the tests need no real drives.
final class VolumesTests: XCTestCase {
    /// A fake source: fixed mounts and properties per path. Paths in `stalled` block until the test ends.
    private struct FakeSource: VolumeSource {
        var records: [MountRecord]
        var properties: [String: VolumeProperties] = [:]
        var stalled: Set<String> = []
        let release: DispatchSemaphore

        func mounts() -> [MountRecord] { records }

        func properties(ofVolumeAt path: String) -> VolumeProperties? {
            if stalled.contains(path) {
                release.wait()
                release.signal()
            }
            return properties[path]
        }
    }

    private var release = DispatchSemaphore(value: 0)

    override func setUp() {
        release = DispatchSemaphore(value: 0)
    }

    override func tearDown() {
        release.signal()
    }

    private func lister(_ records: [MountRecord], properties: [String: VolumeProperties] = [:],
                        stalled: Set<String> = [], timeout: TimeInterval = 1) -> VolumeLister {
        VolumeLister(source: FakeSource(records: records, properties: properties, stalled: stalled, release: release),
                     responseTimeout: timeout)
    }

    private func volume(_ volumes: [MountedVolume], _ path: String) throws -> MountedVolume {
        try XCTUnwrap(volumes.first { $0.path == path }, path)
    }

    func testEachKindOfDriveIsRecognised() throws {
        let volumes = lister([
            MountRecord(path: "/", device: "/dev/disk3s1s1", fileSystem: "apfs", totalBytes: 500, freeBytes: 100),
            MountRecord(path: "/Volumes/Inside", device: "/dev/disk4s1", fileSystem: "apfs"),
            MountRecord(path: "/Volumes/Drive", device: "/dev/disk5s2", fileSystem: "apfs"),
            MountRecord(path: "/Volumes/Stick", device: "/dev/disk6s1", fileSystem: "exfat"),
            MountRecord(path: "/Volumes/Image", device: "/dev/disk7s1", fileSystem: "hfs", isDiskImage: true),
            MountRecord(path: "/Volumes/Share", device: "//me@nas/share", fileSystem: "smbfs", isLocal: false),
        ], properties: [
            "/Volumes/Inside": VolumeProperties(name: "Inside", isInternal: true, isRemovable: false, isEjectable: false),
            "/Volumes/Drive": VolumeProperties(name: "Drive", isInternal: false, isRemovable: false, isEjectable: true),
            "/Volumes/Stick": VolumeProperties(name: "Stick", isInternal: false, isRemovable: true, isEjectable: true),
            "/Volumes/Image": VolumeProperties(name: "Image", isInternal: false, isRemovable: false),
        ]).listNow()

        XCTAssertEqual(try volume(volumes, "/").kind, .startup)
        XCTAssertEqual(try volume(volumes, "/Volumes/Inside").kind, .internalOther)
        XCTAssertEqual(try volume(volumes, "/Volumes/Drive").kind, .external)
        XCTAssertEqual(try volume(volumes, "/Volumes/Stick").kind, .removable)
        XCTAssertEqual(try volume(volumes, "/Volumes/Image").kind, .diskImage)
        XCTAssertEqual(try volume(volumes, "/Volumes/Share").kind, .network)
        XCTAssertEqual(try volume(volumes, "/Volumes/Drive").isEjectable, true)
        XCTAssertEqual(try volume(volumes, "/Volumes/Drive").name, "Drive")
        XCTAssertEqual(volumes.first?.path, "/", "The startup disk is listed first")
    }

    func testSystemVolumesHiddenMountsAndDeviceFileSystemsAreLeftOut() {
        let volumes = lister([
            MountRecord(path: "/"),
            MountRecord(path: "/System/Volumes/Data"),
            MountRecord(path: "/System/Volumes/VM", fileSystem: "apfs"),
            MountRecord(path: "/dev", fileSystem: "devfs"),
            MountRecord(path: "/net", fileSystem: "autofs"),
            MountRecord(path: "/Volumes/.timemachine/snap"),
            MountRecord(path: "/Volumes/Visible"),
        ]).listNow()

        XCTAssertEqual(volumes.map(\.path), ["/", "/Volumes/Visible"])
    }

    func testAVolumeThatDoesNotAnswerIsShownAsNotResponding() throws {
        let share = MountRecord(path: "/Volumes/Offline", device: "//me@nas/offline", fileSystem: "nfs",
                                isLocal: false, totalBytes: 1_000, freeBytes: 300)
        let start = Date()
        let volumes = lister([share], properties: ["/Volumes/Offline": VolumeProperties(name: "Offline")],
                             stalled: ["/Volumes/Offline"]).listNow()
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "The stalled share did not hold the listing up")

        let offline = try volume(volumes, "/Volumes/Offline")
        XCTAssertFalse(offline.isResponding)
        XCTAssertFalse(offline.isBrowsable)
        XCTAssertEqual(offline.kind, .network)
        XCTAssertEqual(offline.name, "Offline", "The folder name stands in for the volume name")
        XCTAssertEqual(offline.freeBytes, 300, "Shows the last numbers the kernel knows")
    }

    func testAnAnsweringShareIsBrowsableAndUsesMacOSFreeSpace() throws {
        let share = MountRecord(path: "/Volumes/NAS", device: "//me@nas/data", fileSystem: "smbfs",
                                isLocal: false, totalBytes: 1_000, freeBytes: 100)
        let volumes = lister([share], properties: [
            "/Volumes/NAS": VolumeProperties(name: "NAS", freeBytesForImportantUsage: 250),
        ], timeout: 5).listNow()

        let nas = try volume(volumes, "/Volumes/NAS")
        XCTAssertTrue(nas.isResponding)
        XCTAssertTrue(nas.isBrowsable)
        XCTAssertEqual(nas.freeBytes, 250)
        XCTAssertEqual(nas.totalBytes, 1_000)
    }

    func testMissingDetailsFallBackToTheFolderNameAndKernelNumbers() throws {
        let volumes = lister([
            MountRecord(path: "/Volumes/Plain", fileSystem: "apfs", isReadOnly: true, totalBytes: 80, freeBytes: 20),
        ]).listNow()
        let plain = try volume(volumes, "/Volumes/Plain")
        XCTAssertEqual(plain.name, "Plain")
        XCTAssertEqual(plain.kind, VolumeKind.internalOther)
        XCTAssertEqual(plain.freeBytes, 20)
        XCTAssertTrue(plain.isReadOnly)
        XCTAssertFalse(plain.isEjectable)
    }

    func testTheSystemSourceFindsTheStartupDisk() async {
        let volumes = await VolumeLister().list()
        XCTAssertEqual(volumes.first?.path, "/")
        XCTAssertEqual(volumes.first?.kind, .startup)
        XCTAssertGreaterThan(volumes.first?.totalBytes ?? 0, 0)
    }
}

/// A volume source that counts the reads of a drive's details. The first read takes `stall` seconds; later ones are quick.
private final class SlowCountingSource: VolumeSource, @unchecked Sendable {
    let records: [MountRecord]
    let stall: TimeInterval
    private let lock = NSLock()
    private var reads = 0

    init(records: [MountRecord], stall: TimeInterval) {
        self.records = records
        self.stall = stall
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }

    func mounts() -> [MountRecord] { records }

    func properties(ofVolumeAt path: String) -> VolumeProperties? {
        lock.lock()
        reads += 1
        let first = reads == 1
        lock.unlock()
        if first { Thread.sleep(forTimeInterval: stall) }
        return VolumeProperties(name: "Share")
    }
}

extension VolumesTests {
    func testAShareWithAStuckReadIsNotAskedAgainUntilItReturns() {
        let source = SlowCountingSource(records: [MountRecord(path: "/Volumes/Share", fileSystem: "smbfs", isLocal: false)],
                                        stall: 0.8)
        let stuck = StuckReads()
        let lister = VolumeLister(source: source, responseTimeout: 0.2, stuckReads: stuck)

        XCTAssertEqual(lister.listNow().first?.isResponding, false)
        XCTAssertEqual(source.count, 1)
        XCTAssertEqual(stuck.count("/Volumes/Share"), 1, "The read that did not answer is still running")

        // While it runs, the share is shown as not responding straight away, without another read.
        let start = Date()
        XCTAssertEqual(lister.listNow().first?.isResponding, false)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(source.count, 1, "No new read was started on the share")

        // Once the stuck read returns, the share is asked again and answers.
        let end = Date().addingTimeInterval(3)
        while stuck.count("/Volumes/Share") > 0 && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(lister.listNow().first?.isResponding, true)
        XCTAssertEqual(source.count, 2)
    }
}
