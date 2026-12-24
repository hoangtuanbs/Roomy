import Foundation

/// One folder whose contents match another folder's exactly.
public struct DuplicateFolder: Sendable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    /// Files (and symbolic links) inside, at any depth. Finder's `.DS_Store` files are not counted.
    public let fileCount: Int
    /// The length of all its files together.
    public let length: Int64
    /// The space moving this folder to the Trash would free. Files that share their blocks with another file (APFS
    /// clones, hard links) free only their own space, so this can be much less than `length`.
    public let bytes: Int64
    /// The space its files share with other files through APFS clones or hard links, which moving it does not free.
    public let sharedBytes: Int64
    public let modified: Date
    /// Why this folder may not go to the Trash, when the safety rules advise against it. It can still be the copy kept.
    public let protection: String?
    /// What the folder held when it was compared, to check just before a clean that nothing changed since.
    public let snapshot: FolderSnapshot?

    public init(path: String, fileCount: Int, length: Int64, bytes: Int64, sharedBytes: Int64 = 0,
                modified: Date, protection: String? = nil, snapshot: FolderSnapshot? = nil) {
        self.path = path
        self.fileCount = fileCount
        self.length = length
        self.bytes = bytes
        self.sharedBytes = sharedBytes
        self.modified = modified
        self.protection = protection
        self.snapshot = snapshot
    }

    public var name: String { (path as NSString).lastPathComponent }
    public var canBeTrashed: Bool { protection == nil }
    /// True when most of the folder's space is shared with its copies, so moving it frees little.
    public var isMostlyShared: Bool { sharedBytes > 0 && sharedBytes >= bytes }
}

/// A file's identity, length and times, read with `lstat`. Any write changes the change time (`ctime`), which no
/// app can set back, so an equal stamp means the file was not written since.
public struct FileStamp: Sendable, Hashable {
    let device: UInt64
    let inode: UInt64
    let length: Int64
    let modified: Int64
    let modifiedNanos: Int64
    let changed: Int64
    let changedNanos: Int64

    static func read(_ path: String) -> FileStamp? {
        var st = stat()
        guard FileNameBytes.withPath(path, { lstat($0, &st) }) == 0 else { return nil }
        #if canImport(Darwin)
        let m = st.st_mtimespec, c = st.st_ctimespec
        #else
        let m = st.st_mtim, c = st.st_ctim
        #endif
        return FileStamp(device: UInt64(truncatingIfNeeded: st.st_dev), inode: UInt64(truncatingIfNeeded: st.st_ino),
                         length: Int64(st.st_size), modified: Int64(m.tv_sec), modifiedNanos: Int64(m.tv_nsec),
                         changed: Int64(c.tv_sec), changedNanos: Int64(c.tv_nsec))
    }
}

/// What a folder held when it was compared: every item, and the stamp of every file before it was read.
public final class FolderSnapshot: Sendable, Hashable {
    let items: [DuplicateFolderFinder.Item]
    /// By path relative to the folder.
    let stamps: [String: FileStamp]

    init(items: [DuplicateFolderFinder.Item], stamps: [String: FileStamp]) {
        self.items = items
        self.stamps = stamps
    }

    /// True when the folder at `path` holds exactly the same items now, and no file in it was written, replaced or
    /// resized since the snapshot.
    func isCurrent(at path: String) -> Bool {
        guard let now = DuplicateFolderFinder.listing(path), now == items else { return false }
        return stamps.allSatisfy { relative, stamp in FileStamp.read(path + "/" + relative) == stamp }
    }

    public static func == (a: FolderSnapshot, b: FolderSnapshot) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// Folders that hold the same files with the same contents. The copy the keep rule prefers comes first.
public struct DuplicateFolderGroup: Sendable, Identifiable, Equatable {
    public let id: String
    public let fileCount: Int
    /// Length of each copy in bytes.
    public let length: Int64
    public let folders: [DuplicateFolder]

    public init(id: String, fileCount: Int, length: Int64, folders: [DuplicateFolder]) {
        self.id = id
        self.fileCount = fileCount
        self.length = length
        self.folders = folders.sorted(by: Self.prefers)
    }

    /// The copy to keep when the results first appear.
    public var suggestedKeep: DuplicateFolder { folders[0] }

    /// Space that moving every copy but the suggested one to the Trash would free.
    public var wastedBytes: Int64 {
        folders.dropFirst().filter(\.canBeTrashed).reduce(0) { $0 + $1.bytes }
    }

    /// Space the copies share with each other (clones and hard links), which removing them does not free.
    public var sharedBytes: Int64 { folders.dropFirst().reduce(0) { $0 + $1.sharedBytes } }

    /// True when every copy but the suggested one is named like a copy of it. See `looksLikeCopies(keeping:)`.
    public var looksLikeCopies: Bool { looksLikeCopies(keeping: suggestedKeep.path) }

    /// True when every copy that can go, other than `keptPath`, is named like a copy of the kept folder ("Photos
    /// copy", "Photos 2", "Photos (1)", "Photos backup", "Backup/Photos"). When not, the folders may only happen to
    /// match (two projects with the same assets), so the app asks the person to review the group before anything is
    /// ticked.
    public func looksLikeCopies(keeping keptPath: String) -> Bool {
        let others = folders.filter { $0.canBeTrashed && $0.path != keptPath }
        return !others.isEmpty && others.allSatisfy { Self.isNamedLikeCopy($0.path, of: keptPath) }
    }

