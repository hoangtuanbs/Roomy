import XCTest
@testable import RoomyCore

/// ScanDiff on hand-made records, and on two real scans of a temporary folder.
final class ScanDiffTests: XCTestCase {
    private let mb: Int64 = 1_000_000
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ sizes: [String: Int64], date: Date? = nil) -> FolderSizes {
        FolderSizes(rootPath: "/scan", date: date ?? now, sizes: sizes)
    }

    // MARK: Synthetic records

    func testDeltasAreNewMinusOldForFoldersInBothRecords() {
        let old = record(["/scan": 1000 * mb, "/scan/A": 200 * mb, "/scan/B": 300 * mb])
        let new = record(["/scan": 1100 * mb, "/scan/A": 260 * mb, "/scan/B": 240 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertEqual(diff.totalDelta, 100 * mb)
        XCTAssertEqual(diff.changes.first { $0.path == "/scan/A" }?.delta, 60 * mb)
        XCTAssertEqual(diff.changes.first { $0.path == "/scan/B" }?.delta, -60 * mb)
        // The root grew by 100 MB, and A explains 60 of it: below 80%, so the root stays in the list.
        XCTAssertEqual(diff.grew(limit: 10).map(\.path), ["/scan", "/scan/A"])
        XCTAssertEqual(diff.shrank(limit: 10).map(\.path), ["/scan/B"])
    }

    func testFolderMissingFromOneSideCountsZeroWhenItsParentIsThere() {
        let old = record(["/scan": 100 * mb, "/scan/Kept": 50 * mb])
        let new = record(["/scan": 160 * mb, "/scan/Kept": 50 * mb, "/scan/New": 60 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        let added = diff.changes.first { $0.path == "/scan/New" }
        XCTAssertEqual(added?.oldBytes, 0)
        XCTAssertEqual(added?.newBytes, 60 * mb)
    }

    func testFolderWhoseParentIsMissingIsSkipped() {
        let old = record(["/scan": 100 * mb])
        let new = record(["/scan": 160 * mb, "/scan/Hidden/Deep": 60 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertNil(diff.changes.first { $0.path == "/scan/Hidden/Deep" })
        XCTAssertNil(diff.changes.first { $0.path == "/scan/Hidden" })
    }

    func testChangesBelowTheThresholdAreNotReported() {
        let old = record(["/scan": 5_000 * mb, "/scan/Small": 100 * mb, "/scan/Big": 100 * mb])
        let new = record(["/scan": 5_030 * mb, "/scan/Small": 105 * mb, "/scan/Big": 200 * mb])

        // The root is 5 GB, so 1% (50 MB) is the threshold: Small (5 MB) is left out, Big (100 MB) is reported.
        let diff = ScanDiff(old: old, new: new)

        XCTAssertEqual(diff.threshold, 50_300_000)
        XCTAssertEqual(diff.grew(limit: 10).map(\.path), ["/scan/Big"])
        XCTAssertTrue(diff.shrank(limit: 10).isEmpty)
    }

    func testMostSpecificChangeIsReportedInsteadOfItsParent() {
        let old = record(["/scan": 0, "/scan/Downloads": 500 * mb, "/scan/Downloads/Movies": 400 * mb, "/scan/Music": 0])
        // Movies explains 380 of Downloads' 400 MB growth (95%), so Downloads is dropped from the list.
        let new = record(["/scan": 400 * mb, "/scan/Downloads": 900 * mb, "/scan/Downloads/Movies": 780 * mb, "/scan/Music": 20 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertEqual(diff.grew(limit: 10).map(\.path), ["/scan/Downloads/Movies", "/scan/Music"])
    }

    func testParentIsKeptWhenNoSingleChildExplainsMostOfIt() {
        let old = record(["/scan": 0, "/scan/Downloads": 100 * mb, "/scan/Downloads/A": 0, "/scan/Downloads/B": 0])
        let new = record(["/scan": 0, "/scan/Downloads": 200 * mb, "/scan/Downloads/A": 50 * mb, "/scan/Downloads/B": 50 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertEqual(diff.grew(limit: 10).map(\.path), ["/scan/Downloads", "/scan/Downloads/A", "/scan/Downloads/B"])
    }

    func testLimitAndOrderBiggestFirst() {
        let old = record(["/scan": 0, "/scan/A": 0, "/scan/B": 0, "/scan/C": 0])
        let new = record(["/scan": 0, "/scan/A": 30 * mb, "/scan/B": 90 * mb, "/scan/C": 60 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertEqual(diff.grew(limit: 2).map(\.path), ["/scan/B", "/scan/C"])
        XCTAssertEqual(diff.grew(limit: 0), [])
    }

    func testChildrenOfAFolderAreItsDirectSubfoldersBiggestChangeFirst() {
        let old = record(["/scan": 0, "/scan/A": 0, "/scan/A/x": 0, "/scan/A/x/deep": 0, "/scan/A/y": 0])
        let new = record(["/scan": 60 * mb, "/scan/A": 60 * mb, "/scan/A/x": 20 * mb, "/scan/A/x/deep": 20 * mb, "/scan/A/y": 40 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertEqual(diff.children(of: "/scan/A").map(\.path), ["/scan/A/y", "/scan/A/x"])
        XCTAssertEqual(diff.children(of: "/scan").map(\.path), ["/scan/A"])
    }

    func testMissingRootMeansNoTotalChange() {
        let old = record(["/scan/A": 10 * mb])
        let new = record(["/scan/A": 20 * mb])

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertEqual(diff.totalDelta, 0)
    }

    // MARK: Two real scans

    func testDiffOfTwoRealScansMatchesTheScanSizes() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyDiffTests-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: base) }
        let root = DiskScanner.standardize(base)
        try fm.createDirectory(atPath: root + "/sub/inner", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/other", withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2_000_000).write(to: URL(fileURLWithPath: root + "/sub/inner/a.bin"))
        try Data(repeating: 2, count: 1_000_000).write(to: URL(fileURLWithPath: root + "/other/b.bin"))

        let first = try await DiskScanner(options: ScanOptions()).scan(root: root)

        // Grow one folder, shrink another and add a new one.
        try Data(repeating: 3, count: 6_000_000).write(to: URL(fileURLWithPath: root + "/sub/grow.bin"))
        try fm.removeItem(atPath: root + "/other/b.bin")
        try fm.createDirectory(atPath: root + "/fresh", withIntermediateDirectories: true)
        try Data(repeating: 4, count: 3_000_000).write(to: URL(fileURLWithPath: root + "/fresh/c.bin"))

        let second = try await DiskScanner(options: ScanOptions()).scan(root: root)

        let before = FolderSizes(tree: first, maxDepth: 10, minimumBytes: 0)
        let after = FolderSizes(tree: second, maxDepth: 10, minimumBytes: 0)
        let diff = ScanDiff(old: before, new: after, minimumChange: 1, minimumShare: 0)

        XCTAssertEqual(diff.changes.count, Set(before.sizes.keys).union(after.sizes.keys).count)
        for change in diff.changes {
            let oldNode = first.index(ofPath: change.path)
            let newNode = second.index(ofPath: change.path)
            let expectedOld = oldNode.map { first.size($0) } ?? 0
            let expectedNew = newNode.map { second.size($0) } ?? 0
            XCTAssertEqual(change.oldBytes, expectedOld, change.path)
            XCTAssertEqual(change.newBytes, expectedNew, change.path)
            XCTAssertEqual(change.delta, expectedNew - expectedOld, change.path)
        }

        XCTAssertEqual(diff.totalDelta, second.size(ScanTree.root) - first.size(ScanTree.root))
        let grown = try XCTUnwrap(diff.changes.first { $0.path == root + "/sub" })
        XCTAssertGreaterThanOrEqual(grown.delta, 6_000_000)
        XCTAssertEqual(diff.grew(limit: 10).first { $0.path == root + "/fresh" }?.delta, second.size(second.index(ofPath: root + "/fresh")!))
        XCTAssertLessThan(diff.changes.first { $0.path == root + "/other" }?.delta ?? 0, 0)
    }

    // MARK: Folders too small to be recorded

    func testAFolderThatWasTooSmallBeforeOnlyCountsAsAtLeastItsBound() {
        // Small was 45 MB (under the 50 MB minimum) and is 55 MB now: the change is at least 5 MB, below the floor.
        let old = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 1000 * mb], minimumBytes: 50 * mb)
        let new = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 1010 * mb, "/scan/Small": 55 * mb],
                              minimumBytes: 50 * mb)

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertNil(diff.grew(limit: 10).first { $0.path == "/scan/Small" }, "+55 MB was never a real change")
        XCTAssertEqual(diff.changes.first { $0.path == "/scan/Small" }?.delta, 5 * mb, "The bound is 55 MB less the 50 MB minimum")
    }

    func testAFolderThatGrewPastTheMinimumIsReportedAsAtLeastTheBound() {
        // Big was under 50 MB and is 120 MB now: at least 70 MB of growth, which is reported as an estimate.
        let old = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 1000 * mb], minimumBytes: 50 * mb)
        let new = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 1120 * mb, "/scan/Big": 120 * mb],
                              minimumBytes: 50 * mb)

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        let big = diff.grew(limit: 10).first { $0.path == "/scan/Big" }
        XCTAssertEqual(big?.delta, 70 * mb)
        XCTAssertEqual(big?.isEstimate, true)
        XCTAssertEqual(diff.changes.first { $0.path == "/scan" }?.isEstimate, false, "Exact folders are not estimates")
    }

    func testAFolderThatShrankBelowTheMinimumIsReportedAsAtLeastTheBound() {
        let old = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 1000 * mb, "/scan/Gone": 200 * mb],
                              minimumBytes: 50 * mb)
        let new = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 800 * mb], minimumBytes: 50 * mb)

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        let gone = diff.shrank(limit: 10).first { $0.path == "/scan/Gone" }
        XCTAssertEqual(gone?.delta, -150 * mb, "At least 150 MB went away: it was 200 MB and is under 50 MB now")
        XCTAssertEqual(gone?.isEstimate, true)
    }

    func testABoundWhoseDirectionIsNotCertainIsNotReported() {
        // Small was under 50 MB and is 30 MB now: it may have grown or shrunk, so no change is claimed.
        let old = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 1000 * mb], minimumBytes: 50 * mb)
        let new = FolderSizes(rootPath: "/scan", date: now, sizes: ["/scan": 1030 * mb, "/scan/Small": 30 * mb],
                              minimumBytes: 50 * mb)

        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)

        XCTAssertNil(diff.changes.first { $0.path == "/scan/Small" })
    }

    func testRecordsFromBeforeTheMinimumWasStoredUseTheDefault() throws {
        let json = #"{"rootPath":"/scan","date":0,"volumeID":"","sizes":{"/scan":1}}"#
        let record = try JSONDecoder().decode(FolderSizes.self, from: Data(json.utf8))
        XCTAssertEqual(record.minimumBytes, FolderSizes.defaultMinimumBytes)
    }
}
