import Foundation

/// Runs work that might block (for example a read from a stalled network share) and stops waiting after a deadline.
///
/// The work itself is never cancelled: a thread stuck in a system call cannot be stopped. It is left to finish on
/// its own thread and its result is dropped. Each call gets a thread of its own rather than a shared queue or the
/// Swift concurrency pool, so a stuck call never holds up other work.
public enum TimeLimit {
    /// Runs `work` on a dedicated thread and waits up to `seconds` for its result. Returns nil when it did not
    /// finish in time. `T` should not itself be optional, since nil means "timed out".
    ///
    /// Blocks the calling thread while it waits, so don't call it from the main thread or from Swift concurrency.
    public static func run<T: Sendable>(seconds: TimeInterval, _ work: @escaping @Sendable () -> T) -> T? {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        startThread {
            box.set(work())
            done.signal()
        }
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        return box.get()
    }

    /// The asynchronous version of `run`. It suspends instead of blocking a thread while it waits, and it gives up
    /// at once when the calling task is cancelled.
    public static func run<T: Sendable>(seconds: TimeInterval, _ work: @escaping @Sendable () -> T) async -> T? {
        let gate = ResumeOnce<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                gate.arm(continuation)
                startThread { gate.finish(work()) }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { gate.finish(nil) }
            }
        } onCancel: {
            gate.finish(nil)
        }
    }

    private static func startThread(_ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.stackSize = 512 * 1024
        thread.start()
    }

    private final class ResultBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T?
        func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
        func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Resumes a continuation exactly once: with the work's result, or with nil when the deadline or a cancellation
    /// comes first. Whatever comes later is dropped.
    private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var finished = false

        /// Stores the continuation. If the call already finished (cancelled before it started), resumes at once.
        func arm(_ continuation: CheckedContinuation<T?, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func finish(_ value: T?) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }
}
