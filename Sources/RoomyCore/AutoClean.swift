import Foundation

// MARK: Presets and schedules

/// What an Auto Clean rule looks for in its folders.
public enum AutoCleanPreset: String, Codable, CaseIterable, Sendable {
    /// Build output folders inside projects (node_modules, .build, Pods, target…), each only when a marker file in its
    /// project proves it is build output, and only in projects nobody touched for the rule's days.
    case buildArtifacts
    /// The project folders inside Xcode's DerivedData.
    case xcodeDerivedData
    /// Items in Downloads not used for the rule's days.
    case oldDownloads
    /// Items directly inside a folder the user picks, not used for the rule's days.
    case oldFiles
    /// Simulators Xcode can no longer use (their runtime is gone) and CoreSimulator's caches. Never a simulator Xcode
    /// can still use, one that is running, or anything while Xcode or Simulator is open.
    case xcodeSimulators
    /// Android virtual devices (an `.avd` folder with its `.ini`) and the emulator's cache. Never a device that is
    /// running or in use.
    case androidEmulators

    public var label: String {
        switch self {
        case .buildArtifacts: return String(localized: "Build artifacts")
        case .xcodeDerivedData: return String(localized: "Xcode build data")
        case .oldDownloads: return String(localized: "Old downloads")
        case .oldFiles: return String(localized: "Old files in a folder")
        case .xcodeSimulators: return String(localized: "Xcode simulators")
        case .androidEmulators: return String(localized: "Android emulators")
        }
    }

    /// The days a new rule of this preset starts with.
    public var defaultDays: Int {
        switch self {
        case .buildArtifacts, .xcodeDerivedData, .xcodeSimulators, .androidEmulators: return 14
        case .oldDownloads, .oldFiles: return 30
        }
    }

    /// The command line name: `build`, `xcode`, `downloads`, `files`, `simulators` or `android`.
    public var commandName: String {
        switch self {
        case .buildArtifacts: return "build"
        case .xcodeDerivedData: return "xcode"
        case .oldDownloads: return "downloads"
        case .oldFiles: return "files"
        case .xcodeSimulators: return "simulators"
        case .androidEmulators: return "android"
        }
    }

    public static func named(_ name: String) -> AutoCleanPreset? {
        allCases.first { $0.commandName == name }
    }
}

/// How often a rule runs.
public enum AutoCleanSchedule: String, Codable, CaseIterable, Sendable {
    case daily, weekly, onLaunch

    public var label: String {
        switch self {
        case .daily: return String(localized: "Every day")
        case .weekly: return String(localized: "Every week")
        case .onLaunch: return String(localized: "When RoomyDisk opens")
        }
    }

    /// The time between runs. Nil for `onLaunch`, which runs once per launch.
    public var interval: TimeInterval? {
        switch self {
        case .daily: return 86_400
        case .weekly: return 7 * 86_400
        case .onLaunch: return nil
        }
    }

    /// A run this much early still counts, so a check that comes a few minutes before the day is up does not wait for
    /// the next one.
    public static let slack: TimeInterval = 15 * 60
    /// A rule that runs at launch waits at least this long between runs, so quitting and reopening does not clean twice.
    public static let launchGap: TimeInterval = 3_600

    /// True when a rule on this schedule should run now. A rule that never ran is due at once. A run missed while the
    /// Mac was off or RoomyDisk was closed is caught up at the next check (which happens at launch). A last run in the
    /// future (the clock was set back) counts as due.
    public func isDue(lastRun: Date?, now: Date, atLaunch: Bool) -> Bool {
        guard let lastRun else { return self != .onLaunch || atLaunch }
        if lastRun > now { return self != .onLaunch || atLaunch }
        let elapsed = now.timeIntervalSince(lastRun)
        guard let interval else { return atLaunch && elapsed >= Self.launchGap }
        return elapsed >= interval - Self.slack
    }

