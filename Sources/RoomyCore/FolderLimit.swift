import Foundation

// MARK: Strategies and dates

/// The order in which a folder over its limit is cleaned.
public enum FolderCleaningStrategy: String, Codable, CaseIterable, Sendable {
    /// Whole top-level items (folders and files directly inside the folder), oldest first.
    case oldestTopLevelFirst
    /// Single files anywhere inside the folder, oldest first. Packages count as one file.
    case oldestFilesFirst
    /// Single files anywhere inside the folder, largest first. Packages count as one file.
    case largestFilesFirst
    /// Whole top-level items, largest first.
    case largestTopLevelFirst

    public var label: String {
        switch self {
        case .oldestTopLevelFirst: return String(localized: "Oldest top-level items first")
        case .oldestFilesFirst: return String(localized: "Oldest files first")
        case .largestFilesFirst: return String(localized: "Largest files first")
        case .largestTopLevelFirst: return String(localized: "Largest top-level items first")
        }
    }

    /// True when the order is by date, so the oldest goes first. Otherwise the largest goes first.
    public var isOrderedByDate: Bool {
        self == .oldestTopLevelFirst || self == .oldestFilesFirst
    }

    /// True when each candidate is a whole top-level item rather than a single file.
    public var isTopLevel: Bool {
        self == .oldestTopLevelFirst || self == .largestTopLevelFirst
    }

    /// The name used on the command line, such as `oldest-top`.
    public var commandName: String {
        switch self {
        case .oldestTopLevelFirst: return "oldest-top"
        case .oldestFilesFirst: return "oldest-files"
        case .largestFilesFirst: return "largest-files"
        case .largestTopLevelFirst: return "largest-top"
        }
    }

    /// The strategy with this command line name, or nil.
    public static func named(_ commandName: String) -> FolderCleaningStrategy? {
        allCases.first { $0.commandName == commandName }
    }
}

/// Which date decides how old an item is.
public enum FolderDateBasis: String, Codable, CaseIterable, Sendable {
    /// When the content last changed. The default.
    case modified
    /// When the item was added to its folder, or created when macOS does not know that.
    case added
    /// When the item was last opened, or modified when macOS does not know that.
    case lastOpened

    public var label: String {
        switch self {
        case .modified: return String(localized: "Date modified")
        case .added: return String(localized: "Date added to folder")
        case .lastOpened: return String(localized: "Date last opened")
        }
    }
}

/// What cleaning does with each item a limit picks.
public enum FolderLimitAction: String, Codable, CaseIterable, Sendable {
    /// Moved to the Trash, where Put Back restores it. The default.
    case trash
    /// Removed at once. Frees the space immediately; nothing can be put back.
    case deletePermanently
    /// Zipped next to the item, the archive checked, then the original is moved to the Trash or deleted (see
    /// `FolderLimitRule.compressThenDeleteOriginal`).
    case compress

    public var label: String {
        switch self {
        case .trash: return String(localized: "Move to the Trash")
        case .deletePermanently: return String(localized: "Delete right away")
        case .compress: return String(localized: "Compress")
        }
    }

    /// The name used on the command line: `trash`, `delete` or `compress`.
    public var commandName: String {
        switch self {
        case .trash: return "trash"
        case .deletePermanently: return "delete"
        case .compress: return "compress"
        }
    }

    /// The action with this command line name, or nil.
    public static func named(_ commandName: String) -> FolderLimitAction? {
        allCases.first { $0.commandName == commandName }
    }
}

// MARK: Rules

