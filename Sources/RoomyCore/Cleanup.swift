import Foundation

public protocol Trasher: Sendable {
    func moveToTrash(path: String) throws -> String?
}

public enum CleanupError: Error, LocalizedError {
    case trashUnavailable
    case blocked(String)

    public var errorDescription: String? {
        switch self {
        case .trashUnavailable: return String(localized: "The Trash is not available on this system.")
        case .blocked(let reason): return reason
        }
    }
}

/// Uses Finder's Trash, so Put Back keeps working.
public struct SystemTrasher: Trasher {
    public init() {}

    public func moveToTrash(path: String) throws -> String? {
        #if os(macOS)
        var resulting: NSURL?
        try FileManager.default.trashItem(at: FileNameBytes.fileURL(path), resultingItemURL: &resulting)
        return (resulting as URL?).map(FileNameBytes.path(of:))
        #else
        throw CleanupError.trashUnavailable
        #endif
    }
}

public struct CleanupItem: Sendable, Equatable {
    public let path: String
    public let bytes: Int64
    public let verdict: SafetyVerdict

    public init(path: String, bytes: Int64, verdict: SafetyVerdict) {
        self.path = path
        self.bytes = bytes
        self.verdict = verdict
    }
}

public struct CleanupResult: Codable, Sendable, Equatable {
    public let path: String
    public let bytes: Int64
    public let trashedTo: String?
    public let error: String?
    /// True when the item was deleted permanently rather than moved to the Trash: Put Back cannot bring it back.
    public let deletedPermanently: Bool

    public init(path: String, bytes: Int64, trashedTo: String?, error: String?, deletedPermanently: Bool = false) {
        self.path = path
        self.bytes = bytes
        self.trashedTo = deletedPermanently ? nil : trashedTo
        self.error = error
        self.deletedPermanently = deletedPermanently
    }

    private enum CodingKeys: String, CodingKey { case path, bytes, trashedTo, error, deletedPermanently }

    /// History lines written before the flag existed read as not deleted permanently.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(path: try c.decode(String.self, forKey: .path), bytes: try c.decode(Int64.self, forKey: .bytes),
                  trashedTo: try c.decodeIfPresent(String.self, forKey: .trashedTo),
                  error: try c.decodeIfPresent(String.self, forKey: .error),
                  deletedPermanently: (try? c.decodeIfPresent(Bool.self, forKey: .deletedPermanently)) ?? false)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(path, forKey: .path)
        try c.encode(bytes, forKey: .bytes)
        try c.encodeIfPresent(trashedTo, forKey: .trashedTo)
        try c.encodeIfPresent(error, forKey: .error)
        if deletedPermanently { try c.encode(true, forKey: .deletedPermanently) }
    }

    public var succeeded: Bool { error == nil }
}

/// The part of RoomyDisk that made a clean, kept in the history. Older history lines have none.
public enum CleanupTool: String, Codable, Sendable, CaseIterable {
    case smartClean, duplicates, uninstaller, spaceHunters, review, quickClean, compress, loginItems, shortcuts, commandLine
    case developerSpace
    /// A folder limit that moved items to the Trash (see `FolderLimitCleaner`).
    case folderLimits
    /// An Auto Clean rule that moved build output or old items to the Trash (see `AutoCleanRunner`).
    case autoClean
    /// Videos re-encoded smaller, with the originals moved to the Trash (see `ShrinkVideosService`).
    case shrinkVideos
}

public struct CleanupReport: Codable, Sendable, Equatable {
    public let date: Date
    public let results: [CleanupResult]
    /// Which tool made the clean. Nil in history written before tools were noted, and for unknown tools.
    public let tool: CleanupTool?

    public init(date: Date, results: [CleanupResult], tool: CleanupTool? = nil) {
        self.date = date
        self.results = results
        self.tool = tool
    }

