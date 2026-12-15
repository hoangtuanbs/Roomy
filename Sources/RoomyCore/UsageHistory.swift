import Foundation

// MARK: Samples

/// One day's reading of one volume: its size, what is free, and what macOS could free on its own.
///
/// Stored with short keys so two years of daily samples for a few disks stay small.
public struct UsageSample: Codable, Sendable, Equatable {
    /// The calendar day the sample belongs to, as `yyyy-MM-dd` in the time zone it was recorded in.
    public var day: String
    /// When the sample was read.
    public var date: Date
    public var total: Int64
    /// Free right now.
    public var free: Int64
    /// Free plus what macOS can free when an app needs room (what Finder calls "available"). Nil when macOS does not say.
    public var important: Int64?

    public init(day: String, date: Date, total: Int64, free: Int64, important: Int64? = nil) {
        self.day = day
        self.date = date
        self.total = max(0, total)
        self.free = min(max(0, free), self.total)
        self.important = important.map { min(max(self.free, $0), self.total) }
    }

    /// Space that macOS reports as available to the user, counting purgeable space, as Finder shows it.
    public var available: Int64 { important ?? free }
    /// Used space as Finder shows it: everything that is not available.
    public var used: Int64 { total - available }
    /// Space macOS frees by itself when it needs room, such as local snapshots and cached iCloud files.
    public var purgeable: Int64 { available - free }

    enum CodingKeys: String, CodingKey {
        case day = "d", date = "at", total = "t", free = "f", important = "i"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(day: try c.decode(String.self, forKey: .day),
                  date: Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .date)),
                  total: try c.decode(Int64.self, forKey: .total),
                  free: try c.decode(Int64.self, forKey: .free),
                  important: try c.decodeIfPresent(Int64.self, forKey: .important))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(day, forKey: .day)
        try c.encode(date.timeIntervalSince1970.rounded(), forKey: .date)
        try c.encode(total, forKey: .total)
        try c.encode(free, forKey: .free)
        try c.encodeIfPresent(important, forKey: .important)
    }
}

/// The daily samples of one volume, kept under the volume's UUID so a renamed volume keeps its history and a volume
/// that is not connected keeps it until it ages out.
public struct VolumeUsageHistory: Codable, Sendable, Equatable, Identifiable {
    /// The volume's UUID, or `path:<mount point>` when macOS gives none.
    public var id: String
    /// The name the volume had when it was last seen.
    public var name: String
    /// The mount point it had when it was last seen.
    public var path: String
    public var isStartup: Bool
    /// When the volume was last read.
    public var lastSeen: Date
    /// Oldest first, at most one per day.
    public var samples: [UsageSample]

    public init(id: String, name: String, path: String, isStartup: Bool, lastSeen: Date, samples: [UsageSample] = []) {
        self.id = id
        self.name = name
        self.path = path
        self.isStartup = isStartup
        self.lastSeen = lastSeen
        self.samples = samples
    }

    public var latest: UsageSample? { samples.last }

    enum CodingKeys: String, CodingKey {
        case id, name, path, isStartup = "startup", lastSeen = "seen", samples
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        isStartup = try c.decodeIfPresent(Bool.self, forKey: .isStartup) ?? false
        lastSeen = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .lastSeen))
        samples = try c.decode([UsageSample].self, forKey: .samples)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(path, forKey: .path)
        if isStartup { try c.encode(true, forKey: .isStartup) }
        try c.encode(lastSeen.timeIntervalSince1970.rounded(), forKey: .lastSeen)
        try c.encode(samples, forKey: .samples)
    }
}