    /// True for "Photos copy", "Photos copy 2", "Photos (1)", "Photos 2", "Photos-old" or "Photos backup", and for a
    /// folder with the same name inside a folder named like a backup ("Backup/Photos", "Old Mac/Photos"). Only the
    /// folders below the part the two paths share count, so "Archive/ProjA/Resources" and "Archive/ProjB/Resources"
    /// are not copies: they only share a name, and both may be needed.
    public static func isNamedLikeCopy(_ path: String, of originalPath: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        if KeepRule.looksLikeCopy(name) { return true }
        let lower = name.lowercased(), base = (originalPath as NSString).lastPathComponent.lowercased()
        if lower == base {
            let parents = Array((path as NSString).deletingLastPathComponent.split(separator: "/"))
            let originalParents = Array((originalPath as NSString).deletingLastPathComponent.split(separator: "/"))
            var shared = 0
            while shared < min(parents.count, originalParents.count),
                  parents[shared].lowercased() == originalParents[shared].lowercased() { shared += 1 }
            return parents.dropFirst(shared).contains { component in
                component.lowercased().range(of: #"(^|[ _-])(backups?|old|archives?|archived|copy|copies|bak)([ _-]|$)"#,
                                             options: .regularExpression) != nil
            }
        }
        guard lower.hasPrefix(base) else { return false }
        let rest = String(lower.dropFirst(base.count))
        return rest.range(of: #"^[ _.-]*(\d+|\(\d+\)|copy( \d+)?|kopie|copia|copie|backup|bak|old|orig|original)$"#,
                          options: .regularExpression) != nil
    }

    /// The same group without the given paths, or nil when fewer than two copies, or no copy that can be moved, are left.
    public func removing(_ removed: Set<String>) -> DuplicateFolderGroup? {
        let left = folders.filter { folder in
            !removed.contains { folder.path == $0 || folder.path.hasPrefix($0 + "/") }
        }
        guard left.count > 1, left.contains(where: \.canBeTrashed) else { return nil }
        return DuplicateFolderGroup(id: id, fileCount: fileCount, length: length, folders: left)
    }

    /// Keeps a protected folder first (it can never go anyway), then the copy the file keep rule prefers: not in
    /// Downloads or the Trash, not named like a copy, then the oldest, then the shortest path.
    static func prefers(_ a: DuplicateFolder, _ b: DuplicateFolder) -> Bool {
        if a.canBeTrashed != b.canBeTrashed { return !a.canBeTrashed }
        return KeepRule.prefers(DuplicateFile(path: a.path, bytes: a.bytes, modified: a.modified),
                                DuplicateFile(path: b.path, bytes: b.bytes, modified: b.modified))
    }
}

public struct DuplicateFolderProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        /// Reading the folder, when no scan was given.
        case listing
        /// Comparing folders that hold the same names, and reading the files that differ.
        case comparing
    }

    public var stage: Stage
    /// Files found for `listing`, folders compared for `comparing`.
    public var done: Int64
    public var total: Int64
    /// Bytes of file contents read so far.
    public var bytesRead: Int64
    /// Groups of duplicate folders found so far.
    public var found: Int

    public init(stage: Stage, done: Int64 = 0, total: Int64 = 0, bytesRead: Int64 = 0, found: Int = 0) {
        self.stage = stage
        self.done = done
        self.total = total
        self.bytesRead = bytesRead
        self.found = found
    }

    /// How far the search is, from 0 to 1.
    public var fraction: Double {
        switch stage {
        case .listing: return 0
        case .comparing: return total > 0 ? 0.05 + 0.95 * min(1, Double(done) / Double(total)) : 0.05
        }
    }
}

/// Finds folders whose whole contents match another folder: the same relative paths, and files with the same bytes.
/// Finder's metadata (`.DS_Store`, `._` files, `Icon\r`) is ignored. Only the topmost matching folders are reported:
/// when two folders match, their matching subfolders are not reported again.
///
/// The scan is used first to find folders with the same names and file counts, without reading anything. Only those
/// folders' files are then compared by length and read (the first and last 64 KB, then whole files that still match),
/// reusing `DuplicateFinder`'s hashing. Folders holding cloud-only items, unreadable items, libraries the safety rules
/// protect (Photos, Music and the like) or anything the rules block are never read. It only looks; removing goes
/// through `CleanupService`.
public struct DuplicateFolderFinder: Sendable {
    public let policy: SafetyPolicy
    /// Folders whose files are shorter than this together are left out. Empty folders always are.
    public var minimumSize: Int64
    public var maxConcurrentReads: Int
    /// Called with every file whose contents are read. For tests.
    var onRead: (@Sendable (String) -> Void)?

    /// Finder's own view settings, which differ between copies without meaning anything. AppleDouble (`._`) files
    /// hold real data (resource forks, extended attributes) and are compared like any other file.
    static func isFinderMetadata(_ name: String) -> Bool {
        name == ".DS_Store" || name == "Icon\r" || name == ".localized"
    }

    /// System stores and Trash folders. A folder that holds one (such as the top of a disk) is never compared: its
    /// copy would not hold the same store, and moving it would take the store along.
    static let refusedFolderNames: Set<String> = [
        ".Trash", ".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".MobileBackups",
        ".TemporaryItems",
    ]