    private enum CodingKeys: String, CodingKey { case date, results, tool }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decode(Date.self, forKey: .date)
        results = try container.decode([CleanupResult].self, forKey: .results)
        // A tool a newer version wrote is read as unknown rather than dropping the whole line.
        tool = (try? container.decodeIfPresent(String.self, forKey: .tool)).flatMap { $0.flatMap(CleanupTool.init(rawValue:)) }
    }

    public var freedBytes: Int64 { results.filter(\.succeeded).reduce(0) { $0 + $1.bytes } }
    public var succeeded: [CleanupResult] { results.filter(\.succeeded) }
    public var failed: [CleanupResult] { results.filter { !$0.succeeded } }
}

public struct CleanupService: Sendable {
    public let policy: SafetyPolicy
    public let trasher: Trasher
    public let history: CleanupHistory?
    /// Noted with each clean in the history.
    public var tool: CleanupTool?

    /// Tried once, for every item the trasher was refused permission for, all together. The Uninstaller uses
    /// Finder here, so an app installed by an administrator or a protected app container goes to the Trash after
    /// one password prompt from Finder rather than failing.
    public var fallback: BatchTrasher?

    public init(policy: SafetyPolicy = SafetyPolicy(), trasher: Trasher = SystemTrasher(), history: CleanupHistory? = .standard,
                tool: CleanupTool? = nil, fallback: BatchTrasher? = nil) {
        self.policy = policy
        self.trasher = trasher
        self.history = history
        self.tool = tool
        self.fallback = fallback
    }

    public func plan(paths: [String], sizeOf: (String) -> Int64) -> [CleanupItem] {
        Selection.normalized(paths).map { path in
            CleanupItem(path: path, bytes: sizeOf(path), verdict: policy.verdict(for: path))
        }
    }

    /// Moves each item to the Trash unless the policy blocks it. `progress` is called after each item. Items the
    /// Trash refuses for lack of permission are handed to `fallback` together, once, after the others.
    public func execute(_ items: [CleanupItem], progress: ((CleanupResult) -> Void)? = nil) -> CleanupReport {
        var results: [CleanupResult?] = Array(repeating: nil, count: items.count)
        var refused: [Int] = []
        for (index, item) in items.enumerated() {
            let result: CleanupResult
            if case .blocked(let reason) = policy.verdict(for: item.path) {
                result = CleanupResult(path: item.path, bytes: item.bytes, trashedTo: nil, error: reason)
            } else {
                do {
                    let destination = try trasher.moveToTrash(path: item.path)
                    result = CleanupResult(path: item.path, bytes: item.bytes, trashedTo: destination, error: nil)
                } catch {
                    result = CleanupResult(path: item.path, bytes: item.bytes, trashedTo: nil, error: error.localizedDescription)
                    if fallback != nil, Self.isPermissionDenied(error) {
                        results[index] = result
                        refused.append(index)
                        continue
                    }
                }
            }
            results[index] = result
            progress?(result)
        }
        if let fallback, !refused.isEmpty {
            let paths = refused.map { items[$0].path }
            let outcome = fallback.moveToTrash(paths: paths)
            for index in refused {
                let item = items[index]
                if let destination = outcome.moved[item.path] {
                    results[index] = CleanupResult(path: item.path, bytes: item.bytes, trashedTo: destination, error: nil)
                } else if let reason = outcome.error, let earlier = results[index]?.error {
                    results[index] = CleanupResult(path: item.path, bytes: item.bytes, trashedTo: nil, error: earlier + " " + reason)
                }
                if let result = results[index] { progress?(result) }
            }
        }
        let report = CleanupReport(date: Date(), results: results.compactMap { $0 }, tool: tool)
        try? history?.append(report)
        return report
    }

