import Foundation
import Observation
import RoomyCore

/// State for Shrink Videos: the chosen videos, the quality, and re-encoding them one at a time off the main thread
/// with `ShrinkVideosService`. Opened from Big videos in Space Hunters or from a video's context menu.
@MainActor
@Observable
final class ShrinkVideosModel {
    /// Which window shows the sheet: the main window, or the Space Hunters sheet on top of it.
    enum Presentation: Equatable {
        case main, spaceHunters
    }

    enum Phase: Equatable {
        case loading, ready, working, finished
    }

    enum RowState: Equatable {
        case waiting
        case working(Double)
        case done(ShrinkResult)
    }

    struct Row: Identifiable, Equatable {
        var id: String { candidate.path }
        let candidate: ShrinkCandidate
        var state: RowState = .waiting

        var result: ShrinkResult? {
            if case .done(let result) = state { return result }
            return nil
        }
    }

    var presentation: Presentation?
    private(set) var phase: Phase = .loading
    private(set) var rows: [Row] = []
    var quality: ShrinkQuality = .sameSize
    /// The videos a running pass works through, fixed when it starts.
    private(set) var queue: [String] = []
    /// How far along the current video is, from 0 to 1.
    private(set) var currentFraction: Double = 0
    private(set) var doneCount = 0
    private var task: Task<Void, Never>?
    /// The end-of-pass sweep while it runs.
    @ObservationIgnored private var sweepTask: Task<ShrinkJournal.SweepReport, Never>?
    /// Set while the app is quitting, so the quit is asked once and replied once.
    @ObservationIgnored let quitGate = ShrinkQuitGate()
    /// Called on the main thread after each video that was shrunk, so the scan and Space Hunters show its new size.
    var onShrunk: ((ShrinkResult) -> Void)?

    /// Smaller videos are shown as too small. The flow test lowers it for its small fixture video.
    static var minimumBytes: Int64 { AppEnvironment.isFlowTest ? 1_000_000 : 20_000_000 }

    /// Where shrinks in progress are noted: the flow test's sandbox, or Application Support.
    static let journal: ShrinkJournal = AppEnvironment.flowSandbox.map {
        ShrinkJournal(directory: $0 + "/state/ShrinkInProgress")
    } ?? .standard

    func makeService() -> ShrinkVideosService {
        // The flow test's fixture is its own file in its sandbox: it skips lsof, which can take seconds per check.
        let neverOpen: @Sendable (String) -> Bool = { _ in false }
        return ShrinkVideosService(policy: AppEnvironment.policy, history: AppEnvironment.history, journal: Self.journal,
                            minimumBytes: Self.minimumBytes,
                            isOpenElsewhere: AppEnvironment.isFlowTest ? neverOpen : nil)
    }

    init() {
        // Clean up what a crash or forced quit left behind in earlier runs. The flow test, the screen tour and the
        // background check never do, so they cannot touch the files of a RoomyDisk that is running.
        guard !AppEnvironment.isFlowTest, !AppEnvironment.isBackgroundCheck, !AppEnvironment.isScreenTour else { return }
        let journal = Self.journal
        Task.detached(priority: .utility) { journal.sweep(trasher: SystemTrasher()) }
    }

    /// Stops the work and calls `done` on the main thread once the current video is cleaned up.
    /// The reply comes on a later turn of the main run loop, never before the caller has returned.
    /// When quitting, the end-of-pass sweep is skipped, or waited for at most 2 seconds if it already runs (what it
    /// has not finished waits for the next launch).
    func stop(quitting: Bool = false, then done: @escaping @MainActor () -> Void) {
        let task = self.task
        task?.cancel()
        Task { @MainActor in
            _ = await task?.value
            if let sweep = self.sweepTask {
                if quitting {
                    _ = await ShrinkQuitGate.wait(for: sweep, atMost: 2)
                } else {
                    _ = await sweep.value
                }
            }
            DispatchQueue.main.async { done() }
        }
    }

    var isWorking: Bool { phase == .working }

    /// Rows that will be shrunk at the chosen quality.
    var shrinkableRows: [Row] { rows.filter { $0.candidate.skip(for: quality) == nil } }

    var estimatedSaving: Int64 { shrinkableRows.reduce(0) { $0 + $1.candidate.estimatedSaving(quality) } }

