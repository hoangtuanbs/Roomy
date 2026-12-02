import Foundation

/// The kinds of big video that Space Hunters looks for.
public enum VideoGroupKind: String, CaseIterable, Sendable, Identifiable {
    /// Recordings made with the screen capture tool, in Desktop, Documents, Movies or Downloads.
    case screenRecordings
    /// Large videos in Movies that have not changed for a long time, most likely exports.
    case exports
    /// Downloads kept by the Apple TV app. Look only: the TV app's library points at them.
    case tvDownloads
    /// Episodes cached by the Podcasts app. Podcasts downloads them again when played.
    case podcastDownloads

    public var id: String { rawValue }

    /// False for files the TV app keeps track of: moving them to the Trash would leave its library broken.
    public var canTrash: Bool { self != .tvDownloads }

    public var title: String {
        switch self {
        case .screenRecordings: return String(localized: "Screen recordings")
        case .exports: return String(localized: "Old exported videos")
        case .tvDownloads: return String(localized: "TV app downloads")
        case .podcastDownloads: return String(localized: "Podcast downloads")
        }
    }

    /// A short note shown with the group, or nil when there is nothing to add.
    public var note: String? {
        switch self {
        case .screenRecordings, .exports:
            return nil
        case .tvDownloads:
            return String(localized: "Remove downloads in the TV app. Its library still points at them, so Roomy only shows them.")
        case .podcastDownloads:
            return String(localized: "Podcasts downloads an episode again when you play it, so it is safe to remove here.")
        }
    }
}

/// One video or audio file that may be removed.
public struct VideoItem: Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    public let name: String
    /// Space the file takes on disk.
    public let bytes: Int64
    /// When the file was last modified.
    public let date: Date
    /// Checked by default. Only screen recordings older than the preselect age are.
    public let isPreselected: Bool

    public init(path: String, name: String, bytes: Int64, date: Date, isPreselected: Bool) {
        self.path = path
        self.name = name
        self.bytes = bytes
        self.date = date
        self.isPreselected = isPreselected
    }
}

/// Files of one kind, largest first.
public struct VideoGroup: Sendable, Identifiable, Equatable {
    public var id: VideoGroupKind { kind }
    public let kind: VideoGroupKind
    public let items: [VideoItem]

    public init(kind: VideoGroupKind, items: [VideoItem]) {
        self.kind = kind
        self.items = items
    }

    public var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    public var canTrash: Bool { kind.canTrash }
}

/// Finds big videos and podcast episodes that take space and may be removed.
///
/// Every candidate passes `SafetyPolicy` and lies outside Photos, iMovie, Final Cut, TV and Music library bundles,
/// which are only ever changed by their own apps. Walks are capped, so a very large folder is only partly read.
public struct BigVideoFinder: Sendable {
    /// Size and age limits. Tests lower them so small fake files qualify.
    public struct Thresholds: Sendable, Equatable {
        public var screenRecordingBytes: Int64 = 20_000_000
        public var exportBytes: Int64 = 200_000_000
        public var exportAge: TimeInterval = 90 * 86_400
        public var tvBytes: Int64 = 20_000_000
        public var podcastBytes: Int64 = 5_000_000
        /// Screen recordings at least this old are checked by default.
        public var preselectAge: TimeInterval = 30 * 86_400
        /// Entries looked at across one folder walk before it stops.
        public var maxEntries: Int = 200_000

        public init() {}
    }

