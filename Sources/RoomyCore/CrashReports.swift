import Foundation

/// One crash or hang of RoomyDisk that macOS diagnosed (through MetricKit) and handed to the app on its next launch.
/// Reports are kept only when the person turned them on, stay on this Mac, and are only shared when the person copies
/// one and posts it themselves. Paths inside the home folder are shortened to `~`, so the user name never shows.
public struct CrashReport: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case crash, hang
    }

    /// Stable for the same diagnostic, so a payload macOS hands over twice is kept once.
    public let id: String
    public let kind: Kind
    /// When it happened: the end of the period macOS's payload covers, or when the report was read when the payload
    /// has no time. (The name is kept so saved reports still read.)
    public let receivedAt: Date
    /// The RoomyDisk version and build that crashed, such as "0.2.0 (130)"; empty when macOS left it out.
    public let appVersion: String
    /// Such as "macOS 15.2 (24C101)"; empty when macOS left it out.
    public let osVersion: String
    /// One line: what happened, such as "Crash: EXC_BAD_ACCESS (SIGSEGV)" or "Hang: 4 sec".
    public let summary: String
    /// The whole report as it would be shared: a header, the frames of the thread that crashed, then macOS's
    /// diagnostic, all with home folder paths shortened.
    public let text: String

    public init(id: String, kind: Kind, receivedAt: Date, appVersion: String, osVersion: String, summary: String, text: String) {
        self.id = id
        self.kind = kind
        self.receivedAt = receivedAt
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.summary = summary
        self.text = text
    }
}

/// Turns a MetricKit diagnostic payload (`MXDiagnosticPayload.jsonRepresentation()`) into crash reports. It only
/// reads the JSON, so it is tested without MetricKit.
public enum CrashReportParser {
    /// The crashes and hangs in one payload, in the order macOS listed them. Anything it cannot read gives no report.
    /// `receivedAt` is used only when the payload carries no time of its own.
    public static func reports(fromPayload data: Data, receivedAt: Date, homePath: String) -> [CrashReport] {
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let receivedAt = payloadDate(payload["timeStampEnd"]) ?? payloadDate(payload["timeStampBegin"]) ?? receivedAt
        var reports: [CrashReport] = []
        for (key, kind) in [("crashDiagnostics", CrashReport.Kind.crash), ("hangDiagnostics", .hang)] {
            for diagnostic in payload[key] as? [[String: Any]] ?? [] {
                if let report = report(from: diagnostic, kind: kind, receivedAt: receivedAt, homePath: homePath) {
                    reports.append(report)
                }
            }
        }
        return reports
    }

    static func report(from diagnostic: [String: Any], kind: CrashReport.Kind, receivedAt: Date, homePath: String) -> CrashReport? {
        guard let raw = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let rawText = String(data: raw, encoding: .utf8) else { return nil }
        let meta = diagnostic["diagnosticMetaData"] as? [String: Any] ?? [:]
        let version = string(meta["appVersion"])
        let build = string(meta["appBuildVersion"])
        let appVersion = build.isEmpty || build == version ? version : "\(version) (\(build))"
        let osVersion = string(meta["osVersion"])
        let summary = kind == .crash ? crashSummary(meta) : hangSummary(meta)
        let frames = crashedThreadFrames(diagnostic["callStackTree"])

        var lines = ["RoomyDisk \(kind == .crash ? "crash" : "hang") report"]
        lines.append("Summary: \(summary)")
        if !appVersion.isEmpty { lines.append("RoomyDisk: \(appVersion)") }
        if !osVersion.isEmpty { lines.append("System: \(osVersion)") }
        let architecture = string(meta["platformArchitecture"])
        if !architecture.isEmpty { lines.append("Architecture: \(architecture)") }
        let reason = string(meta["terminationReason"])
        if !reason.isEmpty { lines.append("Termination: \(reason)") }
        if !frames.isEmpty {
            lines.append("")
            lines.append("Thread that \(kind == .crash ? "crashed" : "hung"):")
            for (index, frame) in frames.enumerated() { lines.append("\(index)  \(frame)") }
        }
        lines.append("")
        lines.append("Diagnostic from macOS:")
        lines.append(rawText)
        let text = redact(lines.joined(separator: "\n"), homePath: homePath)
        return CrashReport(id: stableID(kind.rawValue + "\n" + rawText), kind: kind, receivedAt: receivedAt,
                           appVersion: appVersion, osVersion: osVersion, summary: summary, text: text)
    }

