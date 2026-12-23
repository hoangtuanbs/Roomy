import XCTest
@testable import RoomyCore

final class ScanSearchTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// /scan
    ///   Movies/            folder, 0
    ///     Holiday Café.mov  file, 900, modified 400 days ago
    ///     holiday.mov       file, 300, modified 1 day ago
    ///     notes.txt         file, 50, modified 800 days ago
    ///   Documents/         folder, 0
    ///     Report Final.pdf  file, 400, modified 2 days ago
    ///     report draft.pdf  file, 120, modified 500 days ago
    ///     Résumé.docx       file, 60, modified 900 days ago
    ///   Apps/
    ///     Tool.app          package, 700, modified 10 days ago
    ///   removed.bin         file, 5000, flagged removed
    private func tree() -> ScanTree {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 0)
        let t = { (days: Double) in Int64(self.now.addingTimeInterval(-days * self.day).timeIntervalSince1970) }
        let movies = tree.append(name: "Movies", parent: ScanTree.root, kind: .directory, size: 0, modified: 0, flags: [])
        tree.append(name: "Holiday Café.mov", parent: movies, kind: .file, size: 900, modified: t(400), flags: [])
        tree.append(name: "holiday.mov", parent: movies, kind: .file, size: 300, modified: t(1), flags: [])
        tree.append(name: "notes.txt", parent: movies, kind: .file, size: 50, modified: t(800), flags: [])
        let documents = tree.append(name: "Documents", parent: ScanTree.root, kind: .directory, size: 0, modified: 0, flags: [])
        tree.append(name: "Report Final.pdf", parent: documents, kind: .file, size: 400, modified: t(2), flags: [])
        tree.append(name: "report draft.pdf", parent: documents, kind: .file, size: 120, modified: t(500), flags: [])
        tree.append(name: "Résumé.docx", parent: documents, kind: .file, size: 60, modified: t(900), flags: [])
        let apps = tree.append(name: "Apps", parent: ScanTree.root, kind: .directory, size: 0, modified: 0, flags: [])
        tree.append(name: "Tool.app", parent: apps, kind: .package, size: 700, modified: t(10), flags: [])
        tree.append(name: "removed.bin", parent: ScanTree.root, kind: .file, size: 5000, modified: t(1), flags: [.removed])
        tree.finalize()
        return tree
    }

    private func names(_ results: ScanSearchResults, in tree: ScanTree) -> [String] {
        results.matches.map { tree.name($0) }
    }

    private func run(_ search: ScanSearch, in tree: ScanTree, limit: Int = ScanSearch.defaultLimit) throws -> ScanSearchResults {
        try search.run(on: tree, limit: limit)
    }

    // MARK: Matching

    func testNameMatchIgnoresCaseAndDiacritics() throws {
        let t = tree()
        XCTAssertEqual(names(try run(ScanSearch(text: "HOLIDAY"), in: t), in: t), ["Holiday Café.mov", "holiday.mov"])
        XCTAssertEqual(names(try run(ScanSearch(text: "cafe"), in: t), in: t), ["Holiday Café.mov"])
        XCTAssertEqual(names(try run(ScanSearch(text: "resume"), in: t), in: t), ["Résumé.docx"])
    }

    func testSubstringMatchesAnywhereInTheName() throws {
        let t = tree()
        XCTAssertEqual(names(try run(ScanSearch(text: "final"), in: t), in: t), ["Report Final.pdf"])
        XCTAssertEqual(names(try run(ScanSearch(text: "  notes  "), in: t), in: t), ["notes.txt"])
    }

    func testWildcardMatchesTheWholeName() throws {
        let t = tree()
        XCTAssertEqual(names(try run(ScanSearch(text: "*.pdf"), in: t), in: t), ["Report Final.pdf", "report draft.pdf"])
        XCTAssertEqual(names(try run(ScanSearch(text: "report*"), in: t), in: t), ["Report Final.pdf", "report draft.pdf"])
        XCTAssertEqual(names(try run(ScanSearch(text: "hol*.mov"), in: t), in: t), ["Holiday Café.mov", "holiday.mov"])
        XCTAssertEqual(names(try run(ScanSearch(text: "*day*.mov"), in: t), in: t), ["Holiday Café.mov", "holiday.mov"])
        // The pattern must cover the whole name: "*.mo" does not match "holiday.mov".
        XCTAssertEqual(names(try run(ScanSearch(text: "*.mo"), in: t), in: t), [])
        XCTAssertEqual(names(try run(ScanSearch(text: "*.txt"), in: t), in: t), ["notes.txt"])
    }

    func testWildcardHelperBacktracks() {
        let match = { (p: String, n: String) in ScanSearch.wildcardMatch(Array(p), Array(n)) }
        XCTAssertTrue(match("a*b*c", "aXXbYYc"))
        XCTAssertTrue(match("*", ""))
        XCTAssertTrue(match("a**", "a"))
        XCTAssertFalse(match("a*b", "aXXbc"))
        XCTAssertFalse(match("", "a"))
        XCTAssertTrue(match("", ""))
    }

    func testKindAloneFindsEveryItemOfThatKind() throws {
        let t = tree()
        let everything = try run(ScanSearch(kind: .video), in: t)
        XCTAssertEqual(Set(names(everything, in: t)), ["Holiday Café.mov", "holiday.mov"])
    }

    func testRemovedItemsAreNeverMatched() throws {
        let t = tree()
        let results = try run(ScanSearch(text: "removed"), in: t)
        XCTAssertEqual(results.total, 0)
        XCTAssertTrue(results.matches.isEmpty)
    }

    func testRootIsNeverMatched() throws {
        let t = tree()
        let results = try run(ScanSearch(text: "scan", includeFolders: true), in: t)
        XCTAssertFalse(results.matches.contains(ScanTree.root))
    }

    // MARK: Filters

    func testFoldersAreMatchedOnlyWhenAskedFor() throws {
        let t = tree()
        XCTAssertEqual(try run(ScanSearch(text: "movies"), in: t).total, 0)
        let withFolders = try run(ScanSearch(text: "movies", includeFolders: true), in: t)
        XCTAssertEqual(names(withFolders, in: t), ["Movies"])
    }

    func testKindFilterUsesFileCategory() throws {
        let t = tree()
        XCTAssertEqual(names(try run(ScanSearch(kind: .document), in: t), in: t),
                       ["Report Final.pdf", "report draft.pdf", "Résumé.docx", "notes.txt"])
        XCTAssertEqual(names(try run(ScanSearch(kind: .application), in: t), in: t), ["Tool.app"])
        XCTAssertEqual(try run(ScanSearch(kind: .archive), in: t).total, 0)
    }

    func testMinimumSizeIsInclusive() throws {
        let t = tree()
        let results = try run(ScanSearch(minimumSize: 300), in: t)
        XCTAssertEqual(names(results, in: t), ["Holiday Café.mov", "Tool.app", "Report Final.pdf", "holiday.mov"])
    }

    func testModifiedBeforeFindsItemsNotTouchedForAWhile() throws {
        let t = tree()
        let cutoff = now.addingTimeInterval(-365 * day)
        let results = try run(ScanSearch(modifiedBefore: cutoff), in: t)
        XCTAssertEqual(Set(names(results, in: t)), ["Holiday Café.mov", "notes.txt", "report draft.pdf", "Résumé.docx"])
    }

    func testFiltersCombine() throws {
        let t = tree()
        let cutoff = now.addingTimeInterval(-365 * day)
        let search = ScanSearch(text: "report", kind: .document, minimumSize: 100, modifiedBefore: cutoff)
        XCTAssertEqual(names(try run(search, in: t), in: t), ["report draft.pdf"])
    }

    // MARK: Ordering, cap and totals

    func testResultsAreSortedLargestFirst() throws {
        let t = tree()
        let results = try run(ScanSearch(text: "o"), in: t)
        let sizes = results.matches.map { t.size($0) }
        XCTAssertEqual(sizes, sizes.sorted(by: >))
    }

    func testCapKeepsTheLargestAndCountsEverything() throws {
        let tree = ScanTree(rootPath: "/big", size: 0, modified: 0)
        for i in 0..<1_000 {
            tree.append(name: "item \(i).dat", parent: ScanTree.root, kind: .file, size: Int64((i * 37) % 1_000),
                        modified: 0, flags: [])
        }
        tree.finalize()

        let results = try run(ScanSearch(text: "item"), in: tree, limit: 10)
        XCTAssertEqual(results.total, 1_000)
        XCTAssertEqual(results.matches.count, 10)
        XCTAssertTrue(results.isTruncated)
        // The ten largest sizes are 999 down to 990, in that order.
        XCTAssertEqual(results.matches.map { tree.size($0) }, Array((990...999).reversed()).map { Int64($0) })
    }

    func testTrimmingDuringTheScanKeepsTheSameAnswer() throws {
        // More matches than the buffer holds before trimming, so the buffer is trimmed several times over.
        let tree = ScanTree(rootPath: "/many", size: 0, modified: 0)
        for i in 0..<20_000 {
            tree.append(name: "f\(i)", parent: ScanTree.root, kind: .file, size: Int64((i * 7919) % 20_011),
                        modified: 0, flags: [])
        }
        tree.finalize()
        let results = try run(ScanSearch(text: "f"), in: tree, limit: 50)
        let all = (1..<tree.count).map { ScanTree.Index($0) }.sorted {
            tree.size($0) != tree.size($1) ? tree.size($0) > tree.size($1) : $0 < $1
        }
        XCTAssertEqual(results.total, 20_000)
        XCTAssertEqual(results.matches, Array(all.prefix(50)))
    }

    func testTotalIsNotTruncatedWhenEverythingFits() throws {
        let t = tree()
        let results = try run(ScanSearch(text: "report"), in: t)
        XCTAssertEqual(results.total, 2)
        XCTAssertFalse(results.isTruncated)
    }

    // MARK: Edge cases

    func testEmptyTreeHasNoMatches() throws {
        let empty = ScanTree(rootPath: "/empty", size: 0, modified: 0)
        empty.finalize()
        let results = try run(ScanSearch(text: "anything", includeFolders: true), in: empty)
        XCTAssertEqual(results, ScanSearchResults(matches: [], total: 0))
        XCTAssertEqual(try run(ScanSearch(kind: .video), in: empty).total, 0)
    }

    func testInactiveSearchIsDetectedFromItsFilters() {
        XCTAssertFalse(ScanSearch().isActive)
        XCTAssertFalse(ScanSearch(text: "   ", includeFolders: true).isActive)
        XCTAssertTrue(ScanSearch(text: "a").isActive)
        XCTAssertTrue(ScanSearch(kind: .image).isActive)
        XCTAssertTrue(ScanSearch(minimumSize: 1).isActive)
        XCTAssertTrue(ScanSearch(modifiedBefore: now).isActive)
    }

    func testSnapshotIsUnaffectedByLaterChangesToTheTree() throws {
        let t = tree()
        let snapshot = t.searchSnapshot()
        t.append(name: "late.mov", parent: ScanTree.root, kind: .file, size: 10, modified: 0, flags: [])
        let results = try ScanSearch(text: "late").run(on: snapshot)
        XCTAssertEqual(results.total, 0)
    }

    func testCancelledSearchThrows() async {
        let snapshot = tree().searchSnapshot()
        let task = Task.detached {
            // Cancel this very task before the search starts, so the outcome does not depend on timing.
            withUnsafeCurrentTask { $0?.cancel() }
            return try ScanSearch(text: "a").run(on: snapshot)
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled search should throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

}
