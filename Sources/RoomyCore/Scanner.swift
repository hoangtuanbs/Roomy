import Foundation

public struct ScanProgress: Sendable, Equatable {
    public var files: Int = 0
    public var directories: Int = 0
    public var bytes: Int64 = 0
    public var currentPath: String = ""
    public var elapsed: Duration = .zero

    public init() {}
}

/// When the scanner puts a time limit on each folder read.
public enum ResponseLimit: Sendable, Equatable {
    /// Only when the scanned folder is on a volume that is not local (a network share), as macOS reports it.
    case nonLocalVolumes
    /// On every read, wherever the folder is. For tests.
    case always
    /// Never. Reads wait as long as the system takes.
    case never
}

public struct ScanOptions: Sendable {
    public var maxConcurrentReads: Int
    public var stayOnVolume: Bool
    public var excludedPaths: Set<String>
    public var progressInterval: Duration
    /// Asks APFS which files are clones, so their shared blocks are counted once.
    public var detectClones: Bool
    /// Reads the folders. Cloud folders whose app does not answer are given up on after a short wait.
    public var reader: FolderReader
    /// Which scans give each folder read a time limit (see `folderTimeout`). Local disks are never limited by default,
    /// so their scans are not slowed down.
    public var responseLimit: ResponseLimit
    /// How long one folder read may take before the folder is recorded as not answering.
    public var folderTimeout: TimeInterval
    /// How many folders in a row may not answer before the scan stops early (`ScanCompletion.volumeNotResponding`).
    public var timeoutsBeforeStop: Int
    /// Counts the reads that passed their deadline per volume. While a volume has one stuck, its scans give up at once.
    public var stuckReads: StuckReads

    public init(
        maxConcurrentReads: Int = max(4, ProcessInfo.processInfo.activeProcessorCount * 2),
        stayOnVolume: Bool = true,
        excludedPaths: Set<String> = [],
        progressInterval: Duration = .milliseconds(100),
        detectClones: Bool = true,
        reader: FolderReader = .standard,
        responseLimit: ResponseLimit = .nonLocalVolumes,
        folderTimeout: TimeInterval = 10,
        timeoutsBeforeStop: Int = 3,
        stuckReads: StuckReads = .shared
    ) {
        self.maxConcurrentReads = maxConcurrentReads
        self.stayOnVolume = stayOnVolume
        self.excludedPaths = excludedPaths
        self.progressInterval = progressInterval
        self.detectClones = detectClones
        self.reader = reader
        self.responseLimit = responseLimit
        self.folderTimeout = folderTimeout
        self.timeoutsBeforeStop = timeoutsBeforeStop
        self.stuckReads = stuckReads
    }
}

public enum ScanError: Error, LocalizedError, Equatable {
    case notFound(String)
    case notADirectory(String)
    /// The folder's disk did not answer in time, so nothing was read.
    case notResponding(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let path): return String(format: String(localized: "%@ does not exist."), path)
        case .notADirectory(let path): return String(format: String(localized: "%@ is not a folder."), path)
        case .notResponding(let path): return String(format: String(localized: "%@ is not answering."), path)
        }
    }
}

/// Walks a folder tree in parallel. Only the collecting loop touches the tree.
public struct DiskScanner: Sendable {
    public var options: ScanOptions

    public init(options: ScanOptions = ScanOptions()) {
        self.options = options
    }