    /// When a rule that last ran at `lastRun` is next due; nil for `onLaunch`, which waits for a launch.
    public func nextRun(after lastRun: Date?, now: Date) -> Date? {
        guard let interval else { return nil }
        guard let lastRun, lastRun <= now else { return now }
        return max(now, lastRun.addingTimeInterval(interval - Self.slack))
    }
}

/// What started a run.
public enum AutoCleanTrigger: String, Codable, Sendable {
    case schedule, launch, manual, commandLine
}

// MARK: Rules

/// What a run does with each item it takes.
public enum AutoCleanAction: String, Codable, CaseIterable, Sendable {
    /// Moved to the Trash, where Put Back restores it. The default.
    case trash
    /// Removed at once and for good, but only in the folders the user confirmed for it one by one
    /// (`AutoCleanRule.deleteConfirmedFolders`); elsewhere the item still goes to the Trash.
    case deletePermanently

    public var label: String {
        switch self {
        case .trash: return String(localized: "Move to the Trash")
        case .deletePermanently: return String(localized: "Delete permanently")
        }
    }
}

/// A folder (or several) that RoomyDisk cleans by itself, what it cleans there and when. Off until the user turns it
/// on after seeing a preview (`confirmedAt`). Items go to the Trash, unless the action is to delete permanently and the
/// item's folder is one the user confirmed for that.
public struct AutoCleanRule: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var preset: AutoCleanPreset
    /// The folders looked in, standardized: project roots for build artifacts, the folder itself for the others.
    public var folders: [String]
    /// Only items (and, for build artifacts, projects) not changed for this many days are cleaned. At least 1.
    public var olderThanDays: Int
    public var schedule: AutoCleanSchedule
    /// Runs by itself only when on and confirmed.
    public var enabled: Bool
    /// When the user saw the preview and said yes. Nil until then, and again after the folders or the kind change.
    public var confirmedAt: Date?
    /// How many folder levels below each root are searched for projects. Build artifacts only.
    public var maxDepth: Int
    /// The build output folders this rule cleans. Build artifacts only.
    public var outputKinds: [ProjectOutputKind]
    /// The run cleans only when at least this much would be freed. 0 cleans whatever is found.
    public var minimumBytes: Int64
    /// What a run does with what it takes. Trash unless the user chose otherwise.
    public var action: AutoCleanAction
    /// The rule folders the user confirmed, one by one, for deleting permanently. Items found elsewhere go to the
    /// Trash. Cleared, and the action set back to the Trash, whenever the folders, the action or what the rule takes
    /// changes, or the rule is turned off. Never empty while the action deletes.
    public var deleteConfirmedFolders: [String]

    /// The build outputs a new rule cleans: rebuilt from the project by its own tool. Virtual environments and
    /// Composer's vendor folder are left out, since they can hold things installed by hand.
    public static let defaultOutputKinds: [ProjectOutputKind] = [
        .nodeModules, .nextBuild, .nuxtBuild, .target, .swiftBuild, .gradleBuild, .gradleCache, .pycache, .pods,
        .derivedData, .dartTool,
    ]
    public static let defaultMaxDepth = 6

    public init(id: UUID = UUID(), preset: AutoCleanPreset, folders: [String], olderThanDays: Int? = nil,
                schedule: AutoCleanSchedule = .daily, enabled: Bool = false, confirmedAt: Date? = nil,
                maxDepth: Int = AutoCleanRule.defaultMaxDepth, outputKinds: [ProjectOutputKind] = AutoCleanRule.defaultOutputKinds,
                minimumBytes: Int64 = 0, action: AutoCleanAction = .trash, deleteConfirmedFolders: [String] = []) {
        self.id = id
        self.preset = preset
        var seen = Set<String>()
        self.folders = folders.map(DiskScanner.standardize).filter { seen.insert($0).inserted }
        self.olderThanDays = max(1, olderThanDays ?? preset.defaultDays)
        self.schedule = schedule
        self.enabled = enabled
        self.confirmedAt = confirmedAt
        self.maxDepth = min(12, max(1, maxDepth))
        self.outputKinds = ProjectOutputKind.allCases.filter { outputKinds.contains($0) }
        self.minimumBytes = max(0, minimumBytes)
        self.action = action
        // Only folders of the rule, and only while the action deletes.
        let standardized = Set(deleteConfirmedFolders.map(DiskScanner.standardize))
        self.deleteConfirmedFolders = action == .deletePermanently ? self.folders.filter { standardized.contains($0) } : []
        // Deleting with no folder confirmed for it is the Trash.
        self.action = self.deleteConfirmedFolders.isEmpty ? .trash : action
    }

    /// True when the item at `path`, found in `root`, is deleted permanently rather than moved to the Trash: the action
    /// deletes, the user confirmed that very folder for deleting, and every other folder of the rule that holds the
    /// item was confirmed too (so a folder left unticked inside a ticked one keeps going to the Trash). The rule need
    /// not be on: the per-folder sheet is its own confirmation, and previews say "deleted permanently" from then on.
    public func deletesPermanently(_ path: String, inRoot root: String) -> Bool {
        guard action == .deletePermanently else { return false }
        let root = DiskScanner.standardize(root), path = DiskScanner.standardize(path)
        guard deleteConfirmedFolders.contains(root), SafetyPolicy.isSameOrInside(path, root) else { return false }
        return folders.allSatisfy { folder in
            !(SafetyPolicy.isSameOrInside(path, folder) || SafetyPolicy.isSameOrInside(folder, path))
                || deleteConfirmedFolders.contains(folder)
        }
    }

    /// True when a run would delete anything at all.
    public var deletesAnywhere: Bool { action == .deletePermanently && !deleteConfirmedFolders.isEmpty }

    /// Why `folder` cannot join a rule that already looks in `others`: one folder inside another would let the same
    /// item be found twice, under two different confirmations.
    public static func nestingProblem(folder: String, others: [String]) -> String? {
        let folder = DiskScanner.standardize(folder).lowercased()
        for other in others.map({ DiskScanner.standardize($0).lowercased() }) where other != folder {
            if SafetyPolicy.isSameOrInside(folder, other) || SafetyPolicy.isSameOrInside(other, folder) {
                return String(localized: "This folder is inside another folder of the rule, or holds one. Use one of them.")
            }
        }
        return nil
    }

    /// The rule as edited from `old`: when the edit changes which folders are looked in, the action, or widens what is
    /// taken, the folders confirmed for deleting are cleared, so deleting has to be confirmed again.
    public func clearingDeleteConfirmations(from old: AutoCleanRule) -> AutoCleanRule {
        let widened = folders != old.folders || preset != old.preset || action != old.action
            || !Set(outputKinds).isSubset(of: Set(old.outputKinds)) || olderThanDays < old.olderThanDays
            || maxDepth > old.maxDepth
        guard widened, !deleteConfirmedFolders.isEmpty else { return self }
        var copy = self
        copy.deleteConfirmedFolders = []
        copy.action = .trash
        return copy
    }

    /// The preset's rule with its usual folders under `home`. Build artifacts start with the usual project folders that
    /// exist (not Documents or Desktop); old files start with none, for the user to pick.
    public static func make(_ preset: AutoCleanPreset, home: String) -> AutoCleanRule {
        let home = DiskScanner.standardize(home)
        let folders: [String]
        switch preset {
        case .buildArtifacts:
            folders = OldProjectFinder.defaultRoots(homePath: home).filter {
                !["documents", "desktop"].contains(($0 as NSString).lastPathComponent.lowercased())
            }
        case .xcodeDerivedData: folders = [xcodeDerivedDataPath(home: home)]
        case .oldDownloads: folders = [home + "/Downloads"]
        case .oldFiles: folders = []
        case .xcodeSimulators, .androidEmulators:
            // The usual folders that exist; the first one even when it does not, so the rule says what it looks for.
            let usual = fixedFolders(preset, home: home)
            let existing = usual.filter { DirectoryReader.entry(atPath: $0)?.kind == .directory }
            folders = existing.isEmpty ? Array(usual.prefix(1)) : existing
        }
        return AutoCleanRule(preset: preset, folders: folders)
    }

    /// The only folders a simulator or emulator rule may look in. Empty for the other presets.
    public static func fixedFolders(_ preset: AutoCleanPreset, home: String) -> [String] {
        let home = DiskScanner.standardize(home)
        switch preset {
        case .xcodeSimulators:
            return [home + "/Library/Developer/CoreSimulator/Devices", home + "/Library/Developer/CoreSimulator/Caches"]
        case .androidEmulators:
            return [home + "/.android/avd", home + "/.android/cache"]
        default:
            return []
        }
    }

    public static func xcodeDerivedDataPath(home: String) -> String {
        DiskScanner.standardize(home) + "/Library/Developer/Xcode/DerivedData"
    }

    /// Runs by itself: on, confirmed after a preview, with a folder to look in.
    public var isActive: Bool { enabled && confirmedAt != nil && !folders.isEmpty }

    /// A name for lists and notices, such as "Build artifacts · Developer, Projects".
    public var title: String {
        let names = folders.map { ($0 as NSString).lastPathComponent }
        if names.isEmpty || preset == .xcodeDerivedData || preset == .oldDownloads || preset == .xcodeSimulators
            || preset == .androidEmulators { return preset.label }
        return preset.label + " · " + names.joined(separator: ", ")
    }

    /// A copy whose folders or kind changed: it needs a new preview before it runs by itself again.
    public func needingConfirmation() -> AutoCleanRule {
        var copy = self
        copy.enabled = false
        copy.confirmedAt = nil
        copy.deleteConfirmedFolders = []
        copy.action = .trash
        return copy
    }

    /// Why `folder` cannot be cleaned by a rule of `preset`, or nil when it can. The rules of Folder Limits apply (not
    /// the whole disk, the home folder or its Library, nothing the safety rules block, no link, package or file), and
    /// only the Xcode preset may look inside Library, at DerivedData itself.
    public static func validate(folder rawFolder: String, preset: AutoCleanPreset, policy: SafetyPolicy) -> String? {
        let folder = DiskScanner.standardize(rawFolder)
        let fixed = fixedFolders(preset, home: policy.homePath) + fixedFolders(preset, home: policy.resolvedHomePath)
        if !fixed.isEmpty {
            // Simulators and emulators: exactly their own folders, as real folders (not links to somewhere else).
            let spelled = folder.lowercased()
            guard fixed.contains(where: { $0.lowercased() == spelled }) else {
                return preset == .xcodeSimulators
                    ? String(localized: "This is not Xcode's simulator folder.")
                    : String(localized: "This is not the Android emulator folder.")
            }
            guard let entry = DirectoryReader.entry(atPath: folder) else { return String(localized: "This folder does not exist.") }
            guard entry.kind == .directory else { return String(localized: "This is a link or a file, not a folder.") }
            return nil
        }
        if let reason = FolderLimitRule.validate(folder: folder, policy: policy) { return reason }
        let library = (policy.homePath + "/Library").lowercased()
        let realLibrary = (policy.resolvedHomePath + "/Library").lowercased()
        let spellings = [folder, SafetyPolicy.realPath(folder) ?? folder].map { $0.lowercased() }
        let inLibrary = spellings.contains { SafetyPolicy.isSameOrInside($0, library) || SafetyPolicy.isSameOrInside($0, realLibrary) }
        if preset == .xcodeDerivedData {
            let derived = xcodeDerivedDataPath(home: policy.homePath).lowercased()
            let realDerived = xcodeDerivedDataPath(home: policy.resolvedHomePath).lowercased()
            guard spellings.contains(where: { $0 == derived || $0 == realDerived }) else {
                return String(localized: "This is not Xcode's DerivedData folder.")
            }
            return nil
        }
        if inLibrary {
            return String(localized: "Apps keep their data in Library, so Auto Clean does not look there. Use the Xcode preset for DerivedData.")
        }
        return nil
    }

    /// A UUID that depends only on `text` (two FNV-1a hashes).
    static func stableID(_ text: String) -> UUID {
        func fnv(_ seed: UInt64) -> UInt64 {
            var hash = seed
            for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
            return hash
        }
        let a = fnv(0xcbf29ce484222325), b = fnv(0x84222325cbf29ce4)
        let bytes = (0..<8).map { UInt8(truncatingIfNeeded: a >> ($0 * 8)) } + (0..<8).map { UInt8(truncatingIfNeeded: b >> ($0 * 8)) }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The rule in one entry of the rules file, or nil when this version cannot take it whole: it does not decode, or
    /// it names an action or a build folder kind this version does not know (a newer version wrote it). Such an entry
    /// is not run and is written back unchanged.
    static func readable(_ entry: Any) -> AutoCleanRule? {
        guard let object = entry as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object),
              let rule = try? JSONDecoder.autoClean.decode(AutoCleanRule.self, from: data) else { return nil }
        if let action = object["action"], (action as? String).flatMap(AutoCleanAction.init(rawValue:)) == nil { return nil }
        if let kinds = object["outputKinds"] {
            guard let names = kinds as? [String], names.allSatisfy({ ProjectOutputKind(rawValue: $0) != nil }) else { return nil }
        }
        return rule
    }

    /// The keys this version reads and writes.
    static let knownKeys: Set<String> = Set(CodingKeys.allCases.map(\.rawValue))

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id, preset, folders, olderThanDays, schedule, enabled, confirmedAt, maxDepth, outputKinds, minimumBytes
        case action, deleteConfirmedFolders
    }

    /// Keys an older version did not write take their defaults. A rule without a known preset fails to decode, and
    /// output kinds a newer version wrote that this one does not know are dropped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let preset = try c.decode(AutoCleanPreset.self, forKey: .preset)
        let kinds = (try? c.decodeIfPresent([String].self, forKey: .outputKinds))?.compactMap(ProjectOutputKind.init(rawValue:))
        self.init(
            // Without a readable id, one made from the rule itself, so every read of the file gives the same id.
            id: (try? c.decodeIfPresent(UUID.self, forKey: .id))
                ?? Self.stableID(preset.rawValue + "\u{0}" + ((try? c.decodeIfPresent([String].self, forKey: .folders)) ?? []).joined(separator: "\u{0}")),
            preset: preset,
            folders: (try? c.decodeIfPresent([String].self, forKey: .folders)) ?? [],
            olderThanDays: try? c.decodeIfPresent(Int.self, forKey: .olderThanDays),
            schedule: (try? c.decodeIfPresent(AutoCleanSchedule.self, forKey: .schedule)) ?? .daily,
            enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false,
            confirmedAt: try? c.decodeIfPresent(Date.self, forKey: .confirmedAt),
            maxDepth: (try? c.decodeIfPresent(Int.self, forKey: .maxDepth)) ?? Self.defaultMaxDepth,
            outputKinds: kinds ?? Self.defaultOutputKinds,
            minimumBytes: (try? c.decodeIfPresent(Int64.self, forKey: .minimumBytes)) ?? 0,
            // An action this version does not know is read as the Trash, never as deleting.
            action: (try? c.decodeIfPresent(AutoCleanAction.self, forKey: .action)) ?? .trash,
            deleteConfirmedFolders: (try? c.decodeIfPresent([String].self, forKey: .deleteConfirmedFolders)) ?? []
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(preset, forKey: .preset)
        try c.encode(folders, forKey: .folders)
        try c.encode(olderThanDays, forKey: .olderThanDays)
        try c.encode(schedule, forKey: .schedule)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(confirmedAt, forKey: .confirmedAt)
        try c.encode(maxDepth, forKey: .maxDepth)
        try c.encode(outputKinds.map(\.rawValue), forKey: .outputKinds)
        try c.encode(minimumBytes, forKey: .minimumBytes)
        try c.encode(action, forKey: .action)
        try c.encode(deleteConfirmedFolders, forKey: .deleteConfirmedFolders)
    }
}

