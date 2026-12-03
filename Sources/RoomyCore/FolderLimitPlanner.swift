import Foundation

/// One item found while walking a folder: a file, a link, a plain folder or a package (an app or library, which
/// counts as one item however much is inside it).
struct FolderNode: Sendable {
    enum Kind: Sendable { case file, link, folder, package }

    let path: String
    let kind: Kind
    /// Bytes on disk, with everything inside included.
    let bytes: Int64
    /// The date the rule's basis gives. A folder or package takes the newest date inside it, so a folder you still
    /// add to is not old.
    let date: Date
    /// The safety verdict, made stricter by anything blocked inside.
    let verdict: SafetyVerdict
    /// The items inside a folder. Empty for files, links and packages.
    let children: [FolderNode]
    /// True when something inside was left out of `bytes`: cloud-only content, another volume, or a folder that
    /// could not be read. See `FolderLimitCandidate.hasContentLeftOut`.
    var hasContentLeftOut = false
}

/// Walks folders the way the scanner does: links are never followed and counted as links, hard links and APFS
/// clones are counted once, cloud-only files take no space, and folders on another volume are left out.
struct FolderWalker: Sendable {
    let policy: SafetyPolicy
    let basis: FolderDateBasis

    /// The item at `path` with everything inside it, or nil when it is gone or takes no space here.
    func node(at path: String) -> FolderNode? {
        guard let entry = DirectoryReader.entry(atPath: path) else { return nil }
        var counter = SpaceCounter()
        let parent = (path as NSString).deletingLastPathComponent
        return node(for: entry, at: path, rootDevice: entry.device,
                    inCloudFolder: CloudPlaceholder.isInCloudFolder(parent), counter: &counter)
    }

    /// The items directly inside `folder`, in name order, each with what is inside it. Nil when the folder cannot
    /// be read.
    func items(in folder: String, rootDevice: UInt64, counter: inout SpaceCounter) -> [FolderNode]? {
        var leftOut = false
        return items(in: folder, rootDevice: rootDevice, counter: &counter, leftOut: &leftOut)
    }

    /// As above; `leftOut` turns true when an entry was left out (cloud-only or on another volume).
    private func items(in folder: String, rootDevice: UInt64, counter: inout SpaceCounter,
                       leftOut: inout Bool) -> [FolderNode]? {
        guard let entries = DirectoryReader.list(path: folder, clones: true) else { return nil }
        let inCloud = CloudPlaceholder.isInCloudFolder(folder)
        var nodes: [FolderNode] = []
        for entry in entries.sorted(by: { $0.name < $1.name }) {
            let path = DiskScanner.join(folder, entry.name)
            if let node = node(for: entry, at: path, rootDevice: rootDevice, inCloudFolder: inCloud, counter: &counter) {
                nodes.append(node)
            } else {
                leftOut = true
            }
        }
        return nodes
    }

    private func node(for entry: RawEntry, at path: String, rootDevice: UInt64, inCloudFolder: Bool,
                      counter: inout SpaceCounter) -> FolderNode? {
        let isFolder = entry.kind == .directory
        // Cloud-only content takes no space here, and looking inside it could make macOS fetch it.
        if CloudPlaceholder.isDataless(flags: entry.fileFlags, allocated: entry.allocated, length: entry.length,
                                       isDirectory: isFolder, inCloudFolder: inCloudFolder) {
            return nil
        }
        // A folder on another volume is not part of this one, as in the scanner.
        if isFolder && entry.device != rootDevice { return nil }

        // Same rules as the scanner: a hard link after the first adds nothing, and a clone of a family already counted
        // adds only its private space.
        var bytes = entry.allocated
        if !isFolder && entry.linkCount > 1
            && !counter.seenInodes.insert(InodeKey(device: entry.device, inode: entry.inode)).inserted {
            bytes = 0
        } else if let clone = entry.clone {
            let family = SpaceCounter.family(device: entry.device, id: clone.id)
            if !counter.cloneFamilies.insert(family).inserted { bytes = clone.privateBytes }
        }

        let verdict = policy.verdict(for: path)
        if !isFolder {
            let kind: FolderNode.Kind = entry.kind == .symlink ? .link : .file
            return FolderNode(path: path, kind: kind, bytes: bytes, date: date(for: entry, at: path),
                              verdict: verdict, children: [])
        }

        // Packages are looked inside, so their size and any blocked content count, but they are kept as one item.
        let isPackage = PackageTypes.isPackage(name: entry.name)
        var leftOut = false
        let listed = items(in: path, rootDevice: rootDevice, counter: &counter, leftOut: &leftOut)
        let inside = listed ?? []
        if listed == nil || inside.contains(where: \.hasContentLeftOut) { leftOut = true }
        let total = inside.reduce(bytes) { $0 + $1.bytes }
        let newest = inside.map(\.date).max() ?? date(for: entry, at: path)
        let combined = inside.reduce(verdict) { SafetyPolicy.stricter($0, $1.verdict) }
        return FolderNode(path: path, kind: isPackage ? .package : .folder, bytes: total, date: newest,
                          verdict: combined, children: isPackage ? [] : inside, hasContentLeftOut: leftOut)
    }