/// Every volume's daily samples. The startup disk comes first, then the others by name.
public struct UsageHistory: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version: Int
    public var volumes: [VolumeUsageHistory]

    public init(volumes: [VolumeUsageHistory] = []) {
        self.version = Self.currentVersion
        self.volumes = volumes
    }

    public var isEmpty: Bool { volumes.allSatisfy { $0.samples.isEmpty } }

    public func volume(_ id: String) -> VolumeUsageHistory? {
        volumes.first { $0.id == id }
    }

    /// Sorts the volumes: the startup disk first, then by name.
    mutating func sortVolumes() {
        volumes.sort { a, b in
            if a.isStartup != b.isStartup { return a.isStartup }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

// MARK: Readings

/// What one volume holds right now, as `UsageHistoryStore.record` stores it.
public struct VolumeUsageReading: Sendable, Equatable {
    public var id: String
    public var name: String
    public var path: String
    public var isStartup: Bool
    public var total: Int64
    public var free: Int64
    public var important: Int64?

    public init(id: String, name: String, path: String, isStartup: Bool, total: Int64, free: Int64, important: Int64? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.isStartup = isStartup
        self.total = total
        self.free = free
        self.important = important
    }

    /// Used space as Finder shows it.
    public var used: Int64 {
        UsageSample(day: "", date: Date(), total: total, free: free, important: important).used
    }
}

/// Reads the volumes whose use is recorded.
public protocol VolumeUsageSource: Sendable {
    func read() -> [VolumeUsageReading]
}

/// Reads the startup disk and every other local disk that can be written to: internal, external and removable drives.
/// Network shares, disk images and read-only volumes are left out. Uses `VolumeLister`, which reads the mount table
/// without contacting any volume, and then asks each local volume for its UUID and capacity.
public struct SystemVolumeUsageSource: VolumeUsageSource {
    public var lister: VolumeLister
    /// The UUID of the volume mounted at a path; nil when macOS gives none.
    public var uuid: @Sendable (String) -> String?
    /// Total, free and available-for-important-usage of the volume mounted at a path.
    public var capacity: @Sendable (String) -> (total: Int64, free: Int64, important: Int64?)?

    public init(lister: VolumeLister = VolumeLister(),
                uuid: @escaping @Sendable (String) -> String? = SystemVolumeUsageSource.systemUUID,
                capacity: @escaping @Sendable (String) -> (total: Int64, free: Int64, important: Int64?)? = SystemVolumeUsageSource.systemCapacity) {
        self.lister = lister
        self.uuid = uuid
        self.capacity = capacity
    }

    public func read() -> [VolumeUsageReading] {
        lister.listNow().compactMap { volume in
            guard Self.isRecorded(volume) else { return nil }
            let isStartup = volume.kind == .startup
            let reading = capacity(volume.path)
            let total = reading?.total ?? volume.totalBytes
            guard total > 0 else { return nil }
            // The startup disk's own UUID belongs to the sealed system snapshot, which changes with every macOS update;
            // the data volume's UUID stays the same.
            let idPath = isStartup && FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : volume.path
            let id = uuid(idPath) ?? uuid(volume.path) ?? "path:" + volume.path
            return VolumeUsageReading(id: id, name: volume.name, path: volume.path, isStartup: isStartup,
                                      total: total, free: reading?.free ?? volume.freeBytes,
                                      important: reading?.important ?? volume.freeBytes)
        }
    }

    /// Whether a listed volume's use is recorded: local, answering, writable, and not a disk image.
    public static func isRecorded(_ volume: MountedVolume) -> Bool {
        guard volume.isResponding else { return false }
        switch volume.kind {
        case .startup: return true
        case .internalOther, .external, .removable: return !volume.isReadOnly
        case .network, .diskImage: return false
        }
    }

    public static let systemUUID: @Sendable (String) -> String? = { path in
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey])
        return values?.volumeUUIDString
    }

    public static let systemCapacity: @Sendable (String) -> (total: Int64, free: Int64, important: Int64?)? = { path in
        #if os(macOS)
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity else { return nil }
        return (Int64(total), Int64(free), values.volumeAvailableCapacityForImportantUsage)
        #else
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity else { return nil }
        return (Int64(total), Int64(free), nil)
        #endif
    }
}

/// Fixed readings, for the tests, the flow test and the screen tour.
public struct FixedVolumeUsageSource: VolumeUsageSource {
    public var readings: [VolumeUsageReading]