    /// Scans `rawRoot`. Clones of the `cloneFamilies` count only their own space, because another part of a larger
    /// tree already carries the space they share.
    public func scan(
        root rawRoot: String,
        cloneFamilies: Set<UInt64> = [],
        progress: (@Sendable (ScanProgress) -> Void)? = nil
    ) async throws -> ScanTree {
        let root = Self.standardize(rawRoot)
        // Taken first, so whatever changes while the scan runs is in the history a quick rescan reads.
        let journalID = ChangeJournal.currentEventID()
        let volumeKey = VolumeInfo.mountKey(forPath: root)
        guard let probe = await Self.probeRoot(root, volumeKey: volumeKey, options: options) else {
            // Nil also means the task was cancelled before the look began: that is a cancellation, not a stalled disk.
            try Task.checkCancellation()
            throw ScanError.notResponding(root)
        }
        guard let rootEntry = probe.entry else { throw ScanError.notFound(root) }
        guard rootEntry.kind == .directory else { throw ScanError.notADirectory(root) }

        let tree = ScanTree(rootPath: root, size: rootEntry.allocated, modified: rootEntry.modified)
        tree.journalID = journalID
        tree.volumeID = probe.volumeID
        let rules = EntryRules(root: root, rootDevice: rootEntry.device, options: options)
        // Only set for scans whose folder reads get a time limit (network shares); nil keeps local reads untouched.
        let limit = Self.folderTimeLimit(isLocal: probe.isLocal, options: options)
        let stuckReads = options.stuckReads
        let stopAfter = max(1, options.timeoutsBeforeStop)
        var unansweredInARow = 0

        let clock = ContinuousClock()
        let start = clock.now
        var lastReport = start
        var stats = ScanProgress()
        var counter = SpaceCounter(cloneFamilies: cloneFamilies)
        let maxReads = max(1, options.maxConcurrentReads)
        let clones = options.detectClones
        let reader = options.reader

        try await withThrowingTaskGroup(of: Listing.self) { group in
            var pending: [(ScanTree.Index, String)] = [(ScanTree.root, root)]
            var running = 0

            loop: while true {
                while running < maxReads, let (node, path) = pending.popLast() {
                    group.addTask {
                        guard let limit else {
                            return Listing(node: node, path: path, outcome: .read(reader.list(path, clones: clones)))
                        }
                        // The read runs on a thread of its own; a folder that does not answer in time is given up on.
                        guard let read = await TimeLimit.run(seconds: limit, stuck: stuckReads, volume: volumeKey,
                                                             { reader.list(path, clones: clones) }) else {
                            return Listing(node: node, path: path, outcome: .notAnswering)
                        }
                        return Listing(node: node, path: path, outcome: .read(read))
                    }
                    running += 1
                }
                guard let listing = try await group.next() else { break }
                running -= 1
                try Task.checkCancellation()

                let entries: [RawEntry]
                switch listing.outcome {
                case .notAnswering:
                    tree.markUnanswered(listing.node)
                    unansweredInARow += 1
                    if unansweredInARow >= stopAfter {
                        // The volume has stopped answering: keep what was read and drop the reads still waiting.
                        tree.completion = .volumeNotResponding
                        group.cancelAll()
                        break loop
                    }
                    continue
                case .read(.entries(let listed)):
                    entries = listed
                case .read(.unreadable):
                    tree.insertFlags(.inaccessible, at: listing.node)
                    unansweredInARow = 0
                    continue
                case .read(.unavailable):
                    // A cloud drive whose app is not running: nothing of it is counted, and the scan goes on.
                    tree.insertFlags(.unavailable, at: listing.node)
                    unansweredInARow = 0
                    continue
                }
                unansweredInARow = 0
                stats.directories += 1
                let inCloud = CloudPlaceholder.isInCloudFolder(listing.path)

                for entry in entries {
                    let childPath = Self.join(listing.path, entry.name)
                    let item = rules.classify(entry, path: childPath, inCloudFolder: inCloud, counter: &counter)
                    let index = tree.append(
                        name: entry.name,
                        parent: listing.node,
                        kind: item.kind,
                        size: item.size,
                        modified: entry.modified,
                        flags: item.flags
                    )
                    if let clone = item.clone { tree.setClone(clone, at: index) }
                    if let online = item.onlineBytes { tree.setOnlineSize(online, at: index) }
                    if item.descend {
                        pending.append((index, childPath))
                    } else if !item.kind.isContainer {
                        stats.files += 1
                    }
                    stats.bytes += item.size
                }

                if let progress, clock.now - lastReport >= options.progressInterval {
                    lastReport = clock.now
                    stats.currentPath = listing.path
                    stats.elapsed = lastReport - start
                    progress(stats)
                }
            }
        }

        tree.finalize()
        if let progress {
            stats.currentPath = root
            stats.elapsed = clock.now - start
            progress(stats)
        }
        return tree
    }

    /// The time limit for each folder read of a scan whose root is on a local (`isLocal`) or other volume, or nil
    /// when reads are not limited.
    static func folderTimeLimit(isLocal: Bool, options: ScanOptions) -> TimeInterval? {
        switch options.responseLimit {
        case .never: return nil
        case .always: return options.folderTimeout
        case .nonLocalVolumes: return isLocal ? nil : options.folderTimeout
        }
    }

    /// Reads the scan's root with the time limit that applies to its folder reads, so a share that does not answer
    /// cannot hold the scan (nil: it did not answer in time). With `.never` the read waits as long as it takes.
    static func probeRoot(_ root: String, volumeKey: String, options: ScanOptions) async -> RootProbe? {
        let probe = options.reader.probe
        if options.responseLimit == .never { return probe(root) }
        // Every root is limited, local or not: a stuck disk must not stall the start of a scan either.
        return await TimeLimit.run(seconds: options.folderTimeout, stuck: options.stuckReads, volume: volumeKey) {
            probe(root)
        }
    }

