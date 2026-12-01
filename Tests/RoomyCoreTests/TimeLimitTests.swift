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
}
