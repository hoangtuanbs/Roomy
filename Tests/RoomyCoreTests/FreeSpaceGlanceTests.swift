import XCTest
@testable import RoomyCore

/// What the desktop widget shows for each drive.
final class FreeSpaceGlanceTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000

    private func volume(_ path: String, _ kind: VolumeKind, total: Int64, free: Int64,
                        responding: Bool = true) -> MountedVolume {
        MountedVolume(path: path, name: (path as NSString).lastPathComponent, kind: kind, fileSystem: "apfs",
                      totalBytes: total, freeBytes: free, isReadOnly: false, isEjectable: kind != .startup,
                      isResponding: responding)
    }

    func testLevelsOnALargeDiskCountGigabytesLeft() {
        let total = 1_000 * gb
        XCTAssertEqual(FreeSpaceGlance.level(free: 300 * gb, total: total), .plenty)
        XCTAssertEqual(FreeSpaceGlance.level(free: 24 * gb, total: total), .low)
        XCTAssertEqual(FreeSpaceGlance.level(free: 9 * gb, total: total), .critical)
        // A big disk is judged by what is left, not its share: 320 GB free is plenty on 4 TB.
        XCTAssertEqual(FreeSpaceGlance.level(free: 320 * gb, total: 4_000 * gb), .plenty)
        XCTAssertEqual(FreeSpaceGlance.level(free: 25 * gb, total: total), .plenty)
        XCTAssertEqual(FreeSpaceGlance.level(free: 10 * gb, total: total), .low)
    }

    func testASmallDriveIsJudgedByItsShareAlone() {
        XCTAssertEqual(FreeSpaceGlance.level(free: 3 * gb, total: 16 * gb), .plenty)
        XCTAssertEqual(FreeSpaceGlance.level(free: 1_200_000_000, total: 16 * gb), .low)
        XCTAssertEqual(FreeSpaceGlance.level(free: 500_000_000, total: 16 * gb), .critical)
    }

    func testAnEmptyOrUnknownDiskIsNotAlarming() {
        XCTAssertEqual(FreeSpaceGlance.level(free: 0, total: 0), .plenty)
        let glance = FreeSpaceGlance(path: "/x", name: "x", isStartup: false, totalBytes: 0, freeBytes: 0)
        XCTAssertEqual(glance.usedFraction, 0)
    }

    func testFreeSpaceIsKeptWithinTheDisk() {
        let over = FreeSpaceGlance(path: "/", name: "HD", isStartup: true, totalBytes: 100, freeBytes: 150)
        XCTAssertEqual(over.freeBytes, 100)
        XCTAssertEqual(over.usedFraction, 0)
        let under = FreeSpaceGlance(path: "/", name: "HD", isStartup: true, totalBytes: 100, freeBytes: -5)
        XCTAssertEqual(under.freeBytes, 0)
        XCTAssertEqual(under.usedFraction, 1)
    }

    func testPickPutsTheStartupDiskFirstThenTheLargestLocalDrives() {
        let volumes = [
            volume("/Volumes/Stick", .removable, total: 16 * gb, free: 8 * gb),
            volume("/", .startup, total: 1_000 * gb, free: 300 * gb),
            volume("/Volumes/Share", .network, total: 8_000 * gb, free: 4_000 * gb),
            volume("/Volumes/Installer", .diskImage, total: 2 * gb, free: 0),
            volume("/Volumes/Backup", .external, total: 4_000 * gb, free: 1_000 * gb),
            volume("/Volumes/Gone", .external, total: 500 * gb, free: 100 * gb, responding: false),
        ]
        let picked = FreeSpaceGlance.pick(from: volumes, limit: 3)
        XCTAssertEqual(picked.map(\.path), ["/", "/Volumes/Backup", "/Volumes/Stick"])
        XCTAssertTrue(picked[0].isStartup)
        XCTAssertFalse(picked[1].isStartup)
        XCTAssertEqual(FreeSpaceGlance.pick(from: volumes, limit: 1).map(\.path), ["/"])
        XCTAssertTrue(FreeSpaceGlance.pick(from: volumes, limit: 0).isEmpty)
    }

    func testSamplesCoverEveryLevelTheGalleryShows() {
        XCTAssertEqual(FreeSpaceGlance.samples.first?.isStartup, true)
        XCTAssertEqual(Set(FreeSpaceGlance.samples.map(\.level)), [.plenty, .low])
    }

    func testTheWidgetRefreshesOnlyWhenFreeSpaceMovedEnough() {
        XCTAssertTrue(FreeSpaceGlance.shouldRefresh(lastShown: nil, now: 100 * gb))
        XCTAssertFalse(FreeSpaceGlance.shouldRefresh(lastShown: 100 * gb, now: 100 * gb + 499_999_999))
        XCTAssertTrue(FreeSpaceGlance.shouldRefresh(lastShown: 100 * gb, now: 100 * gb + 500_000_000))
        XCTAssertTrue(FreeSpaceGlance.shouldRefresh(lastShown: 100 * gb, now: 99 * gb))
    }
}