/// A folder with a size limit, and how it is cleaned when it goes over.
public struct FolderLimitRule: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    /// The folder, standardized. Only what is inside it can be moved.
    public var folderPath: String
    public var limitBytes: Int64
    public var strategy: FolderCleaningStrategy
    public var dateBasis: FolderDateBasis
    /// Items with a date newer than this many days ago are never moved. 0 turns the protection off.
    public var keepNewerThanDays: Int
    /// Cleaning goes down to this percent of the limit. 100 is exactly the limit; less leaves headroom, so the
    /// folder does not go over again at once.
    public var cleanDownToPercent: Int
    /// Cleans by itself when the folder goes over. When false, RoomyDisk only tells the user.
    public var autoClean: Bool
    public var enabled: Bool
    /// What happens to each picked item. Trash by default.
    public var action: FolderLimitAction
    /// With `.compress`: true deletes the original once its archive is checked, so the space is freed. False moves the
    /// original to the Trash, where Put Back restores it. Ignored by the other actions.
    public var compressThenDeleteOriginal: Bool

    public init(id: UUID = UUID(), folderPath: String, limitBytes: Int64,
                strategy: FolderCleaningStrategy = .oldestTopLevelFirst, dateBasis: FolderDateBasis = .modified,
                keepNewerThanDays: Int = 0, cleanDownToPercent: Int = 100, autoClean: Bool = false, enabled: Bool = true,
                action: FolderLimitAction = .trash, compressThenDeleteOriginal: Bool = false) {
        self.id = id
        self.folderPath = DiskScanner.standardize(folderPath)
        self.limitBytes = limitBytes
        self.strategy = strategy
        self.dateBasis = dateBasis
        self.keepNewerThanDays = max(0, keepNewerThanDays)
        self.cleanDownToPercent = min(100, max(1, cleanDownToPercent))
        self.autoClean = autoClean
        self.enabled = enabled
        self.action = action
        self.compressThenDeleteOriginal = compressThenDeleteOriginal
    }

    /// True when cleaning removes items for good rather than into the Trash: a delete, or a compress that deletes the
    /// original. The sheet and the automatic clean ask first for these.
    public var removesForGood: Bool {
        action == .deletePermanently || (action == .compress && compressThenDeleteOriginal)
    }

    private enum CodingKeys: String, CodingKey {
        case id, folderPath, limitBytes, strategy, dateBasis, keepNewerThanDays, cleanDownToPercent, autoClean, enabled
        case action, compressThenDeleteOriginal
    }

    /// Keys that an older version did not write take their defaults, and a value a newer version wrote that this one
    /// does not know takes its default too. A rule without a folder or a limit is not a rule, so it fails to decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
            folderPath: try container.decode(String.self, forKey: .folderPath),
            limitBytes: try container.decode(Int64.self, forKey: .limitBytes),
            strategy: (try? container.decodeIfPresent(FolderCleaningStrategy.self, forKey: .strategy)) ?? .oldestTopLevelFirst,
            dateBasis: (try? container.decodeIfPresent(FolderDateBasis.self, forKey: .dateBasis)) ?? .modified,
            keepNewerThanDays: (try? container.decodeIfPresent(Int.self, forKey: .keepNewerThanDays)) ?? 0,
            cleanDownToPercent: (try? container.decodeIfPresent(Int.self, forKey: .cleanDownToPercent)) ?? 100,
            autoClean: (try? container.decodeIfPresent(Bool.self, forKey: .autoClean)) ?? false,
            enabled: (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true,
            action: (try? container.decodeIfPresent(FolderLimitAction.self, forKey: .action)) ?? .trash,
            compressThenDeleteOriginal: (try? container.decodeIfPresent(Bool.self, forKey: .compressThenDeleteOriginal)) ?? false
        )
    }

    /// Why `folder` cannot have a limit, or nil when it can. Refused: the whole disk, the home folder, a folder that
    /// holds the home folder, anything the safety rules block (macOS's own folders, Keychains, the Music and Photos
    /// libraries and so on), a folder that does not exist, a link, a package, and a file.
    public static func validate(folder rawFolder: String, policy: SafetyPolicy) -> String? {
        let folder = DiskScanner.standardize(rawFolder)
        // The standard folders of the home folder are fine: only what is inside them is moved.
        if case .blocked(let reason) = policy.folderVerdict(for: folder) { return reason }
        // The home folder and its Library, written as given or with links resolved (/var and /private/var are one place).
        let spellings = [folder, SafetyPolicy.realPath(folder) ?? folder].map { $0.lowercased() }
        let homes = [policy.homePath, policy.resolvedHomePath].map { $0.lowercased() }
        if spellings.contains(where: { homes.contains($0) }) {
            return String(localized: "This is your home folder.")
        }
        if spellings.contains(where: { spelling in homes.contains { spelling == $0 + "/library" } }) {
            return String(localized: "This is your Library folder. Apps keep their settings and data here, so it cannot have a limit. Choose a folder inside it instead.")
        }
        // Another account's home folder: the safety rules only know this user's Library, Keychains and so on.
        if spellings.contains(where: { spelling in
            (spelling as NSString).deletingLastPathComponent == "/users" && spelling != "/users/shared"
        }) {
            return String(localized: "This is another user's home folder.")
        }
        guard let entry = DirectoryReader.entry(atPath: folder) else {
            return String(localized: "This folder does not exist.")
        }
        switch entry.kind {
        case .directory:
            if PackageTypes.isPackage(name: entry.name) {
                return String(localized: "This is a package, such as an app or a library. Choose the folder that holds it.")
            }
            return nil
        case .symlink:
            return String(localized: "This is a link. Choose the folder it points to.")
        default:
            return String(localized: "This is not a folder.")
        }
    }
}