    public init(_ readings: [VolumeUsageReading]) {
        self.readings = readings
    }

    public func read() -> [VolumeUsageReading] { readings }
}

// MARK: Store

/// The daily usage history, kept as compact JSON (normally
/// ~/Library/Application Support/RoomyDisk/usage-history.json). One sample per volume per day; samples older than
/// `retentionDays` are dropped when a new one is recorded.
public struct UsageHistoryStore: Sendable {
    /// One sample per day, or one per hour.
    public enum Granularity: Sendable, Equatable {
        case daily, hourly
    }

    /// About two years of daily samples.
    public static let retentionDays = 731
    /// One week of hourly samples.
    public static let hourlyRetentionDays = 7

    public let fileURL: URL
    public var calendar: Calendar
    public var granularity: Granularity

    public init(fileURL: URL, calendar: Calendar = .autoupdatingCurrent, granularity: Granularity = .daily) {
        self.fileURL = fileURL
        self.calendar = calendar
        self.granularity = granularity
    }

    /// The hourly history kept next to this one (`usage-history-hourly.json` beside `usage-history.json`).
    public var hourly: UsageHistoryStore {
        if granularity == .hourly { return self }
        let name = fileURL.deletingPathExtension().lastPathComponent + "-hourly.json"
        return UsageHistoryStore(fileURL: fileURL.deletingLastPathComponent().appendingPathComponent(name),
                                 calendar: calendar, granularity: .hourly)
    }

    /// How long samples are kept: two years daily, one week hourly.
    public var retention: Int {
        granularity == .daily ? Self.retentionDays : Self.hourlyRetentionDays
    }

    /// The key of the period `date` falls in: its day, or its hour.
    public func periodKey(_ date: Date) -> String {
        granularity == .daily ? UsageTrend.dayKey(date, calendar: calendar) : UsageTrend.hourKey(date, calendar: calendar)
    }