    /// MetricKit writes its times as "2026-12-22 10:00:00", in the Mac's own time zone.
    static func payloadDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd'T'HH:mm:ssZ"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text.trimmingCharacters(in: .whitespaces)) { return date }
        }
        return nil
    }

    /// "EXC_BAD_ACCESS (SIGSEGV)", from the Mach exception type and the signal numbers macOS gives.
    static func crashSummary(_ meta: [String: Any]) -> String {
        let exception = (meta["exceptionType"] as? NSNumber).map { exceptionNames[$0.intValue] ?? "exception \($0)" }
        let signal = (meta["signal"] as? NSNumber).map { signalNames[$0.intValue] ?? "signal \($0)" }
        switch (exception, signal) {
        case let (exception?, signal?): return "Crash: \(exception) (\(signal))"
        case let (exception?, nil): return "Crash: \(exception)"
        case let (nil, signal?): return "Crash: \(signal)"
        default: return "Crash"
        }
    }

    static func hangSummary(_ meta: [String: Any]) -> String {
        let duration = string(meta["hangDuration"])
        return duration.isEmpty ? "Hang" : "Hang: \(duration)"
    }

    static let exceptionNames: [Int: String] = [
        1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION", 5: "EXC_SOFTWARE",
        6: "EXC_BREAKPOINT", 10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD", 13: "EXC_CORPSE_NOTIFY",
    ]
    static let signalNames: [Int: String] = [
        4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 7: "SIGEMT", 8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV",
        12: "SIGSYS", 13: "SIGPIPE", 15: "SIGTERM",
    ]

    /// The frames of the thread macOS marked as the one that crashed (or the first thread when none is marked),
    /// innermost first, as "RoomyDisk + 0x1a2b". At most 40.
    static func crashedThreadFrames(_ tree: Any?) -> [String] {
        guard let tree = tree as? [String: Any], let stacks = tree["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        var frames: [String] = []
        var level = stack["callStackRootFrames"] as? [[String: Any]] ?? []
        // Each frame's caller is its first sub-frame.
        while let frame = level.first, frames.count < 40 {
            let name = string(frame["binaryName"])
            let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value
            let address = (frame["address"] as? NSNumber)?.uint64Value
            var line = name.isEmpty ? "???" : name
            if let offset { line += " + 0x" + String(offset, radix: 16) } else if let address { line += " 0x" + String(address, radix: 16) }
            frames.append(line)
            level = frame["subFrames"] as? [[String: Any]] ?? []
        }
        return frames
    }

    /// Shortens the home folder to `~`, and any other `/Users/<name>` to `/Users/<user>`, so a shared report never
    /// carries a user name. JSON escapes slashes as `\/`, so both spellings are replaced.
    public static func redact(_ text: String, homePath: String) -> String {
        var text = text
        let end = #"(?=[/\s"\\,:)\]]|$)"#
        var rules: [(String, String)] = []
        let home = homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath
        if home.count > 1 {
            // Only the whole folder: /Users/bob, not the start of /Users/bobby.
            // Case-insensitive, as the Mac's disk is.
            rules.append(("(?i)" + NSRegularExpression.escapedPattern(for: home) + end, "~"))
            rules.append(("(?i)" + NSRegularExpression.escapedPattern(for: home.replacingOccurrences(of: "/", with: "\\/")) + end, "~"))
        }
        // /Users/Shared is the same on every Mac, so it stays. A name may hold spaces, so everything up to the next
        // slash, quote or line end goes.
        rules.append((#"(?i)/Users/(?!Shared"# + end + #")[^/"\\\n]+"#, "/Users/<user>"))
        rules.append((#"(?i)\\/Users\\/(?!Shared"# + end + #")[^/"\\\n]+"#, "\\\\/Users\\\\/<user>"))
        for (pattern, template) in rules {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        return text
    }

    private static func string(_ value: Any?) -> String {
        switch value {
        case let value as String: return value.trimmingCharacters(in: .whitespacesAndNewlines)
        case let value as NSNumber: return value.stringValue
        default: return ""
        }
    }

    /// FNV-1a, 64 bits, in hex: the same text gives the same id on every launch (Swift's `Hasher` does not).
    static func stableID(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}

/// The crash reports kept on this Mac: one JSON file each in a folder of their own. It keeps the newest
/// `limit` reports and those of the last `maxAge`, and never keeps the same report twice.
public struct CrashReportStore: Sendable {
    public let directory: URL
    public let limit: Int
    public let maxAge: TimeInterval

    public init(directory: URL, limit: Int = 20, maxAge: TimeInterval = 90 * 24 * 3600) {
        self.directory = directory
        self.limit = limit
        self.maxAge = maxAge
    }

    public static var standard: CrashReportStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return CrashReportStore(directory: support.appendingPathComponent("RoomyDisk/Crash Reports"))
    }

    /// The kept reports, newest first. Files it cannot read are left out (and left alone).
    public func load() -> [CrashReport] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let decoder = Self.decoder
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(CrashReport.self, from: Data(contentsOf: $0)) }
            .sorted { ($0.receivedAt, $0.id) > ($1.receivedAt, $1.id) }
    }

    /// Keeps the reports never seen before, then drops the old ones. Returns the reports that are new. A report
    /// that was kept once is remembered (`seen.list`), so one the person deleted, or one dropped for its age, does
    /// not come back when macOS hands the same diagnostic over again.
    @discardableResult
    public func add(_ reports: [CrashReport], now: Date = Date()) throws -> [CrashReport] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = Self.encoder
        var seen = seenIDs()
        var added: [CrashReport] = []
        for report in reports where !seen.contains(report.id) && now.timeIntervalSince(report.receivedAt) <= maxAge {
            try encoder.encode(report).write(to: url(for: report.id), options: .atomic)
            seen.insert(report.id)
            added.append(report)
        }
        if !added.isEmpty { try saveSeen(seen) }
        prune(now: now)
        return added.filter { FileManager.default.fileExists(atPath: url(for: $0.id).path) }
    }

    /// The ids of every report kept so far, deleted ones too.
    func seenIDs() -> Set<String> {
        let text = (try? String(contentsOf: seenURL, encoding: .utf8)) ?? ""
        var ids = Set(text.split(whereSeparator: \.isNewline).map(String.init))
        // Reports kept before the list existed count as seen.
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        ids.formUnion(files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) })
        return ids
    }

    private func saveSeen(_ ids: Set<String>) throws {
        // Ids are 16 hex characters; 1000 of them are far more than macOS ever hands back.
        try ids.sorted().suffix(1000).joined(separator: "\n").write(to: seenURL, atomically: true, encoding: .utf8)
    }

    private var seenURL: URL { directory.appendingPathComponent("seen.list") }

    public func delete(id: String) throws {
        let file = url(for: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }

    public func deleteAll() throws {
        for report in load() { try delete(id: report.id) }
    }

    /// Drops reports older than `maxAge`, then all but the newest `limit`.
    func prune(now: Date) {
        let reports = load()
        for (index, report) in reports.enumerated() where index >= limit || now.timeIntervalSince(report.receivedAt) > maxAge {
            try? delete(id: report.id)
        }
    }

    /// The file of the report with this id. Ids are hex, so they make safe file names; anything else is reduced to
    /// its letters and digits.
    public func url(for id: String) -> URL {
        let safe = String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
        return directory.appendingPathComponent((safe.isEmpty ? "report" : safe) + ".json")
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// The link that starts a GitHub issue for a report. It carries only a title and a note to paste the report (the
/// report itself goes on the clipboard), so nothing about the Mac is in the link, and the person sees the report in
/// the issue before they post it.
public enum CrashReportLink {
    public static func newIssueURL(project: URL, report: CrashReport) -> URL? {
        var components = URLComponents(url: project.appendingPathComponent("issues/new"), resolvingAgainstBaseURL: false)
        let title = "\(report.kind == .crash ? "Crash" : "Hang") in RoomyDisk \(report.appVersion.isEmpty ? "" : report.appVersion + " ")– \(report.summary)"
        let body = """
            **What were you doing when it happened?**


            **Report** (RoomyDisk copied it to the clipboard: paste it below, and remove anything you'd rather not share)

            ```

            ```
            """
        components?.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: body),
                                  URLQueryItem(name: "labels", value: "crash")]
        return components?.url
    }
}
