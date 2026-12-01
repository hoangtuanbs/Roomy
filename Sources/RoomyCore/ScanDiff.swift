import Foundation

/// How one folder's size changed between two recorded scans.
public struct SizeChange: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let oldBytes: Int64
    public let newBytes: Int64

    public init(path: String, oldBytes: Int64, newBytes: Int64) {
        self.path = path
        self.oldBytes = oldBytes
        self.newBytes = newBytes
    }

    /// Positive when the folder grew, negative when it shrank.
    public var delta: Int64 { newBytes - oldBytes }
}

/// What grew or shrank between an older and a newer `FolderSizes` record of the same root.
///
/// A folder present in both records has an exact change. A folder missing from one record counts as 0 there only when
/// its parent is recorded on that side, because then it was too small to be kept. When the parent is missing too, the
/// folder's size is unknown and it is skipped. Changes below the threshold are never reported: the threshold is the
/// larger of `minimumChange` and `minimumShare` of the root's larger recorded size.
public struct ScanDiff: Sendable, Equatable {
    /// Changes smaller than this (10 MB) are not reported by default.
    public static let defaultMinimumChange: Int64 = 10_000_000
    /// Changes smaller than this share of the root's size are not reported by default (1%).
    public static let defaultMinimumShare = 0.01
    /// A parent's change is dropped when one change inside it, in the same direction, explains this much of it.
    static let explainedShare = 0.8

    public let rootPath: String
    /// The date of the older record.
    public let oldDate: Date
    /// The date of the newer record.
    public let newDate: Date
    /// Every folder whose size could be compared, by path. Changes below `threshold` are included here.
    public let changes: [SizeChange]
    /// The change of the root folder, or 0 when it could not be compared.
    public let totalDelta: Int64
    /// The smallest change that is reported.
    public let threshold: Int64

    public init(
        old: FolderSizes,
        new: FolderSizes,
        minimumChange: Int64 = ScanDiff.defaultMinimumChange,
        minimumShare: Double = ScanDiff.defaultMinimumShare
    ) {
        rootPath = old.rootPath
        oldDate = old.date
        newDate = new.date

        var comparable: [SizeChange] = []
        for path in Set(old.sizes.keys).union(new.sizes.keys).sorted() {
            guard let before = Self.size(of: path, in: old), let after = Self.size(of: path, in: new) else { continue }
            comparable.append(SizeChange(path: path, oldBytes: before, newBytes: after))
        }
        changes = comparable
        let rootSize = max(old.rootBytes ?? 0, new.rootBytes ?? 0)
        threshold = max(minimumChange, Int64(Double(rootSize) * minimumShare))
        totalDelta = comparable.first { $0.path == old.rootPath }?.delta ?? 0
    }

    /// The biggest folders that grew, biggest first. Where one folder inside a parent explains most of the parent's
    /// growth, only the inner folder is listed.
    public func grew(limit: Int) -> [SizeChange] {
        mostSpecific(reportable.filter { $0.delta > 0 }, limit: limit)
    }

    /// The biggest folders that shrank, biggest first. Same rules as `grew(limit:)`.
    public func shrank(limit: Int) -> [SizeChange] {
        mostSpecific(reportable.filter { $0.delta < 0 }, limit: limit)
    }

    /// The reported changes of the direct subfolders of `path`, biggest change first.
    public func children(of path: String) -> [SizeChange] {
        let parent = DiskScanner.standardize(path)
        return reportable
            .filter { Self.parentPath(of: $0.path) == parent }
            .sorted { abs($0.delta) != abs($1.delta) ? abs($0.delta) > abs($1.delta) : $0.path < $1.path }
    }

    // MARK: Helpers

    private var reportable: [SizeChange] {
        changes.filter { abs($0.delta) >= threshold && $0.delta != 0 }
    }

    /// Keeps the most specific changes of one direction, sorted by size of change.
    private func mostSpecific(_ candidates: [SizeChange], limit: Int) -> [SizeChange] {
        let kept = candidates.filter { parent in
            !candidates.contains { child in
                child.path != parent.path
                    && child.path.hasPrefix(parent.path == "/" ? "/" : parent.path + "/")
                    && Double(abs(child.delta)) >= Self.explainedShare * Double(abs(parent.delta))
            }
        }
        let sorted = kept.sorted { abs($0.delta) != abs($1.delta) ? abs($0.delta) > abs($1.delta) : $0.path < $1.path }
        return Array(sorted.prefix(max(0, limit)))
    }

    /// The recorded size of `path` in `record`, or nil when it cannot be known (see the type's description).
    private static func size(of path: String, in record: FolderSizes) -> Int64? {
        if let bytes = record.sizes[path] { return bytes }
        guard let parent = parentPath(of: path), record.sizes[parent] != nil else { return nil }
        return 0
    }

    /// The folder above `path`, or nil for "/".
    static func parentPath(of path: String) -> String? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        let parent = path[..<slash]
        return parent.isEmpty ? "/" : String(parent)
    }
}
