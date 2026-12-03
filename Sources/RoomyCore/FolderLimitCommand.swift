import Foundation

/// `roomy-scan limit <folder> --max SIZE [--strategy NAME] [--keep-days N] [--action trash|delete|compress]
/// [--delete-original] [--apply]`: works out what a folder limit would act on and lists it. Nothing changes without
/// `--apply`. With it, the items are trashed, deleted or compressed through `FolderLimitCleaner`.
public struct FolderLimitCommand {
    public struct Options: Equatable, Sendable {
        public var folder: String
        public var limitBytes: Int64
        public var strategy: FolderCleaningStrategy = .oldestTopLevelFirst
        public var keepNewerThanDays = 0
        public var apply = false
        public var action: FolderLimitAction = .trash
        /// With `--action compress`: delete the original once its archive is checked.
        public var deleteOriginal = false
    }

    public enum ParseError: Error, LocalizedError, Equatable {
        case missingFolder
        case missingMax
        case missingValue(String)
        case invalidSize(String)
        case unknownStrategy(String)
        case unknownAction(String)
        case invalidDays(String)
        case deleteOriginalNeedsCompress
        case unexpected(String)

        public var errorDescription: String? {
            switch self {
            case .missingFolder:
                return String(localized: "Name the folder to limit.")
            case .missingMax:
                return String(localized: "Give the limit with --max, such as --max 20GB.")
            case .missingValue(let option):
                return String(format: String(localized: "%@ needs a value."), option)
            case .invalidSize(let text):
                return String(format: String(localized: "“%@” is not a size. Use a number and a unit, such as 20GB."), text)
            case .unknownStrategy(let name):
                return String(format: String(localized: "“%@” is not a strategy."), name)
            case .unknownAction(let name):
                return String(format: String(localized: "“%@” is not an action. Use trash, delete or compress."), name)
            case .invalidDays(let text):
                return String(format: String(localized: "“%@” is not a number of days."), text)
            case .deleteOriginalNeedsCompress:
                return String(localized: "--delete-original only applies with --action compress.")
            case .unexpected(let argument):
                return String(format: String(localized: "“%@” is not an option this command knows."), argument)
            }
        }
    }

    public static let usage = "usage: roomy-scan limit <folder> --max SIZE "
        + "[--strategy oldest-top|oldest-files|largest-files|largest-top] [--keep-days N] "
        + "[--action trash|delete|compress] [--delete-original] [--apply]"

    public var options: Options
    public var planner: FolderLimitPlanner
    public var cleaner: FolderLimitCleaner
    /// Receives each line of output. Standard output by default.
    public var write: (String) -> Void = { print($0) }

    public init(options: Options, planner: FolderLimitPlanner, cleaner: FolderLimitCleaner) {
        self.options = options
        self.planner = planner
        self.cleaner = cleaner
    }