    public static var standard: UsageHistoryStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return UsageHistoryStore(fileURL: support.appendingPathComponent("RoomyDisk/usage-history.json"))
    }

    /// The saved history, for showing. Empty when there is no file or it cannot be read. It only reads: a file it
    /// cannot read, or one a newer RoomyDisk wrote, stays where it is, so looking at the history never moves it.
    public func load() -> UsageHistory {
        guard let data = try? Data(contentsOf: fileURL),
              let history = try? JSONDecoder().decode(UsageHistory.self, from: data),
              history.version <= UsageHistory.currentVersion else { return UsageHistory() }
        return history
    }

    /// The saved history, for a change that is saved again; call it holding the lock. A file that cannot be decoded,
    /// or that a newer RoomyDisk wrote, is moved aside (`usage-history.unreadable-<time>.json`) first, so saving
    /// never overwrites it. A file that is there but cannot be read at all (for example its permissions changed)
    /// throws, rather than being taken for an empty history and saved over.
    func loadForWriting() throws -> UsageHistory {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return UsageHistory()
        }
        if let history = try? JSONDecoder().decode(UsageHistory.self, from: data),
           history.version <= UsageHistory.currentVersion {
            return history
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = fileURL.deletingLastPathComponent()
            .appendingPathComponent(fileURL.deletingPathExtension().lastPathComponent + ".unreadable-\(stamp).json")
        try FileManager.default.moveItem(at: fileURL, to: aside)
        return UsageHistory()
    }

    /// Runs `body` holding a lock on the history, so the app and the background check never save over each other's
    /// change. The lock is a file next to the history, released when `body` returns.
    func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lockPath = fileURL.path + ".lock"
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return try body() }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    public func save(_ history: UsageHistory) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(history).write(to: fileURL, options: .atomic)
    }

    /// Removes the whole history.
    public func clear() throws {
        try withLock {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    /// The `yyyy-MM-dd` day of a date in this store's calendar.
    public func dayKey(_ date: Date) -> String {
        UsageTrend.dayKey(date, calendar: calendar)
    }

    /// Adds this hour's sample for each reading, only when `entitlements` include hourly tracking (Premium). Without
    /// it nothing is read from or written to the hourly file and nothing is added.
    @discardableResult
    public func recordHourly(_ readings: [VolumeUsageReading], now: Date = Date(),
                             entitlements: Entitlements) throws -> [String] {
        guard entitlements.allows(.hourlyUsage) else { return [] }
        let store = granularity == .hourly ? self : hourly
        return try store.record(readings, now: now).added
    }

    /// Adds today's sample for each reading that has none yet, updates each volume's name and mount point, drops
    /// samples older than `retentionDays`, and saves. Volumes that are not in `readings` keep their samples.
    /// Returns the history as saved and the ids of the volumes that got a new sample.
    @discardableResult
    public func record(_ readings: [VolumeUsageReading], now: Date = Date()) throws -> (history: UsageHistory, added: [String]) {
        try withLock {
            let saved = try loadForWriting()
            let (history, added) = Self.recording(readings, into: saved, now: now, calendar: calendar,
                                                  retentionDays: retention, period: periodKey)
            if history != saved {
                try save(history)
            }
            return (history, added)
        }
    }

    /// The pure part of `record`: the history with the readings added and old samples dropped.
    public static func recording(_ readings: [VolumeUsageReading], into history: UsageHistory, now: Date,
                                 calendar: Calendar = .current,
                                 retentionDays: Int = UsageHistoryStore.retentionDays,
                                 period: ((Date) -> String)? = nil) -> (UsageHistory, [String]) {
        var history = history
        let today = period?(now) ?? UsageTrend.dayKey(now, calendar: calendar)
        var added: [String] = []
        for reading in readings where reading.total > 0 {
            let sample = UsageSample(day: today, date: now, total: reading.total, free: reading.free, important: reading.important)
            if let index = history.volumes.firstIndex(where: { $0.id == reading.id }) {
                var volume = history.volumes[index]
                volume.name = reading.name
                volume.path = reading.path
                volume.isStartup = reading.isStartup
                volume.lastSeen = max(volume.lastSeen, now)
                if volume.samples.last?.day != today && !volume.samples.contains(where: { $0.day == today }) {
                    volume.samples.append(sample)
                    volume.samples.sort { $0.date < $1.date }
                    added.append(reading.id)
                }
                history.volumes[index] = volume
            } else {
                history.volumes.append(VolumeUsageHistory(id: reading.id, name: reading.name, path: reading.path,
                                                          isStartup: reading.isStartup, lastSeen: now, samples: [sample]))
                added.append(reading.id)
            }
        }
        // Only one volume can be the startup disk: the one read now, when there is one.
        if let startup = readings.first(where: \.isStartup) {
            for index in history.volumes.indices where history.volumes[index].id != startup.id {
                history.volumes[index].isStartup = false
            }
        }
        history = pruned(history, now: now, retentionDays: retentionDays)
        history.sortVolumes()
        return (history, added)
    }

    /// The history without samples older than `retentionDays` before `now`, and without volumes left with no samples.
    public static func pruned(_ history: UsageHistory, now: Date, retentionDays: Int = UsageHistoryStore.retentionDays) -> UsageHistory {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        var history = history
        for index in history.volumes.indices {
            history.volumes[index].samples.removeAll { $0.date < cutoff }
        }
        history.volumes.removeAll { $0.samples.isEmpty }
        return history
    }
}

// MARK: Trend

/// What the daily samples of one volume say: changes over a period, the average growth per day, when the disk would
/// be full at the current pace, and the biggest jumps from one sample to the next.
public enum UsageTrend {
    /// The ranges the history screen offers. The two hourly ones read the hourly history (Premium).
    public enum Range: String, CaseIterable, Sendable, Identifiable {
        case hours24 = "24h", weekHourly = "7d-hourly", week = "7d", month = "30d", quarter = "90d", year = "1y"
        public var id: String { rawValue }

        /// How many days back the range reaches.
        public var days: Int {
            switch self {
            case .hours24: return 1
            case .weekHourly, .week: return 7
            case .month: return 30
            case .quarter: return 90
            case .year: return 365
            }
        }

        /// True for the ranges drawn from hourly readings.
        public var isHourly: Bool { self == .hours24 || self == .weekHourly }
    }

    /// The `yyyy-MM-dd'T'HH` key of a date's hour, always in UTC: local hours repeat when the clocks go back or the
    /// time zone changes, and a repeated key would drop that hour's reading. `calendar` is accepted for symmetry with
    /// `dayKey`; only its calendar system is used.
    public static func hourKey(_ date: Date, calendar: Calendar = .current) -> String {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = utc.dateComponents([.year, .month, .day, .hour], from: date)
        return String(format: "%04d-%02d-%02dT%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0)
    }

    /// One rise from one sample to the next.
    public struct Jump: Sendable, Equatable, Identifiable {
        public var id: String { day }
        /// The day of the later sample.
        public let day: String
        public let date: Date
        /// The day of the sample before it.
        public let previousDate: Date
        public let delta: Int64
        /// How full the disk was after the jump.
        public let used: Int64
    }

    /// The `yyyy-MM-dd` key of a date's day.
    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The samples from the last `days` days up to `now`, oldest first.
    public static func samples(_ samples: [UsageSample], lastDays days: Int, now: Date) -> [UsageSample] {
        let start = now.addingTimeInterval(-Double(days) * 86_400)
        return samples.filter { $0.date >= start && $0.date <= now.addingTimeInterval(86_400) }
    }

    /// How much more is used now than `days` days ago: the latest sample against the oldest sample in the period.
    /// Nil when the period has fewer than two samples.
    public static func change(_ samples: [UsageSample], overDays days: Int, now: Date) -> Int64? {
        let period = self.samples(samples, lastDays: days, now: now)
        guard let first = period.first, let last = period.last, period.count >= 2 else { return nil }
        return last.used - first.used
    }

    /// The average change in used space per day over the last `days` days, by least squares over the samples, so one
    /// odd day does not swing it. Nil with fewer than two samples or when they all fall on the same day.
    public static func dailyGrowth(_ samples: [UsageSample], overDays days: Int = 30, now: Date) -> Double? {
        let period = self.samples(samples, lastDays: days, now: now)
        guard period.count >= 2, let origin = period.first?.date else { return nil }
        let xs = period.map { $0.date.timeIntervalSince(origin) / 86_400 }
        let ys = period.map { Double($0.used) }
        let n = Double(period.count)
        let meanX = xs.reduce(0, +) / n
        let meanY = ys.reduce(0, +) / n
        var covariance = 0.0, variance = 0.0
        for (x, y) in zip(xs, ys) {
            covariance += (x - meanX) * (y - meanY)
            variance += (x - meanX) * (x - meanX)
        }
        guard variance > 0.0001 else { return nil }
        return covariance / variance
    }

    /// The smallest growth per day that counts as filling up (1 MB a day). Below it the disk is called steady.
    public static let minimumGrowthPerDay: Double = 1_000_000

    /// How many days until the disk is full at the average pace of the last `days` days, counted from the latest
    /// sample. Nil when the disk is not filling up (steady or shrinking), or there is too little history (at least
    /// three samples over three days).
    public static func daysUntilFull(_ samples: [UsageSample], overDays days: Int = 30, now: Date) -> Double? {
        let period = self.samples(samples, lastDays: days, now: now)
        guard period.count >= 3, let first = period.first, let last = period.last,
              last.date.timeIntervalSince(first.date) >= 2 * 86_400,
              let growth = dailyGrowth(samples, overDays: days, now: now), growth >= minimumGrowthPerDay
        else { return nil }
        let left = Double(last.available)
        return max(0, left / growth)
    }

    /// The date the disk would be full at the current pace, or nil (see `daysUntilFull`).
    public static func projectedFullDate(_ samples: [UsageSample], overDays days: Int = 30, now: Date) -> Date? {
        guard let last = self.samples(samples, lastDays: days, now: now).last,
              let left = daysUntilFull(samples, overDays: days, now: now) else { return nil }
        return last.date.addingTimeInterval(left * 86_400)
    }

    /// The biggest rises from one sample to the next, largest first. Falls are left out.
    public static func biggestJumps(_ samples: [UsageSample], limit: Int = 5) -> [Jump] {
        guard samples.count >= 2 else { return [] }
        var jumps: [Jump] = []
        for (before, after) in zip(samples, samples.dropFirst()) {
            let delta = after.used - before.used
            guard delta > 0 else { continue }
            jumps.append(Jump(day: after.day, date: after.date, previousDate: before.date, delta: delta, used: after.used))
        }
        jumps.sort { $0.delta != $1.delta ? $0.delta > $1.delta : $0.date > $1.date }
        return Array(jumps.prefix(limit))
    }

    /// The latest change from the sample of the day before: the latest sample against the one before it, when that one
    /// is from the previous calendar day. Nil otherwise.
    public static func lastDayChange(_ samples: [UsageSample], calendar: Calendar = .current) -> Int64? {
        guard samples.count >= 2 else { return nil }
        let last = samples[samples.count - 1], before = samples[samples.count - 2]
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: before.date),
                                           to: calendar.startOfDay(for: last.date)).day ?? 0
        guard days == 1 else { return nil }
        return last.used - before.used
    }

    /// How much used space changed since yesterday's record, for the live reading `live`. Used space is counted as
    /// the history counts it (as Finder does, purgeable space as free), so purgeable space is not taken for growth.
    /// Nil when there is no record from yesterday (after a few days away nothing is said rather than a wrong
    /// "since yesterday"), or when the record is of a disk of another size (the disk was replaced or reformatted).
    public static func changeSinceYesterday(_ samples: [UsageSample], live: DiskSpace, now: Date,
                                            calendar: Calendar = .current) -> Int64? {
        guard let baseline = baseline(samples, now: now, calendar: calendar),
              abs(Double(live.total - baseline.total)) <= Double(baseline.total) * 0.01,
              isYesterday(baseline, now: now, calendar: calendar) else { return nil }
        let liveUsed = live.total - live.availableForImportantUsage
        return liveUsed - baseline.used
    }

    /// The latest sample from a day before `now`'s day, to compare the live reading against. Nil when there is none.
    public static func baseline(_ samples: [UsageSample], now: Date, calendar: Calendar = .current) -> UsageSample? {
        let today = dayKey(now, calendar: calendar)
        return samples.last { $0.day < today }
    }

    /// True when `sample` was taken on the calendar day before `now`'s.
    public static func isYesterday(_ sample: UsageSample, now: Date, calendar: Calendar = .current) -> Bool {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: sample.date),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        return days == 1
    }

    /// True when the last `days` days hold enough samples to say whether the disk is filling up: the same rule
    /// `daysUntilFull` uses (three samples over at least two days).
    public static func hasEnoughHistory(_ samples: [UsageSample], overDays days: Int = 30, now: Date) -> Bool {
        let period = self.samples(samples, lastDays: days, now: now)
        guard period.count >= 3, let first = period.first, let last = period.last else { return false }
        return last.date.timeIntervalSince(first.date) >= 2 * 86_400
    }
}

