import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: What System Data is made of

/// The named pieces "What's in System Data" measures. The order is the order they are shown in and the order they
/// claim space in: a folder already counted by an earlier piece is never counted again by a later one.
public enum SystemDataKind: String, CaseIterable, Sendable, Identifiable {
    case swap
    case snapshots
    case purgeable
    case deviceBackups
    case installers
    case onDeviceAssets
    case logs
    case userCaches
    case developer
    case virtualMachines
    case mail

    public var id: String { rawValue }

    /// Pieces whose size is read from folders on disk. The other two come from the disk itself (purgeable) or from
    /// Time Machine (snapshots).
    public static var measured: [SystemDataKind] { allCases.filter { $0 != .snapshots && $0 != .purgeable } }

    /// The tool in RoomyDisk that handles this piece, or `managedByMacOS` when only macOS can change it.
    public var action: SystemDataAction {
        switch self {
        case .swap, .onDeviceAssets: return .managedByMacOS
        case .snapshots: return .showSnapshots
        case .purgeable: return .freePurgeable
        case .deviceBackups, .mail: return .spaceHunters
        case .installers: return .showInFinder
        case .logs, .userCaches: return .smartClean
        case .developer, .virtualMachines: return .developerSpace
        }
    }
}

/// What a piece's button does. RoomyDisk's "What's in System Data" removes nothing itself; it only opens the tool
/// that does, or says that macOS manages the piece.
public enum SystemDataAction: String, Sendable, Equatable {
    case freePurgeable
    case showSnapshots
    case spaceHunters
    case developerSpace
    case smartClean
    case showInFinder
    case fullDiskAccess
    case managedByMacOS
}

/// Why a folder could not be read.
public enum FolderAccess: Sendable, Equatable {
    /// macOS protects it (privacy), and Full Disk Access would let RoomyDisk read it.
    case needsFullDiskAccess
    /// Only an administrator or macOS itself may read it. RoomyDisk never asks for admin rights.
    case notReadable
}

/// How big a piece, or one of its folders, is. Never a made-up number: a folder that could not be read says so.
public enum SystemDataSize: Sendable, Equatable {
    /// Every file was read.
    case bytes(Int64)
    /// Some folders inside could not be read, so the real size is at least this.
    case atLeast(Int64, FolderAccess)
    /// Reading stopped at the time limit; at least this much was found by then.
    case timedOut(Int64)
    /// Nothing could be read.
    case denied(FolderAccess)
    /// macOS does not say, without admin rights.
    case unknown

    /// What is known for sure. Zero when nothing could be read.
    public var knownBytes: Int64 {
        switch self {
        case .bytes(let b), .atLeast(let b, _), .timedOut(let b): return b
        case .denied, .unknown: return 0
        }
    }

    public var isComplete: Bool {
        if case .bytes = self { return true }
        return false
    }

    /// The sizes of several folders of one piece, as one size. A missing folder counts as 0 bytes.
    public static func combined(_ sizes: [SystemDataSize]) -> SystemDataSize {
        guard !sizes.isEmpty else { return .bytes(0) }
        let total = sizes.reduce(Int64(0)) { $0 + $1.knownBytes }
        if sizes.contains(where: { if case .timedOut = $0 { return true }; return false }) { return .timedOut(total) }
        let accesses: [FolderAccess] = sizes.compactMap {
            switch $0 {
            case .denied(let access), .atLeast(_, let access): return access
            default: return nil
            }
        }
        // Full Disk Access is the one thing the person can do about it, so it wins when both reasons are there.
        let access: FolderAccess? = accesses.isEmpty ? nil
            : (accesses.contains(.needsFullDiskAccess) ? .needsFullDiskAccess : .notReadable)
        if sizes.allSatisfy({ if case .unknown = $0 { return true }; return false }) { return .unknown }
        if let access {
            let anyRead = sizes.contains { if case .denied = $0 { return false }; return true }
            // Nothing found where something was refused: say why, not "at least zero".
            return anyRead && total > 0 ? .atLeast(total, access) : .denied(access)
        }
        return .bytes(total)
    }
}