// MARK: Plans

/// One item a plan could move: a file, a link, a plain folder (its date and size cover everything inside it) or a
/// package, which is one item however much is inside it.
public struct FolderLimitCandidate: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    /// Bytes on disk, with everything inside included.
    public let bytes: Int64
    /// The date the rule's basis gives. For a folder, the newest date of anything inside it.
    public let date: Date
    /// True for a plain folder. Files, links and packages are false.
    public let isDirectory: Bool
    /// True for a symbolic link, which is counted and moved as the link itself.
    public let isLink: Bool
    public let verdict: SafetyVerdict
    /// True when a folder holds something the size leaves out: cloud-only files, another volume mounted inside, or a
    /// folder that cannot be read. Deleting or zipping such a folder would reach past what was measured (deleting
    /// cloud files for good, downloading them, or walking into the other volume), so only the Trash takes it.
    public var hasContentLeftOut: Bool = false
}

/// What cleaning a folder would move, and why it stops where it does. Nothing has moved when a plan is made.
public struct FolderLimitPlan: Sendable, Equatable {
    public let rule: FolderLimitRule
    /// Everything inside the folder, in bytes on disk.
    public let totalBytes: Int64
    /// The size cleaning aims for: the limit times `cleanDownToPercent`.
    public let targetBytes: Int64
    /// How far over the limit the folder is. 0 when it is within the limit.
    public let overBy: Int64
    /// What has to leave the folder to reach `targetBytes`. 0 when the folder is within the limit.
    public let bytesToFree: Int64
    /// The items to act on, in the order the strategy gives.
    public let picked: [FolderLimitCandidate]
    /// What is still to free after every allowed item has been picked. 0 when the picks are enough.
    public let shortfall: Int64
    /// Items left out because the safety rules block them.
    public let skippedBlocked: Int
    /// Items left out because they are newer than the rule's "keep newer than" days.
    public let skippedProtected: Int
    /// Items the automatic clean left for the user to review, because the safety rules mark them as caution. Always 0
    /// for a plan made for the sheet, which offers them with their caution message.
    public var skippedCaution: Int = 0
    /// Items left out of a compress plan because they are already compressed (archives, disk images, media, PDFs).
    public var skippedAlreadyCompressed: Int = 0
    /// What the picks are expected to free from the folder: their bytes for trash and delete, and the estimated saving
    /// for compress (see `CompressionEstimate`).
    public var estimatedFreedBytes: Int64 = 0

    public var isOverLimit: Bool { overBy > 0 }
    /// The bytes on disk of the picked items, before any compression.
    public var pickedBytes: Int64 { picked.reduce(0) { $0 + $1.bytes } }
}

public enum FolderLimitError: Error, LocalizedError, Equatable {
    case notFound(String)
    case notAFolder(String)
    case unreadable(String)
    /// The folder cannot have a limit; the reason is what the user sees.
    case notAllowed(String)
    case invalidLimit

    public var errorDescription: String? {
        switch self {
        case .notFound(let path): return String(format: String(localized: "%@ does not exist."), path)
        case .notAFolder(let path): return String(format: String(localized: "%@ is not a folder."), path)
        case .unreadable(let path): return String(format: String(localized: "%@ cannot be read."), path)
        case .notAllowed(let reason): return reason
        case .invalidLimit: return String(localized: "The limit must be more than zero.")
        }
    }
}

// MARK: Store

/// The folder limits, kept as JSON (normally ~/Library/Application Support/RoomyDisk/folder-limits.json).
public struct FolderLimitStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static var standard: FolderLimitStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return FolderLimitStore(fileURL: support.appendingPathComponent("RoomyDisk/folder-limits.json"))
    }

    /// The saved rules, in the order they were added. Empty when there is no file or it cannot be read. A rule that
    /// cannot be read is left out and the others are kept.
    public func load() -> [FolderLimitRule] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let lossy = try? JSONDecoder().decode([LossyRule].self, from: data)
        return lossy?.compactMap(\.rule) ?? []
    }

    public func save(_ rules: [FolderLimitRule]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(rules).write(to: fileURL, options: .atomic)
    }

    /// Reads one rule at a time, so a single bad entry does not lose the rest.
    private struct LossyRule: Decodable {
        let rule: FolderLimitRule?

        init(from decoder: Decoder) throws {
            rule = try? FolderLimitRule(from: decoder)
        }
    }
}