    public let homePath: String
    public var now: Date
    public var thresholds: Thresholds
    /// When set, folder contents and sizes come from this scan instead of the disk.
    public var scanTree: ScanTree?
    let policy: SafetyPolicy

    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    static let podcastExtensions: Set<String> = ["mp3", "m4a", "mp4"]
    /// Names macOS gives screen recordings, in the languages macOS is offered in.
    static let screenRecordingPrefixes = [
        "Screen Recording", "Bildschirmaufnahme", "Enregistrement de l’écran",
        "Enregistrement de l'écran", "Grabación de pantalla", "Ghi màn hình", "Bản ghi màn hình",
        "画面収録", "屏幕录制", "录屏",
    ]
    /// Library packages and projects of the photo, video, music and audio apps. Their contents are never walked.
    static let libraryBundleExtensions = [
        "imovielibrary", "fcpbundle", "tvlibrary", "photoslibrary", "musiclibrary",
        "photolibrary", "aplibrary", "lrlibrary", "lrdata", "logicx", "band",
    ]
    /// Bundles and folders the walk never enters.
    static let skippedFolderExtensions = libraryBundleExtensions + ["app", "localized"]
    static let podcastCache = "/Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Cache"

    public init(homePath: String = NSHomeDirectory(), now: Date = Date(), thresholds: Thresholds = Thresholds(),
                scanTree: ScanTree? = nil) {
        self.homePath = DiskScanner.standardize(homePath)
        self.now = now
        self.thresholds = thresholds
        self.scanTree = scanTree
        policy = SafetyPolicy(homePath: self.homePath)
    }

    /// The groups that have anything in them, in the order of `VideoGroupKind.allCases`.
    public func find() -> [VideoGroup] {
        var found: [VideoGroupKind: [VideoItem]] = [
            .screenRecordings: screenRecordings(),
            .exports: exports(),
            .tvDownloads: tvDownloads(),
            .podcastDownloads: podcastDownloads(),
        ]
        return VideoGroupKind.allCases.compactMap { kind in
            let items = (found.removeValue(forKey: kind) ?? []).sorted {
                $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name
            }
            return items.isEmpty ? nil : VideoGroup(kind: kind, items: items)
        }
    }

    /// True for any path inside a Photos, iMovie, Final Cut, TV or Music library bundle.
    public static func isInsideLibraryBundle(_ path: String) -> Bool {
        path.split(separator: "/").contains { part in
            let lower = part.lowercased()
            return libraryBundleExtensions.contains { lower.hasSuffix("." + $0) }
        }
    }

    /// True for a file whose name starts like a screen recording, in any supported language. Loose: a file named
    /// only that way is listed, and it is kept out of Old exported videos.
    public static func isScreenRecordingName(_ name: String) -> Bool {
        screenRecordingPrefixes.contains { name.hasPrefix($0) }
    }

