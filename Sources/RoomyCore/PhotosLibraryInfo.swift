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

    public init(path: String, name: String, isReadable: Bool, bytes: Int64, originalsBytes: Int64?,
                isSystemLibrary: Bool, optimizeStorage: Bool?) {
        self.path = path
        self.name = name
        self.isReadable = isReadable
        self.bytes = bytes
        self.originalsBytes = originalsBytes
        self.isSystemLibrary = isSystemLibrary
        self.optimizeStorage = optimizeStorage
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

    public init(homePath: String = NSHomeDirectory(),
                optimizeStorageSetting: @escaping @Sendable (String) -> Bool? = { _ in nil }) {
        self.homePath = DiskScanner.standardize(homePath)
        self.optimizeStorageSetting = optimizeStorageSetting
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
                return PhotosLibrary(
                    path: path,
                    name: String(entry.name.dropLast(".photoslibrary".count)),
                    isReadable: readable,
                    bytes: readable ? DiskUsage.allocatedSize(atPath: path) : 0,
                    originalsBytes: hasOriginals ? DiskUsage.allocatedSize(atPath: originals) : nil,
                    isSystemLibrary: entry.name == Self.systemLibraryName,
                    optimizeStorage: optimizeStorageSetting(path)
                )
            }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
    }

    /// Tells the user where to change Optimize Mac Storage, since Roomy cannot read or change it.
    public static var settingsHint: String {
        String(localized: "Open Photos, then choose Settings › iCloud to see whether Optimize Mac Storage is on.")
    }
}