// MARK: Reading folders (injectable, so tests use fake trees)

/// One file or folder, as the reader sees it.
public struct SystemDataEntry: Sendable, Equatable {
    public var name: String
    public var isDirectory: Bool
    /// Space it takes on disk.
    public var allocated: Int64
    public var device: UInt64
    public var inode: UInt64
    public var linkCount: UInt64
    /// For an APFS clone: the id its family shares, and the space only this file uses.
    public var cloneID: UInt64?
    public var clonePrivateBytes: Int64
    /// Its contents are in the cloud (an iCloud or cloud drive placeholder): it takes no space and is not opened.
    public var isDataless: Bool

    public init(name: String, isDirectory: Bool, allocated: Int64, device: UInt64 = 0, inode: UInt64 = 0,
                linkCount: UInt64 = 1, cloneID: UInt64? = nil, clonePrivateBytes: Int64 = 0, isDataless: Bool = false) {
        self.name = name
        self.isDirectory = isDirectory
        self.allocated = allocated
        self.device = device
        self.inode = inode
        self.linkCount = linkCount
        self.cloneID = cloneID
        self.clonePrivateBytes = clonePrivateBytes
        self.isDataless = isDataless
    }
}

/// What listing a folder gave.
public enum SystemDataListing: Sendable, Equatable {
    case entries([SystemDataEntry])
    case missing
    case denied(FolderAccess)
}

/// Reads sizes from the disk. The app uses `DiskSystemDataReader`; tests use a fake tree.
public protocol SystemDataFileReader: Sendable {
    /// The item at `path` itself, without following a symbolic link. Nil when there is nothing there.
    func item(atPath path: String) -> SystemDataEntry?
    /// The entries of the folder at `path`, with clones marked.
    func list(_ path: String) -> SystemDataListing
}

/// Reads the real disk with POSIX calls. Never follows symbolic links and never asks for admin rights.
public struct DiskSystemDataReader: SystemDataFileReader {
    /// With Full Disk Access on, a folder macOS still refuses is one only macOS or an administrator may read.
    public let fullDiskAccess: Bool
    public let home: String

    public init(fullDiskAccess: Bool, home: String) {
        self.fullDiskAccess = fullDiskAccess
        self.home = DiskScanner.standardize(home)
    }

    public func item(atPath path: String) -> SystemDataEntry? {
        guard let raw = DirectoryReader.entry(atPath: path) else { return nil }
        return Self.entry(raw)
    }

    public func list(_ path: String) -> SystemDataListing {
        // errno is read right after open, before anything else can change it.
        var code: Int32 = 0
        let fd = FileNameBytes.withPath(path) { cPath -> Int32 in
            let result = open(cPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if result < 0 { code = errno }
            return result
        }
        if fd < 0 {
            if code == ENOENT || code == ENOTDIR { return .missing }
            return .denied(SystemDataLocations.access(forErrno: code, path: path, home: home, fullDiskAccess: fullDiskAccess))
        }
        close(fd)
        // Clones are asked for, so a family's shared blocks are counted once, as in the scan.
        guard let entries = DirectoryReader.list(path: path, clones: true) else { return .denied(.notReadable) }
        return .entries(entries.map(Self.entry))
    }

    private static func entry(_ raw: RawEntry) -> SystemDataEntry {
        let isDirectory = raw.kind == .directory
        return SystemDataEntry(
            name: raw.name, isDirectory: isDirectory, allocated: raw.allocated,
            device: raw.device, inode: raw.inode, linkCount: raw.linkCount,
            cloneID: raw.clone?.id, clonePrivateBytes: raw.clone?.privateBytes ?? 0,
            isDataless: CloudPlaceholder.isDataless(flags: raw.fileFlags, allocated: raw.allocated, length: raw.length,
                                                    isDirectory: isDirectory, inCloudFolder: false)
        )
    }
}

// MARK: Where each piece lives

/// The folders each piece is read from.
public struct SystemDataLocations: Sendable {
    public let home: String

