import XCTest
@testable import RoomyCore

/// "What's in System Data" with fake folder trees and a fake clock. Nothing here reads the real system folders.
final class SystemDataBreakdownTests: XCTestCase {
    /// A fake disk: files with sizes, folders, and folders that refuse to be listed.
    final class FakeTree: SystemDataFileReader, @unchecked Sendable {
        private let lock = NSLock()
        var files: [String: Int64] = [:]
        var folders: Set<String> = []
        var refused: [String: FolderAccess] = [:]
        /// Hard links: path → inode, for files with more than one link.
        var links: [String: UInt64] = [:]
        /// Seconds each listing takes, to stand for a slow or stuck disk.
        var listDelay: TimeInterval = 0
        private(set) var listings = 0

        init(files: [String: Int64] = [:], refused: [String: FolderAccess] = [:]) {
            self.refused = refused
            for (path, size) in files { add(path, size) }
            for path in refused.keys { addFolder(path) }
        }

        func add(_ path: String, _ size: Int64) {
            files[path] = size
            addFolder((path as NSString).deletingLastPathComponent)
        }

        func addFolder(_ path: String) {
            var p = path
            while p != "/" && !p.isEmpty {
                folders.insert(p)
                p = (p as NSString).deletingLastPathComponent
            }
        }

        func item(atPath path: String) -> SystemDataEntry? {
            let name = (path as NSString).lastPathComponent
            if let size = files[path] { return entry(name, path: path, size: size) }
            if folders.contains(path) { return SystemDataEntry(name: name, isDirectory: true, allocated: 0) }
            return nil
        }

        func list(_ path: String) -> SystemDataListing {
            lock.withLock { listings += 1 }
            if listDelay > 0 { Thread.sleep(forTimeInterval: listDelay) }
            if let access = refused[path] { return .denied(access) }
            guard folders.contains(path) else { return .missing }
            let prefix = path + "/"
            var out: [SystemDataEntry] = []
            for (file, size) in files where file.hasPrefix(prefix) && !file.dropFirst(prefix.count).contains("/") {
                out.append(entry((file as NSString).lastPathComponent, path: file, size: size))
            }
            for folder in folders where folder.hasPrefix(prefix) && !folder.dropFirst(prefix.count).contains("/") {
                out.append(SystemDataEntry(name: (folder as NSString).lastPathComponent, isDirectory: true, allocated: 0))
            }
            return .entries(out)
        }

        private func entry(_ name: String, path: String, size: Int64) -> SystemDataEntry {
            if let inode = links[path] {
                return SystemDataEntry(name: name, isDirectory: false, allocated: size, device: 1, inode: inode, linkCount: 2)
            }
            return SystemDataEntry(name: name, isDirectory: false, allocated: size)
        }
    }