// MARK: Store

/// The Auto Clean rules, as JSON (normally ~/Library/Application Support/RoomyDisk/auto-clean.json).
public struct AutoCleanStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static var standard: AutoCleanStore {
        AutoCleanStore(fileURL: AutoCleanLog.supportFolder.appendingPathComponent("auto-clean.json"))
    }

    /// The saved rules. A rule that cannot be read is left out here, and kept in the file by `save`.
    public func load() -> [AutoCleanRule] {
        entries().compactMap(AutoCleanRule.readable)
    }

    /// The entries of the file, or none when it is missing or not a list.
    private func entries() -> [Any] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [Any] ?? []
    }

    /// True when the file is there but is not a list of rules at all. `save` keeps a copy of it before writing.
    public var isDamaged: Bool {
        guard let data = try? Data(contentsOf: fileURL) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) as? [Any] == nil
    }

    /// The entries of the file this version cannot read (a rule of a newer version, or a broken one), as they are.
    func unreadableEntries() -> [Any] {
        entries().filter { AutoCleanRule.readable($0) == nil }
    }

    /// Saves `rules`. Entries of the file this version cannot read are written back unchanged after them, so saving
    /// never loses a rule a newer version made. A file that is not a list of rules is first copied beside itself
    /// (auto-clean.json.damaged-<time>), and the copy's path is returned; nil otherwise.
    @discardableResult
    public func save(_ rules: [AutoCleanRule]) throws -> String? {
        let manager = FileManager.default
        try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var backup: String?
        if isDamaged {
            let copy = fileURL.path + ".damaged-" + String(Int(Date().timeIntervalSince1970))
            try manager.copyItem(atPath: fileURL.path, toPath: copy)
            backup = copy
        }
        let old = backup == nil ? entries() : []
        let kept = old.filter { AutoCleanRule.readable($0) == nil }
        // Keys a newer version added to a rule this one reads are kept: the rule is written over its old entry.
        var oldByID: [String: [String: Any]] = [:]
        for entry in old {
            if let object = entry as? [String: Any], let rule = AutoCleanRule.readable(object) { oldByID[rule.id.uuidString] = object }
        }
        var data = try JSONEncoder.autoClean.encode(rules)
        if !kept.isEmpty || !oldByID.isEmpty, let encoded = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            let merged: [Any] = encoded.map { object in
                guard let id = object["id"] as? String, let previous = oldByID[id] else { return object }
                // Only keys this version does not know: a known key it left out (confirmedAt after turning off) stays out.
                let unknown = previous.filter { AutoCleanRule.knownKeys.contains($0.key) == false }
                return object.merging(unknown) { mine, _ in mine }
            }
            data = try JSONSerialization.data(withJSONObject: merged + kept, options: [.prettyPrinted, .sortedKeys])
        }
        try data.write(to: fileURL, options: .atomic)
        return backup
    }
}

