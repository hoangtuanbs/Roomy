import XCTest
@testable import RoomyCore

/// Refuses the items it is told to, with the error macOS gives when you lack permission.
private final class RefusingTrasher: Trasher, @unchecked Sendable {
    let folder: String
    let refused: Set<String>
    let refusal: Error

    init(folder: String, refused: Set<String>, refusal: Error = CocoaError(.fileWriteNoPermission)) {
        self.folder = folder
        self.refused = refused
        self.refusal = refusal
    }

    func moveToTrash(path: String) throws -> String? {
        if refused.contains(path) { throw refusal }
        let destination = folder + "/" + (path as NSString).lastPathComponent
        try FileManager.default.moveItem(atPath: path, toPath: destination)
        return destination
    }
}

/// Stands in for Finder: records each call and moves what it is allowed to.
private final class RecordingBatchTrasher: BatchTrasher, @unchecked Sendable {
    let folder: String
    let cancels: Bool
    private let lock = NSLock()
    private var batches: [[String]] = []

    init(folder: String, cancels: Bool = false) {
        self.folder = folder
        self.cancels = cancels
    }

    var calls: [[String]] { lock.withLock { batches } }

    func moveToTrash(paths: [String]) -> BatchTrashOutcome {
        lock.withLock { batches.append(paths) }
        if cancels { return BatchTrashOutcome(error: "The password prompt was cancelled.") }
        var outcome = BatchTrashOutcome()
        for path in paths {
            let destination = folder + "/admin-" + (path as NSString).lastPathComponent
            if (try? FileManager.default.moveItem(atPath: path, toPath: destination)) != nil {
                outcome.moved[path] = .some(destination)
            }
        }
        return outcome
    }
}

final class CleanupFallbackTests: XCTestCase {
    private var home = ""
    private var bin = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyFallback-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.path)
        bin = home + "/FakeTrash"
        try fm.createDirectory(atPath: bin, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    private func file(_ relative: String) throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100).write(to: URL(fileURLWithPath: path))
        return path
    }

    func testEverythingRefusedForPermissionGoesToTheFallbackInOneCall() throws {
        let cache = try file("Library/Caches/com.example.app/db")
        let container = try file("Library/Containers/com.example.app/data")
        let app = try file("Applications/Example.app")
        let trasher = RefusingTrasher(folder: bin, refused: [container, app])
        let finder = RecordingBatchTrasher(folder: bin)
        let service = CleanupService(policy: SafetyPolicy(homePath: home), trasher: trasher, history: nil, fallback: finder)
        var progressed: [String] = []

        let items = [cache, container, app].map { CleanupItem(path: $0, bytes: 10, verdict: .allowed) }
        let report = service.execute(items) { progressed.append($0.path) }

        XCTAssertEqual(finder.calls, [[container, app]], "One call, so Finder asks for the password once")
        XCTAssertEqual(report.results.map(\.path), [cache, container, app], "Results keep the order of the plan")
        XCTAssertEqual(report.succeeded.count, 3)
        XCTAssertEqual(report.results[2].trashedTo, bin + "/admin-Example.app")
        XCTAssertEqual(report.freedBytes, 30)
        XCTAssertEqual(Set(progressed), Set([cache, container, app]))
        XCTAssertEqual(progressed.count, 3, "Each item is reported once")
    }

    func testACancelledPromptLeavesTheItemsWithBothReasons() throws {
        let app = try file("Applications/Example.app")
        let trasher = RefusingTrasher(folder: bin, refused: [app])
        let finder = RecordingBatchTrasher(folder: bin, cancels: true)
        let service = CleanupService(policy: SafetyPolicy(homePath: home), trasher: trasher, history: nil, fallback: finder)

        let report = service.execute([CleanupItem(path: app, bytes: 10, verdict: .allowed)])

        XCTAssertEqual(report.failed.map(\.path), [app])
        XCTAssertTrue(report.failed[0].error?.hasSuffix("The password prompt was cancelled.") ?? false)
        XCTAssertTrue(fm.fileExists(atPath: app))
    }

    func testOtherFailuresAndBlockedItemsNeverReachTheFallback() throws {
        let busy = try file("Downloads/busy.bin")
        let trasher = RefusingTrasher(folder: bin, refused: [busy], refusal: CocoaError(.fileWriteVolumeReadOnly))
        let finder = RecordingBatchTrasher(folder: bin)
        let service = CleanupService(policy: SafetyPolicy(homePath: home), trasher: trasher, history: nil, fallback: finder)

        let report = service.execute([
            CleanupItem(path: busy, bytes: 10, verdict: .allowed),
            CleanupItem(path: home + "/Library/Keychains", bytes: 10, verdict: .allowed),
        ])

        XCTAssertTrue(finder.calls.isEmpty)
        XCTAssertEqual(report.failed.count, 2)
    }

    func testWithoutAFallbackAPermissionErrorIsReportedAsBefore() throws {
        let app = try file("Applications/Example.app")
        let trasher = RefusingTrasher(folder: bin, refused: [app])
        let service = CleanupService(policy: SafetyPolicy(homePath: home), trasher: trasher, history: nil)

        let report = service.execute([CleanupItem(path: app, bytes: 10, verdict: .allowed)])

        XCTAssertEqual(report.failed.map(\.path), [app])
    }

    func testPermissionErrorsAreRecognisedThroughUnderlyingErrors() {
        XCTAssertTrue(CleanupService.isPermissionDenied(CocoaError(.fileWriteNoPermission)))
        XCTAssertTrue(CleanupService.isPermissionDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])
        XCTAssertTrue(CleanupService.isPermissionDenied(wrapped))
        XCTAssertFalse(CleanupService.isPermissionDenied(CocoaError(.fileNoSuchFile)))
        XCTAssertFalse(CleanupService.isPermissionDenied(CocoaError(.fileWriteOutOfSpace)))
    }

    func testFinderOutcomeCountsOnlyWhatIsGone() {
        let paths = ["/Applications/A.app", "/Applications/B.app"]
        let all = FinderTrasher.outcome(paths: paths, destinations: ["/Users/x/.Trash/A.app", "/Users/x/.Trash/B.app"],
                                        status: 0, message: "", exists: { _ in false })
        XCTAssertEqual(all.moved["/Applications/B.app"], .some("/Users/x/.Trash/B.app"))
        XCTAssertNil(all.error)

        let cancelled = FinderTrasher.outcome(paths: paths, destinations: [], status: 1,
                                              message: "execution error: User canceled. (-128)", exists: { _ in true })
        XCTAssertTrue(cancelled.moved.isEmpty)
        XCTAssertEqual(cancelled.error, "The password prompt was cancelled.")

        let half = FinderTrasher.outcome(paths: paths, destinations: [], status: 1, message: "",
                                         exists: { $0 == "/Applications/B.app" })
        XCTAssertEqual(half.moved.count, 1)
        XCTAssertEqual(half.moved["/Applications/A.app"], .some(nil), "Moved, place unknown")
        XCTAssertNotNil(half.error)
    }
}