    /// A clock that moves forward by `step` each time it is read.
    final class SteppingClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = Date(timeIntervalSince1970: 1_000_000)
        let step: TimeInterval
        init(step: TimeInterval) { self.step = step }
        func now() -> Date {
            lock.withLock {
                time = time.addingTimeInterval(step)
                return time
            }
        }
    }

    let home = "/Users/test"

    private func measurer(_ tree: FakeTree, timeLimit: TimeInterval = 20, clock: SteppingClock? = nil) -> SystemDataMeasurer {
        if let clock {
            return SystemDataMeasurer(reader: tree, home: home, timeLimit: timeLimit, now: { clock.now() })
        }
        return SystemDataMeasurer(reader: tree, home: home, timeLimit: timeLimit)
    }

    // MARK: Sizing

    func testSwapAndSleepImageAreAddedUp() {
        let tree = FakeTree(files: ["/private/var/vm/sleepimage": 2_000, "/private/var/vm/swapfile0": 1_000,
                                    "/private/var/vm/swapfile1": 1_000])
        let m = measurer(tree).measureNow(.swap)
        XCTAssertEqual(m.size, .bytes(4_000))
        XCTAssertEqual(m.paths.map(\.path), ["/private/var/vm"])
    }

    func testNestedFoldersAreWalkedAndHardLinksCountedOnce() {
        let tree = FakeTree(files: ["\(home)/Library/Caches/a/b/c.bin": 300, "\(home)/Library/Caches/x.bin": 100,
                                    "\(home)/Library/Caches/a/linked1": 50, "\(home)/Library/Caches/a/linked2": 50])
        tree.links["\(home)/Library/Caches/a/linked1"] = 9
        tree.links["\(home)/Library/Caches/a/linked2"] = 9
        XCTAssertEqual(measurer(tree).measureNow(.userCaches).size, .bytes(450))
    }

    func testMissingFoldersAreZeroNotAnError() {
        let m = measurer(FakeTree()).measureNow(.logs)
        XCTAssertEqual(m.size, .bytes(0))
        XCTAssertEqual(m.paths.count, 3)
    }

    func testInstallersFindSoftwareUpdatesAndMacOSInstallersByName() {
        let tree = FakeTree(files: [
            "\(home)/Library/iTunes/iPhone Software Updates/iPhone.ipsw": 7_000,
            "\(home)/Library/iTunes/iPad Software Updates/iPad.ipsw": 6_000,
            "\(home)/Library/iTunes/Other/song.m4a": 5,
            "/Applications/Install macOS Tahoe.app/Contents/SharedSupport/SharedSupport.dmg": 12_000,
            "/Applications/Installer Helper.app/Contents/x": 3,
            "/Library/Updates/update.pkg": 1_000,
        ])
        let m = measurer(tree).measureNow(.installers)
        XCTAssertEqual(m.size, .bytes(26_000))
        XCTAssertEqual(Set(m.paths.map(\.path)), [
            "\(home)/Library/iTunes/iPad Software Updates", "\(home)/Library/iTunes/iPhone Software Updates",
            "/Library/Updates", "/Applications/Install macOS Tahoe.app",
        ])
    }

    func testDeviceBackupsAreMeasured() {
        let tree = FakeTree(files: ["\(home)/Library/Application Support/MobileSync/Backup/0001/Manifest.db": 9_000])
        XCTAssertEqual(measurer(tree).measureNow(.deviceBackups).size, .bytes(9_000))
    }

    // MARK: Unreadable folders

    func testProtectedFolderSaysFullDiskAccessNotANumber() {
        let backups = "\(home)/Library/Application Support/MobileSync/Backup"
        let tree = FakeTree(refused: [backups: .needsFullDiskAccess])
        let m = measurer(tree).measureNow(.deviceBackups)
        XCTAssertEqual(m.size, .denied(.needsFullDiskAccess))
        XCTAssertEqual(m.size.knownBytes, 0)

        let breakdown = SystemDataBreakdown.make(measurements: [m], hidden: 10_000, purgeable: 0, snapshotCount: nil) { _ in 0 }
        let piece = breakdown.pieces.first { $0.kind == .deviceBackups }
        XCTAssertEqual(piece?.action, .fullDiskAccess)
        XCTAssertEqual(piece?.countedBytes, 0)
        XCTAssertEqual(breakdown.unexplained, 10_000)
    }

    func testAdminOnlyFolderSaysNotReadable() {
        let tree = FakeTree(files: ["/System/Library/AssetsV2/fonts/a.ttf": 400],
                            refused: ["/private/var/MobileAsset": .notReadable,
                                      "/System/Library/AssetsV2/com_apple_MobileAsset_UAF_FM": .notReadable])
        let m = measurer(tree).measureNow(.onDeviceAssets)
        XCTAssertEqual(m.size, .atLeast(400, .notReadable), "part of it was read, the rest is marked, not guessed")
        XCTAssertEqual(m.paths.first { $0.path == "/private/var/MobileAsset" }?.size, .denied(.notReadable))
    }

    func testPartlyReadableFolderIsAtLeastWhatWasRead() {
        let tree = FakeTree(files: ["\(home)/Library/Caches/ok/file": 700],
                            refused: ["\(home)/Library/Caches/com.apple.private": .needsFullDiskAccess])
        XCTAssertEqual(measurer(tree).measureNow(.userCaches).size, .atLeast(700, .needsFullDiskAccess))
    }

    func testErrnoDecidesTheReason() {
        XCTAssertEqual(SystemDataLocations.access(forErrno: EPERM, fullDiskAccess: false), .needsFullDiskAccess)
        XCTAssertEqual(SystemDataLocations.access(forErrno: EPERM, fullDiskAccess: true), .notReadable,
                       "with Full Disk Access already on, asking for it again would not help")
        XCTAssertEqual(SystemDataLocations.access(forErrno: EACCES, fullDiskAccess: false), .notReadable)
    }

    func testCombinedSizes() {
        XCTAssertEqual(SystemDataSize.combined([]), .bytes(0))
        XCTAssertEqual(SystemDataSize.combined([.bytes(1), .bytes(2)]), .bytes(3))
        XCTAssertEqual(SystemDataSize.combined([.bytes(1), .denied(.notReadable)]), .atLeast(1, .notReadable))
        XCTAssertEqual(SystemDataSize.combined([.denied(.notReadable), .denied(.needsFullDiskAccess)]),
                       .denied(.needsFullDiskAccess))
        XCTAssertEqual(SystemDataSize.combined([.bytes(5), .timedOut(2), .denied(.notReadable)]), .timedOut(7))
    }

    // MARK: Time limits

    func testWalkStopsAtTheTimeLimitAndKeepsWhatItFound() {
        let tree = FakeTree()
        for i in 0..<50 { tree.add("\(home)/Library/Caches/f\(i)/file", 10) }
        // Each clock read moves one second on; the limit is 5 seconds, so only a few folders are read.
        let m = measurer(tree, timeLimit: 5, clock: SteppingClock(step: 1)).measureNow(.userCaches)
        guard case .timedOut(let found) = m.size else { return XCTFail("expected a time-out, got \(m.size)") }
        XCTAssertLessThan(found, 500)
        XCTAssertLessThan(tree.listings, 10, "it kept reading after the deadline")
    }

    func testCancelledWalkStops() {
        let tree = FakeTree()
        for i in 0..<50 { tree.add("\(home)/Library/Caches/f\(i)/file", 10) }
        let m = SystemDataMeasurer(reader: tree, home: home, isCancelled: { true }).measureNow(.userCaches)
        XCTAssertEqual(m.size, .timedOut(0))
        XCTAssertEqual(tree.listings, 0)
    }

    func testStuckDiskIsLeftBehindByTheHardLimit() async {
        let tree = FakeTree(files: ["/private/var/vm/swapfile0": 1_000])
        tree.listDelay = 3
        let start = Date()
        let m = await measurer(tree, timeLimit: 0.2).measure(.swap)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5, "it waited for the stuck read")
        guard case .timedOut = m.size else { return XCTFail("expected a time-out, got \(m.size)") }
    }

    func testTimedOutPieceStillCountsWhatItFound() {
        let m = SystemDataMeasurement(kind: .userCaches, paths: [SystemDataPathSize(path: "\(home)/Library/Caches", size: .timedOut(300))])
        let b = SystemDataBreakdown.make(measurements: [m], hidden: 1_000, purgeable: 0, snapshotCount: nil) { _ in 0 }
        XCTAssertEqual(b.pieces.first { $0.kind == .userCaches }?.countedBytes, 300)
        XCTAssertEqual(b.unexplained, 700)
    }

    // MARK: The unexplained rest

    func testUnexplainedIsTotalLessWhatWasMeasured() {
        let measurements = [
            SystemDataMeasurement(kind: .swap, paths: [SystemDataPathSize(path: "/private/var/vm", size: .bytes(2_000))]),
            SystemDataMeasurement(kind: .logs, paths: [SystemDataPathSize(path: "/private/var/log", size: .bytes(500))]),
        ]
        let b = SystemDataBreakdown.make(measurements: measurements, hidden: 10_000, purgeable: 1_500, snapshotCount: 3) { _ in 0 }
        XCTAssertEqual(b.total, 11_500)
        XCTAssertEqual(b.measured, 4_000, "swap, logs and purgeable")
        XCTAssertEqual(b.unexplained, 7_500)
        XCTAssertEqual(b.pieces.map(\.kind), [.swap, .snapshots, .purgeable, .logs])
        XCTAssertEqual(b.pieces.first { $0.kind == .snapshots }?.itemCount, 3)
        XCTAssertEqual(b.pieces.first { $0.kind == .snapshots }?.countedBytes, 0, "snapshot sizes are unknown, never guessed")
        let fractions = b.segments.map(\.fraction).reduce(0, +)
        XCTAssertEqual(fractions, 1, accuracy: 0.0001)
        XCTAssertEqual(b.segments.last?.kind, nil)
    }

    func testUnexplainedIsNeverNegative() {
        let measurements = [
            SystemDataMeasurement(kind: .userCaches, paths: [SystemDataPathSize(path: "\(home)/Library/Caches", size: .bytes(9_000))]),
        ]
        let b = SystemDataBreakdown.make(measurements: measurements, hidden: 1_000, purgeable: 500, snapshotCount: nil) { _ in 0 }
        XCTAssertEqual(b.unexplained, 0)
        XCTAssertEqual(b.explained, 1_500)
        XCTAssertLessThanOrEqual(b.segments.map(\.fraction).reduce(0, +), 1.0001, "the bar never overflows")
        XCTAssertNil(b.segments.first { $0.kind == nil })
    }

    func testEmptyDiskHasNoSegments() {
        let b = SystemDataBreakdown.make(measurements: [], hidden: 0, purgeable: 0, snapshotCount: nil) { _ in 0 }
        XCTAssertEqual(b.unexplained, 0)
        XCTAssertTrue(b.segments.isEmpty)
    }

    func testWhatTheScanFoundIsNotCountedTwice() {
        let caches = "\(home)/Library/Caches"
        let measurements = [
            SystemDataMeasurement(kind: .userCaches, paths: [SystemDataPathSize(path: caches, size: .bytes(3_000))]),
            SystemDataMeasurement(kind: .swap, paths: [SystemDataPathSize(path: "/private/var/vm", size: .bytes(2_000))]),
        ]
        // A scan of home found all of the caches.
        let b = SystemDataBreakdown.make(measurements: measurements, hidden: 5_000, purgeable: 0, snapshotCount: nil) { path in
            path == caches ? 3_000 : 0
        }
        let piece = b.pieces.first { $0.kind == .userCaches }
        XCTAssertEqual(piece?.foundByScan, 3_000)
        XCTAssertEqual(piece?.countedBytes, 0)
        XCTAssertEqual(piece?.isAllFoundElsewhere, true)
        XCTAssertEqual(b.unexplained, 3_000)
        XCTAssertFalse(b.segments.contains { $0.kind == .userCaches })
    }

    func testScanThatFoundPartOfAFolderLeavesTheRest() {
        let m = SystemDataMeasurement(kind: .logs, paths: [SystemDataPathSize(path: "/private/var/log", size: .bytes(1_000))])
        let b = SystemDataBreakdown.make(measurements: [m], hidden: 5_000, purgeable: 0, snapshotCount: nil) { _ in 400 }
        let logs = b.pieces.first { $0.kind == .logs }
        XCTAssertEqual(logs?.countedBytes, 600)
        XCTAssertEqual(logs?.foundByScan, 400)
    }

    func testFolderInsideAnEarlierPieceIsNotCountedTwice() {
        // The developer piece (later) measures a folder inside the caches piece (earlier), and a folder that holds one.
        let caches = "\(home)/Library/Caches"
        let measurements = [
            SystemDataMeasurement(kind: .userCaches, paths: [SystemDataPathSize(path: caches, size: .bytes(1_000))]),
            SystemDataMeasurement(kind: .developer, paths: [SystemDataPathSize(path: caches + "/com.apple.dt.Xcode", size: .bytes(300))]),
            SystemDataMeasurement(kind: .mail, paths: [SystemDataPathSize(path: "\(home)/Library", size: .bytes(5_000))]),
        ]
        let b = SystemDataBreakdown.make(measurements: measurements, hidden: 50_000, purgeable: 0, snapshotCount: nil) { _ in 0 }
        XCTAssertEqual(b.pieces.first { $0.kind == .developer }?.countedBytes, 0)
        XCTAssertEqual(b.pieces.first { $0.kind == .developer }?.countedElsewhere, 300)
        XCTAssertEqual(b.pieces.first { $0.kind == .mail }?.countedBytes, 4_000, "the caches inside it were counted already")
        XCTAssertEqual(b.measured, 5_000)
    }

    func testOrderOfMeasurementsDoesNotMatter() {
        let caches = "\(home)/Library/Caches"
        let a = SystemDataMeasurement(kind: .userCaches, paths: [SystemDataPathSize(path: caches, size: .bytes(1_000))])
        let d = SystemDataMeasurement(kind: .developer, paths: [SystemDataPathSize(path: caches + "/x", size: .bytes(300))])
        let one = SystemDataBreakdown.make(measurements: [a, d], hidden: 9_000, purgeable: 0, snapshotCount: nil) { _ in 0 }
        let two = SystemDataBreakdown.make(measurements: [d, a], hidden: 9_000, purgeable: 0, snapshotCount: nil) { _ in 0 }
        XCTAssertEqual(one, two)
    }

    func testDefaultFoldersDoNotOverlap() {
        let locations = SystemDataLocations(home: home)
        let tree = FakeTree()
        let all = SystemDataKind.measured.flatMap { locations.paths(for: $0, reader: tree) }
        for a in all {
            for b in all where a != b {
                XCTAssertFalse(SystemDataBreakdown.isInside(a, b), "\(a) is inside \(b)")
            }
        }
    }

    func testFullDiskAccessIsOnlyOfferedForWhatItHelps() {
        let swap = SystemDataPiece(kind: .swap, size: .denied(.needsFullDiskAccess), countedBytes: 0)
        XCTAssertEqual(swap.action, .managedByMacOS)
        let mail = SystemDataPiece(kind: .mail, size: .denied(.needsFullDiskAccess), countedBytes: 0)
        XCTAssertEqual(mail.action, .fullDiskAccess)
        let read = SystemDataPiece(kind: .mail, size: .bytes(10), countedBytes: 10)
        XCTAssertEqual(read.action, .spaceHunters)
    }

    // MARK: Looking up what the scan found

    func testScanLookupFindsFoldersInAScan() {
        // A scan of the data volume: /System/Volumes/Data/Users/test/Library/Caches (300) and …/private/var/vm (200).
        let tree = ScanTree(rootPath: "/System/Volumes/Data", size: 0, modified: 0)
        let users = tree.append(name: "Users", parent: ScanTree.root, kind: .directory, size: 0, modified: 0, flags: [])
        let test = tree.append(name: "test", parent: users, kind: .directory, size: 0, modified: 0, flags: [])
        let library = tree.append(name: "Library", parent: test, kind: .directory, size: 0, modified: 0, flags: [])
        let caches = tree.append(name: "Caches", parent: library, kind: .directory, size: 0, modified: 0, flags: [])
        tree.append(name: "a", parent: caches, kind: .file, size: 300, modified: 0, flags: [])
        let priv = tree.append(name: "private", parent: ScanTree.root, kind: .directory, size: 0, modified: 0, flags: [])
        let varFolder = tree.append(name: "var", parent: priv, kind: .directory, size: 0, modified: 0, flags: [])
        let vm = tree.append(name: "vm", parent: varFolder, kind: .directory, size: 0, modified: 0, flags: [])
        tree.append(name: "swapfile0", parent: vm, kind: .file, size: 200, modified: 0, flags: [])
        tree.finalize()
        let lookup = SystemDataBreakdown.scanLookup(tree)
        XCTAssertEqual(lookup("\(home)/Library/Caches"), 300)
        XCTAssertEqual(lookup("/private/var/vm"), 200)
        XCTAssertEqual(lookup("/Library/Logs"), 0, "not in the scan")
    }

    func testScanOfAFolderInsideAPieceCountsAsFoundInside() {
        let tree = ScanTree(rootPath: "\(home)/Library/Caches/app", size: 0, modified: 0)
        tree.append(name: "blob", parent: ScanTree.root, kind: .file, size: 700, modified: 0, flags: [])
        tree.finalize()
        let lookup = SystemDataBreakdown.scanLookup(tree)
        XCTAssertEqual(lookup("\(home)/Library/Caches"), 700)
        XCTAssertEqual(lookup("\(home)/Library/Logs"), 0)
    }

    // MARK: The real reader on a temporary folder

    func testDiskReaderReadsATemporaryFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("systemdata-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/Library/Caches/app", withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100_000).write(to: URL(fileURLWithPath: root + "/Library/Caches/app/blob"))
        let reader = DiskSystemDataReader(fullDiskAccess: false)
        XCTAssertEqual(reader.list(root + "/nothing-here"), .missing)
        let m = SystemDataMeasurer(reader: reader, home: root).measureNow(.userCaches)
        XCTAssertTrue(m.size.isComplete)
        XCTAssertGreaterThanOrEqual(m.size.knownBytes, 100_000)
    }
}