// MARK: Alerts

/// When to alert about a volume's daily use.
public struct UsageAlertSettings: Sendable, Equatable {
    /// Alert when used space grew by more than `jumpBytes` or `jumpPercent` of the disk, whichever is smaller, in a day.
    public var jumpEnabled: Bool
    public var jumpBytes: Int64
    /// Percent of the disk's size, such as 5.
    public var jumpPercent: Double
    /// Alert when the disk would be full within `fullWithinDays` days at the current pace.
    public var fullEnabled: Bool
    public var fullWithinDays: Int

    public init(jumpEnabled: Bool = true, jumpBytes: Int64 = 10_000_000_000, jumpPercent: Double = 5,
                fullEnabled: Bool = true, fullWithinDays: Int = 30) {
        self.jumpEnabled = jumpEnabled
        self.jumpBytes = jumpBytes
        self.jumpPercent = jumpPercent
        self.fullEnabled = fullEnabled
        self.fullWithinDays = fullWithinDays
    }

    /// The growth in one day that alerts for a disk of `total` bytes: the smaller of the two thresholds that are set.
    public func jumpThreshold(total: Int64) -> Int64 {
        let byPercent = jumpPercent > 0 ? Int64(Double(total) * jumpPercent / 100) : Int64.max
        let byBytes = jumpBytes > 0 ? jumpBytes : Int64.max
        return min(byPercent, byBytes)
    }
}