    public init(home: String) {
        self.home = DiskScanner.standardize(home)
    }

    /// A refused folder. `EPERM` inside the home folder is macOS's privacy protection, which Full Disk Access lifts
    /// (unless it is already on). Outside the home folder, and for anything else (`EACCES`, …), only macOS or an
    /// administrator may read it: system protection refuses with `EPERM` too, and Full Disk Access does not lift it.
    public static func access(forErrno code: Int32, path: String, home: String, fullDiskAccess: Bool) -> FolderAccess {
        guard code == EPERM, !fullDiskAccess, SystemDataBreakdown.isInside(DiskScanner.standardize(path),
                                                                            DiskScanner.standardize(home)) else {
            return .notReadable
        }
        return .needsFullDiskAccess
    }

    /// Folders macOS guards with a permission prompt ("would like to access files in your Documents folder", "data
    /// from other apps"): Documents, Desktop, Downloads and other apps' containers. They are only read with Full Disk
    /// Access, so measuring never makes macOS ask.
    public func promptsForAccess(_ path: String) -> Bool {
        let p = DiskScanner.standardize(path)
        for folder in ["Documents", "Desktop", "Downloads"] where SystemDataBreakdown.isInside(p, home + "/" + folder) {
            return true
        }
        return p.hasPrefix(home + "/Library/Containers/")
    }

    /// The folders of `kind`. Names that match a pattern (such as `Install macOS*.app`) are looked up with `reader`.
    public func paths(for kind: SystemDataKind, reader: SystemDataFileReader) -> [String] {
        let library = home + "/Library"
        switch kind {
        case .swap:
            // Swap files live on their own volume since macOS 10.15 and can be measured without root; the sleep
            // image stays in /private/var/vm.
            return ["/System/Volumes/VM", "/private/var/vm/sleepimage"]
        case .snapshots, .purgeable:
            return []
        case .deviceBackups:
            return [library + "/Application Support/MobileSync/Backup"]
        case .installers:
            // Finder (and iTunes before it) keeps iPhone and iPad software in "iPhone Software Updates" and the like.
            let itunes = library + "/iTunes"
            var paths = children(of: itunes, reader: reader) { $0.isDirectory && $0.name.hasSuffix("Software Updates") }
            paths.append("/Library/Updates")
            paths += children(of: "/Applications", reader: reader) {
                $0.isDirectory && $0.name.hasPrefix("Install macOS") && $0.name.hasSuffix(".app")
            }
            return paths
        case .onDeviceAssets:
            // Apple Intelligence models, voices, dictionaries and other assets macOS downloads on its own. Older
            // macOS kept some in /private/var/MobileAsset, which current macOS no longer has.
            var paths = ["/System/Library/AssetsV2"]
            if reader.item(atPath: "/private/var/MobileAsset") != nil { paths.append("/private/var/MobileAsset") }
            return paths
        case .logs:
            // Diagnostic reports are inside each of these.
            return ["/private/var/log", "/Library/Logs", library + "/Logs"]
        case .userCaches:
            return [library + "/Caches"]
        case .developer:
            return [library + "/Developer"]
        case .virtualMachines:
            var paths = VirtualMachineFinder(homePath: home).locations().map(\.folder)
            paths.append(library + "/Containers/com.docker.docker/Data/vms")
            var seen = Set<String>()
            return paths.filter { seen.insert($0).inserted }
        case .mail:
            return [library + "/Mail", library + "/Containers/com.apple.mail/Data/Library/Mail Downloads"]
        }
    }

    /// The folders of `kind` that are known without reading anything: patterns are not looked up.
    public func fixedPaths(for kind: SystemDataKind) -> [String] {
        paths(for: kind, reader: NothingReader())
    }