    /// Reads the arguments after "limit". Options may come in any order. Sizes are decimal, as elsewhere in RoomyDisk
    /// (20GB is 20,000,000,000 bytes).
    public static func options(_ arguments: [String]) throws -> Options {
        var folder: String?
        var limit: Int64?
        var strategy = FolderCleaningStrategy.oldestTopLevelFirst
        var keepDays = 0
        var apply = false
        var action = FolderLimitAction.trash
        var deleteOriginal = false
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--max":
                let text = try value(after: argument, in: &rest)
                guard let bytes = ToolSize.bytes(text, base: 1000), bytes > 0 else { throw ParseError.invalidSize(text) }
                limit = bytes
            case "--strategy":
                let name = try value(after: argument, in: &rest)
                guard let chosen = FolderCleaningStrategy.named(name) else { throw ParseError.unknownStrategy(name) }
                strategy = chosen
            case "--keep-days":
                let text = try value(after: argument, in: &rest)
                guard let days = Int(text), days >= 0 else { throw ParseError.invalidDays(text) }
                keepDays = days
            case "--action":
                let name = try value(after: argument, in: &rest)
                guard let chosen = FolderLimitAction.named(name) else { throw ParseError.unknownAction(name) }
                action = chosen
            case "--delete-original":
                deleteOriginal = true
            case "--apply":
                apply = true
            default:
                guard !argument.hasPrefix("-"), folder == nil else { throw ParseError.unexpected(argument) }
                folder = argument
            }
        }
        guard let folder else { throw ParseError.missingFolder }
        guard let limit else { throw ParseError.missingMax }
        if deleteOriginal && action != .compress { throw ParseError.deleteOriginalNeedsCompress }
        return Options(folder: folder, limitBytes: limit, strategy: strategy, keepNewerThanDays: keepDays, apply: apply,
                       action: action, deleteOriginal: deleteOriginal)
    }

    private static func value(after option: String, in rest: inout ArraySlice<String>) throws -> String {
        guard let text = rest.popFirst() else { throw ParseError.missingValue(option) }
        return text
    }

    /// Prints the plan and, with `apply`, acts on its items. Returns the exit status: 0 when done, 1 when the plan
    /// could not be made or an item could not be changed.
    public func run() async -> Int32 {
        let rule = FolderLimitRule(folderPath: options.folder, limitBytes: options.limitBytes,
                                   strategy: options.strategy, keepNewerThanDays: options.keepNewerThanDays,
                                   action: options.action, compressThenDeleteOriginal: options.deleteOriginal)
        let plan: FolderLimitPlan
        do {
            plan = try planner.plan(for: rule)
        } catch {
            write(error.localizedDescription)
            return 1
        }
        write(String(localized: "\(rule.folderPath): \(ByteFormat.string(plan.totalBytes)) of \(ByteFormat.string(rule.limitBytes)) limit"))
        guard plan.isOverLimit else {
            write(String(localized: "Within the limit. Nothing to clean."))
            return 0
        }
        write(String(localized: "Over by \(ByteFormat.string(plan.overBy)). Cleaning down to \(ByteFormat.string(plan.targetBytes)) frees \(ByteFormat.string(plan.bytesToFree))."))
        write(String(localized: "Strategy: \(rule.strategy.label)"))
        write(String(localized: "Action: \(rule.action.label)"))
        for item in plan.picked {
            let date = item.date.formatted(date: .abbreviated, time: .omitted)
            write("\(ByteFormat.string(item.bytes))\t\(date)\t\(item.path)\(item.isDirectory ? "/" : "")")
        }
        let count = plan.picked.count
        if plan.picked.isEmpty {
            write(String(localized: "Nothing can be moved."))
        } else {
            switch rule.action {
            case .trash:
                write(String(localized: "\(count) items, \(ByteFormat.string(plan.pickedBytes)), would go to the Trash."))
            case .deletePermanently:
                write(String(localized: "\(count) items, \(ByteFormat.string(plan.pickedBytes)), would be deleted for good."))
            case .compress:
                write(String(localized: "\(count) items, \(ByteFormat.string(plan.pickedBytes)), would be compressed. About \(ByteFormat.string(plan.estimatedFreedBytes)) can be saved."))
            }
        }
        if plan.skippedBlocked > 0 {
            write(String(localized: "\(plan.skippedBlocked) left alone: the safety rules block them."))
        }
        if plan.skippedProtected > 0 {
            write(String(localized: "\(plan.skippedProtected) left alone: newer than \(rule.keepNewerThanDays) days."))
        }
        if plan.skippedAlreadyCompressed > 0 {
            write(String(localized: "\(plan.skippedAlreadyCompressed) left alone: already compressed."))
        }
        if plan.shortfall > 0 {
            write(String(localized: "Short by \(ByteFormat.string(plan.shortfall)): the items allowed are not enough to reach the limit."))
        }
        guard options.apply else {
            switch rule.action {
            case .trash:
                write(String(localized: "Dry run: nothing was moved. Run again with --apply to move these to the Trash."))
            case .deletePermanently:
                write(String(localized: "Dry run: nothing was deleted. Run again with --apply to delete these for good."))
            case .compress:
                write(String(localized: "Dry run: nothing was compressed. Run again with --apply to compress these."))
            }
            return 0
        }
        let report = await cleaner.clean(plan)
        let done = report.succeeded.count
        switch rule.action {
        case .trash:
            write(String(localized: "Moved \(done) of \(count) to the Trash, freeing \(ByteFormat.string(report.freedBytes)). Use Put Back in Finder to restore anything."))
        case .deletePermanently:
            write(String(localized: "Deleted \(done) of \(count), freeing \(ByteFormat.string(report.freedBytes)). Deleted items cannot be put back."))
        case .compress:
            if rule.compressThenDeleteOriginal {
                write(String(localized: "Compressed \(done) of \(count), saving \(ByteFormat.string(report.freedBytes)). The originals were deleted."))
            } else {
                write(String(localized: "Compressed \(done) of \(count), saving \(ByteFormat.string(report.freedBytes)). The originals are in the Trash."))
            }
        }
        let over = cleaner.stillOver(rule)
        if over > 0 {
            write(String(localized: "Still over the limit by \(ByteFormat.string(over))."))
        }
        for failure in report.failed {
            write(String(localized: "Not done: \(failure.path). \(failure.error ?? "")"))
        }
        return report.failed.isEmpty ? 0 : 1
    }
}