/// One alert about one volume.
public struct UsageAlertEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Used space grew by `delta` since the day before.
        case jump(delta: Int64)
        /// At the current pace the disk is full in `days` days.
        case fillingUp(days: Int)

        public var key: String {
            switch self {
            case .jump: return "jump"
            case .fillingUp: return "full"
            }
        }
    }

    public let volumeID: String
    public let volumeName: String
    public let kind: Kind
}

/// Decides which volumes should alert after a new sample. At most one alert per volume per day: a jump comes before
/// the filling-up warning. The filling-up warning repeats at most once a week per volume.
public enum UsageAlert {
    public static let fillingUpRepeatDays = 7

    /// - Parameters:
    ///   - lastAlerts: when each volume last alerted, by `"<kind>:<volume id>"` and `"any:<volume id>"`. A time in the
    ///     future (the clock went back) does not hold an alert back.
    ///   - volumes: only these volume ids are looked at; nil for all. Pass the volumes just read, so a disk that is not
    ///     connected does not alert about old samples.
    public static func evaluate(_ history: UsageHistory, settings: UsageAlertSettings, lastAlerts: [String: Date],
                                volumes: Set<String>? = nil, now: Date, calendar: Calendar = .current) -> [UsageAlertEvent] {
        var events: [UsageAlertEvent] = []
        let today = UsageTrend.dayKey(now, calendar: calendar)
        for volume in history.volumes {
            if let volumes, !volumes.contains(volume.id) { continue }
            guard let latest = volume.latest, latest.day == today else { continue }
            // A second of slack: the times are saved as seconds since 1970 and can read back a hair after `now`.
            if let any = lastAlerts["any:" + volume.id], any <= now.addingTimeInterval(1), UsageTrend.dayKey(any, calendar: calendar) == today { continue }

            if settings.jumpEnabled, let delta = UsageTrend.lastDayChange(volume.samples, calendar: calendar),
               delta > 0, delta >= settings.jumpThreshold(total: latest.total) {
                events.append(UsageAlertEvent(volumeID: volume.id, volumeName: volume.name, kind: .jump(delta: delta)))
                continue
            }

            if settings.fullEnabled, settings.fullWithinDays > 0,
               let days = UsageTrend.daysUntilFull(volume.samples, now: now), days <= Double(settings.fullWithinDays) {
                if let last = lastAlerts["full:" + volume.id], last <= now.addingTimeInterval(1),
                   now.timeIntervalSince(last) < Double(fillingUpRepeatDays) * 86_400 { continue }
                events.append(UsageAlertEvent(volumeID: volume.id, volumeName: volume.name,
                                              kind: .fillingUp(days: Int(days.rounded(.down)))))
            }
        }
        return events
    }

