import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The size of the folders of one scan, small enough to keep a record for every scan day.
///
/// It holds each folder down to `maxDepth` levels whose size is at least `minimumBytes`, plus the root and its direct
/// subfolders whatever their size. Smaller folders are left out, because they change too little to matter over time.
public struct FolderSizes: Codable, Sendable, Equatable {
    /// How many levels below the root are recorded by default.
    public static let defaultMaxDepth = 4
    /// The smallest folder recorded by default (50 MB).
    public static let defaultMinimumBytes: Int64 = 50_000_000

    /// The folder the scan started from, standardized.
    public let rootPath: String
    /// When the scan was made.
    public let date: Date
    /// The disk the scan was made on, when known; empty otherwise.
    public let volumeID: String
    /// Allocated bytes by folder path, with paths as `ScanTree.path(of:)` writes them.
    public let sizes: [String: Int64]
    /// The smallest folder this record keeps. A folder missing from `sizes` was smaller than this when it was scanned
    /// (if its parent is recorded). Records saved before this was stored use the default.
    public let minimumBytes: Int64

    public init(rootPath: String, date: Date, volumeID: String = "", sizes: [String: Int64],
                minimumBytes: Int64 = FolderSizes.defaultMinimumBytes) {
        self.rootPath = rootPath
        self.date = date
        self.volumeID = volumeID
        self.sizes = sizes
        self.minimumBytes = minimumBytes
    }

    /// Records the folders of a finished scan. See the type's description for which folders are kept. `alwaysInclude`
    /// lists folders that are kept whatever their depth or size, with the folders above them, so a watched folder
    /// always has a size in the record.
    public init(
        tree: ScanTree,
        maxDepth: Int = FolderSizes.defaultMaxDepth,
        minimumBytes: Int64 = FolderSizes.defaultMinimumBytes,
        date: Date = Date(),
        alwaysInclude: [String] = []
    ) {
        var sizes: [String: Int64] = [tree.rootPath: tree.size(ScanTree.root)]
        // Size is a total, so a folder under the minimum has no recorded folder under it either: stop there.
        var pending: [(node: ScanTree.Index, depth: Int)] = [(ScanTree.root, 0)]
        while let (node, depth) = pending.popLast() {
            for child in tree.children(node) where tree.kind(child).isContainer {
                let childDepth = depth + 1
                let size = tree.size(child)
                guard childDepth == 1 || (childDepth <= maxDepth && size >= minimumBytes) else { continue }
                sizes[tree.path(of: child)] = size
                if childDepth < maxDepth && size >= minimumBytes {
                    pending.append((child, childDepth))
                }
            }
        }
        for watched in alwaysInclude {
            var node = tree.index(ofPath: DiskScanner.standardize(watched))
            while let current = node {
                if tree.kind(current).isContainer { sizes[tree.path(of: current)] = tree.size(current) }
                node = tree.parent(current)
            }
        }
        self.init(rootPath: tree.rootPath, date: date, volumeID: tree.volumeID, sizes: sizes, minimumBytes: minimumBytes)
    }

    /// Reads a record saved before `minimumBytes` was stored: the default applies to those.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rootPath = try container.decode(String.self, forKey: .rootPath)
        date = try container.decode(Date.self, forKey: .date)
        volumeID = try container.decode(String.self, forKey: .volumeID)
        sizes = try container.decode([String: Int64].self, forKey: .sizes)
        minimumBytes = try container.decodeIfPresent(Int64.self, forKey: .minimumBytes) ?? FolderSizes.defaultMinimumBytes
    }

    /// The recorded size of the root folder.
    public var rootBytes: Int64? { sizes[rootPath] }

    /// The recorded size of one folder, or nil when it was not recorded (too small, too deep, or not in the scan).
    public func bytes(at path: String) -> Int64? {
        sizes[DiskScanner.standardize(path)]
    }
}

