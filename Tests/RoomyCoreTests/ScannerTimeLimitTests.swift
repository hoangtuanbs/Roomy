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
    /// block until the test ends.
    private func reader(stalled: Set<String> = [], allStall: Bool = false) -> FolderReader {
        let release = self.release
        let root = self.root
        return FolderReader(timeout: 60, stalls: StallGuard()) { path, clones in
            if path != root && (allStall || stalled.contains(path)) {
                release.wait()
                release.signal()
            }
            return DirectoryReader.list(path: path, clones: clones)
        }
    }

    private func options(_ reader: FolderReader, timeoutsBeforeStop: Int = 3, concurrency: Int = 4) -> ScanOptions {
        ScanOptions(maxConcurrentReads: concurrency, reader: reader, responseLimit: .always,
                    folderTimeout: 0.6, timeoutsBeforeStop: timeoutsBeforeStop)
    }

    private func node(_ tree: ScanTree, _ name: String) throws -> ScanTree.Index {
        try XCTUnwrap(tree.index(ofPath: root + "/" + name), name)
    }

    func testAFolderThatDoesNotAnswerIsMarkedAndTheRestIsScanned() async throws {
        let start = Date()
        let tree = try await DiskScanner(options: options(reader(stalled: [root + "/b"]))).scan(root: root)

        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "The stalled folder did not hold the scan up")
        XCTAssertEqual(tree.completion, .complete, "One folder is not enough to stop the scan")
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

    func testAnAnsweringFolderResetsTheCountOfTimeouts() async throws {
        // Reads run one at a time, in whatever order the folders are listed: the 1st, 2nd, 4th and 5th folder read
        // stall and the 3rd answers, so no run of timeouts reaches three and the scan completes.
        let release = self.release
        let root = self.root
        let calls = CallCounter()
        let reader = FolderReader(timeout: 60, stalls: StallGuard()) { path, clones in
            if path != root, [1, 2, 4, 5].contains(calls.next()) {
                release.wait()
                release.signal()
            }
            return DirectoryReader.list(path: path, clones: clones)
        }
        let tree = try await DiskScanner(options: options(reader, timeoutsBeforeStop: 3, concurrency: 1)).scan(root: root)

        XCTAssertEqual(tree.completion, .complete)
        XCTAssertEqual(tree.unansweredFolders.count, 4)
        XCTAssertEqual(tree.children(ScanTree.root).count, 5, "Every folder is still in the tree")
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
        XCTAssertNil(DiskScanner.folderTimeLimit(for: root, options: ScanOptions(responseLimit: .never)))
        // The temporary folder is on a local disk, so the default check leaves its reads unlimited.
        XCTAssertNil(DiskScanner.folderTimeLimit(for: root, options: ScanOptions()))
        XCTAssertEqual(DiskScanner.folderTimeLimit(for: root, options: ScanOptions(responseLimit: .always, folderTimeout: 4)), 4)
    }

    func testTheLocalCheckIsTrueForTheStartupDisk() {
        XCTAssertTrue(VolumeInfo.isLocal(path: "/"))
    }
}