    /// The alert times of volumes that are still in the history; the others are dropped.
    public static func pruned(_ lastAlerts: [String: Date], keeping history: UsageHistory) -> [String: Date] {
        let ids = Set(history.volumes.map(\.id))
        return lastAlerts.filter { key, _ in
            guard let colon = key.firstIndex(of: ":") else { return false }
            return ids.contains(String(key[key.index(after: colon)...]))
        }
    }

    /// The alert times with these events noted at `now`.
    public static func noting(_ events: [UsageAlertEvent], in lastAlerts: [String: Date], at now: Date) -> [String: Date] {
        var alerts = lastAlerts
        for event in events {
            alerts["any:" + event.volumeID] = now
            alerts[event.kind.key + ":" + event.volumeID] = now
        }
        return alerts
    }
}

// MARK: Demo data

/// Made-up history for the screen tour and the README pictures: a startup disk that fills up slowly with a few
/// jumps and a cleanup, and an external drive that grows in steps.
public enum UsageHistoryDemo {
    public static func history(now: Date = Date(), days: Int = 400, calendar: Calendar = .current) -> UsageHistory {
        let startupTotal: Int64 = 994_662_584_320
        let backupTotal: Int64 = 2_000_189_177_856
        var startup: [UsageSample] = []
        var backup: [UsageSample] = []
        var used = 380_000_000_000.0
        var backupUsed = 760_000_000_000.0
        for back in stride(from: days, through: 0, by: -1) {
            guard let date = calendar.date(byAdding: .day, value: -back, to: now) else { continue }
            let day = UsageTrend.dayKey(date, calendar: calendar)
            let index = days - back
            // A steady creep with a weekly wave, a few downloads and builds, and a big cleanup.
            used += 620_000_000 + sin(Double(index) / 3.2) * 900_000_000
            if index % 37 == 11 { used += 14_000_000_000 }
            if index % 53 == 20 { used += 8_500_000_000 }
            if index == days - 120 { used -= 60_000_000_000 }
            if index == days - 3 { used += 18_400_000_000 }
            used = min(used, Double(startupTotal) * 0.94)
            let free = Int64(Double(startupTotal) - used)
            let purgeable = Int64(6_000_000_000 + (sin(Double(index) / 5) + 1) * 4_000_000_000)
            startup.append(UsageSample(day: day, date: date, total: startupTotal, free: max(0, free - purgeable),
                                       important: free))
            // The backup drive is plugged in now and then and grows in steps.
            if index % 3 == 0 || back < 10 {
                if index % 30 == 0 { backupUsed += 45_000_000_000 }
                backupUsed += 300_000_000
                let backupFree = Int64(Double(backupTotal) - backupUsed)
                backup.append(UsageSample(day: day, date: date, total: backupTotal, free: backupFree, important: backupFree))
            }
        }
        return UsageHistory(volumes: [
            VolumeUsageHistory(id: "DEMO-STARTUP", name: "Macintosh HD", path: "/", isStartup: true, lastSeen: now, samples: startup),
            VolumeUsageHistory(id: "DEMO-BACKUP", name: "Backup", path: "/Volumes/Backup", isStartup: false, lastSeen: now, samples: backup),
        ])
    }
}