    /// True when the error says the file could not be moved for lack of permission (as opposed to, say, a file
    /// that is gone or a disk that is full).
    public static func isPermissionDenied(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let e = current {
            if e.domain == NSCocoaErrorDomain && (e.code == NSFileWriteNoPermissionError || e.code == NSFileReadNoPermissionError) {
                return true
            }
            if e.domain == NSPOSIXErrorDomain && (e.code == Int(EPERM) || e.code == Int(EACCES)) { return true }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

/// What a `BatchTrasher` did: where each moved path went (nil when the place is unknown), and why the rest did
/// not move, when it knows.
public struct BatchTrashOutcome: Sendable, Equatable {
    public var moved: [String: String?]
    public var error: String?

    public init(moved: [String: String?] = [:], error: String? = nil) {
        self.moved = moved
        self.error = error
    }
}

/// Moves several items to the Trash in one go, such as through Finder, which can ask once for an administrator's
/// password for all of them.
public protocol BatchTrasher: Sendable {
    func moveToTrash(paths: [String]) -> BatchTrashOutcome
}

/// Asks Finder to move items to the Trash, the same as dragging them there: Finder asks for an administrator's
/// password once when an item needs one, and Put Back keeps working. The first time, macOS asks whether
/// RoomyDisk may control Finder (`NSAppleEventsUsageDescription`).
public struct FinderTrasher: BatchTrasher {
    public init() {}

    /// The script gets the paths as arguments, so no path is ever read as AppleScript.
    static let script = [
        "on run argv",
        "set targets to {}",
        "repeat with p in argv",
        "set end of targets to (POSIX file (contents of p)) as alias",
        "end repeat",
        "set out to \"\"",
        // Finder may wait for a password; the default two-minute wait would report a move that still happens.
        "with timeout of 3600 seconds",
        "tell application \"Finder\"",
        "set trashed to delete targets",
        "if class of trashed is not list then set trashed to {trashed}",
        "repeat with t in trashed",
        "set out to out & (POSIX path of (t as alias)) & linefeed",
        "end repeat",
        "end tell",
        "end timeout",
        "return out",
        "end run",
    ]

    public func moveToTrash(paths: [String]) -> BatchTrashOutcome {
        #if os(macOS)
        // AppleScript only takes valid text, so a path with bytes that are not UTF-8 cannot be named to Finder.
        let existing = paths.filter { !FileNameBytes.hasEscapes($0) && FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return BatchTrashOutcome() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = Self.script.flatMap { ["-e", $0] } + existing
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            return BatchTrashOutcome(error: error.localizedDescription)
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let destinations = String(decoding: outData, as: UTF8.self).split(separator: "\n").map {
            DiskScanner.standardize(String($0))
        }
        return Self.outcome(paths: existing, destinations: destinations, status: process.terminationStatus,
                            message: String(decoding: errData, as: UTF8.self),
                            exists: { FileManager.default.fileExists(atPath: $0) })
        #else
        return BatchTrashOutcome(error: CleanupError.trashUnavailable.localizedDescription)
        #endif
    }

    /// Reads what Finder did. A path counts as moved only when it is gone; Finder names the trashed items in the
    /// order given, so the places are matched by position when every item moved.
    static func outcome(paths: [String], destinations: [String], status: Int32, message: String,
                        exists: (String) -> Bool) -> BatchTrashOutcome {
        var result = BatchTrashOutcome()
        let byPosition = destinations.count == paths.count
        for (index, path) in paths.enumerated() where !exists(path) {
            // `.some` keeps the key when the place is unknown; assigning nil would drop it.
            result.moved[path] = .some(byPosition ? destinations[index] : nil)
        }
        if result.moved.count < paths.count {
            result.error = reason(status: status, message: message)
        }
        return result
    }

    /// Why Finder did not move the items. `automationDenied` is the one a retry cannot fix.
    public static let automationDenied = String(localized: "RoomyDisk is not allowed to ask Finder: turn it on in System Settings › Privacy & Security › Automation.")

    static func reason(status: Int32, message: String) -> String {
        if message.contains("-128") { return String(localized: "The password prompt was cancelled.") }
        if message.contains("-1743") { return automationDenied }
        return String(localized: "Finder could not move it either.")
    }
}

public struct CleanupHistory: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static var standard: CleanupHistory {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return CleanupHistory(fileURL: base.appendingPathComponent("Roomy/cleanup-history.jsonl"))
    }

    public func append(_ report: CleanupReport) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(report)
        line.append(0x0A)
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: fileURL)
        }
    }

    public func load() -> [CleanupReport] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(CleanupReport.self, from: Data($0)) }
    }
}