/// The record a growth comparison starts from, and whether it is really about a week ago.
public struct WeekBaseline: Sendable, Equatable {
    public let record: FolderSizes
    /// True when no record is at least six days old, so `record` is the oldest one there is.
    public let isFallback: Bool
}

/// Keeps a short history of folder sizes for each scanned folder, one JSON file per root in `directory`.
///
/// The store keeps the newest `keepCount` records and at most one per calendar day: a newer scan on the same day
/// replaces that day's record. Writes are atomic. A file that cannot be read is treated as empty and is replaced the
/// next time a record is saved.
public struct ScanHistoryStore: Sendable {
    /// How many records are kept per root by default.
    public static let defaultKeepCount = 12
    /// The age a record needs to be a week-ago baseline.
    public static let weekAge: TimeInterval = 6 * 24 * 60 * 60
    /// The most folders whose history is kept by default.
    public static let defaultMaxRoots = 50
    /// How long a folder's history is kept by default (90 days) after its newest record.
    public static let defaultMaxAge: TimeInterval = 90 * 24 * 60 * 60
    static let fileExtension = ".roomyhistory"

    /// The folder the history files are written to.
    public let directory: String
    /// The most records kept per root (at least 1).
    public let keepCount: Int

    /// The folders kept at most (the oldest go first).
    public let maxRoots: Int
    /// How long a folder's history is kept after its newest record.
    public let maxAge: TimeInterval

    public init(directory: String, keepCount: Int = ScanHistoryStore.defaultKeepCount,
                maxRoots: Int = ScanHistoryStore.defaultMaxRoots, maxAge: TimeInterval = ScanHistoryStore.defaultMaxAge) {
        self.directory = directory
        self.keepCount = max(1, keepCount)
        self.maxRoots = max(1, maxRoots)
        self.maxAge = maxAge
    }

    /// The file that holds the history of `root`, named by a hash of its standardized path.
    public func filePath(forRoot root: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in DiskScanner.standardize(root).utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return directory + "/" + String(hash, radix: 16) + Self.fileExtension
    }

    /// The saved records of `root`, newest first. Empty when there are none or the file cannot be read.
    public func records(for root: String) -> [FolderSizes] {
        let root = DiskScanner.standardize(root)
        guard let file = Self.readFile(atPath: filePath(forRoot: root)), file.rootPath == root else { return [] }
        return file.records.sorted { $0.date > $1.date }
    }

    /// Saves a scan's record. A record for the same calendar day is replaced; the oldest records beyond
    /// `keepCount` are dropped. Then folders with no record in the last `maxAge` are removed, and so are the oldest
    /// folders beyond `maxRoots`. The app and the background check both write here, so each write holds an exclusive
    /// lock on the folder, and no two writes can interleave.
    public func append(_ record: FolderSizes, calendar: Calendar = .current) throws {
        let root = DiskScanner.standardize(record.rootPath)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try locked {
            var kept = records(for: root).filter { !calendar.isDate($0.date, inSameDayAs: record.date) }
            kept.append(record)
            kept.sort { $0.date > $1.date }
            kept = Array(kept.prefix(keepCount))

            let data = try JSONEncoder().encode(HistoryFile(version: HistoryFile.currentVersion, rootPath: root, records: kept))
            try data.write(to: URL(fileURLWithPath: filePath(forRoot: root)), options: .atomic)
            prune(now: record.date)
        }
    }

