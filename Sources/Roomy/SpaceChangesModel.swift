import AppKit
import Observation
import RoomyCore

/// State for Space Changes: compares the newest saved size record of the scanned folder with the one from about a
/// week ago, and lists what grew and what shrank. The sheet can drill into a folder, and each row can be shown on the
/// map or in Finder. Nothing here changes a file.
@MainActor
@Observable
final class SpaceChangesModel {
    /// The two records compared, with the change between them and the history for the trend chart.
    struct Comparison: Sendable {
        let root: String
        let newest: FolderSizes
        let baseline: WeekBaseline
        let diff: ScanDiff
        let trend: SizeTrend
        /// How many records are saved for this folder.
        let recordCount: Int
    }

    /// How many changes each list shows at most.
    static let listLimit = 12

    /// The scanned folder the sheet is about, or nil when no folder is scanned.
    private(set) var root: String?
    /// Nil until the history has been read, and when there is nothing to compare yet.
    private(set) var comparison: Comparison?
    /// How many records are saved for the folder, so the sheet can say what is missing.
    private(set) var recordCount = 0
    private(set) var loaded = false
    /// The folder the lists show: the root, or a folder drilled into.
    private(set) var focus: String?

    private let store: ScanHistoryStore
    private var generation = 0

    init(store: ScanHistoryStore = AppEnvironment.scanHistory) {
        self.store = store
    }

    /// Reads the history of `root` off the main thread and compares it. Nil means no folder is scanned.
    func open(root: String?, now: Date = Date()) {
        self.root = root
        focus = root
        comparison = nil
        recordCount = 0
        loaded = false
        generation += 1
        let current = generation
        guard let root else {
            loaded = true
            return
        }
        let store = store
        Task {
            let (result, count) = await Task.detached(priority: .userInitiated) { () -> (Comparison?, Int) in
                let records = store.records(for: root)
                guard records.count >= 2, let newest = records.first,
                      let baseline = store.weekAgo(for: root, now: now), baseline.record.date < newest.date else {
                    return (nil, records.count)
                }
                let comparison = Comparison(root: root, newest: newest, baseline: baseline,
                                            diff: ScanDiff(old: baseline.record, new: newest),
                                            trend: SizeTrend(path: root, records: records), recordCount: records.count)
                return (comparison, records.count)
            }.value
            guard current == generation else { return }
            comparison = result
            recordCount = count
            loaded = true
        }
    }

    /// The change in the root, or nil when there is no comparison.
    var totalDelta: Int64? { comparison?.diff.totalDelta }

    /// The biggest folders inside `focus` that grew, biggest first.
    var grew: [SizeChange] { changes(growing: true) }

    /// The biggest folders inside `focus` that shrank, biggest first.
    var shrank: [SizeChange] { changes(growing: false) }

    private func changes(growing: Bool) -> [SizeChange] {
        guard let comparison, let focus else { return [] }
        if focus == comparison.root {
            return growing ? comparison.diff.grew(limit: Self.listLimit) : comparison.diff.shrank(limit: Self.listLimit)
        }
        let inside = comparison.diff.children(of: focus).filter { growing ? $0.delta > 0 : $0.delta < 0 }
        return Array(inside.prefix(Self.listLimit))
    }

    /// Shows the changes inside `path` in the lists. Only folders inside the root can be shown.
    func drill(into path: String) {
        guard let root, DiskScanner.isInside(path, folder: root) else { return }
        focus = path
    }

    /// Goes back to the changes of the whole root.
    func showAll() {
        focus = root
    }

    /// Whether the lists show something other than the whole root.
    var isDrilled: Bool { focus != nil && focus != root }

    /// The date the comparison is measured from, and whether it is the oldest record rather than one about a week old.
    var baselineDate: Date? { comparison?.baseline.record.date }
    var isFallback: Bool { comparison?.baseline.isFallback ?? false }
}
