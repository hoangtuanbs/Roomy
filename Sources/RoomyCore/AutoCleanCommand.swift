import Foundation

/// `roomy-scan autoclean --dry-run <folder> [--preset build|xcode|downloads|files] [--days N] [--depth N]`: lists what an
/// Auto Clean rule would move to the Trash, and what it would leave alone and why. It never moves anything: cleaning by
/// itself is turned on in the app, after its preview.
public struct AutoCleanCommand {
    public struct Options: Equatable, Sendable {
        public var folder: String
        public var preset: AutoCleanPreset = .buildArtifacts
        public var days: Int?
        public var depth: Int = AutoCleanRule.defaultMaxDepth
        /// The action to show. The command never acts either way.
        public var action: AutoCleanAction = .trash
    }

    public enum ParseError: Error, LocalizedError, Equatable {
        case dryRunOnly
        case missingFolder
        case missingValue(String)
        case unknownPreset(String)
        case unknownAction(String)
        case invalidNumber(String)
        case unexpected(String)

        public var errorDescription: String? {
            switch self {
            case .dryRunOnly:
                return String(localized: "The command line only lists what Auto Clean would move: add --dry-run. Turn on cleaning in the app.")
            case .missingFolder:
                return String(localized: "Name the folder to look in.")
            case .missingValue(let option):
                return String(format: String(localized: "%@ needs a value."), option)
            case .unknownPreset(let name):
                return String(format: String(localized: "“%@” is not a preset. Use build, xcode, downloads or files."), name)
            case .unknownAction(let name):
                return String(format: String(localized: "“%@” is not an action. Use trash or delete."), name)
            case .invalidNumber(let text):
                return String(format: String(localized: "“%@” is not a number of days."), text)
            case .unexpected(let argument):
                return String(format: String(localized: "“%@” is not an option this command knows."), argument)
            }
        }
    }

    public static let usage = "usage: roomy-scan autoclean --dry-run <folder> [--preset build|xcode|downloads|files] "
        + "[--days N] [--depth N] [--action trash|delete]"

    public var options: Options
    public var planner: AutoCleanPlanner
    /// Receives each line of output. Standard output by default.
    public var write: (String) -> Void = { print($0) }

    public init(options: Options, planner: AutoCleanPlanner) {
        self.options = options
        self.planner = planner
    }

    public static func options(_ arguments: [String]) throws -> Options {
        var dryRun = false
        var folder: String?
        var preset = AutoCleanPreset.buildArtifacts
        var days: Int?
        var depth = AutoCleanRule.defaultMaxDepth
        var action = AutoCleanAction.trash
        var index = 0
        func value(_ option: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw ParseError.missingValue(option) }
            return arguments[index]
        }
        func number(_ option: String) throws -> Int {
            let text = try value(option)
            guard let n = Int(text), n > 0 else { throw ParseError.invalidNumber(text) }
            return n
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--dry-run", "-n": dryRun = true
            case "--preset":
                let name = try value(argument)
                guard let named = AutoCleanPreset.named(name) else { throw ParseError.unknownPreset(name) }
                preset = named
            case "--days": days = try number(argument)
            case "--depth": depth = try number(argument)
            case "--action":
                let name = try value(argument)
                switch name {
                case "trash": action = .trash
                case "delete": action = .deletePermanently
                default: throw ParseError.unknownAction(name)
                }
            default:
                guard !argument.hasPrefix("-"), folder == nil else { throw ParseError.unexpected(argument) }
                folder = argument
            }
            index += 1
        }
        guard dryRun else { throw ParseError.dryRunOnly }
        guard let folder else { throw ParseError.missingFolder }
        let full = (folder as NSString).expandingTildeInPath
        let absolute = full.hasPrefix("/") ? full : FileManager.default.currentDirectoryPath + "/" + full
        return Options(folder: DiskScanner.standardize(absolute), preset: preset, days: days, depth: depth, action: action)
    }

    /// Prints the plan. Returns the exit status: 0, or 1 when the folder cannot be cleaned.
    public func run() -> Int32 {
        let rule = AutoCleanRule(preset: options.preset, folders: [options.folder], olderThanDays: options.days,
                                 maxDepth: options.depth)
        if let reason = AutoCleanRule.validate(folder: options.folder, preset: rule.preset, policy: planner.policy) {
            write("roomy-scan: \(reason)")
            return 1
        }
        // Planned with the action, as the app would: a rule that deletes skips more (such as folders Git cannot vouch for).
        let deleting = options.action == .deletePermanently
        let shown = AutoCleanRule(preset: rule.preset, folders: rule.folders, olderThanDays: rule.olderThanDays,
                                  maxDepth: rule.maxDepth, action: options.action,
                                  deleteConfirmedFolders: deleting ? rule.folders : [])
        let plan = planner.plan(for: shown)
        write("\(rule.preset.label) in \(options.folder), not changed for \(rule.olderThanDays) days, action: "
              + (deleting ? "delete permanently (in the app, only in folders you confirm for it)" : "move to the Trash")
              + " (dry run, nothing moves):")
        // The verb of each item comes from the app's own rule logic, as if this folder were ticked for deleting.
        var deletedCount = 0
        for candidate in plan.candidates {
            let kind = candidate.outputKind.map { " [\($0.folderName)]" } ?? ""
            let size = ByteFormat.string(candidate.bytes)
            let itemDeletes = shown.deletesPermanently(candidate.path, inRoot: candidate.root)
            if itemDeletes { deletedCount += 1 }
            write(String(repeating: " ", count: max(0, 10 - size.count)) + size + "  " + (itemDeletes ? "delete" : "trash ")
                  + "  " + candidate.path + kind)
        }
        for skip in plan.skipped {
            write("  skipped  \(skip.path): \(skip.reason)")
        }
        write("\(plan.candidates.count) item(s), \(ByteFormat.string(plan.totalBytes)): "
              + (deletedCount > 0
                 ? "\(deletedCount) would be deleted permanently and could not be put back, the rest would go to the Trash."
                 : "would go to the Trash."))
        return 0
    }
}