    /// Every folder that would prompt, of every piece. Patterns are not looked up (none of them prompts), so this
    /// reads nothing and can run on the main thread.
    public func promptingPaths() -> [String] {
        SystemDataKind.measured.flatMap(fixedPaths).filter(promptsForAccess)
    }

    private func children(of folder: String, reader: SystemDataFileReader,
                          where matches: (SystemDataEntry) -> Bool) -> [String] {
        guard case .entries(let entries) = reader.list(folder) else { return [] }
        return entries.filter(matches).map { DiskScanner.join(folder, $0.name) }.sorted()
    }

    private struct NothingReader: SystemDataFileReader {
        func item(atPath path: String) -> SystemDataEntry? { nil }
        func list(_ path: String) -> SystemDataListing { .missing }
    }
}

// MARK: Measuring

/// The size of one folder of a piece.
public struct SystemDataPathSize: Sendable, Equatable {
    public let path: String
    public let size: SystemDataSize

    public init(path: String, size: SystemDataSize) {
        self.path = path
        self.size = size
    }
}

/// What measuring one piece found: the size of each of its folders.
public struct SystemDataMeasurement: Sendable, Equatable {
    public let kind: SystemDataKind
    public let paths: [SystemDataPathSize]

    public init(kind: SystemDataKind, paths: [SystemDataPathSize]) {
        self.kind = kind
        self.paths = paths
    }

    public var size: SystemDataSize { SystemDataSize.combined(paths.map(\.size)) }
}

/// Counts each piece of disk space once across every piece of one breakdown, as the scanner does: a hard link after
/// the first adds nothing, and a clone after the first of its family adds only its private space. Shared by the
/// pieces' walks, which run at the same time, so it locks.
public final class SystemDataSpaceCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counter = SpaceCounter()

    public init() {}

    /// The space `entry` adds that nothing counted before it.
    public func bytes(for entry: SystemDataEntry) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        if !entry.isDirectory && entry.linkCount > 1 {
            guard counter.seenInodes.insert(InodeKey(device: entry.device, inode: entry.inode)).inserted else { return 0 }
        }
        if let id = entry.cloneID, !entry.isDirectory {
            let family = SpaceCounter.family(device: entry.device, id: id)
            if !counter.cloneFamilies.insert(family).inserted { return entry.clonePrivateBytes }
        }
        return entry.allocated
    }
}

/// Measures the pieces of System Data off the main thread, each within a time limit. Pure apart from `reader`,
/// so tests give it a fake tree and a fake clock.
public struct SystemDataMeasurer: Sendable {
    public let reader: SystemDataFileReader
    public let locations: SystemDataLocations
    /// How long one piece may take. A piece that runs out shows what it found so far, marked as unfinished.
    public var timeLimit: TimeInterval
    public var now: @Sendable () -> Date
    /// Asked between folders: true stops the walk. The walk runs on a thread of its own, outside the task that
    /// waits for it, so task cancellation alone does not reach it.
    public var isCancelled: @Sendable () -> Bool
    /// With Full Disk Access off, folders that would make macOS ask for permission are not read.
    public var fullDiskAccess: Bool
    /// What the scan found in those folders, used instead of reading them. A folder missing here is left out.
    public var scannedPromptingPaths: [String: Int64]
    /// Counts hard links and clones once across all the pieces measured with this measurer.
    public let counter: SystemDataSpaceCounter

    public init(reader: SystemDataFileReader, home: String, timeLimit: TimeInterval = 20,
                fullDiskAccess: Bool = false, scannedPromptingPaths: [String: Int64] = [:],
                counter: SystemDataSpaceCounter = SystemDataSpaceCounter(),
                now: @escaping @Sendable () -> Date = { Date() },
                isCancelled: @escaping @Sendable () -> Bool = { false }) {
        self.reader = reader
        self.locations = SystemDataLocations(home: home)
        self.timeLimit = timeLimit
        self.fullDiskAccess = fullDiskAccess
        self.scannedPromptingPaths = scannedPromptingPaths
        self.counter = counter
        self.now = now
        self.isCancelled = isCancelled
    }