    /// The date of one item on the rule's basis. Where macOS does not know the asked-for date, the modification date
    /// is used.
    private func date(for entry: RawEntry, at path: String) -> Date {
        let modified = Date(timeIntervalSince1970: TimeInterval(entry.modified))
        #if canImport(Darwin)
        let url = URL(fileURLWithPath: path)
        switch basis {
        case .modified:
            return modified
        case .added:
            let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
            return values?.addedToDirectoryDate ?? values?.creationDate ?? modified
        case .lastOpened:
            let values = try? url.resourceValues(forKeys: [.contentAccessDateKey])
            return values?.contentAccessDate ?? modified
        }
        #else
        return modified
        #endif
    }
}

/// Works out what a folder over its limit would have to lose, and which items would go. Makes no change.
public struct FolderLimitPlanner: Sendable {
    public let policy: SafetyPolicy
    /// The moment "keep anything newer than N days" counts back from.
    public let now: Date

    public init(policy: SafetyPolicy = SafetyPolicy(), now: Date = Date()) {
        self.policy = policy
        self.now = now
    }

    /// The bytes on disk of everything inside `folder`, counted as the scanner counts them. Packages count as one item.
    public func measure(_ folder: String) throws -> Int64 {
        try topLevel(of: folder, basis: .modified).reduce(0) { $0 + $1.bytes }
    }

    /// The plan for `rule`. It lists what `FolderLimitCleaner` would move; it moves nothing.
    ///
    /// Items are taken in the strategy's order until enough would be freed to reach the target. Blocked items are
    /// never taken, and items newer than the rule's keep-days are not either. When the allowed items are not enough,
    /// `shortfall` says how much is still over and the picks made so far are still offered.
    ///
    /// With `onlyAllowed` (the automatic clean), items the safety rules mark as caution are not taken either; they
    /// are counted in `skippedCaution` while they would still have been needed, so the user can review them.
    public func plan(for rule: FolderLimitRule, onlyAllowed: Bool = false) throws -> FolderLimitPlan {
        guard rule.limitBytes > 0 else { throw FolderLimitError.invalidLimit }
        let folder = DiskScanner.standardize(rule.folderPath)
        if let reason = FolderLimitRule.validate(folder: folder, policy: policy) {
            throw FolderLimitError.notAllowed(reason)
        }
        let top = try topLevel(of: folder, basis: rule.dateBasis)
        let total = top.reduce(0) { $0 + $1.bytes }
        let target = rule.limitBytes * Int64(rule.cleanDownToPercent) / 100
        let overBy = max(0, total - rule.limitBytes)
        let needed = overBy > 0 ? max(0, total - target) : 0
        let cutoff = rule.keepNewerThanDays > 0
            ? now.addingTimeInterval(-Double(rule.keepNewerThanDays) * 86_400) : nil

        let candidates = Self.candidates(in: top, strategy: rule.strategy)
            .sorted { Self.precedes($0, $1, strategy: rule.strategy) }
        var picked: [FolderLimitCandidate] = []
        // What the picks free from the folder: their bytes, or the estimated saving when they are compressed.
        var freed: Int64 = 0
        var skippedBlocked = 0
        var skippedProtected = 0
        var skippedCaution = 0
        var skippedAlreadyCompressed = 0
        let compressing = rule.action == .compress
        for candidate in candidates where candidate.bytes > 0 {
            if candidate.verdict.isBlocked {
                skippedBlocked += 1
                continue
            }
            // Deleting or zipping a folder with cloud-only files or another volume inside would reach past what was
            // measured: cloud files deleted for good or downloaded, or the other volume walked. Only the Trash takes it.
            if rule.action != .trash, candidate.hasContentLeftOut { continue }
            if let cutoff, candidate.date > cutoff {
                skippedProtected += 1
                continue
            }
            if compressing {
                // A link cannot be zipped in place, and compressed files would barely shrink.
                if candidate.isLink { continue }
                if CompressionEstimate.isAlreadyCompressed(candidate.path) {
                    skippedAlreadyCompressed += 1
                    continue
                }
            }
            guard freed < needed else { continue }
            if onlyAllowed, candidate.verdict != .allowed {
                skippedCaution += 1
                continue
            }
            picked.append(candidate)
            freed += compressing ? CompressionEstimate.savedBytes(bytes: candidate.bytes) : candidate.bytes
        }
        return FolderLimitPlan(rule: rule, totalBytes: total, targetBytes: target, overBy: overBy,
                               bytesToFree: needed, picked: picked, shortfall: max(0, needed - freed),
                               skippedBlocked: skippedBlocked, skippedProtected: skippedProtected,
                               skippedCaution: skippedCaution, skippedAlreadyCompressed: skippedAlreadyCompressed,
                               estimatedFreedBytes: freed)
    }