/// Reads one element at a time, so a single bad entry does not lose the rest.
struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

extension JSONEncoder {
    static var autoClean: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var autoClean: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: Log

/// An item a run moved to the Trash, or deleted permanently.
public struct AutoCleanTrashed: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let bytes: Int64
    /// Where it is in the Trash, when known. Always nil for an item deleted permanently.
    public let trashedTo: String?
    /// True when the item was deleted permanently: it is not in the Trash and cannot be put back.
    public let deletedPermanently: Bool

    public init(path: String, bytes: Int64, trashedTo: String?, deletedPermanently: Bool = false) {
        self.path = path
        self.bytes = bytes
        self.trashedTo = deletedPermanently ? nil : trashedTo
        self.deletedPermanently = deletedPermanently
    }

    private enum CodingKeys: String, CodingKey { case path, bytes, trashedTo, deletedPermanently }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(path: try c.decode(String.self, forKey: .path), bytes: try c.decode(Int64.self, forKey: .bytes),
                  trashedTo: try? c.decodeIfPresent(String.self, forKey: .trashedTo),
                  deletedPermanently: (try? c.decodeIfPresent(Bool.self, forKey: .deletedPermanently)) ?? false)
    }
}

/// An item a plan or a run left alone, and why.
public struct AutoCleanSkip: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path + "\u{0}" + reason }
    public let path: String
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