    /// Measures one piece. The walk stops itself at the time limit; a call stuck inside the file system (which cannot
    /// be stopped) is left behind a little later by `TimeLimit`, and the piece is reported as timed out.
    public func measure(_ kind: SystemDataKind) async -> SystemDataMeasurement {
        let me = self
        let hardLimit = timeLimit + max(1, timeLimit * 0.25)
        let result = await TimeLimit.run(seconds: hardLimit) { me.measureNow(kind) }
        if let result { return result }
        // Stuck: keep the piece's folders (those known without reading anything), so "Show in Finder" and its tool
        // still work.
        let paths = locations.fixedPaths(for: kind).map { SystemDataPathSize(path: $0, size: .timedOut(0)) }
        return SystemDataMeasurement(kind: kind, paths: paths.isEmpty ? [SystemDataPathSize(path: "", size: .timedOut(0))] : paths)
    }

    /// Measures one piece on the calling thread. Blocking.
    public func measureNow(_ kind: SystemDataKind) -> SystemDataMeasurement {
        let deadline = now().addingTimeInterval(timeLimit)
        var out: [SystemDataPathSize] = []
        for path in locations.paths(for: kind, reader: reader) {
            if !fullDiskAccess && locations.promptsForAccess(path) {
                // Never read, not even looked up: macOS would ask. The scan may already know its size; otherwise
                // say that Full Disk Access is needed, rather than showing it as empty.
                let size: SystemDataSize = scannedPromptingPaths[path].map { .bytes($0) } ?? .denied(.needsFullDiskAccess)
                out.append(SystemDataPathSize(path: path, size: size))
                continue
            }
            out.append(SystemDataPathSize(path: path, size: size(of: path, deadline: deadline)))
        }
        return SystemDataMeasurement(kind: kind, paths: out)
    }

    /// The space a file or folder takes, counting hard links and clones once and staying on its volume. A missing
    /// path is 0 bytes.
    public func size(of path: String, deadline: Date) -> SystemDataSize {
        guard let root = reader.item(atPath: path) else {
            // lstat is refused too when a folder above it is protected; a missing folder above is just missing.
            if case .denied(let access) = reader.list(path) { return .denied(access) }
            return .bytes(0)
        }
        guard root.isDirectory else { return .bytes(counter.bytes(for: root)) }
        if root.isDataless { return .bytes(0) }
        var total = root.allocated
        var refused: FolderAccess?
        var stack = [path]
        var first = true
        while let folder = stack.popLast() {
            if now() >= deadline || isCancelled() || Task.isCancelled { return .timedOut(total) }
            switch reader.list(folder) {
            case .missing:
                break
            case .denied(let access):
                if first { return .denied(access) }
                if refused != .needsFullDiskAccess { refused = access }
            case .entries(let entries):
                for entry in entries {
                    // Cloud-only items take no space here, and opening them could make macOS download them.
                    if entry.isDataless { continue }
                    if entry.isDirectory {
                        // Another volume mounted inside is not part of this folder, as in the scan.
                        guard entry.device == root.device else { continue }
                        total += entry.allocated
                        stack.append(DiskScanner.join(folder, entry.name))
                    } else {
                        total += counter.bytes(for: entry)
                    }
                }
            }
            first = false
        }
        if let refused { return total > 0 ? .atLeast(total, refused) : .denied(refused) }
        return .bytes(total)
    }
}

// MARK: Putting it together

