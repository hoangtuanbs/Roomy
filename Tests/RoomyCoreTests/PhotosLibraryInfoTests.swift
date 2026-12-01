import Foundation
import XCTest
@testable import RoomyCore

/// Photos libraries in Pictures: which ones count, sizes, the originals folder, the system library guess, and that
/// the optimize setting stays unknown unless a reader is given.
final class PhotosLibraryInfoTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyPhotos-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    private func file(_ relative: String, bytes: Int = 8_000) throws {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    func testFindsLibrariesInPicturesAndIgnoresOtherFolders() throws {
        try file("Pictures/Photos Library.photoslibrary/originals/IMG_1.heic")
        try file("Pictures/Old Trip.photoslibrary/originals/IMG_2.heic")
        try file("Pictures/Lightroom Library.lrlibrary/x.db")
        try file("Pictures/holiday.jpg")

        let libs = PhotosLibraryInspector(homePath: home).libraries()
        XCTAssertEqual(Set(libs.map(\.name)), ["Photos Library", "Old Trip"])
        XCTAssertTrue(libs.allSatisfy(\.isReadable))
        XCTAssertTrue(libs.allSatisfy { $0.bytes > 0 })
        XCTAssertTrue(libs.allSatisfy { $0.originalsBytes ?? 0 > 0 })
    }

    func testSystemLibraryIsTheDefaultNamedOne() throws {
        try file("Pictures/Photos Library.photoslibrary/database/x")
        try file("Pictures/Other.photoslibrary/database/x")

        let libs = PhotosLibraryInspector(homePath: home).libraries()
        XCTAssertEqual(libs.first { $0.name == "Photos Library" }?.isSystemLibrary, true)
        XCTAssertEqual(libs.first { $0.name == "Other" }?.isSystemLibrary, false)
    }

    func testMissingOriginalsFolderIsNil() throws {
        try file("Pictures/Thumbs Only.photoslibrary/database/x")

        let lib = try XCTUnwrap(PhotosLibraryInspector(homePath: home).libraries().first)
        XCTAssertNil(lib.originalsBytes)
    }

    func testOptimizeStorageIsUnknownByDefault() throws {
        try file("Pictures/Photos Library.photoslibrary/originals/IMG_1.heic")

        let lib = try XCTUnwrap(PhotosLibraryInspector(homePath: home).libraries().first)
        XCTAssertNil(lib.optimizeStorage)
    }

    func testOptimizeStorageComesFromInjectedReader() throws {
        try file("Pictures/Photos Library.photoslibrary/originals/IMG_1.heic")

        let inspector = PhotosLibraryInspector(homePath: home) { path in
            path.hasSuffix("Photos Library.photoslibrary") ? true : nil
        }
        XCTAssertEqual(inspector.libraries().first?.optimizeStorage, true)
    }

    /// The sizes from the one walk match what a separate measure of the library and its originals gives.
    func testSizesMatchSeparateMeasuresOfTheLibraryAndItsOriginals() throws {
        try file("Pictures/Photos Library.photoslibrary/database/Photos.sqlite", bytes: 50_000)
        try file("Pictures/Photos Library.photoslibrary/originals/A/IMG_1.heic", bytes: 30_000)
        try file("Pictures/Photos Library.photoslibrary/resources/thumb.jpg", bytes: 9_000)

        let library = try XCTUnwrap(PhotosLibraryInspector(homePath: home).libraries().first)
        let path = library.path
        XCTAssertEqual(library.bytes, DiskUsage.allocatedSize(atPath: path))
        XCTAssertEqual(library.originalsBytes, DiskUsage.allocatedSize(atPath: path + "/originals"))
        XCTAssertFalse(library.isPartial)
    }

    /// A library with more entries than the cap is measured partly, and says so.
    func testAWalkThatHitsItsCapIsReportedAsPartial() throws {
        for index in 0..<10 {
            try file("Pictures/Big.photoslibrary/resources/thumb\(index).jpg", bytes: 4_000)
        }
        let library = try XCTUnwrap(PhotosLibraryInspector(homePath: home, maxEntries: 5).libraries().first)
        XCTAssertTrue(library.isPartial)
        XCTAssertLessThan(library.bytes, DiskUsage.allocatedSize(atPath: library.path))
    }

    func testEmptyPicturesFolderGivesNoLibraries() {
        XCTAssertEqual(PhotosLibraryInspector(homePath: home).libraries(), [])
    }
}
