import Foundation
import XCTest
@testable import RoomyCore

/// Counts reads, in the order the scanner makes them.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

/// Scans of a folder whose reads may not answer in time (network shares). A fake reader stands in for the share.
final class ScannerTimeLimitTests: XCTestCase {
    private var root = ""
    private let fm = FileManager.default
    private var release = DispatchSemaphore(value: 0)
    /// Fresh for each test, so a read stuck in one test does not block scans in another.
    private let stuckReads = StuckReads()

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyLimit-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        root = DiskScanner.standardize(base.path)
        release = DispatchSemaphore(value: 0)
        for name in ["a", "b", "c", "d", "e"] {
            try fm.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 20_000).write(to: URL(fileURLWithPath: root + "/" + name + "/file.bin"))
        }
    }

    override func tearDownWithError() throws {
        // Lets every stalled read finish, so no thread is left waiting.
        release.signal()
        try? fm.removeItem(atPath: root)
    }

    /// Reads from the disk, except that the folders in `stalled` (or every folder but the root, when `allStall`)
    /// block until the test ends. `rootStalls` makes the look at the root itself block too.
    private func reader(stalled: Set<String> = [], allStall: Bool = false, rootStalls: Bool = false) -> FolderReader {
        let release = self.release
        let root = self.root
        return FolderReader(timeout: 60, stalls: StallGuard(), read: { path, clones in
            if path != root && (allStall || stalled.contains(path)) {
                release.wait()
                release.signal()
            }
            return DirectoryReader.list(path: path, clones: clones)
        }, probe: { path in
            if rootStalls {
                release.wait()
                release.signal()
            }
            return RootProbe.read(path: path)
        })
    }

    private func options(_ reader: FolderReader, timeoutsBeforeStop: Int = 3, concurrency: Int = 4) -> ScanOptions {
        ScanOptions(maxConcurrentReads: concurrency, reader: reader, responseLimit: .always,
                    folderTimeout: 0.6, timeoutsBeforeStop: timeoutsBeforeStop, stuckReads: stuckReads)
    }

    private func node(_ tree: ScanTree, _ name: String) throws -> ScanTree.Index {
        try XCTUnwrap(tree.index(ofPath: root + "/" + name), name)
    }

    func testAFolderThatDoesNotAnswerIsMarkedAndTheRestIsScanned() async throws {
        let start = Date()
        let tree = try await DiskScanner(options: options(reader(stalled: [root + "/b"]))).scan(root: root)

        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "The stalled folder did not hold the scan up")
        XCTAssertEqual(tree.completion, .complete, "One folder is not enough to stop the scan")
        XCTAssertFalse(tree.isComplete, "A folder that did not answer makes the scan partial")
        let stalled = try node(tree, "b")
        XCTAssertTrue(tree.isUnanswered(stalled))
        XCTAssertEqual(tree.size(stalled), 0)
        XCTAssertEqual(tree.children(stalled).count, 0)
        for name in ["a", "c", "d", "e"] {
            let i = try node(tree, name)
            XCTAssertFalse(tree.isUnanswered(i), name)
            XCTAssertGreaterThan(tree.size(i), 0, name)
        }
        XCTAssertEqual(tree.unansweredFolders, [stalled])
    }

    func testTheScanStopsAfterConsecutiveFoldersDoNotAnswer() async throws {
        // One read at a time, so the folders are reached in order and every one of them stalls.
        let tree = try await DiskScanner(options: options(reader(allStall: true), timeoutsBeforeStop: 3, concurrency: 1))
            .scan(root: root)

        XCTAssertEqual(tree.completion, .volumeNotResponding)
        XCTAssertEqual(tree.unansweredFolders.count, 3, "Stops at the third folder in a row that did not answer")
        XCTAssertEqual(tree.fileCount(ScanTree.root), 0, "Nothing that did not answer is counted")
    }

    func testAVolumeAnswersAgainOnceItsStuckReadReturns() async throws {
        let tree = try await DiskScanner(options: options(reader(stalled: [root + "/c"]), concurrency: 1))
            .scan(root: root)
        XCTAssertTrue(tree.isUnanswered(try node(tree, "c")))
        XCTAssertEqual(stuckReads.count(VolumeInfo.mountKey(forPath: root)), 1, "The stalled read is still running")

        // Once the stuck read returns, the volume answers again and a new scan is complete.
        release.signal()
        let key = VolumeInfo.mountKey(forPath: root)
        let end = Date().addingTimeInterval(5)
        while stuckReads.count(key) > 0 && Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        let again = try await DiskScanner(options: options(reader())).scan(root: root)
        XCTAssertEqual(again.completion, .complete)
        XCTAssertTrue(again.unansweredFolders.isEmpty)
    }

    func testAPartialRescanOfASubfolderLeavesTheOldSubfolderInPlace() async throws {
        let tree = try await DiskScanner().scan(root: root)
        let before = tree.size(try node(tree, "b"))
        XCTAssertGreaterThan(before, 0)
        // Reading the subfolder again stalls, so its fresh scan is partial and must not replace what the tree holds.
        let report = try await QuickRescan.apply(folders: [], subtrees: [root + "/b"], to: tree,
                                                 options: options(reader(stalled: [root + "/b"])))
        XCTAssertEqual(report.scannedFolders, 0)
        XCTAssertEqual(tree.size(try node(tree, "b")), before)
        XCTAssertEqual(tree.children(try node(tree, "b")).count, 1)
    }

    func testAScanThatAnswersInTimeIsTheSameAsAPlainScan() async throws {
        let plain = try await DiskScanner(options: ScanOptions(reader: reader())).scan(root: root)
        let limited = try await DiskScanner(options: options(reader())).scan(root: root)

        XCTAssertEqual(limited.completion, .complete)
        XCTAssertTrue(limited.unansweredFolders.isEmpty)
        XCTAssertEqual(limited.size(ScanTree.root), plain.size(ScanTree.root))
        XCTAssertEqual(limited.fileCount(ScanTree.root), plain.fileCount(ScanTree.root))
    }

    func testLocalScansAreNotTimeLimitedByDefault() {
        XCTAssertNil(DiskScanner.folderTimeLimit(isLocal: false, options: ScanOptions(responseLimit: .never)))
        // A local disk is left unlimited by default; a network share is limited.
        XCTAssertNil(DiskScanner.folderTimeLimit(isLocal: true, options: ScanOptions()))
        XCTAssertEqual(DiskScanner.folderTimeLimit(isLocal: false, options: ScanOptions()), 10)
        XCTAssertEqual(DiskScanner.folderTimeLimit(isLocal: true, options: ScanOptions(responseLimit: .always, folderTimeout: 4)), 4)
    }

    func testAStalledRootReturnsNotRespondingWithinTheDeadline() async {
        let start = Date()
        do {
            _ = try await DiskScanner(options: options(reader(rootStalls: true))).scan(root: root)
            XCTFail("The scan of a root that does not answer should fail")
        } catch {
            XCTAssertEqual(error as? ScanError, .notResponding(root))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "The root's look is given up on at its deadline")
    }

    func testACancelledScanReportsCancellationNotAStalledDisk() async {
        let task = Task { try await DiskScanner(options: options(reader(rootStalls: true))).scan(root: root) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("A cancelled scan should not finish")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAVolumeWithAStuckReadGivesUpAtOnce() async throws {
        // The first scan leaves the stalled folder's read running. A second scan of the same volume must not start
        // any read there: it reports that the volume is not answering straight away.
        let tree = try await DiskScanner(options: options(reader(stalled: [root + "/b"]))).scan(root: root)
        XCTAssertTrue(tree.isUnanswered(try node(tree, "b")))
        XCTAssertEqual(stuckReads.count(VolumeInfo.mountKey(forPath: root)), 1)

        let calls = CallCounter()
        let counted = FolderReader(timeout: 60, stalls: StallGuard(), read: { path, clones in
            _ = calls.next()
            return DirectoryReader.list(path: path, clones: clones)
        })
        let start = Date()
        do {
            _ = try await DiskScanner(options: options(counted)).scan(root: root)
            XCTFail("A scan on a volume with a stuck read should not run")
        } catch {
            XCTAssertEqual(error as? ScanError, .notResponding(root))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual(calls.next(), 1, "No folder was read")
    }

    func testTheStuckReadIsForgottenOnceItReturns() async throws {
        _ = try await DiskScanner(options: options(reader(stalled: [root + "/b"]))).scan(root: root)
        let key = VolumeInfo.mountKey(forPath: root)
        XCTAssertEqual(stuckReads.count(key), 1)
        release.signal()
        let end = Date().addingTimeInterval(5)
        while stuckReads.count(key) > 0 && Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(stuckReads.count(key), 0)
    }

    func testTheLocalCheckIsTrueForTheStartupDisk() {
        XCTAssertTrue(VolumeInfo.isLocal(path: "/"))
    }
}
