import Foundation

/// How one folder's size changed between two recorded scans.
public struct SizeChange: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    /// The recorded size before, or 0 when the folder was too small to be recorded then (see `isEstimate`).
    public let oldBytes: Int64
    /// The recorded size after, or 0 when the folder was too small to be recorded then (see `isEstimate`).
    public let newBytes: Int64
    /// True when one side was too small to be recorded, so its size is only known to be under the record's minimum.
    /// Then `delta` is a lower bound: the folder changed by at least this much, in the same direction.
    public let isEstimate: Bool
    /// Positive when the folder grew, negative when it shrank. For an estimate, the smallest change that is certain.
    public let delta: Int64

    public init(path: String, oldBytes: Int64, newBytes: Int64) {
        self.init(path: path, oldBytes: oldBytes, newBytes: newBytes, isEstimate: false, delta: newBytes - oldBytes)
    }

    init(path: String, oldBytes: Int64, newBytes: Int64, isEstimate: Bool, delta: Int64) {
        self.path = path
        self.oldBytes = oldBytes
        self.newBytes = newBytes
        self.isEstimate = isEstimate
        self.delta = delta
    }
}

/// What grew or shrank between an older and a newer `FolderSizes` record of the same root.
///
/// A folder present in both records has an exact change. A folder missing from one record was too small to be kept
/// there, so its size on that side is somewhere under that record's minimum. Its change is then only known as a bound:
/// a folder that appeared (or grew from nothing) counts at least `newBytes - oldMinimum`, and it is reported only when
/// that bound is a growth; one that disappeared counts at least `oldBytes - newMinimum` as a shrink, and only when that
/// bound is a shrink. A folder whose parent is missing too has an unknown size and is skipped. Changes below the
/// threshold are never reported: the threshold is the larger of `minimumChange` and `minimumShare` of the root's larger
/// recorded size. A bound is also reported only when it is bigger than the record's minimum.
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
    /// The smallest size a bound is reported for: the larger minimum of the two records.
    let estimateFloor: Int64

    public init(
        old: FolderSizes,
        new: FolderSizes,
        minimumChange: Int64 = ScanDiff.defaultMinimumChange,
        minimumShare: Double = ScanDiff.defaultMinimumShare
    ) {
        rootPath = old.rootPath
        oldDate = old.date
        newDate = new.date
        estimateFloor = max(old.minimumBytes, new.minimumBytes)

        var comparable: [SizeChange] = []
        for path in Set(old.sizes.keys).union(new.sizes.keys).sorted() {
            switch (old.sizes[path], new.sizes[path]) {
            case let (before?, after?):
                comparable.append(SizeChange(path: path, oldBytes: before, newBytes: after))
            case let (nil, after?):
                // Missing before. Only a folder whose parent was recorded then was too small to be kept.
                guard Self.wasTooSmall(path, in: old) else { continue }
                let growth = after - old.minimumBytes
                if growth > 0 {
                    comparable.append(SizeChange(path: path, oldBytes: 0, newBytes: after, isEstimate: true, delta: growth))
                }
            case let (before?, nil):
                guard Self.wasTooSmall(path, in: new) else { continue }
                let shrink = before - new.minimumBytes
                if shrink > 0 {
                    comparable.append(SizeChange(path: path, oldBytes: before, newBytes: 0, isEstimate: true, delta: -shrink))
                }
            case (nil, nil):
                continue
            }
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

    /// The reported changes of the direct subfolders of `path`, biggest change first. Estimates are marked with
    /// `isEstimate`, so the UI can say "at least".
    public func children(of path: String) -> [SizeChange] {
        let parent = DiskScanner.standardize(path)
        return reportable
            .filter { Self.parentPath(of: $0.path) == parent }
            .sorted { abs($0.delta) != abs($1.delta) ? abs($0.delta) > abs($1.delta) : $0.path < $1.path }
    }

    // MARK: Helpers

    private var reportable: [SizeChange] {
        changes.filter { change in
            guard abs(change.delta) >= threshold, change.delta != 0 else { return false }
            return !change.isEstimate || abs(change.delta) > estimateFloor
        }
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

    /// True when `path` is missing from `record` while its parent is recorded: the folder was then too small to be kept.
    private static func wasTooSmall(_ path: String, in record: FolderSizes) -> Bool {
        guard let parent = parentPath(of: path) else { return false }
        return record.sizes[parent] != nil
    }

    /// The folder above `path`, or nil for "/".
    static func parentPath(of path: String) -> String? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        let parent = path[..<slash]
        return parent.isEmpty ? "/" : String(parent)
    }
}
