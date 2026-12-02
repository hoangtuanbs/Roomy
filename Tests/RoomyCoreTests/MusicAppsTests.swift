import Foundation
import XCTest
@testable import RoomyCore

/// Sound libraries: measured from injectable folders, installed apps detected in an injectable Applications folder,
/// the entry cap, and that sound libraries are never trashable.
final class MusicAppsTests: XCTestCase {
    private var base = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("RoomySound-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        base = DiskScanner.standardize(root.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: base)
    }

    private func file(_ relative: String, bytes: Int = 8_000) throws {
        let path = base + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    private func inspector(maxEntries: Int = 200_000) -> SoundLibraryInspector {
        SoundLibraryInspector(
            locations: [
                .garageBand: [base + "/GarageBand"],
                .logic: [base + "/Logic", base + "/Loops"],
                .mainStage: [base + "/MainStage-missing"],
            ],
            applicationsFolder: base + "/Applications",
            maxEntries: maxEntries
        )
    }

    func testMeasuresOnlyLocationsThatExist() throws {
        try file("GarageBand/Piano.band/a.aif")
        try file("GarageBand/Drums.band/b.aif")
        try file("Loops/loop.caf")

        let libs = inspector().libraries()
        XCTAssertEqual(Set(libs.map(\.app)), [.garageBand, .logic])
        let garage = try XCTUnwrap(libs.first { $0.app == .garageBand })
        XCTAssertEqual(garage.paths, [base + "/GarageBand"])
        XCTAssertGreaterThanOrEqual(garage.bytes, 8_000 * 2)
        XCTAssertFalse(garage.isPartial)
        let logic = try XCTUnwrap(libs.first { $0.app == .logic })
        XCTAssertEqual(logic.paths, [base + "/Loops"])
    }

    func testLargestLibraryFirst() throws {
        try file("GarageBand/one.aif", bytes: 8_000)
        try file("Logic/big.aif", bytes: 40_000)
        try file("Logic/more.aif", bytes: 40_000)

        let libs = inspector().libraries()
        XCTAssertEqual(libs.map(\.app), [.logic, .garageBand])
    }

    func testInstalledAppsAreDetected() throws {
        try file("GarageBand/x.aif")
        try file("Applications/GarageBand.app/Contents/Info.plist")
        try file("Logic/x.aif")
        try file("Applications/Logic Pro X.app/Contents/Info.plist")

        let libs = inspector().libraries()
        XCTAssertEqual(libs.first { $0.app == .garageBand }?.installedApp, true)
        XCTAssertEqual(libs.first { $0.app == .logic }?.installedApp, true)
    }

    func testNotInstalledWhenAppIsMissing() throws {
        try file("GarageBand/x.aif")

        XCTAssertEqual(inspector().libraries().first?.installedApp, false)
    }

    func testWalkStopsAtEntryCapAndSaysSo() throws {
        for i in 0..<20 {
            try file("GarageBand/item\(i).aif", bytes: 100)
        }

        let garage = try XCTUnwrap(inspector(maxEntries: 5).libraries().first { $0.app == .garageBand })
        XCTAssertTrue(garage.isPartial)
    }

    func testSoundLibrariesAreNeverTrashable() throws {
        try file("GarageBand/x.aif")

        let garage = try XCTUnwrap(inspector().libraries().first)
        XCTAssertFalse(garage.canTrash)
        XCTAssertFalse(garage.app.applicationBundles.isEmpty)
    }

    func testNothingWhenNoLocationExists() {
        XCTAssertEqual(inspector().libraries(), [])
    }
}