/// One run of one rule: what went to the Trash and what was left alone.
public struct AutoCleanLogEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let date: Date
    public let ruleID: UUID
    public let ruleTitle: String
    public let preset: AutoCleanPreset
    public let trigger: AutoCleanTrigger
    public let trashed: [AutoCleanTrashed]
    public let skipped: [AutoCleanSkip]

    public init(id: UUID = UUID(), date: Date, ruleID: UUID, ruleTitle: String, preset: AutoCleanPreset,
                trigger: AutoCleanTrigger, trashed: [AutoCleanTrashed], skipped: [AutoCleanSkip]) {
        self.id = id
        self.date = date
        self.ruleID = ruleID
        self.ruleTitle = ruleTitle
        self.preset = preset
        self.trigger = trigger
        self.trashed = trashed
        self.skipped = skipped
    }

    public var freedBytes: Int64 { trashed.reduce(0) { $0 + $1.bytes } }
    /// The items deleted permanently rather than moved to the Trash.
    public var deletedCount: Int { trashed.filter(\.deletedPermanently).count }
    /// True when the run moved or left out anything worth showing.
    public var isEmpty: Bool { trashed.isEmpty && skipped.isEmpty }
}

/// The record of Auto Clean runs, as JSON (normally ~/Library/Application Support/RoomyDisk/auto-clean-log.json).
/// Runs older than 90 days are dropped, and no more than the last 1,000 are kept.
public struct AutoCleanLog: Sendable {
    public let fileURL: URL
    public static let maximumAge: TimeInterval = 90 * 86_400
    public static let maximumCount = 1_000

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    static var supportFolder: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return support.appendingPathComponent("RoomyDisk")
    }

    public static var standard: AutoCleanLog {
        AutoCleanLog(fileURL: supportFolder.appendingPathComponent("auto-clean-log.json"))
    }

    /// The runs, oldest first. Empty when there is no file. An entry that cannot be read is left out.
    public func load() -> [AutoCleanLogEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder.autoClean.decode([Lossy<AutoCleanLogEntry>].self, from: data))?.compactMap(\.value) ?? []
    }

    /// Adds a run and drops what is too old or too many.
    public func append(_ entry: AutoCleanLogEntry, now: Date = Date()) throws {
        let entries = Self.trimmed(load() + [entry], now: now)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder.autoClean.encode(entries).write(to: fileURL, options: .atomic)
    }

    /// Takes the run lock beside the log, so the app and the background check never run rules at the same time.
    /// Returns the lock to hand back to `unlock`, or nil when another process holds it.
    public func lock() -> Int32? {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(fileURL.path + ".lock", O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    public func unlock(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// The entries in date order, without those older than `maximumAge`, and only the newest `maximumCount`.
    public static func trimmed(_ entries: [AutoCleanLogEntry], now: Date,
                               maximumAge: TimeInterval = maximumAge, maximumCount: Int = maximumCount) -> [AutoCleanLogEntry] {
        let cutoff = now.addingTimeInterval(-maximumAge)
        let kept = entries.filter { $0.date >= cutoff }.sorted { $0.date < $1.date }
        return Array(kept.suffix(maximumCount))
    }

    /// When each rule last ran by itself (on its schedule or at launch), by rule id. Runs from the preview or Run Now
    /// do not move the schedule.
    /// Runs dated after `now` (logged while the clock was wrong) are left out, so one wrong date does not make a rule
    /// due at every check until that date comes.
    public static func lastRuns(in entries: [AutoCleanLogEntry], now: Date) -> [UUID: Date] {
        var last: [UUID: Date] = [:]
        for entry in entries where (entry.trigger == .schedule || entry.trigger == .launch) && entry.date <= now {
            last[entry.ruleID] = max(last[entry.ruleID] ?? .distantPast, entry.date)
        }
        return last
    }
}
