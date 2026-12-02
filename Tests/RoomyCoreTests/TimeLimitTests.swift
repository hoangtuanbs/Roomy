import Foundation
import XCTest
@testable import RoomyCore

/// TimeLimit gives up on work that does not finish in time, without waiting for it.
final class TimeLimitTests: XCTestCase {
    private var release = DispatchSemaphore(value: 0)

    override func setUp() {
        release = DispatchSemaphore(value: 0)
    }

    override func tearDown() {
        release.signal()
    }

    /// Work that waits until the test ends, like a read from a stalled share.
    private func stalled(_ value: Int) -> @Sendable () -> Int {
        let release = self.release
        return {
            release.wait()
            release.signal()
            return value
        }
    }

    func testFastWorkReturnsItsResult() {
        XCTAssertEqual(TimeLimit.run(seconds: 2) { 42 }, 42)
    }

    func testWorkThatIsTooSlowReturnsNilAtTheDeadline() {
        let start = Date()
        XCTAssertNil(TimeLimit.run(seconds: 0.2, stalled(1)))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "Gave up at the deadline, not when the work ends")
    }

    func testTheAsyncVersionGivesUpAtTheDeadline() async {
        let start = Date()
        let result = await TimeLimit.run(seconds: 0.2, stalled(1))
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let later = await TimeLimit.run(seconds: 2) { "done" }
        XCTAssertEqual(later, "done")
    }

    func testCancellingTheTaskGivesUpAtOnce() async {
        let task = Task { await TimeLimit.run(seconds: 30, self.stalled(1)) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let start = Date()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "Cancellation does not wait for the 30 s deadline")
    }

    func testAStuckReadBlocksNewReadsOnItsVolumeUntilItEnds() {
        let stuck = StuckReads()
        XCTAssertNil(TimeLimit.run(seconds: 0.2, stuck: stuck, volume: "/Volumes/Share", stalled(1)))
        XCTAssertEqual(stuck.count("/Volumes/Share"), 1, "The read that passed its deadline is still counted")
        XCTAssertFalse(stuck.isStuck("/Volumes/Other"), "Other volumes are not affected")

        let started = Flag()
        let blocked = TimeLimit.run(seconds: 2, stuck: stuck, volume: "/Volumes/Share") { () -> Int in
            started.set()
            return 2
        }
        XCTAssertNil(blocked)
        XCTAssertFalse(started.value, "No new read starts on a volume that has a stuck read")

        release.signal()
        waitUntil { stuck.count("/Volumes/Share") == 0 }
        XCTAssertEqual(stuck.count("/Volumes/Share"), 0, "The count drops once the stuck read returns")
        XCTAssertEqual(TimeLimit.run(seconds: 2, stuck: stuck, volume: "/Volumes/Share") { 3 }, 3)
    }

    func testAStuckReadIsCountedOnceAndClearedOnceWhenTheAsyncVersionGivesUp() async {
        let stuck = StuckReads()
        let result = await TimeLimit.run(seconds: 0.2, stuck: stuck, volume: "v", stalled(1))
        XCTAssertNil(result)
        XCTAssertEqual(stuck.count("v"), 1)
        release.signal()
        waitUntil { stuck.count("v") == 0 }
        XCTAssertEqual(stuck.count("v"), 0)
    }

    func testWorkCancelledBeforeItStartsNeverRuns() async {
        let ran = Flag()
        let result: Int? = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await TimeLimit.run(seconds: 5) { ran.set(); return 1 }
        }.value
        XCTAssertNil(result)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(ran.value, "A cancelled call starts no thread and does no work")
    }

    /// Waits up to two seconds for a condition that another thread makes true.
    private func waitUntil(_ condition: () -> Bool) {
        let end = Date().addingTimeInterval(2)
        while !condition() && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
