import Foundation

/// A Photos library on this Mac. Read only: Photos alone changes its own library.
public struct PhotosLibrary: Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    /// The library's name without the `.photoslibrary` extension.
    public let name: String
    /// False when the library cannot be read, usually because Roomy has no Full Disk Access. Its sizes are then 0.
    public let isReadable: Bool
    /// Space the whole library takes on disk.
    public let bytes: Int64
    /// Space the originals folder takes on disk, when it can be read.
    public let originalsBytes: Int64?
    /// True for the library in Pictures that Photos opens by default. This is a name check, because Photos' own
    /// setting for the system library cannot be read.
    public let isSystemLibrary: Bool
    /// Whether Optimize Mac Storage is on. Nil when it cannot be known, which is the case on every Mac checked so far.
    public let optimizeStorage: Bool?
    /// True when the walk stopped at its entry cap, so the sizes are minimums.
    public let isPartial: Bool

    public init(path: String, name: String, isReadable: Bool, bytes: Int64, originalsBytes: Int64?,
                isSystemLibrary: Bool, optimizeStorage: Bool?, isPartial: Bool = false) {
        self.path = path
        self.name = name
        self.isReadable = isReadable
        self.bytes = bytes
        self.originalsBytes = originalsBytes
        self.isSystemLibrary = isSystemLibrary
        self.optimizeStorage = optimizeStorage
        self.isPartial = isPartial
    }
}

/// Looks at the Photos libraries in Pictures and what is known about iCloud Photos storage. Never writes.
///
/// Optimize Mac Storage is stored by Photos, not in a file this app can read: the library's database is protected
/// and `defaults` does not show it. So `optimizeStorage` is nil unless `optimizeStorageSetting` is given a reader.
/// The app sends the user to Photos for the setting instead (see `settingsHint`).
public struct PhotosLibraryInspector: Sendable {
    /// Photos' bundle identifier, for opening it.
    public static let bundleIdentifier = "com.apple.Photos"
    /// Where Photos is installed on macOS 14 and later.
    public static let applicationPath = "/System/Applications/Photos.app"
    public static let systemLibraryName = "Photos Library.photoslibrary"

    public let homePath: String
    /// Reads Optimize Mac Storage for the library at a path, or nil when unknown.
    public let optimizeStorageSetting: @Sendable (String) -> Bool?
    /// Entries counted across one library's walk before it stops. A library has many thumbnails, so the cap is high.
    public let maxEntries: Int

    public init(homePath: String = NSHomeDirectory(),
                optimizeStorageSetting: @escaping @Sendable (String) -> Bool? = { _ in nil },
                maxEntries: Int = 500_000) {
        self.homePath = DiskScanner.standardize(homePath)
        self.optimizeStorageSetting = optimizeStorageSetting
        self.maxEntries = maxEntries
    }

    /// The Photos libraries in Pictures, by name.
    public func libraries() -> [PhotosLibrary] {
        guard let entries = DirectoryReader.list(path: homePath + "/Pictures") else { return [] }
        return entries
            .filter { $0.kind == .directory && $0.name.lowercased().hasSuffix(".photoslibrary") }
            .map { entry -> PhotosLibrary in
                let path = DiskScanner.join(homePath + "/Pictures", entry.name)
                let readable = DirectoryReader.list(path: path) != nil
                let originals = path + "/originals"
                let hasOriginals = readable && DirectoryReader.entry(atPath: originals) != nil
                let measured = readable
                    ? Self.measure(path, originals: hasOriginals ? originals : nil, maxEntries: maxEntries)
                    : (bytes: Int64(0), originalsBytes: Int64(0), partial: false)
                return PhotosLibrary(
                    path: path,
                    name: String(entry.name.dropLast(".photoslibrary".count)),
                    isReadable: readable,
                    bytes: measured.bytes,
                    originalsBytes: hasOriginals ? measured.originalsBytes : nil,
                    isSystemLibrary: entry.name == Self.systemLibraryName,
                    optimizeStorage: optimizeStorageSetting(path),
                    isPartial: measured.partial
                )
            }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
    }

    /// One walk of a library that records its whole size and the size of its originals folder, counting hard links
    /// once. It stops after `maxEntries` entries or when the task is cancelled, and says so.
    static func measure(_ path: String, originals: String?, maxEntries: Int) -> (bytes: Int64, originalsBytes: Int64, partial: Bool) {
        guard let root = DirectoryReader.entry(atPath: path) else { return (0, 0, false) }
        var total = root.allocated
        var originalsTotal: Int64 = 0
        guard root.kind == .directory else { return (total, 0, false) }
        var counted = 0
        var seen = Set<FileIdentity>()
        var stack: [(path: String, inOriginals: Bool)] = [(path, false)]
        while let (dir, inOriginals) = stack.popLast() {
            if Task.isCancelled { return (total, originalsTotal, true) }
            guard let entries = DirectoryReader.list(path: dir) else { continue }
            for entry in entries {
                counted += 1
                if counted > maxEntries { return (total, originalsTotal, true) }
                if entry.kind != .directory && entry.linkCount > 1 {
                    if !seen.insert(FileIdentity(device: entry.device, inode: entry.inode)).inserted { continue }
                }
                let childPath = DiskScanner.join(dir, entry.name)
                let within = inOriginals || childPath == originals
                total += entry.allocated
                if within { originalsTotal += entry.allocated }
                if entry.kind == .directory { stack.append((childPath, within)) }
            }
        }
        return (total, originalsTotal, false)
    }

    private struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    /// Tells the user where to change Optimize Mac Storage, since Roomy cannot read or change it.
    public static var settingsHint: String {
        String(localized: "Open Photos, then choose Settings › iCloud to see whether Optimize Mac Storage is on.")
    }
}
