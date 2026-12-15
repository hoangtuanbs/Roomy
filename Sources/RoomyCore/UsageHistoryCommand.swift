import Foundation

/// `roomy-scan history [--days N] [--volume NAME] [--json] [--record]`: prints the daily disk usage RoomyDisk recorded,
/// one table per volume, newest day first. `--record` first adds today's sample when it is missing.
public struct UsageHistoryCommand {
    public struct Options: Equatable {
        public var days: Int = 30
        public var volume: String?
        public var json = false
        public var record = false

        public init(days: Int = 30, volume: String? = nil, json: Bool = false, record: Bool = false) {
            self.days = days
            self.volume = volume
            self.json = json
            self.record = record
        }
    }

    public struct UsageError: LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static let usage = "usage: roomy-scan history [--days N] [--volume NAME] [--json] [--record]"

    public static func options(_ args: [String]) throws -> Options {
        var options = Options()
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--days":
                guard i + 1 < args.count, let days = Int(args[i + 1]), days > 0 else {
                    throw UsageError(message: "--days needs a number of days")
                }
                options.days = days
                i += 1
            case "--volume":
                guard i + 1 < args.count else { throw UsageError(message: "--volume needs a volume name") }
                options.volume = args[i + 1]
                i += 1
            case "--json": options.json = true
            case "--record": options.record = true
            default: throw UsageError(message: "unknown option \(args[i])")
            }
            i += 1
        }
        return options
    }

    public let options: Options
    public let store: UsageHistoryStore
    public let source: any VolumeUsageSource
    public let now: Date

    public init(options: Options, store: UsageHistoryStore = .standard, source: any VolumeUsageSource = SystemVolumeUsageSource(),
                now: Date = Date()) {
        self.options = options
        self.store = store
        self.source = source
        self.now = now
    }

    /// Runs the command, writing to `output`. Returns the exit status.
    public func run(output: (String) -> Void = { print($0) }) -> Int32 {
        if options.record {
            do {
                try store.record(source.read(), now: now)
            } catch {
                output("roomy-scan: could not save the history: \(error.localizedDescription)")
                return 1
            }
        }
        var volumes = store.load().volumes
        if let name = options.volume {
            volumes = volumes.filter { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame || $0.id == name }
            if volumes.isEmpty {
                output("roomy-scan: no history for a volume named \(name)")
                return 1
            }
        }
        let all = Dictionary(volumes.map { ($0.id, $0.samples) }, uniquingKeysWith: { a, _ in a })
        for index in volumes.indices {
            volumes[index].samples = UsageTrend.samples(volumes[index].samples, lastDays: options.days, now: now)
        }
        if options.json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let rows = volumes.map { volume in
                JSONVolume(id: volume.id, name: volume.name, path: volume.path, startup: volume.isStartup,
                           days: volume.samples.map { JSONDay(day: $0.day, total: $0.total, used: $0.used, free: $0.free,
                                                              available: $0.available) })
            }
            if let data = try? encoder.encode(rows) { output(String(decoding: data, as: UTF8.self)) }
            return 0
        }
        if volumes.allSatisfy({ $0.samples.isEmpty }) {
            output("No disk usage recorded in the last \(options.days) days. RoomyDisk records it once a day while it runs.")
            return 0
        }
        for (n, volume) in volumes.enumerated() where !volume.samples.isEmpty {
            if n > 0 { output("") }
            output(Self.table(for: volume, allSamples: all[volume.id] ?? volume.samples, now: now))
        }
        return 0
    }

    /// One volume's samples as a table, newest day first, with a summary line under it worked out over the last 30
    /// days of `allSamples` (all the volume's samples; the table's by default).
    public static func table(for volume: VolumeUsageHistory, allSamples: [UsageSample]? = nil, now: Date) -> String {
        let trendSamples = allSamples ?? volume.samples
        var lines = ["\(volume.name) (\(volume.path))\(volume.isStartup ? ", startup disk" : "")"]
        lines.append(pad("Day", 12) + pad("Used", 12, right: true) + pad("Free", 12, right: true)
                     + pad("Total", 12, right: true) + pad("Change", 12, right: true))
        let samples = volume.samples
        for (index, sample) in samples.enumerated().reversed() {
            var change = ""
            if index > 0 { change = signed(sample.used - samples[index - 1].used) }
            lines.append(pad(sample.day, 12) + pad(ByteFormat.string(sample.used), 12, right: true)
                         + pad(ByteFormat.string(sample.available), 12, right: true)
                         + pad(ByteFormat.string(sample.total), 12, right: true) + pad(change, 12, right: true))
        }
        var summary: [String] = []
        if let growth = UsageTrend.dailyGrowth(trendSamples, overDays: 30, now: now) {
            summary.append("average \(signed(Int64(growth))) a day")
        }
        if let days = UsageTrend.daysUntilFull(trendSamples, now: now) {
            summary.append("full in about \(Int(days)) days at this pace")
        } else if UsageTrend.hasEnoughHistory(trendSamples, now: now) {
            summary.append("not filling up")
        }
        if !summary.isEmpty { lines.append(summary.joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }

    static func signed(_ bytes: Int64) -> String {
        if bytes == 0 { return "0" }
        return (bytes > 0 ? "+" : "-") + ByteFormat.string(abs(bytes))
    }

    private static func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
        let count = text.count
        guard count < width else { return text + " " }
        let space = String(repeating: " ", count: width - count)
        return right ? space + text : text + space
    }

    private struct JSONVolume: Encodable {
        let id: String
        let name: String
        let path: String
        let startup: Bool
        let days: [JSONDay]
    }

    private struct JSONDay: Encodable {
        let day: String
        let total: Int64
        let used: Int64
        let free: Int64
        let available: Int64
    }
}