    /// Runs `body` while holding an exclusive lock on the history folder, released when it returns.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        let descriptor = open(directory + "/.lock", O_RDWR | O_CREAT, 0o644)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// Removes the history of roots whose newest record is older than `maxAge` before `now`, then of the oldest roots
    /// beyond `maxRoots`. A file that cannot be read counts as the oldest.
    private func prune(now: Date) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory) else { return }
        var kept: [(path: String, newest: Date)] = []
        for name in names where name.hasSuffix(Self.fileExtension) {
            let path = directory + "/" + name
            let newest = Self.readFile(atPath: path)?.records.map(\.date).max() ?? .distantPast
            if now.timeIntervalSince(newest) > maxAge {
                try? manager.removeItem(atPath: path)
            } else {
                kept.append((path, newest))
            }
        }
        guard kept.count > maxRoots else { return }
        for old in kept.sorted(by: { $0.newest < $1.newest }).prefix(kept.count - maxRoots) {
            try? manager.removeItem(atPath: old.path)
        }
    }

    /// Reads one history file, or nil when it is missing, unreadable or in another format.
    private static func readFile(atPath path: String) -> HistoryFile? {
        guard let data = FileManager.default.contents(atPath: path),
              let file = try? JSONDecoder().decode(HistoryFile.self, from: data),
              file.version == HistoryFile.currentVersion else { return nil }
        return file
    }

    /// The saved record whose date is nearest to `date`, or nil when there are none.
    public func record(for root: String, closestTo date: Date) -> FolderSizes? {
        records(for: root).min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
    }

    /// The newest record at least six days older than `now`. When there is none, the oldest record is returned with
    /// `isFallback` set. A record dated after `now` (the clock went back) never counts as old enough.
    public func weekAgo(for root: String, now: Date) -> WeekBaseline? {
        let saved = records(for: root)
        let cutoff = now.addingTimeInterval(-Self.weekAge)
        if let old = saved.first(where: { $0.date <= cutoff }) {
            return WeekBaseline(record: old, isFallback: false)
        }
        guard let oldest = saved.last else { return nil }
        return WeekBaseline(record: oldest, isFallback: true)
    }

    /// The bytes the history files take on disk, for Settings.
    public func storedBytes() -> Int64 {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory) else { return 0 }
        return names.reduce(Int64(0)) { total, name in
            guard name.hasSuffix(Self.fileExtension),
                  let attributes = try? manager.attributesOfItem(atPath: directory + "/" + name),
                  let size = attributes[.size] as? NSNumber else { return total }
            return total + size.int64Value
        }
    }

    /// The folders that have saved history, as their files name them.
    public func roots() -> [String] {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory) else { return [] }
        return names.filter { $0.hasSuffix(Self.fileExtension) }
            .compactMap { Self.readFile(atPath: directory + "/" + $0)?.rootPath }
    }

    /// The most specific of `roots` that holds `path` (the folder itself or a folder above it), or nil. Used to find the
    /// history of a folder a notice names when no scan is shown.
    public static func root(containing path: String, in roots: [String]) -> String? {
        let target = DiskScanner.standardize(path)
        return roots.map(DiskScanner.standardize)
            .filter { DiskScanner.isInside(target, folder: $0) }
            .max { $0.count < $1.count }
    }

    /// Deletes the saved history of `root`.
    public func remove(root: String) {
        try? locked { try? FileManager.default.removeItem(atPath: filePath(forRoot: root)) }
    }

    /// The on-disk format. Records are newest first.
    struct HistoryFile: Codable {
        static let currentVersion = 1
        let version: Int
        let rootPath: String
        let records: [FolderSizes]
    }
}

/// The sizes of one folder over the saved history, oldest first, for a small chart.
public struct SizeTrend: Sendable, Equatable {
    public struct Point: Sendable, Equatable, Identifiable {
        public var id: Date { date }
        public let date: Date
        public let bytes: Int64
    }

    /// The folder the trend is about.
    public let path: String
    /// One point per record that holds the folder, oldest first.
    public let points: [Point]

    public init(path: String, records: [FolderSizes]) {
        let folder = DiskScanner.standardize(path)
        self.path = folder
        points = records
            .compactMap { record in record.bytes(at: folder).map { Point(date: record.date, bytes: $0) } }
            .sorted { $0.date < $1.date }
    }

    public var isEmpty: Bool { points.isEmpty }
}