/// One row of "What's in System Data".
public struct SystemDataPiece: Sendable, Equatable, Identifiable {
    public var id: SystemDataKind { kind }
    public let kind: SystemDataKind
    public let size: SystemDataSize
    /// The folders it was read from, for "Show in Finder".
    public let paths: [String]
    /// The part that is also in what the scan found, so it is not counted again.
    public let foundByScan: Int64
    /// The part that is already counted by an earlier piece.
    public let countedElsewhere: Int64
    /// What this piece adds to System Data: its size less what the scan or an earlier piece already counts.
    public let countedBytes: Int64
    /// For snapshots: how many there are.
    public let itemCount: Int?

    public init(kind: SystemDataKind, size: SystemDataSize, paths: [String] = [], foundByScan: Int64 = 0,
                countedElsewhere: Int64 = 0, countedBytes: Int64, itemCount: Int? = nil) {
        self.kind = kind
        self.size = size
        self.paths = paths
        self.foundByScan = foundByScan
        self.countedElsewhere = countedElsewhere
        self.countedBytes = countedBytes
        self.itemCount = itemCount
    }

    /// The button: Full Disk Access when that is what stands in the way, otherwise the piece's own tool.
    public var action: SystemDataAction {
        switch size {
        case .denied(.needsFullDiskAccess) where kind.action != .managedByMacOS:
            return .fullDiskAccess
        default:
            return kind.action
        }
    }

    /// The whole piece is already in the scan's results (or another piece), so it adds nothing here.
    public var isAllFoundElsewhere: Bool { size.knownBytes > 0 && countedBytes == 0 }
}

/// One stretch of the stacked bar: a piece, or what is still unexplained (`kind` nil).
public struct SystemDataSegment: Sendable, Equatable, Identifiable {
    public var id: String { kind?.rawValue ?? "unexplained" }
    public let kind: SystemDataKind?
    public let bytes: Int64
    /// Part of the bar's width, 0…1. All segments together never pass 1.
    public let fraction: Double
}

/// What macOS's gray "System Data" is made of: the disk overview's hidden space plus purgeable space, broken into
/// measured pieces, and what is still unexplained.
public struct SystemDataBreakdown: Sendable, Equatable {
    /// Hidden space of the disk overview: used, not found by the scan, not purgeable.
    public let hidden: Int64
    /// Purgeable space that is not part of what the scan found.
    public let purgeable: Int64
    public let pieces: [SystemDataPiece]

    /// Everything the breakdown explains: hidden plus purgeable.
    public var total: Int64 { hidden + purgeable }

    /// What the pieces add up to (each counted once).
    public var measured: Int64 { pieces.reduce(0) { $0 + $1.countedBytes } }

    /// What the pieces explain, never more than the total.
    public var explained: Int64 { min(total, measured) }

    /// The rest: total less what was measured. Never negative.
    public var unexplained: Int64 { max(0, total - measured) }

    /// The bar: one segment per piece that adds something, then the unexplained rest. When the pieces add up to more
    /// than the total (a folder can grow while it is read, and caches may also be purgeable), they are scaled down so
    /// the bar never overflows.
    public var segments: [SystemDataSegment] {
        let scale = Double(max(total, measured))
        guard scale > 0 else { return [] }
        var out = pieces.filter { $0.countedBytes > 0 }.map {
            SystemDataSegment(kind: $0.kind, bytes: $0.countedBytes, fraction: Double($0.countedBytes) / scale)
        }
        if unexplained > 0 {
            out.append(SystemDataSegment(kind: nil, bytes: unexplained, fraction: Double(unexplained) / scale))
        }
        return out
    }

    public init(hidden: Int64, purgeable: Int64, pieces: [SystemDataPiece]) {
        self.hidden = max(0, hidden)
        self.purgeable = max(0, purgeable)
        self.pieces = pieces
    }

