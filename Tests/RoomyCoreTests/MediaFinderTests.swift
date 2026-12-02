import Foundation
import XCTest
@testable import RoomyCore

/// Big videos: which files count, the languages of screen recording names, library bundles that are never
/// returned, what may go to the Trash, and which screen recordings are checked by default. Everything happens in a
/// temporary home folder, with dates and size limits set by the test.
final class MediaFinderTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyMedia-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    /// Small limits so small fake files qualify.
    private var thresholds: BigVideoFinder.Thresholds {
        var t = BigVideoFinder.Thresholds()
        t.screenRecordingBytes = 1_000
        t.exportBytes = 1_000
        t.tvBytes = 1_000
        t.podcastBytes = 1_000
        return t
    }

    private func finder() -> BigVideoFinder {
        BigVideoFinder(homePath: home, now: now, thresholds: thresholds)
    }

    @discardableResult
    private func file(_ relative: String, bytes: Int = 8_000, daysOld: Double = 0) throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-daysOld * 86_400)], ofItemAtPath: path)
        return path
    }

    private func group(_ kind: VideoGroupKind, in groups: [VideoGroup]) -> VideoGroup? {
        groups.first { $0.kind == kind }
    }

    func testScreenRecordingsAreFoundInEveryLanguage() throws {
        let names = ["Screen Recording 2026-01-02 at 10.00.00.mov", "Bildschirmaufnahme 2026.mov",
                     "Enregistrement de l’écran 2026.mov", "Grabación de pantalla 2026.mp4",
                     "Ghi màn hình 2026.mov", "画面収録 2026.mov", "录屏 2026.mov", "Screen Recording copy.mov"]
        for name in names {
            try file("Desktop/" + name)
        }
        try file("Desktop/Holiday.mov")
        try file("Desktop/Screen Recording notes.txt")

        let found = try XCTUnwrap(group(.screenRecordings, in: finder().find()))
        XCTAssertEqual(Set(found.items.map(\.name)), Set(names))
        XCTAssertTrue(found.canTrash)
    }

    func testScreenRecordingsOnlyTwoLevelsDeepInTheListedFolders() throws {
        try file("Documents/Projects/Screen Recording a.mov")
        try file("Documents/Projects/Deeper/Screen Recording b.mov")
        try file("Pictures/Screen Recording c.mov")

        let names = Set(finder().screenRecordings().map(\.name))
        XCTAssertEqual(names, ["Screen Recording a.mov"])
    }

    func testOnlyOldScreenRecordingsArePreselected() throws {
        try file("Desktop/Screen Recording 2025-01-01 at 10.00.00.mov", daysOld: 45)
        try file("Desktop/Screen Recording 2025-06-01 at 10.00.00.mov", daysOld: 3)

        let items = finder().screenRecordings()
        XCTAssertEqual(items.first { $0.name == "Screen Recording 2025-01-01 at 10.00.00.mov" }?.isPreselected, true)
        XCTAssertEqual(items.first { $0.name == "Screen Recording 2025-06-01 at 10.00.00.mov" }?.isPreselected, false)
    }

    /// A name that only starts like a recording is listed, but never checked by default.
    func testLooseNamesAreListedButNotPreselected() throws {
        try file("Desktop/Screen Recording notes.mov", daysOld: 200)
        try file("Desktop/Screenshot 2025-01-01 at 10.00.00.mov", daysOld: 200)

        let items = finder().screenRecordings()
        XCTAssertEqual(Set(items.map(\.name)), ["Screen Recording notes.mov"])
        XCTAssertTrue(items.allSatisfy { !$0.isPreselected }, "Loose names must not be ticked")
    }

    /// Japanese and Chinese names have no "at", only the date after the prefix.
    func testMacOSNamesWithoutAtAreRecognised() {
        XCTAssertTrue(BigVideoFinder.isMacOSRecordingName("画面収録 2025-01-01 10.00.00.mov"))
        XCTAssertTrue(BigVideoFinder.isMacOSRecordingName("Bildschirmaufnahme 2025-01-01 um 10.00.00.mov"))
        XCTAssertTrue(BigVideoFinder.isMacOSRecordingName("Enregistrement de l’écran 2025-01-01 à 10.00.00.mov"))
        XCTAssertFalse(BigVideoFinder.isMacOSRecordingName("Screenshot 2025-01-01 at 10.00.00.mov"))
        XCTAssertFalse(BigVideoFinder.isMacOSRecordingName("Screen Recording.mov"))
    }

    func testExportsNeedToBeOldAndLargeAndExcludeScreenRecordings() throws {
        try file("Movies/Wedding export.mp4", daysOld: 200)
        try file("Movies/Fresh export.mov", daysOld: 5)
        try file("Movies/Screen Recording old.mov", daysOld: 200)

        let exports = finder().exports()
        XCTAssertEqual(exports.map(\.name), ["Wedding export.mp4"])
        XCTAssertEqual(exports.first?.isPreselected, false)
    }

    func testNothingInsideALibraryBundleIsReturned() throws {
        try file("Movies/iMovie Library.imovielibrary/Old Projects/Screen Recording x.mov", daysOld: 200)
        try file("Movies/iMovie Library.imovielibrary/Events/export.mov", daysOld: 200)
        try file("Movies/Final Cut.fcpbundle/Render/export.mov", daysOld: 200)
        try file("Movies/TV/TV Library.tvlibrary/Media/export.mov", daysOld: 200)
        try file("Pictures/Photos Library.photoslibrary/originals/Screen Recording p.mov")
        try file("Desktop/Screen Recording.photoslibrary/Screen Recording q.mov")
        try file("Movies/Screen Recording.imovielibrary/Screen Recording r.mov")

        let all = finder().find().flatMap(\.items)
        XCTAssertTrue(all.isEmpty, "Unexpected: \(all.map(\.path))")
        for item in all {
            XCTAssertFalse(BigVideoFinder.isInsideLibraryBundle(item.path))
        }
    }

    /// A Photos library renamed to a plain folder is recognised by its database and originals, and not walked.
    func testRenamedPhotosLibrariesAreNotWalked() throws {
        try file("Movies/Old Photos/database/Photos.sqlite", bytes: 10)
        try file("Movies/Old Photos/originals/Screen Recording 2025-01-01 at 10.00.00.mov", daysOld: 200)
        try file("Movies/Plain folder/Wedding export.mp4", daysOld: 200)

        XCTAssertTrue(SafetyPolicy.isPhotosLibraryFolder(home + "/Movies/Old Photos"))
        XCTAssertFalse(SafetyPolicy.isPhotosLibraryFolder(home + "/Movies/Plain folder"))
        let exports = finder().exports().map(\.name)
        XCTAssertEqual(exports, ["Wedding export.mp4"])
    }

    func testTVDownloadsAreLookOnly() throws {
        try file("Movies/TV/Media.localized/Movies/Film.m4v")
        try file("Movies/TV/Media.localized/TV Shows/Show/Episode.m4v")

        let found = try XCTUnwrap(group(.tvDownloads, in: finder().find()))
        XCTAssertEqual(found.items.count, 2)
        XCTAssertFalse(found.canTrash)
        XCTAssertFalse(found.kind.canTrash)
        XCTAssertNotNil(found.kind.note)
        XCTAssertTrue(found.items.allSatisfy { !$0.isPreselected })
    }

    func testPodcastCacheEpisodesAreFoundAndTrashable() throws {
        let cache = "Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Cache"
        try file(cache + "/episode-1.mp3", daysOld: 400)
        try file(cache + "/Show/episode-2.m4a")
        try file(cache + "/notes.txt")

        let found = try XCTUnwrap(group(.podcastDownloads, in: finder().find()))
        XCTAssertEqual(Set(found.items.map(\.name)), ["episode-1.mp3", "episode-2.m4a"])
        XCTAssertTrue(found.canTrash)
        XCTAssertTrue(found.items.allSatisfy { !$0.isPreselected })
    }

    func testGroupsAreOmittedWhenEmptyAndLargestFirst() throws {
        try file("Desktop/Screen Recording small.mov", bytes: 2_000)
        try file("Desktop/Screen Recording big.mov", bytes: 9_000)

        let groups = finder().find()
        XCTAssertEqual(groups.map(\.kind), [.screenRecordings])
        XCTAssertEqual(groups.first?.items.map(\.name), ["Screen Recording big.mov", "Screen Recording small.mov"])
        XCTAssertEqual(groups.first?.totalBytes, groups.first?.items.reduce(0) { $0 + $1.bytes })
    }
}