    var results: [ShrinkResult] { rows.compactMap(\.result) }
    var savedBytes: Int64 { results.reduce(0) { $0 + $1.savedBytes } }
    var shrunkCount: Int { results.filter(\.succeeded).count }

    /// The whole pass, from 0 to 1.
    var overallFraction: Double {
        guard !queue.isEmpty else { return phase == .finished ? 1 : 0 }
        return min(1, (Double(doneCount) + currentFraction) / Double(queue.count))
    }

    // MARK: Opening and closing

    /// Opens the sheet with these videos and reads each one.
    func open(paths: [String], from presentation: Presentation) {
        guard !isWorking else { return }
        task?.cancel()
        rows = []
        queue = []
        doneCount = 0
        currentFraction = 0
        phase = .loading
        self.presentation = presentation
        let service = makeService()
        var seen = Set<String>()
        let unique = paths.filter { seen.insert($0).inserted }
        task = Task { [weak self] in
            var found: [ShrinkCandidate] = []
            for path in unique {
                if Task.isCancelled { return }
                found.append(await service.candidate(path: path))
            }
            guard let self, !Task.isCancelled else { return }
            // Videos that can be shrunk first, biggest first; the skipped ones after them.
            self.rows = found.sorted { a, b in
                let aSkip = a.skip(for: self.quality) != nil, bSkip = b.skip(for: self.quality) != nil
                if aSkip != bSkip { return !aSkip }
                return a.bytes != b.bytes ? a.bytes > b.bytes : a.name < b.name
            }.map { Row(candidate: $0) }
            self.phase = .ready
        }
    }

    func close() {
        guard !isWorking else { return }
        task?.cancel()
        task = nil
        presentation = nil
        rows = []
        queue = []
        phase = .loading
    }

    func remove(_ row: Row) {
        guard phase == .ready else { return }
        rows.removeAll { $0.id == row.id }
    }

    // MARK: Shrinking

    func start() {
        guard phase == .ready else { return }
        let paths = shrinkableRows.map(\.id)
        guard !paths.isEmpty else { return }
        queue = paths
        doneCount = 0
        currentFraction = 0
        phase = .working
        let quality = self.quality
        let service = makeService()
        let loop = Task { [weak self] in
            for path in paths {
                if Task.isCancelled { break }
                self?.setState(.working(0), for: path)
                self?.currentFraction = 0
                let report = self?.progressHandler(for: path) ?? { _ in }
                let result = await service.shrink(path: path, quality: quality, progress: report)
                guard let self else { return }
                self.setState(.done(result), for: path)
                self.doneCount += 1
                self.currentFraction = 0
                if result.succeeded || result.newBytes > 0 { self.onShrunk?(result) }
            }
        }
        task = loop
        Task { [weak self] in
            _ = await loop.value
            guard let self else { return }
            // Finish what this pass could not: an original whose rename back failed, a work folder not emptied.
            // Not when quitting, and it stops between entries once a quit begins.
            if !self.quitGate.isQuitting {
                let journal = Self.journal, gate = self.quitGate
                let sweep = Task.detached(priority: .utility) {
                    journal.sweep(trasher: SystemTrasher(), includingOwn: true, shouldStop: { gate.isQuitting })
                }
                self.sweepTask = sweep
                _ = await sweep.value
                self.sweepTask = nil
            }
            self.finish()
        }
    }

    func cancel() {
        task?.cancel()
    }

    /// Hands progress from the encoder's thread to the main thread.
    private nonisolated func progressHandler(for path: String) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor in self?.progress(fraction, for: path) }
        }
    }

    private func progress(_ fraction: Double, for path: String) {
        guard let index = rows.firstIndex(where: { $0.id == path }), case .working = rows[index].state else { return }
        let clamped = min(1, max(0, fraction))
        rows[index].state = .working(clamped)
        currentFraction = clamped
    }

    private func setState(_ state: RowState, for path: String) {
        guard let index = rows.firstIndex(where: { $0.id == path }) else { return }
        rows[index].state = state
    }

    private func finish() {
        // Videos a Stop left waiting were not touched.
        for path in queue {
            guard let index = rows.firstIndex(where: { $0.id == path }), rows[index].result == nil else { continue }
            rows[index].state = .done(ShrinkResult(path: path, originalBytes: rows[index].candidate.bytes, outcome: .cancelled))
        }
        task = nil
        phase = .finished
    }
}