    /// Folders that tools manage. They are compared as part of the folder above, but never offered on their own:
    /// two projects with the same dependencies each need their own copy.
    static let toolFolderNames: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "DerivedData", "Pods", "Carthage", ".venv", "venv",
        "__pycache__", ".gradle", ".next", ".cache", ".idea", ".swiftpm",
    ]

    /// Libraries the safety rules protect. A folder that holds one is never read or offered.
    static let protectedLibraryExtensions = [".photoslibrary", ".musiclibrary", ".tvlibrary", ".imovielibrary", ".fcpbundle"]
        + SafetyPolicy.otherLibraryExtensions

    static func isProtectedLibrary(_ name: String) -> Bool {
        let lower = name.lowercased()
        return protectedLibraryExtensions.contains { lower.hasSuffix($0) }
    }

    public init(homePath: String = NSHomeDirectory(), minimumSize: Int64 = 1_048_576,
                maxConcurrentReads: Int = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))) {
        self.init(policy: SafetyPolicy(homePath: homePath), minimumSize: minimumSize, maxConcurrentReads: maxConcurrentReads)
    }

    public init(policy: SafetyPolicy, minimumSize: Int64 = 1_048_576,
                maxConcurrentReads: Int = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))) {
        self.policy = policy
        self.minimumSize = minimumSize
        self.maxConcurrentReads = maxConcurrentReads
    }

    /// Scans `folder` and looks for duplicate folders in it.
    public func find(folder: String, progress: (@Sendable (DuplicateFolderProgress) -> Void)? = nil,
                     onGroup: (@Sendable (DuplicateFolderGroup) -> Void)? = nil) async throws -> [DuplicateFolderGroup] {
        let tree = try await DiskScanner().scan(root: folder) { scan in
            progress?(DuplicateFolderProgress(stage: .listing, done: Int64(scan.files)))
        }
        return try await find(in: tree, progress: progress, onGroup: onGroup)
    }

    /// Looks for duplicate folders below `start` in a scan. `onGroup` is called with each group as soon as it is
    /// confirmed, largest folders first. The result is sorted by the space it can free, largest first.
    public func find(in tree: ScanTree, under start: ScanTree.Index = ScanTree.root,
                     progress: (@Sendable (DuplicateFolderProgress) -> Void)? = nil,
                     onGroup: (@Sendable (DuplicateFolderGroup) -> Void)? = nil) async throws -> [DuplicateFolderGroup] {
        let shapes = Shapes(tree: tree, start: start)
        try Task.checkCancellation()
        let candidates = candidateGroups(tree: tree, shapes: shapes)
        let total = Int64(candidates.reduce(0) { $0 + $1.count })
        var state = SearchState(total: total, progress: progress)
        state.report(force: true)

        var results: [DuplicateFolderGroup] = []
        for members in candidates {
            try Task.checkCancellation()
            defer {
                state.done += Int64(members.count)
                state.report()
            }
            // Subfolders of folders that already match: implied, so not reported again and not read.
            if let implied = impliedGroup(members, tree: tree, confirmed: state.confirmed) {
                for node in members { state.confirmed[node] = implied }
                continue
            }
            for group in try await confirm(members, tree: tree, state: &state) {
                results.append(group)
                state.found += 1
                onGroup?(group)
                state.report(force: true)
            }
        }
        state.done = total
        state.report(force: true)
        return results.sorted { $0.wastedBytes != $1.wastedBytes ? $0.wastedBytes > $1.wastedBytes : $0.id < $1.id }
    }

    // MARK: Shapes

    /// What the scan alone says about each folder below the start: whether it can be compared at all, a hash of
    /// the names inside it (at every depth), and how many files it holds.
    struct Shapes {
        /// Folders in the order they were reached, parents before their children.
        var order: [ScanTree.Index] = []
        var comparable: [Bool]
        var hash: [Int]
        var files: [Int32]
        var depth: [Int32]
        /// True for a folder that is, or is inside, a package or a folder that tools manage. Never offered.
        var hidden: [Bool]

        init(tree: ScanTree, start: ScanTree.Index) {
            let n = tree.count
            comparable = Array(repeating: false, count: n)
            hash = Array(repeating: 0, count: n)
            files = Array(repeating: 0, count: n)
            depth = Array(repeating: 0, count: n)
            hidden = Array(repeating: false, count: n)
            guard Int(start) < n, tree.kind(start).isContainer else { return }

            var stack: [ScanTree.Index] = [start]
            while let node = stack.popLast() {
                order.append(node)
                for child in tree.children(node) where tree.kind(child).isContainer {
                    let name = tree.name(child)
                    if tree.flags(child).contains(.removed) || DuplicateFolderFinder.refusedFolderNames.contains(name) { continue }
                    depth[Int(child)] = depth[Int(node)] + 1
                    hidden[Int(child)] = hidden[Int(node)] || tree.kind(child) == .package
                        || DuplicateFolderFinder.toolFolderNames.contains(name) || DuplicateFolderFinder.isProtectedLibrary(name)
                    stack.append(child)
                }
            }

            let unreadable: NodeFlags = [.inaccessible, .excluded, .otherVolume, .dataless, .unavailable]
            for node in order.reversed() {
                var ok = tree.flags(node).isDisjoint(with: unreadable) && !tree.isUnanswered(node)
                    && !DuplicateFolderFinder.isProtectedLibrary(tree.name(node))
                var parts: [Int] = []
                var count: Int32 = 0
                for child in tree.children(node) where ok {
                    let flags = tree.flags(child)
                    if flags.contains(.removed) { continue }
                    let name = tree.name(child)
                    var hasher = Hasher()
                    switch tree.kind(child) {
                    case .directory, .package:
                        if DuplicateFolderFinder.refusedFolderNames.contains(name) { ok = false; continue }
                        if !comparable[Int(child)] { ok = false; continue }
                        hasher.combine(0)
                        hasher.combine(name)
                        hasher.combine(hash[Int(child)])
                        count += files[Int(child)]
                    case .file, .symlink:
                        if DuplicateFolderFinder.isFinderMetadata(name) { continue }
                        if !flags.isDisjoint(with: unreadable) { ok = false; continue }
                        hasher.combine(tree.kind(child) == .file ? 1 : 2)
                        hasher.combine(name)
                        count += 1
                    case .other:
                        ok = false
                        continue
                    }
                    parts.append(hasher.finalize())
                }
                guard ok else { continue }
                parts.sort()
                var hasher = Hasher()
                for part in parts { hasher.combine(part) }
                comparable[Int(node)] = true
                hash[Int(node)] = hasher.finalize()
                files[Int(node)] = count
            }
        }
    }

    private struct ShapeKey: Hashable {
        let hash: Int
        let files: Int32
    }

    /// Folders with the same names inside and the same number of files, two or more at a time. Groups of larger
    /// folders come first, so a folder's group is always confirmed before the groups of its subfolders.
    func candidateGroups(tree: ScanTree, shapes: Shapes) -> [[ScanTree.Index]] {
        var byShape: [ShapeKey: [ScanTree.Index]] = [:]
        for node in shapes.order {
            let i = Int(node)
            guard shapes.comparable[i], !shapes.hidden[i], shapes.files[i] > 0, tree.kind(node) == .directory else { continue }
            byShape[ShapeKey(hash: shapes.hash[i], files: shapes.files[i]), default: []].append(node)
        }
        let groups = byShape.values.filter { $0.count > 1 }.map { members in
            members.sorted { tree.path(of: $0) < tree.path(of: $1) }
        }
        // Clones and hard links can make a copy count almost nothing in the scan, so the size check uses the largest.
        let sized = groups.compactMap { members -> (members: [ScanTree.Index], size: Int64, files: Int32, depth: Int32)? in
            let size = members.map { tree.size($0) }.max() ?? 0
            guard size >= minimumSize || members.contains(where: { self.sharesBlocks(under: $0, tree: tree) }) else { return nil }
            return (members, size, shapes.files[Int(members[0])], members.map { shapes.depth[Int($0)] }.min() ?? 0)
        }
        return sized.sorted { a, b in
            if a.size != b.size { return a.size > b.size }
            if a.files != b.files { return a.files > b.files }
            if a.depth != b.depth { return a.depth < b.depth }
            return tree.path(of: a.members[0]) < tree.path(of: b.members[0])
        }.map(\.members)
    }

    /// True when a file inside is a clone or a hard link, whose space the scan counts only once.
    private func sharesBlocks(under node: ScanTree.Index, tree: ScanTree) -> Bool {
        var stack = [node]
        while let n = stack.popLast() {
            for child in tree.children(n) {
                let flags = tree.flags(child)
                if flags.contains(.clone) || flags.contains(.hardLinkDuplicate) { return true }
                if tree.kind(child).isContainer { stack.append(child) }
            }
        }
        return false
    }

    /// The group of `members` when every one of them has the same name and sits in a different folder of one group
    /// that already matched: they are then the same subfolder of matching folders, so they match too.
    func impliedGroup(_ members: [ScanTree.Index], tree: ScanTree, confirmed: [ScanTree.Index: String]) -> String? {
        guard let first = members.first else { return nil }
        let name = tree.name(first)
        var parents = Set<ScanTree.Index>()
        var groupID: String?
        for node in members {
            guard tree.name(node) == name, let parent = tree.parent(node), let id = confirmed[parent],
                  groupID == nil || groupID == id, parents.insert(parent).inserted else { return nil }
            groupID = id
        }
        return groupID.map { $0 + "/" + name }
    }

    // MARK: Confirming

    private struct SearchState {
        let total: Int64
        let throttle: FolderProgressThrottle
        var done: Int64 = 0
        var bytesRead: Int64 = 0
        var found = 0
        /// Each folder that matched, with the id of its group.
        var confirmed: [ScanTree.Index: String] = [:]
        /// Hashes already worked out, by file stamp and kind of hash. The stamp is the one taken when the folder was
        /// described, so a file written since (even to the same length) is read again rather than matched by an old hash.
        var hashes: [HashRequest: String] = [:]

        init(total: Int64, progress: (@Sendable (DuplicateFolderProgress) -> Void)?) {
            self.total = total
            throttle = FolderProgressThrottle(progress)
        }

        func report(force: Bool = false) {
            throttle.send(DuplicateFolderProgress(stage: .comparing, done: min(done, total), total: total,
                                                  bytesRead: bytesRead, found: found), force: force)
        }
    }

    /// One item inside a folder, relative to it.
    struct Item: Hashable {
        enum Kind: Hashable { case folder, file, link }
        let relative: String
        let kind: Kind
        let length: Int64
        /// Where a symbolic link points.
        let target: String
        /// Length of a file's resource fork, 0 when it has none. Copies whose data match but whose resource forks
        /// differ (old Mac fonts, icons, aliases) are not the same.
        var resourceFork: Int64 = 0
    }

    /// The length of the resource fork of the file at `path`, 0 when it has none or it cannot be read.
    static func resourceForkLength(_ path: String) -> Int64 {
        #if canImport(Darwin)
        let length = FileNameBytes.withPath(path) { getxattr($0, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW) }
        return Int64(max(0, length))
        #else
        return 0
        #endif
    }

    /// A file inside a folder, as it is on disk now.
    private struct FileState {
        let path: String
        let length: Int64
        let allocated: Int64
        let identity: FileIdentity
        let linkCount: UInt64
        let node: ScanTree.Index
        /// Taken before the file is read, and the same stamp the folder's snapshot holds.
        let stamp: FileStamp
    }

    private struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    /// A hash of one file as it was when stamped: the stamp holds the file's identity, length and times, so a hash
    /// worked out for an earlier version of the file is never reused.
    private struct HashRequest: Hashable {
        let stamp: FileStamp
        let full: Bool
    }

    /// A folder being confirmed: its items in order, and its files in the same order.
    private struct Member {
        let node: ScanTree.Index
        let path: String
        let identity: FileIdentity
        let protection: String?
        let items: [Item]
        let files: [FileState]
        let snapshot: FolderSnapshot
        var tokens: [String] = []
    }

    /// Reads what is needed to tell which of `members` really match, and returns the groups that do.
    private func confirm(_ members: [ScanTree.Index], tree: ScanTree,
                         state: inout SearchState) async throws -> [DuplicateFolderGroup] {
        var ready: [Member] = []
        var folderIDs = Set<FileIdentity>()
        for node in members {
            try Task.checkCancellation()
            // The same folder reached by two paths (a firmlink) is one folder, never a copy of itself.
            guard let member = describe(node, tree: tree), folderIDs.insert(member.identity).inserted else { continue }
            ready.append(member)
        }

        // Same items with the same lengths.
        var groups = Dictionary(grouping: ready, by: \.items).values.filter { $0.count > 1 }.map(Array.init)
        groups.removeAll { group in group[0].files.reduce(Int64(0)) { $0 + $1.length } < minimumSize }

        // Same first and last 64 KB (whole files up to 128 KB), then the same whole contents.
        for full in [false, true] {
            var next: [[Member]] = []
            for group in groups {
                try Task.checkCancellation()
                next += try await split(group, full: full, state: &state)
            }
            groups = next
        }

        var out: [DuplicateFolderGroup] = []
        for group in groups {
            var digest = ContentDigest()
            for (item, token) in zip(group[0].items.filter { $0.kind == .file }, group[0].tokens) {
                digest.update(Data((item.relative + "\u{0}" + token + "\u{0}").utf8))
            }
            let first = group[0]
            let length = first.files.reduce(Int64(0)) { $0 + $1.length }
            let fileCount = first.items.filter { $0.kind != .folder }.count
            // A link that leads into another copy would break when that copy goes, so such folders are not copies.
            if Self.linksLeadIntoOtherCopies(group.map { ($0.path, $0.items) }) { continue }
            // Part of a group whose other folders differed may still be the same subfolder of matching folders.
            if let implied = impliedGroup(group.map(\.node), tree: tree, confirmed: state.confirmed) {
                for member in group { state.confirmed[member.node] = implied }
                continue
            }
            let id = "\(fileCount)-\(length)-\(digest.finish().prefix(24))-\(first.node)"
            for member in group { state.confirmed[member.node] = id }
            let folders = group.map { folder(for: $0, tree: tree, fileCount: fileCount, length: length) }
            guard folders.contains(where: \.canBeTrashed) else { continue }
            out.append(DuplicateFolderGroup(id: id, fileCount: fileCount, length: length, folders: folders))
        }
        return out
    }

    /// The items of a folder from the scan, checked again on disk. Nil when it must not be read or offered.
    private func describe(_ node: ScanTree.Index, tree: ScanTree) -> Member? {
        let path = tree.path(of: node)
        if CloudPlaceholder.isInCloudFolder(path) { return nil }
        let verdict = policy.verdict(for: path)
        if verdict.isBlocked { return nil }
        // A Photos library renamed to a plain folder, or a folder inside one.
        if SafetyPolicy.isPhotosLibraryFolder(path) || SafetyPolicy.isInsideRenamedPhotosLibrary(path) { return nil }
        guard let entry = DirectoryReader.entry(atPath: path), entry.kind == .directory,
              !CloudPlaceholder.isDataless(flags: entry.fileFlags, allocated: entry.allocated, length: entry.length,
                                           isDirectory: true, inCloudFolder: false) else { return nil }

        var items: [Item] = []
        var files: [(Item, FileState)] = []
        var stamps: [String: FileStamp] = [:]
        var stack: [(ScanTree.Index, String)] = [(node, "")]
        while let (folder, prefix) = stack.popLast() {
            for child in tree.children(folder) {
                let flags = tree.flags(child)
                if flags.contains(.removed) { continue }
                let name = tree.name(child)
                let relative = prefix + name
                let childPath = path + "/" + relative
                // Moving the folder moves everything inside, so nothing inside may be blocked either (the Music app's
                // media folder or a Messages store inside a folder that is itself allowed).
                if policy.verdict(for: childPath).isBlocked { return nil }
                switch tree.kind(child) {
                case .directory, .package:
                    if Self.refusedFolderNames.contains(name) { return nil }
                    items.append(Item(relative: relative, kind: .folder, length: 0, target: ""))
                    stack.append((child, relative + "/"))
                case .file:
                    if Self.isFinderMetadata(name) { continue }
                    // Look again: the file may have changed or gone to the cloud since the scan. The stamp is taken
                    // before the file is read, so a change while it is read shows at the check before a clean.
                    guard let stamp = FileStamp.read(childPath), let now = DirectoryReader.entry(atPath: childPath),
                          now.kind == .file, now.inode == stamp.inode, now.length == stamp.length,
                          !CloudPlaceholder.isDataless(flags: now.fileFlags, allocated: now.allocated, length: now.length,
                                                       isDirectory: false, inCloudFolder: false) else { return nil }
                    let item = Item(relative: relative, kind: .file, length: now.length, target: "",
                                    resourceFork: Self.resourceForkLength(childPath))
                    items.append(item)
                    stamps[relative] = stamp
                    files.append((item, FileState(path: childPath, length: now.length, allocated: now.allocated,
                                                  identity: FileIdentity(device: now.device, inode: now.inode),
                                                  linkCount: now.linkCount, node: child, stamp: stamp)))
                case .symlink:
                    if Self.isFinderMetadata(name) { continue }
                    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: childPath) else { return nil }
                    items.append(Item(relative: relative, kind: .link, length: 0, target: target))
                case .other:
                    return nil
                }
            }
        }
        items.sort { $0.relative < $1.relative }
        files.sort { $0.0.relative < $1.0.relative }
        return Member(node: node, path: path, identity: FileIdentity(device: entry.device, inode: entry.inode),
                      protection: verdict.message, items: items, files: files.map(\.1),
                      snapshot: FolderSnapshot(items: items, stamps: stamps))
    }

    /// Splits a group of folders with the same items by the contents of their files. Files that are the same file on
    /// disk (hard links) are not read, and each file is read at most once.
    private func split(_ group: [Member], full: Bool, state: inout SearchState) async throws -> [[Member]] {
        let count = group[0].files.count
        var requests: [HashRequest: FileState] = [:]
        var positions: [Bool] = Array(repeating: false, count: count)
        for i in 0..<count {
            let identities = Set(group.map { $0.files[i].identity })
            // Whole files up to 128 KB are already read whole by the first pass.
            let needed = identities.count > 1 && (!full || group[0].files[i].length > Int64(2 * DuplicateFinder.edgeSize))
            positions[i] = needed
            guard needed else { continue }
            for member in group {
                let request = HashRequest(stamp: member.files[i].stamp, full: full)
                if state.hashes[request] == nil, requests[request] == nil { requests[request] = member.files[i] }
            }
        }
        let read = try await hashEach(Array(requests), full: full) { bytes in
            state.bytesRead += bytes
            state.report()
        }
        state.hashes.merge(read) { first, _ in first }

        var withTokens: [Member] = []
        for var member in group {
            var tokens = full ? member.tokens : Array(repeating: "", count: count)
            for i in 0..<count where positions[i] {
                // A file that could not be read matches nothing.
                tokens[i] = state.hashes[HashRequest(stamp: member.files[i].stamp, full: full)]
                    ?? "unreadable:" + member.path + "/" + String(i)
            }
            if !full {
                for i in 0..<count where !positions[i] { tokens[i] = "same" }
            }
            member.tokens = tokens
            withTokens.append(member)
        }
        return Dictionary(grouping: withTokens, by: \.tokens).values.filter { $0.count > 1 }
            .map { $0.sorted { $0.path < $1.path } }
            .sorted { $0[0].path < $1[0].path }
    }

    private func hashEach(_ items: [(HashRequest, FileState)], full: Bool,
                          onRead: (Int64) -> Void) async throws -> [HashRequest: String] {
        guard !items.isEmpty else { return [:] }
        let limit = max(1, maxConcurrentReads)
        let readLog = self.onRead
        return try await withThrowingTaskGroup(of: (HashRequest, Int64, String?).self) { group in
            var next = 0
            var out: [HashRequest: String] = [:]
            func add(_ item: (HashRequest, FileState)) {
                let (request, file) = item
                group.addTask {
                    readLog?(file.path)
                    let hash = full ? FileHasher.full(file.path, length: file.length) : FileHasher.edges(file.path, length: file.length)
                    let bytes = full ? file.length : min(file.length, Int64(2 * DuplicateFinder.edgeSize))
                    return (request, bytes, hash)
                }
            }
            while next < min(limit, items.count) {
                add(items[next])
                next += 1
            }
            while let (request, bytes, hash) = try await group.next() {
                try Task.checkCancellation()
                onRead(bytes)
                if let hash { out[request] = hash }
                if next < items.count {
                    add(items[next])
                    next += 1
                }
            }
            return out
        }
    }

    /// What moving `member` to the Trash would free. A hard-linked file frees nothing while another link to it is
    /// left, and an APFS clone frees only its own blocks (the scan's clone accounting), so the space a copy shares is
    /// never counted as freed.
    private func folder(for member: Member, tree: ScanTree, fileCount: Int, length: Int64) -> DuplicateFolder {
        var bytes: Int64 = 0
        var shared: Int64 = 0
        for file in member.files {
            if file.linkCount > 1 {
                shared += file.allocated
            } else if let clone = tree.clones[file.node] {
                let own = max(0, file.allocated - clone.sharedBytes)
                bytes += own
                shared += file.allocated - own
            } else {
                bytes += file.allocated
            }
        }
        return DuplicateFolder(path: member.path, fileCount: fileCount, length: length, bytes: bytes, sharedBytes: shared,
                               modified: tree.modifiedDate(member.node), protection: member.protection,
                               snapshot: member.snapshot)
    }

    /// True when a symbolic link in one folder of the group, absolute or relative, leads into another folder of
    /// the group (or to it).
    static func linksLeadIntoOtherCopies(_ folders: [(path: String, items: [Item])]) -> Bool {
        let roots = folders.map { folder -> [String] in
            [folder.path, SafetyPolicy.realPath(folder.path)].compactMap { $0 }
        }
        for (index, folder) in folders.enumerated() {
            for item in folder.items where item.kind == .link {
                let base = ((folder.path + "/" + item.relative) as NSString).deletingLastPathComponent
                let joined = item.target.hasPrefix("/") ? item.target : base + "/" + item.target
                let targets = [(joined as NSString).standardizingPath, SafetyPolicy.realPath(joined)].compactMap { $0 }
                for (other, paths) in roots.enumerated() where other != index {
                    if targets.contains(where: { target in paths.contains { target == $0 || target.hasPrefix($0 + "/") } }) {
                        return true
                    }
                }
            }
        }
        return false
    }

    // MARK: Checking before a clean

    /// True when `copy` and `original` are still what the search compared, read from disk now: the same items, and
    /// no file in either was written, replaced or resized since (each file's identity, length, modification and
    /// change times are the same). Checked just before a copy goes to the Trash, so a folder that changed since the
    /// search is left alone. Folders without a snapshot from the search never match.
    public static func stillMatches(_ copy: DuplicateFolder, _ original: DuplicateFolder) -> Bool {
        let a = copy.path, b = original.path
        guard a != b, !a.hasPrefix(b + "/"), !b.hasPrefix(a + "/"),
              let copyEntry = DirectoryReader.entry(atPath: a), let originalEntry = DirectoryReader.entry(atPath: b),
              copyEntry.device != originalEntry.device || copyEntry.inode != originalEntry.inode,
              let copySnapshot = copy.snapshot, let originalSnapshot = original.snapshot,
              !copySnapshot.items.isEmpty, copySnapshot.items == originalSnapshot.items,
              copySnapshot.isCurrent(at: a), originalSnapshot.isCurrent(at: b) else { return false }
        // A link added inside since could lead into the kept copy.
        return !linksLeadIntoOtherCopies([(a, copySnapshot.items), (b, originalSnapshot.items)])
    }

    /// Every item inside `folder`, read from disk. Nil when something cannot be read or is only in the cloud.
    static func listing(_ folder: String) -> [Item]? {
        guard let root = DirectoryReader.entry(atPath: folder), root.kind == .directory else { return nil }
        var out: [Item] = []
        var stack: [String] = [""]
        let inCloud = CloudPlaceholder.isInCloudFolder(folder)
        while let prefix = stack.popLast() {
            let path = prefix.isEmpty ? folder : folder + "/" + prefix.dropLast()
            guard let entries = DirectoryReader.list(path: path) else { return nil }
            for entry in entries {
                let relative = prefix + entry.name
                if CloudPlaceholder.isDataless(flags: entry.fileFlags, allocated: entry.allocated, length: entry.length,
                                               isDirectory: entry.kind == .directory, inCloudFolder: inCloud) { return nil }
                switch entry.kind {
                case .directory, .package:
                    if refusedFolderNames.contains(entry.name) { return nil }
                    out.append(Item(relative: relative, kind: .folder, length: 0, target: ""))
                    stack.append(relative + "/")
                case .file:
                    if isFinderMetadata(entry.name) { continue }
                    out.append(Item(relative: relative, kind: .file, length: entry.length, target: "",
                                    resourceFork: resourceForkLength(folder + "/" + relative)))
                case .symlink:
                    if isFinderMetadata(entry.name) { continue }
                    let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: folder + "/" + relative)) ?? ""
                    out.append(Item(relative: relative, kind: .link, length: 0, target: target))
                case .other:
                    return nil
                }
            }
        }
        return out.sorted { $0.relative < $1.relative }
    }
}

