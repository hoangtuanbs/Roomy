import XCTest
@testable import RoomyCore

/// The "What's new" choice: which version's notes show after an update, numeric version order, and the newest
/// notes as the fallback.
final class ReleaseNotesTests: XCTestCase {
    func testFreshInstallShowsNothing() {
        XCTAssertNil(ReleaseNotes.toShow(current: "0.2.0", lastSeen: nil))
    }

    func testSameVersionShowsNothing() {
        XCTAssertNil(ReleaseNotes.toShow(current: "0.2.0", lastSeen: "0.2.0"))
    }

    func testUpdateShowsTheEntryForTheCurrentVersion() {
        let entry = ReleaseNotes.toShow(current: "0.2.0", lastSeen: "0.1.2")
        XCTAssertEqual(entry?.version, "0.2.0")
        XCTAssertEqual(entry, ReleaseNotes.entry(for: "0.2.0"))
    }

    func testNoNewerEntryThanCurrentShowsNothing() {
        // 0.2.0 is the newest entry, so a launch at 0.1.3 (from 0.1.2) has no notes to show.
        XCTAssertNil(ReleaseNotes.toShow(current: "0.1.3", lastSeen: "0.1.2"))
    }

    func testDowngradeShowsNothing() {
        XCTAssertNil(ReleaseNotes.toShow(current: "0.1.0", lastSeen: "0.2.0"))
    }

    func testVersionAfterTheNewestEntryShowsTheNewestEntry() {
        XCTAssertEqual(ReleaseNotes.toShow(current: "0.2.1", lastSeen: "0.1.2")?.version, "0.2.0")
    }

    func testInferredLastSeenForEarlierInstalls() {
        XCTAssertEqual(ReleaseNotes.inferredLastSeen(hasEarlierSettings: true), "0.1.0")
        XCTAssertNil(ReleaseNotes.inferredLastSeen(hasEarlierSettings: false))
        // An upgrade from 0.1.x with the inferred version gets the notes.
        XCTAssertEqual(ReleaseNotes.toShow(current: "0.2.0", lastSeen: ReleaseNotes.inferredLastSeen(hasEarlierSettings: true))?.version, "0.2.0")
    }

    func testVersionsCompareByNumberNotText() {
        let entries = [
            ReleaseNotes.Entry(version: "0.9.0", highlights: []),
            ReleaseNotes.Entry(version: "0.10.0", highlights: []),
        ]
        XCTAssertEqual(ReleaseNotes.compare("0.10.0", "0.9.0"), .orderedDescending)
        XCTAssertEqual(ReleaseNotes.compare("0.9", "0.9.0"), .orderedSame)
        XCTAssertEqual(ReleaseNotes.compare("1.0", "1.0.1"), .orderedAscending)
        XCTAssertEqual(ReleaseNotes.compare("1.2.3", "1.10"), .orderedAscending)
        XCTAssertEqual(entries.map(\.version).max { ReleaseNotes.compare($0, $1) == .orderedAscending }, "0.10.0")
    }

    func testAnOlderLastSeenStillShowsTheCurrentEntry() {
        // A jump over several versions shows the current one, not the ones in between.
        XCTAssertEqual(ReleaseNotes.toShow(current: "0.2.0", lastSeen: "0.0.1")?.version, "0.2.0")
    }

    func testEntryLookupMatchesVersionsByNumber() {
        XCTAssertEqual(ReleaseNotes.entry(for: "0.2"), ReleaseNotes.entry(for: "0.2.0"))
        XCTAssertNil(ReleaseNotes.entry(for: "0.1.2"))
    }

    func testNewestIsTheHighestVersion() {
        XCTAssertEqual(ReleaseNotes.newest?.version, "0.2.0")
    }

    func testEveryEntryHasHighlightsWithSymbols() {
        for entry in ReleaseNotes.entries {
            XCTAssertFalse(entry.highlights.isEmpty, "\(entry.version) has no highlights")
            XCTAssertLessThanOrEqual(entry.highlights.count, 7, "\(entry.version) has too many highlights")
            for highlight in entry.highlights {
                XCTAssertFalse(highlight.symbol.isEmpty)
                XCTAssertFalse(highlight.title.isEmpty)
                XCTAssertFalse(highlight.detail.isEmpty)
            }
        }
    }
}