    /// The items directly inside `folder`, with what is inside them, measured on `basis`.
    private func topLevel(of rawFolder: String, basis: FolderDateBasis) throws -> [FolderNode] {
        let folder = DiskScanner.standardize(rawFolder)
        guard let entry = DirectoryReader.entry(atPath: folder) else { throw FolderLimitError.notFound(folder) }
        guard entry.kind == .directory else { throw FolderLimitError.notAFolder(folder) }
        var counter = SpaceCounter()
        let walker = FolderWalker(policy: policy, basis: basis)
        guard let items = walker.items(in: folder, rootDevice: entry.device, counter: &counter) else {
            throw FolderLimitError.unreadable(folder)
        }
        return items
    }

    /// The things the strategy can move: the top-level items, or every file, link and package inside the folder.
    static func candidates(in top: [FolderNode], strategy: FolderCleaningStrategy) -> [FolderLimitCandidate] {
        var nodes: [FolderNode] = []
        if strategy.isTopLevel {
            nodes = top
        } else {
            collectLeaves(top, into: &nodes)
        }
        return nodes.map { node in
            FolderLimitCandidate(path: node.path, bytes: node.bytes, date: node.date,
                                 isDirectory: node.kind == .folder, isLink: node.kind == .link, verdict: node.verdict,
                                 hasContentLeftOut: node.hasContentLeftOut)
        }
    }

    private static func collectLeaves(_ nodes: [FolderNode], into leaves: inout [FolderNode]) {
        for node in nodes {
            if node.kind == .folder {
                collectLeaves(node.children, into: &leaves)
            } else {
                leaves.append(node)
            }
        }
    }

    /// The order of the strategy. Equal dates or sizes fall back to the path, so the same folder always gives the same plan.
    static func precedes(_ a: FolderLimitCandidate, _ b: FolderLimitCandidate, strategy: FolderCleaningStrategy) -> Bool {
        if strategy.isOrderedByDate {
            if a.date != b.date { return a.date < b.date }
        } else if a.bytes != b.bytes {
            return a.bytes > b.bytes
        }
        return a.path < b.path
    }
}

/// Acts on the items of a plan: moves them to the Trash, deletes them, or compresses them, as the rule's action says.
/// Each item is checked again just before it is touched, because the folder may have changed since the plan was made.
public struct FolderLimitCleaner: Sendable {
    public let policy: SafetyPolicy
    public let trasher: Trasher
    public let history: CleanupHistory?
    /// The moment "keep anything newer than N days" counts back from.
    public let now: Date
    /// True for the automatic clean: an item is acted on only when the safety rules allow it outright. One that is
    /// caution now (or anything inside a folder is) is left for the user to review.
    public let onlyAllowed: Bool

    public init(policy: SafetyPolicy = SafetyPolicy(), trasher: Trasher = SystemTrasher(),
                history: CleanupHistory? = .standard, now: Date = Date(), onlyAllowed: Bool = false) {
        self.policy = policy
        self.trasher = trasher
        self.history = history
        self.now = now
        self.onlyAllowed = onlyAllowed
    }

    /// Acts on each picked item unless it no longer matches the plan. `progress` is called after each item. The report
    /// is kept in the history with the tool `.folderLimits`.
    public func clean(_ plan: FolderLimitPlan, progress: ((CleanupResult) -> Void)? = nil) async -> CleanupReport {
        let rule = plan.rule
        let folder = DiskScanner.standardize(rule.folderPath)
        let folderProblem = FolderLimitRule.validate(folder: folder, policy: policy)
        let walker = FolderWalker(policy: policy, basis: rule.dateBasis)
        let compression = CompressionService(policy: policy, trasher: trasher, history: nil)
        var results: [CleanupResult] = []
        for item in plan.picked {
            let skip = folderProblem ?? reasonToSkip(item, folder: folder, rule: rule, walker: walker)
            let result: CleanupResult
            if let skip {
                result = CleanupResult(path: item.path, bytes: item.bytes, trashedTo: nil, error: skip)
            } else {
                result = await act(on: item, rule: rule, compression: compression)
            }
            results.append(result)
            progress?(result)
        }
        let report = CleanupReport(date: Date(), results: results, tool: .folderLimits)
        try? history?.append(report)
        return report
    }