/// Calls the progress handler at most every 100 ms, unless forced.
private final class FolderProgressThrottle: @unchecked Sendable {
    private let handler: (@Sendable (DuplicateFolderProgress) -> Void)?
    private let clock = ContinuousClock()
    private var last: ContinuousClock.Instant?

    init(_ handler: (@Sendable (DuplicateFolderProgress) -> Void)?) {
        self.handler = handler
    }

    func send(_ progress: DuplicateFolderProgress, force: Bool = false) {
        guard let handler else { return }
        let now = clock.now
        if !force, let last, now - last < .milliseconds(100) { return }
        last = now
        handler(progress)
    }
}

/// Which copies of each group of duplicate folders are ticked for the Trash, and which copy is kept. The kept copy
/// and protected copies can never be ticked, so every group always keeps at least one copy.
///
/// Groups can nest (a folder that matches another may hold a subfolder that also matches a third folder). A clean
/// therefore leaves out every group whose kept copy is inside a folder going to the Trash, so no content is ever
/// left without a copy, and every folder inside a kept copy, so a kept folder never loses a subfolder.
public struct DuplicateFolderSelection: Sendable, Equatable {
    public private(set) var kept: [String: String] = [:]
    public private(set) var ticked: Set<String> = []

    public init() {}

    /// Keeps the suggested copy of each group and ticks the rest, for groups whose folders are named like copies.
    /// Groups that need a review start with nothing ticked. In nested groups, a copy inside a kept folder is kept.
    public init(groups: [DuplicateFolderGroup]) {
        for group in groups.sorted(by: { Self.depth($0) < Self.depth($1) }) { adopt(group) }
    }