    /// Builds the breakdown from what was measured.
    /// - Parameters:
    ///   - hidden: the disk overview's hidden space.
    ///   - purgeable: the disk overview's purgeable part.
    ///   - snapshotCount: local snapshots of the disk, when they were listed.
    ///   - foundByScan: how much the current scan found at a path (0 when the path is outside it).
    public static func make(measurements: [SystemDataMeasurement], hidden: Int64, purgeable: Int64,
                            snapshotCount: Int?, foundByScan: (String) -> Int64) -> SystemDataBreakdown {
        var claimed: [(path: String, counted: Int64)] = []
        var byKind: [SystemDataKind: SystemDataPiece] = [:]
        let purge = max(0, purgeable)
        byKind[.purgeable] = SystemDataPiece(kind: .purgeable, size: .bytes(purge), countedBytes: purge)
        if let snapshotCount, snapshotCount > 0 {
            byKind[.snapshots] = SystemDataPiece(kind: .snapshots, size: .unknown, countedBytes: 0, itemCount: snapshotCount)
        }
        let ordered = measurements.sorted { order($0.kind) < order($1.kind) }
        for measurement in ordered where measurement.kind != .purgeable && measurement.kind != .snapshots {
            var counted: Int64 = 0, scanned: Int64 = 0, elsewhere: Int64 = 0
            for part in measurement.paths where !part.path.isEmpty {
                let path = DiskScanner.standardize(part.path)
                let bytes = part.size.knownBytes
                guard bytes > 0 else { continue }
                if claimed.contains(where: { isInside(path, $0.path) }) {
                    elsewhere += bytes
                    continue
                }
                let found = min(bytes, max(0, foundByScan(part.path)))
                let inside = claimed.filter { isInside($0.path, path) }.reduce(Int64(0)) { $0 + $1.counted }
                let adds = max(0, bytes - found - inside)
                scanned += found
                elsewhere += min(inside, bytes - found)
                counted += adds
                claimed.append((path, adds))
            }
            byKind[measurement.kind] = SystemDataPiece(
                kind: measurement.kind, size: measurement.size, paths: measurement.paths.map(\.path).filter { !$0.isEmpty },
                foundByScan: scanned, countedElsewhere: elsewhere, countedBytes: counted
            )
        }
        let pieces = SystemDataKind.allCases.compactMap { byKind[$0] }
        return SystemDataBreakdown(hidden: hidden, purgeable: purge, pieces: pieces)
    }

    private static func order(_ kind: SystemDataKind) -> Int {
        SystemDataKind.allCases.firstIndex(of: kind) ?? 0
    }

    /// True when `path` is `folder` or inside it.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }
}

extension SystemDataBreakdown {
    /// How much a scan found at `path`: the folder's size when the scan holds it, or the whole scan when it was of a
    /// folder inside `path`. `/private/…` is also looked up without `/private` (paths are standardized), and every
    /// path also under `/System/Volumes/Data`, for a scan of the startup disk's data volume.
    public static func scanLookup(_ tree: ScanTree) -> (String) -> Int64 {
        { path in scanSize(tree, at: path) ?? 0 }
    }

    /// How much a scan found at `path`, or nil when the scan does not cover it.
    public static func scanSize(_ tree: ScanTree, at path: String) -> Int64? {
        let root = tree.rootPath
        var candidates = [path]
        if path.hasPrefix("/private/") { candidates.append(String(path.dropFirst("/private".count))) }
        candidates += candidates.map { "/System/Volumes/Data" + $0 }
        for candidate in candidates {
            if let index = tree.index(ofPath: candidate) { return tree.size(index) }
            if isInside(root, candidate) && root != candidate { return tree.size(ScanTree.root) }
        }
        return nil
    }

    /// What the scan found in the folders that would make macOS ask for permission, so they need not be read.
    public static func scannedPromptingPaths(_ tree: ScanTree?, home: String) -> [String: Int64] {
        guard let tree else { return [:] }
        var out: [String: Int64] = [:]
        for path in SystemDataLocations(home: home).promptingPaths() {
            if let size = scanSize(tree, at: path) { out[path] = size }
        }
        return out
    }
}