    /// What the rule's action does to one item that has passed the checks. The bytes recorded are the bytes freed:
    /// the item's own for trash and delete, the saving for compress.
    private func act(on item: FolderLimitCandidate, rule: FolderLimitRule, compression: CompressionService) async -> CleanupResult {
        switch rule.action {
        case .trash:
            do {
                let destination = try trasher.moveToTrash(path: item.path)
                return CleanupResult(path: item.path, bytes: item.bytes, trashedTo: destination, error: nil)
            } catch {
                return CleanupResult(path: item.path, bytes: item.bytes, trashedTo: nil, error: error.localizedDescription)
            }
        case .deletePermanently:
            do {
                // removeItem deletes a symbolic link itself, never what it points to (as TrashEmptier does).
                try FileManager.default.removeItem(atPath: item.path)
                return CleanupResult(path: item.path, bytes: item.bytes, trashedTo: nil, error: nil)
            } catch {
                return CleanupResult(path: item.path, bytes: item.bytes, trashedTo: nil, error: error.localizedDescription)
            }
        case .compress:
            let removal: CompressionService.OriginalRemoval = rule.compressThenDeleteOriginal ? .delete : .trash
            // Anything written into the item while it is zipped would not be in the archive, so the original is only
            // removed when it is exactly as it was before zipping started.
            let walker = FolderWalker(policy: policy, basis: .modified)
            let before = walker.node(at: item.path)
            let path = item.path
            let outcome = await compression.compress(path: path, originalBytes: item.bytes, removing: removal) {
                guard let before, let after = walker.node(at: path) else { return false }
                return after.bytes == before.bytes && after.date == before.date
                    && !after.hasContentLeftOut && !after.verdict.isBlocked
            }
            return CleanupResult(path: item.path, bytes: outcome.savedBytes, trashedTo: outcome.trashedTo, error: outcome.error)
        }
    }

    /// How far the folder is still over its limit, measured now. 0 when it is within the limit or cannot be read.
    /// Read after a clean, because a compress saves an estimate only.
    public func stillOver(_ rule: FolderLimitRule) -> Int64 {
        guard let total = try? FolderLimitPlanner(policy: policy, now: now).measure(rule.folderPath) else { return 0 }
        return max(0, total - rule.limitBytes)
    }

    /// Why `item` must not be acted on now, or nil when it still matches the plan. Links on the way are followed only
    /// to check where an item lies; nothing is ever moved or deleted through a link.
    func reasonToSkip(_ item: FolderLimitCandidate, folder: String, rule: FolderLimitRule,
                      walker: FolderWalker) -> String? {
        guard let entry = DirectoryReader.entry(atPath: item.path) else {
            return String(localized: "The item is no longer there.")
        }
        // The item must still lie inside the folder once the links on its way are followed.
        guard let realFolder = SafetyPolicy.realPath(folder), let real = SafetyPolicy.resolved(item.path),
              real != realFolder, DiskScanner.isInside(real, folder: realFolder) else {
            return String(localized: "The item is no longer inside the folder.")
        }
        // A file replaced by a link, or a folder replaced by a file, is a different item.
        let isPackage = entry.kind == .directory && PackageTypes.isPackage(name: entry.name)
        let isPlainFolder = entry.kind == .directory && !isPackage
        guard (entry.kind == .symlink) == item.isLink, isPlainFolder == item.isDirectory else {
            return String(localized: "The item changed since it was planned.")
        }
        // A disk mounted where the item was is not part of the folder.
        if let folderEntry = DirectoryReader.entry(atPath: realFolder), folderEntry.device != entry.device {
            return String(localized: "The item changed since it was planned.")
        }
        guard let current = walker.node(at: item.path) else {
            return String(localized: "The item is no longer there.")
        }
        if case .blocked(let reason) = current.verdict { return reason }
        if rule.action != .trash, current.hasContentLeftOut {
            return String(localized: "This folder holds cloud-only files or another disk, so it can only be moved to the Trash.")
        }
        if onlyAllowed, current.verdict != .allowed {
            return String(localized: "This needs a review before it moves, so it was not cleaned automatically.")
        }
        // Sizes may move a little (a log that grew); a larger change means it is not the item that was planned.
        let tolerance = max(1_048_576, item.bytes / 10)
        guard abs(current.bytes - item.bytes) <= tolerance else {
            return String(localized: "The item changed size since it was planned.")
        }
        guard current.date <= item.date.addingTimeInterval(86_400) else {
            return String(localized: "The item was used since it was planned.")
        }
        if rule.keepNewerThanDays > 0,
           current.date > now.addingTimeInterval(-Double(rule.keepNewerThanDays) * 86_400) {
            return String(localized: "The item is newer than the rule keeps.")
        }
        return nil
    }
}
