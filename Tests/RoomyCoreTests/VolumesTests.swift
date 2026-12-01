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
