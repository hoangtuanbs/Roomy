import Foundation
import Observation
import RoomyCore

/// "What's in System Data": measures the pieces of the disk overview's hidden space off the main thread and puts
/// them together as they come in. Read-only; each piece links to the tool that handles it.
///
/// Measuring runs inside the sheet's own task (`measure` is awaited from `.task`), so closing the sheet or pressing
/// Refresh cancels exactly the measuring that belongs to it, and a late close can never stop a newer one.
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

    /// Measures every piece again for the disk as it is now, and returns when all are in or the calling task is
    /// cancelled. The scan's results, when there are any, say which folders were already found, so they are not
    /// counted twice, and give the size of folders that are not read because macOS would ask for permission.
    func measure(space: DiskSpace, isWholeDisk: Bool, snapshotCount: Int?, tree: ScanTree?, fullDiskAccess: Bool,
                 home: String) async {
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
        let stop = StopFlag()
        let measurer = SystemDataMeasurer(
            reader: DiskSystemDataReader(fullDiskAccess: fullDiskAccess, home: home), home: home,
            timeLimit: timeLimit, fullDiskAccess: fullDiskAccess,
            scannedPromptingPaths: SystemDataBreakdown.scannedPromptingPaths(tree, home: home),
            isCancelled: { stop.isSet }
        )
        await withTaskCancellationHandler {
            await withTaskGroup(of: SystemDataMeasurement.self) { group in
                for kind in SystemDataKind.measured {
                    group.addTask { await measurer.measure(kind) }
                }
                for await measurement in group {
                    guard current == generation, !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    measurements[measurement.kind] = measurement
                    rebuild()
                }
            }
        } onCancel: {
            // The walks run on threads of their own; this reaches them.
            stop.set()
        }
        guard current == generation else { return }
        phase = measurements.isEmpty ? .idle : .ready
    }

    /// Forgets what was measured, and stops any measuring still coming in from being shown.
    func reset() {
        generation += 1
        measurements = [:]
        breakdown = nil
        phase = .idle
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