    /// True for a name macOS gives a recording: the prefix, then the date it was made, such as
    /// "Screen Recording 2025-01-01 at 10.00.00.mov". Japanese and Chinese names have no "at", so only the date is
    /// checked after the prefix.
    static func isMacOSRecordingName(_ name: String) -> Bool {
        screenRecordingPrefixes.contains { prefix in
            guard name.hasPrefix(prefix) else { return false }
            return name.dropFirst(prefix.count).range(of: #"^ \d{4}-\d{2}-\d{2}"#, options: .regularExpression) != nil
        }
    }

    // MARK: Groups

    func screenRecordings() -> [VideoItem] {
        let folders = ["Desktop", "Documents", "Movies", "Downloads"].map { homePath + "/" + $0 }
        return folders.flatMap { files(under: $0, maxDepth: 2) }.compactMap { file in
            guard Self.isScreenRecordingName(file.name),
                  accept(file, extensions: Self.videoExtensions, minBytes: thresholds.screenRecordingBytes)
            else { return nil }
            // Only the names macOS gives recordings are checked by default; a loose match is listed for the person to judge.
            let old = now.timeIntervalSince(file.modified) >= thresholds.preselectAge && Self.isMacOSRecordingName(file.name)
            return item(file, preselected: old)
        }
    }

    func exports() -> [VideoItem] {
        let movies = homePath + "/Movies"
        let tvFolder = movies + "/TV"
        return files(under: movies, maxDepth: 8, skipping: { $0 == tvFolder }).compactMap { file in
            guard !Self.isScreenRecordingName(file.name),
                  now.timeIntervalSince(file.modified) >= thresholds.exportAge,
                  accept(file, extensions: Self.videoExtensions, minBytes: thresholds.exportBytes)
            else { return nil }
            return item(file, preselected: false)
        }
    }

    func tvDownloads() -> [VideoItem] {
        let media = ["Media", "Media.localized"].map { homePath + "/Movies/TV/" + $0 }
        // The safety rules keep the TV app's folders out of reach, so they are only listed here, never removed.
        return media.flatMap { files(under: $0, maxDepth: 4) }.compactMap { file in
            guard accept(file, extensions: Self.videoExtensions, minBytes: thresholds.tvBytes, checksPolicy: false)
            else { return nil }
            return item(file, preselected: false)
        }
    }

    func podcastDownloads() -> [VideoItem] {
        files(under: homePath + Self.podcastCache, maxDepth: 3).compactMap { file in
            guard accept(file, extensions: Self.podcastExtensions, minBytes: thresholds.podcastBytes) else { return nil }
            return item(file, preselected: false)
        }
    }

    // MARK: Helpers

    private func item(_ file: FileEntry, preselected: Bool) -> VideoItem {
        VideoItem(path: file.path, name: file.name, bytes: file.bytes, date: file.modified, isPreselected: preselected)
    }

    private func accept(_ file: FileEntry, extensions: Set<String>, minBytes: Int64, checksPolicy: Bool = true) -> Bool {
        let ext = (file.name as NSString).pathExtension.lowercased()
        guard extensions.contains(ext), file.bytes >= minBytes, !Self.isInsideLibraryBundle(file.path) else { return false }
        return !checksPolicy || !policy.verdict(for: file.path).isBlocked
    }

    struct FileEntry {
        let path: String
        let name: String
        let bytes: Int64
        let modified: Date
    }

    private struct Child {
        let name: String
        let isDirectory: Bool
        let isFile: Bool
        let bytes: Int64
        let modified: Date
    }

    /// The files under `root`, down to `maxDepth` folder levels (1 is the folder's own contents). Hidden items,
    /// bundles, renamed Photos libraries and folders `skipping` accepts are not entered. Stops after
    /// `thresholds.maxEntries` entries.
    func files(under root: String, maxDepth: Int, skipping: (String) -> Bool = { _ in false }) -> [FileEntry] {
        var out: [FileEntry] = []
        var visited = 0
        var stack: [(path: String, depth: Int)] = [(root, 1)]
        while let next = stack.popLast() {
            if Task.isCancelled { break }
            let dir = next.path, depth = next.depth
            guard let children = children(of: dir) else { continue }
            for child in children {
                visited += 1
                if visited > thresholds.maxEntries { return out }
                if child.name.hasPrefix(".") { continue }
                let path = DiskScanner.join(dir, child.name)
                if child.isFile {
                    out.append(FileEntry(path: path, name: child.name, bytes: child.bytes, modified: child.modified))
                } else if child.isDirectory, depth < maxDepth, !Self.isSkippedFolder(child.name), !skipping(path),
                          !SafetyPolicy.isPhotosLibraryFolder(path) {
                    stack.append((path, depth + 1))
                }
            }
        }
        return out
    }

    static func isSkippedFolder(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return skippedFolderExtensions.contains(ext)
    }

    private func children(of path: String) -> [Child]? {
        if let tree = scanTree {
            guard let node = tree.index(ofPath: path), tree.kind(node) == .directory else { return nil }
            return tree.children(node).compactMap { child -> Child? in
                guard !tree.flags(child).contains(.removed) else { return nil }
                let kind = tree.kind(child)
                return Child(name: tree.name(child), isDirectory: kind == .directory, isFile: kind == .file,
                             bytes: tree.size(child), modified: tree.modifiedDate(child))
            }
        }
        guard let entries = DirectoryReader.list(path: path) else { return nil }
        return entries.map { entry in
            Child(name: entry.name, isDirectory: entry.kind == .directory, isFile: entry.kind == .file,
                  bytes: entry.allocated, modified: Date(timeIntervalSince1970: TimeInterval(entry.modified)))
        }
    }
}