    /// Chooses the kept copy and the ticks of a group that was just found, next to the groups already chosen.
    /// A group that was already chosen is left as it is.
    public mutating func adopt(_ group: DuplicateFolderGroup) {
        guard kept[group.id] == nil else { return }
        let keptSoFar = Array(kept.values)
        let keep = group.folders.first { f in keptSoFar.contains { Self.isSameOrInside(f.path, $0) } }
            ?? group.folders.first { f in !ticked.contains { Self.isSameOrInside(f.path, $0) } }
            ?? group.suggestedKeep
        kept[group.id] = keep.path
        guard group.looksLikeCopies(keeping: keep.path),
              !ticked.contains(where: { Self.isSameOrInside(keep.path, $0) }) else { return }
        for folder in group.folders where folder.path != keep.path && folder.canBeTrashed
            && !ticked.contains(where: { Self.isSameOrInside(folder.path, $0) })
            && !keptSoFar.contains(where: { Self.isSameOrInside($0, folder.path) }) {
            ticked.insert(folder.path)
        }
    }

    static func depth(_ group: DuplicateFolderGroup) -> Int {
        group.folders.map { $0.path.split(separator: "/").count }.min() ?? 0
    }

    static func isSameOrInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder + "/")
    }

    public func keptPath(in group: DuplicateFolderGroup) -> String {
        if let path = kept[group.id], group.folders.contains(where: { $0.path == path }) { return path }
        return group.suggestedKeep.path
    }

    public func isKept(_ folder: DuplicateFolder, in group: DuplicateFolderGroup) -> Bool {
        keptPath(in: group) == folder.path
    }

    public func isTicked(_ folder: DuplicateFolder, in group: DuplicateFolderGroup) -> Bool {
        folder.canBeTrashed && !isKept(folder, in: group) && ticked.contains(folder.path)
    }

    /// Keeps `folder` instead. The copy that was kept before is ticked in its place when it can be moved.
    public mutating func keep(_ folder: DuplicateFolder, in group: DuplicateFolderGroup) {
        guard group.folders.contains(folder) else { return }
        let previous = group.folders.first { $0.path == keptPath(in: group) }
        kept[group.id] = folder.path
        ticked.remove(folder.path)
        if let previous, previous.path != folder.path, previous.canBeTrashed { ticked.insert(previous.path) }
    }

    public mutating func toggle(_ folder: DuplicateFolder, in group: DuplicateFolderGroup) {
        guard group.folders.contains(folder), folder.canBeTrashed, !isKept(folder, in: group) else { return }
        if ticked.contains(folder.path) { ticked.remove(folder.path) } else { ticked.insert(folder.path) }
    }

    /// Ticks or unticks every copy of the group except the kept one and protected ones.
    public mutating func setAll(_ group: DuplicateFolderGroup, selected: Bool) {
        let others = group.folders.filter { $0.canBeTrashed && $0.path != keptPath(in: group) }.map(\.path)
        if selected { ticked.formUnion(others) } else { ticked.subtract(others) }
    }

    public mutating func remove(_ removed: Set<String>) {
        ticked = ticked.filter { path in !removed.contains { Self.isSameOrInside(path, $0) } }
    }

    public func state(of group: DuplicateFolderGroup) -> JunkSelection.State {
        let count = selectedFolders(in: group).count
        if count == 0 { return .none }
        let movable = group.folders.filter { $0.canBeTrashed && $0.path != keptPath(in: group) }.count
        return count == movable ? .all : .some
    }

    /// The ticked copies of a group. Never every copy.
    public func selectedFolders(in group: DuplicateFolderGroup) -> [DuplicateFolder] {
        let keep = keptPath(in: group)
        let out = group.folders.filter { $0.canBeTrashed && $0.path != keep && ticked.contains($0.path) }
        return out.count < group.folders.count ? out : []
    }

    /// The ticked copies of all groups. A folder inside another ticked folder is left out: it goes with it.
    public func selectedFolders(in groups: [DuplicateFolderGroup]) -> [DuplicateFolder] {
        Self.outermost(groups.flatMap { selectedFolders(in: $0) })
    }

    public func selectedBytes(in groups: [DuplicateFolderGroup]) -> Int64 {
        selectedFolders(in: groups).reduce(0) { $0 + $1.bytes }
    }

    /// What a clean may move to the Trash: the ticked copies of groups whose kept copy is still there and is not
    /// inside (or the same as) a folder that goes to the Trash, leaving out any copy inside another group's kept copy.
    public func removableFolders(in groups: [DuplicateFolderGroup],
                                 fileExists: (String) -> Bool = FileNameBytes.exists) -> [DuplicateFolder] {
        var active = groups.filter { fileExists(keptPath(in: $0)) && !selectedFolders(in: $0).isEmpty }
        while true {
            let trash = active.flatMap { selectedFolders(in: $0) }.map(\.path)
            let safe = active.filter { group in
                let keep = keptPath(in: group)
                return !trash.contains { Self.isSameOrInside(keep, $0) }
            }
            if safe.count == active.count { break }
            active = safe
        }
        // A kept copy never loses a subfolder in the same clean, even when that subfolder is a copy in another group.
        let keptCopies = active.map { keptPath(in: $0) }
        let trash = active.flatMap { selectedFolders(in: $0) }.filter { folder in
            !keptCopies.contains { Self.isSameOrInside(folder.path, $0) }
        }
        return Self.outermost(trash)
    }

    /// The pairs of copy and kept original that a clean may move, for the last check on disk.
    public func removablePairs(in groups: [DuplicateFolderGroup],
                               fileExists: (String) -> Bool = FileNameBytes.exists) -> [(copy: DuplicateFolder, original: DuplicateFolder)] {
        let removable = Set(removableFolders(in: groups, fileExists: fileExists).map(\.path))
        var out: [(DuplicateFolder, DuplicateFolder)] = []
        var seen = Set<String>()
        for group in groups {
            for folder in selectedFolders(in: group) where removable.contains(folder.path) && seen.insert(folder.path).inserted {
                let keep = keptPath(in: group)
                guard let original = group.folders.first(where: { $0.path == keep }) else { continue }
                out.append((folder, original))
            }
        }
        return out
    }

    static func outermost(_ folders: [DuplicateFolder]) -> [DuplicateFolder] {
        var seen = Set<String>()
        let unique = folders.filter { seen.insert($0.path).inserted }
        return unique.filter { folder in
            !unique.contains { $0.path != folder.path && folder.path.hasPrefix($0.path + "/") }
        }
    }
}
