import Foundation
import Observation
import RoomyCore

/// "What's in System Data": measures the pieces of the disk overview's hidden space off the main thread and puts
/// them together as they come in. Read-only; each piece links to the tool that handles it.
@MainActor
@Observable
final class SystemDataModel {
    enum Phase: Equatable {
        case idle, measuring, ready
    }

    private(set) var phase: Phase = .idle
    private(set) var breakdown: SystemDataBreakdown?
    /// The scan covers the whole disk, so the unexplained rest is really hidden, not "the rest of the disk".
    private(set) var isWholeDisk = true
    private(set) var hasFullDiskAccess = true
    private var measurements: [SystemDataKind: SystemDataMeasurement] = [:]
    private var task: Task<Void, Never>?
    /// Stops the walks of the last measuring, which run on threads of their own.
    private var stop = StopFlag()
    private var generation = 0
    private var hidden: Int64 = 0
    private var purgeable: Int64 = 0
    private var snapshotCount: Int?
    private var lookup: (String) -> Int64 = { _ in 0 }

    /// How long one piece may be read for.
    var timeLimit: TimeInterval = 20

    /// True while `kind` is still being read.
    func isMeasuring(_ kind: SystemDataKind) -> Bool {
        phase == .measuring && SystemDataKind.measured.contains(kind) && measurements[kind] == nil
    }

    /// Measures every piece again for the disk as it is now. The scan's results, when there are any, say which
    /// folders were already found, so they are not counted twice.
    func load(space: DiskSpace, isWholeDisk: Bool, snapshotCount: Int?, tree: ScanTree?, fullDiskAccess: Bool, home: String) {
        task?.cancel()
        stop.set()
        stop = StopFlag()
        generation += 1
        let current = generation
        self.isWholeDisk = isWholeDisk
        hasFullDiskAccess = fullDiskAccess
        hidden = space.hidden
        purgeable = space.purgeableShown
        self.snapshotCount = snapshotCount
        lookup = tree.map(SystemDataBreakdown.scanLookup) ?? { _ in 0 }
        measurements = [:]
        phase = .measuring
        rebuild()
        let flag = stop
        let measurer = SystemDataMeasurer(reader: DiskSystemDataReader(fullDiskAccess: fullDiskAccess), home: home,
                                          timeLimit: timeLimit, isCancelled: { flag.isSet })
        task = Task {
            await withTaskGroup(of: SystemDataMeasurement.self) { group in
                for kind in SystemDataKind.measured {
                    group.addTask { await measurer.measure(kind) }
                }
                for await measurement in group {
                    guard current == generation else {
                        group.cancelAll()
                        return
                    }
                    measurements[measurement.kind] = measurement
                    rebuild()
                }
            }
            guard current == generation else { return }
            phase = .ready
        }
    }

    func cancel() {
        task?.cancel()
        stop.set()
        generation += 1
        if phase == .measuring { phase = measurements.isEmpty ? .idle : .ready }
    }

    private func rebuild() {
        breakdown = SystemDataBreakdown.make(measurements: Array(measurements.values), hidden: hidden,
                                             purgeable: purgeable, snapshotCount: snapshotCount, foundByScan: lookup)
    }
}

/// A flag the measuring threads read to stop early.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set() { lock.withLock { value = true } }
}
