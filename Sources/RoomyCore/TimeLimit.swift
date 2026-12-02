import Foundation

/// Runs work that might block (for example a read from a stalled network share) and stops waiting after a deadline.
///
/// The work itself is never cancelled: a thread stuck in a system call cannot be stopped. It is left to finish on
/// its own thread and its result is dropped. Each call gets a thread of its own rather than a shared queue or the
/// Swift concurrency pool, so a stuck call never holds up other work.
///
/// Callers can name the volume a read is for. A read that passes its deadline while it is still running is counted
/// in `StuckReads` for that volume, and while the count is above zero, new reads on that volume are not started:
/// they give up at once, so one dead share never piles up threads.
public enum TimeLimit {
    /// Runs `work` on a dedicated thread and waits up to `seconds` for its result. Returns nil when it did not
    /// finish in time. `T` should not itself be optional, since nil means "timed out".
    ///
    /// Blocks the calling thread while it waits, so don't call it from the main thread or from Swift concurrency.
    public static func run<T: Sendable>(seconds: TimeInterval, stuck: StuckReads? = nil, volume: String = "",
                                        _ work: @escaping @Sendable () -> T) -> T? {
        if let stuck, stuck.isStuck(volume) { return nil }
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        let slot = Slot<T>(stuck: stuck, volume: volume)
        guard slot.arm({ value in box.set(value); done.signal() }) else { return nil }
        startThread { slot.deliver(work()) }
        if done.wait(timeout: .now() + seconds) == .timedOut { slot.giveUp() }
        return box.get()
    }

    /// The asynchronous version of `run`. It suspends instead of blocking a thread while it waits, and it gives up
    /// at once when the calling task is cancelled.
    public static func run<T: Sendable>(seconds: TimeInterval, stuck: StuckReads? = nil, volume: String = "",
                                        _ work: @escaping @Sendable () -> T) async -> T? {
        if let stuck, stuck.isStuck(volume) { return nil }
        let slot = Slot<T>(stuck: stuck, volume: volume)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                // Cancelled before it started: resume at once and start no thread.
                guard slot.arm({ continuation.resume(returning: $0) }) else {
                    continuation.resume(returning: nil)
                    return
                }
                startThread { slot.deliver(work()) }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { slot.giveUp() }
            }
        } onCancel: {
            slot.giveUp()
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
        func set(_ newValue: T?) { lock.lock(); value = newValue; lock.unlock() }
        func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// One call's result, shared by the thread doing the work and whoever waits for it. Each transition happens under
    /// one lock, so a call that finishes after its waiter gave up is counted out of `StuckReads` exactly once.
    private final class Slot<T: Sendable>: @unchecked Sendable {
        private enum State {
            /// Not started yet.
            case idle
            /// Started; the waiter is waiting.
            case running
            /// The result was handed to the waiter.
            case delivered
            /// The waiter gave up before the work started (the task was cancelled).
            case abandoned
            /// The waiter gave up while the work still runs; the call is counted as stuck until it ends.
            case abandonedRunning
        }

        private let lock = NSLock()
        private var state = State.idle
        private var waiter: (@Sendable (T?) -> Void)?
        private let stuck: StuckReads?
        private let volume: String

        init(stuck: StuckReads?, volume: String) {
            self.stuck = stuck
            self.volume = volume
        }

        /// Stores the waiter. Returns false when the call already gave up, so the work must not start.
        func arm(_ waiter: @escaping @Sendable (T?) -> Void) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard state == .idle else { return false }
            self.waiter = waiter
            state = .running
            return true
        }

        /// Called by the work's thread when it returns.
        func deliver(_ value: T) {
            lock.lock()
            switch state {
            case .running:
                state = .delivered
                let waiting = waiter
                waiter = nil
                lock.unlock()
                waiting?(value)
            case .abandonedRunning:
                state = .delivered
                stuck?.ended(volume)
                lock.unlock()
            default:
                lock.unlock()
            }
        }

        /// Called when the deadline passes or the task is cancelled. The waiter gets nil unless the result is in.
        func giveUp() {
            lock.lock()
            switch state {
            case .idle:
                state = .abandoned
                lock.unlock()
            case .running:
                state = .abandonedRunning
                stuck?.began(volume)
                let waiting = waiter
                waiter = nil
                lock.unlock()
                waiting?(nil)
            default:
                lock.unlock()
            }
        }
    }
}

/// Counts, per volume, the reads that passed their deadline and have not returned yet. While a volume has one, new
/// time-limited reads on it are not started: they report that the volume is not answering at once. The app shares
/// `StuckReads.shared`; tests use their own so they do not affect each other.
public final class StuckReads: @unchecked Sendable {
    public static let shared = StuckReads()

    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    public init() {}

    /// True while a read on `volume` is still running after its deadline.
    public func isStuck(_ volume: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (counts[volume] ?? 0) > 0
    }

    /// How many reads on `volume` are still running after their deadline.
    public func count(_ volume: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[volume] ?? 0
    }

    func began(_ volume: String) {
        lock.lock()
        counts[volume, default: 0] += 1
        lock.unlock()
    }

    func ended(_ volume: String) {
        lock.lock()
        let left = (counts[volume] ?? 0) - 1
        counts[volume] = left > 0 ? left : nil
        lock.unlock()
    }
}