extension UsageHistoryDemo {
    /// Made-up hourly readings for the last `days` days, for the screen tour: the startup disk rises in the working
    /// hours, drops a little at night when caches are purged, and gets one big download.
    public static func hourly(now: Date = Date(), days: Int = 7, calendar: Calendar = .current) -> UsageHistory {
        let total: Int64 = 994_662_584_320
        var used = 790_000_000_000.0
        var samples: [UsageSample] = []
        let hours = days * 24
        for back in stride(from: hours, through: 0, by: -1) {
            let date = now.addingTimeInterval(-Double(back) * 3_600)
            let hour = calendar.component(.hour, from: date)
            let working = (9...18).contains(hour)
            used += working ? 260_000_000 + sin(Double(back) / 2.3) * 180_000_000 : -70_000_000
            if back == 30 { used += 6_400_000_000 }
            if back == 52 { used -= 3_100_000_000 }
            let free = Int64(Double(total) - used)
            samples.append(UsageSample(day: UsageTrend.hourKey(date, calendar: calendar), date: date, total: total,
                                       free: max(0, free - 4_000_000_000), important: free))
        }
        return UsageHistory(volumes: [
            VolumeUsageHistory(id: "DEMO-STARTUP", name: "Macintosh HD", path: "/", isStartup: true, lastSeen: now, samples: samples),
        ])
    }
}
