import Foundation

/// A folder the user asks RoomyDisk to keep an eye on.
public struct WatchedFolder: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    /// The folder, as the user gave it (it is standardized when it is looked up).
    public var path: String
    /// Alert when the folder is larger than this. Zero or less means no size limit.
    public var thresholdBytes: Int64
    /// Alert when the folder grew by more than this since about a week ago. Nil means no growth alert.
    public var growthBytes: Int64?

    public init(path: String, thresholdBytes: Int64, growthBytes: Int64? = nil) {
        self.path = path
        self.thresholdBytes = thresholdBytes
        self.growthBytes = growthBytes
    }
}

/// The folders to watch. The app keeps this in its defaults.
public struct GrowthAlertRules: Codable, Sendable, Equatable {
    public var folders: [WatchedFolder]

    public init(folders: [WatchedFolder] = []) {
        self.folders = folders
    }
}

/// One alert about one watched folder.
public struct GrowthAlertEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// The folder is now `bytes`, over its `limit`.
        case overLimit(bytes: Int64, limit: Int64)
        /// The folder grew by `delta` since `since`, the date of the baseline record.
        case grew(delta: Int64, since: Date)
    }

    public let path: String
    public let kind: Kind
    /// A short, friendly sentence for a notification, such as "Downloads is now 42 GB, over the 40 GB you set."
    public let message: String
}

/// Decides which watched folders should alert now. At most one alert per folder per day: a size over the limit comes
/// before growth. Folders missing from the record are skipped.
///
/// A folder over its limit alerts once when it crosses the limit. It stays "over" (see `overLimitPaths`) until it drops
/// back under, and only then can it alert again.
public enum GrowthAlert {
    /// At least this long between two alerts for the same folder.
    public static let repeatInterval: TimeInterval = 24 * 60 * 60

    /// Evaluates the rules against a current record.
    public static func evaluate(
        rules: GrowthAlertRules,
        current: FolderSizes,
        weekAgo: FolderSizes?,
        lastAlerts: [String: Date],
        overLimit: Set<String> = [],
        now: Date
    ) -> [GrowthAlertEvent] {
        evaluate(rules: rules, sizeOf: { current.bytes(at: $0) }, weekAgo: weekAgo, lastAlerts: lastAlerts,
                 overLimit: overLimit, now: now)
    }

    /// Evaluates the rules, reading each folder's current size with `sizeOf` (nil when it is not known).
    ///
    /// - Parameters:
    ///   - weekAgo: the baseline record for growth. Growth is skipped for folders it does not have.
    ///   - lastAlerts: when each folder last alerted, by the folder's path as written in the rules. A folder whose
    ///     last alert is in the future (the clock went back) is not held back.
    ///   - overLimit: the folders (as written in the rules) that were already over their limit at the last check. Such a
    ///     folder does not get another size alert until `overLimitPaths` clears it.
    public static func evaluate(
        rules: GrowthAlertRules,
        sizeOf: (String) -> Int64?,
        weekAgo: FolderSizes?,
        lastAlerts: [String: Date],
        overLimit: Set<String> = [],
        now: Date
    ) -> [GrowthAlertEvent] {
        var events: [GrowthAlertEvent] = []
        for folder in rules.folders {
            if let last = lastAlerts[folder.path] {
                let elapsed = now.timeIntervalSince(last)
                if elapsed >= 0 && elapsed < repeatInterval { continue }
            }
            let key = DiskScanner.standardize(folder.path)
            guard let bytes = sizeOf(key) else { continue }
            let name = folderName(folder.path)

            if folder.thresholdBytes > 0, bytes > folder.thresholdBytes, !overLimit.contains(folder.path) {
                let message = String(
                    format: String(localized: "%@ is now %@, over the %@ you set."),
                    name, ByteFormat.string(bytes), ByteFormat.string(folder.thresholdBytes))
                events.append(GrowthAlertEvent(
                    path: folder.path,
                    kind: .overLimit(bytes: bytes, limit: folder.thresholdBytes),
                    message: message))
                continue
            }

            if let growth = folder.growthBytes, growth > 0, let weekAgo, let before = weekAgo.bytes(at: key) {
                let delta = bytes - before
                guard delta > growth else { continue }
                let message = String(
                    format: String(localized: "%@ grew by %@ since %@."),
                    name, ByteFormat.string(delta), weekAgo.date.formatted(date: .abbreviated, time: .omitted))
                events.append(GrowthAlertEvent(
                    path: folder.path,
                    kind: .grew(delta: delta, since: weekAgo.date),
                    message: message))
            }
        }
        return events
    }

    /// The folders (as written in the rules) that are over their size limit now. A folder whose size is not in the
    /// record keeps its `previous` state, so a folder that is missing from one scan is not alerted again when it returns.
    public static func overLimitPaths(rules: GrowthAlertRules, sizeOf: (String) -> Int64?, previous: Set<String>) -> Set<String> {
        var over = Set<String>()
        for folder in rules.folders {
            guard let bytes = sizeOf(DiskScanner.standardize(folder.path)) else {
                if previous.contains(folder.path) { over.insert(folder.path) }
                continue
            }
            if folder.thresholdBytes > 0, bytes > folder.thresholdBytes { over.insert(folder.path) }
        }
        return over
    }

    /// The alert times of the folders that are still watched; the others are dropped, so the saved times do not grow
    /// with every folder ever watched.
    public static func pruned(_ alerts: [String: Date], keeping folders: [WatchedFolder]) -> [String: Date] {
        let watched = Set(folders.map(\.path))
        return alerts.filter { watched.contains($0.key) }
    }

    /// The last part of a folder's path, such as "Downloads"; "/" for the root of the disk.
    static func folderName(_ path: String) -> String {
        let standard = DiskScanner.standardize(path)
        let last = (standard as NSString).lastPathComponent
        return last.isEmpty ? standard : last
    }
}