    /// True when `path` is `folder` itself or lies inside it. Compares whole path components, so `/a/Downloads2` is not
    /// inside `/a/Downloads`.
    public static func isInside(_ path: String, folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    public static func standardize(_ path: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        p = (p as NSString).standardizingPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func join(_ dir: String, _ name: String) -> String {
        dir == "/" ? "/" + name : dir + "/" + name
    }
}

private struct Listing: Sendable {
    /// What came back for a folder: its read, or nothing because the read did not answer in time.
    enum Outcome: Sendable {
        case read(GuardedListing)
        case notAnswering
    }

    let node: ScanTree.Index
    let path: String
    let outcome: Outcome
}

struct InodeKey: Hashable {
    let device: UInt64
    let inode: UInt64
}

/// Counts each piece of disk space once while entries are added: hard links after the first add nothing, and a
/// clone after the first of its family adds only its private space.
struct SpaceCounter {
    var seenInodes = Set<InodeKey>()
    var cloneFamilies = Set<UInt64>()

    static func family(device: UInt64, id: UInt64) -> UInt64 {
        id ^ (device &* 0x9E37_79B9_7F4A_7C15)
    }
}

/// What the scanner makes of one directory entry.
struct ClassifiedEntry {
    var kind: NodeKind
    var size: Int64
    var flags: NodeFlags
    var descend: Bool
    var clone: CloneInfo?
    var onlineBytes: Int64?
}

/// The rules of one scan for an entry: its kind, the space it adds, its flags, and whether to look inside it.
/// Shared by full scans and quick rescans, so both count the same way.
struct EntryRules: Sendable {
    let allowedDevices: Set<UInt64>
    let excluded: Set<String>
    let stayOnVolume: Bool

    init(root: String, rootDevice: UInt64, options: ScanOptions) {
        var allowed: Set<UInt64> = [rootDevice]
        var excluded = options.excludedPaths
        #if os(macOS)
        if root == "/" {
            if let data = DirectoryReader.entry(atPath: "/System/Volumes/Data") {
                allowed.insert(data.device)
            }
            excluded.insert("/System/Volumes/Data")
        }
        #endif
        self.allowedDevices = allowed
        self.excluded = excluded
        self.stayOnVolume = options.stayOnVolume
    }

    func classify(_ entry: RawEntry, path: String, inCloudFolder: Bool, counter: inout SpaceCounter) -> ClassifiedEntry {
        var out = ClassifiedEntry(kind: entry.kind, size: entry.allocated, flags: [], descend: false)

        if CloudPlaceholder.isDataless(flags: entry.fileFlags, allocated: entry.allocated, length: entry.length,
                                       isDirectory: entry.kind == .directory, inCloudFolder: inCloudFolder) {
            // Its contents are in the cloud. Looking inside a cloud-only folder could make macOS fetch it.
            out.flags.insert(.dataless)
            out.size = 0
            if entry.kind == .file { out.onlineBytes = entry.length }
            if entry.kind == .directory && PackageTypes.isPackage(name: entry.name) { out.kind = .package }
            return out
        }

        if out.kind != .directory && entry.linkCount > 1 {
            if !counter.seenInodes.insert(InodeKey(device: entry.device, inode: entry.inode)).inserted {
                out.size = 0
                out.flags.insert(.hardLinkDuplicate)
                return out
            }
        }
        if let clone = entry.clone {
            let family = SpaceCounter.family(device: entry.device, id: clone.id)
            out.flags.insert(.clone)
            let first = counter.cloneFamilies.insert(family).inserted
            out.clone = CloneInfo(family: family, sharedBytes: entry.allocated - clone.privateBytes, carriesShared: first)
            if !first { out.size = clone.privateBytes }
        }
        if out.kind == .directory && PackageTypes.isPackage(name: entry.name) {
            out.kind = .package
        }

        out.descend = out.kind.isContainer
        if out.descend && stayOnVolume && !allowedDevices.contains(entry.device) {
            out.flags.insert(.otherVolume)
            out.descend = false
        }
        if out.descend && excluded.contains(path) {
            out.flags.insert(.excluded)
            out.descend = false
        }
        return out
    }
}

public enum PackageTypes {
    public static let extensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "appex", "xpc",
        "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band",
        "xcarchive", "xcodeproj", "xcworkspace", "playground", "xcassets",
        "rtfd", "pages", "numbers", "key", "sparsebundle", "pkg", "mpkg",
    ]

    public static func isPackage(name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return extensions.contains(name[name.index(after: dot)...].lowercased())
    }
}

/// What a scan learns about its root folder before reading it: the folder's entry, the disk it is on, and whether that
/// disk is local. Read in one go, with a time limit, because each of these can block on a stalled network share.
struct RootProbe: Sendable {
    let entry: RawEntry?
    let volumeID: String
    let isLocal: Bool

    static func read(path: String) -> RootProbe {
        RootProbe(entry: DirectoryReader.entry(atPath: path),
                  volumeID: ChangeJournal.volumeID(forPath: path),
                  isLocal: VolumeInfo.isLocal(path: path))
    }
}
