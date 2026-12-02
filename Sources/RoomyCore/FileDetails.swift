import Foundation
#if canImport(CoreServices)
import CoreServices
#endif

/// Which right-hand panel shows for a scanned item: a file has its own info, folders stay on the map.
public enum FileInfoPanel {
    /// True when the item is a file that is still in the scan, so the panel shows its info rather than the map.
    public static func showsInfo(kind: NodeKind, removed: Bool) -> Bool {
        !removed && !kind.isContainer
    }
}

/// What the File Info panel says about one file, read from the disk when the panel opens.
public struct FileDetails: Sendable, Equatable {
    public let name: String
    public let path: String
    /// The kind as macOS names it, such as "PDF Document".
    public let kindName: String?
    /// The file's own length in bytes, without the space the disk sets aside for it.
    public let logicalSize: Int64?
    public let created: Date?
    public let modified: Date?
    /// When the file was last opened, as Spotlight records it, or else the last time it was read.
    public let lastOpened: Date?

    public init(name: String, path: String, kindName: String?, logicalSize: Int64?, created: Date?, modified: Date?,
                lastOpened: Date?) {
        self.name = name
        self.path = path
        self.kindName = kindName
        self.logicalSize = logicalSize
        self.created = created
        self.modified = modified
        self.lastOpened = lastOpened
    }

    /// Reads the file's details, or returns nil when nothing is at the path any more.
    public static func load(path: String) -> FileDetails? {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey, .contentAccessDateKey,
                                         .fileSizeKey, .localizedTypeDescriptionKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        return FileDetails(name: url.lastPathComponent,
                           path: path,
                           kindName: values.localizedTypeDescription,
                           logicalSize: values.fileSize.map(Int64.init),
                           created: values.creationDate,
                           modified: values.contentModificationDate,
                           lastOpened: spotlightLastUsed(url) ?? values.contentAccessDate)
    }

    /// The date Spotlight recorded when the file was last used, which Finder shows as "Last Opened".
    private static func spotlightLastUsed(_ url: URL) -> Date? {
        #if canImport(CoreServices)
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        #else
        return nil
        #endif
    }
}
