import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum SafetyVerdict: Equatable, Sendable {
    case allowed
    case caution(String)
    case blocked(String)

    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }

    public var message: String? {
        switch self {
        case .allowed: return nil
        case .caution(let m), .blocked(let m): return m
        }
    }
}

/// Decides which paths may be moved to the Trash.
public struct SafetyPolicy: Sendable {
    public let homePath: String
    /// The home folder with every link resolved, to judge where a path really leads.
    let resolvedHomePath: String
    /// When set, everything that is not inside this folder is blocked, whatever else the rules say. The app's
    /// flow test sets it to its sandbox, so nothing else on the Mac can be moved during a test run.
    public let confinedTo: String?
    let resolvedConfinement: String?

    public init(homePath: String = NSHomeDirectory(), confinedTo: String? = nil) {
        self.homePath = DiskScanner.standardize(homePath)
        resolvedHomePath = Self.realPath(self.homePath) ?? self.homePath
        self.confinedTo = confinedTo.map(DiskScanner.standardize)
        resolvedConfinement = self.confinedTo.map { Self.realPath($0) ?? $0 }
    }

    /// The reason given for a path outside `confinedTo`. Only the flow test confines a policy, so it is not translated.
    public static let outsideConfinement = "This is outside the test sandbox."

    static let systemPrefixes = [
        "/System", "/bin", "/sbin", "/usr", "/etc", "/dev",
        "/private/etc", "/private/var/db", "/private/var/vm", "/Library/Apple",
    ]
    static let systemExceptions = ["/usr/local"]

    /// Folders at the top of the disk that macOS expects to exist.
    static let topLevelFolders = ["/Applications", "/Library", "/Users", "/Volumes", "/tmp", "/var"]

    static let standardHomeFolders = [
        "Desktop", "Documents", "Downloads", "Library", "Pictures", "Movies", "Music",
        "Applications", "Public",
    ]

    public func verdict(for rawPath: String) -> SafetyVerdict {
        verdict(for: rawPath, standardHomeFolderAllowed: false)
    }

    /// The verdict for a folder that a folder limit is set on. The standard folders of the home folder (Downloads,
    /// Desktop, Documents and so on) are allowed here, because a limit never moves the folder itself, only what is
    /// inside it, and each of those items is still judged alone with `verdict(for:)`.
    public func folderVerdict(for rawPath: String) -> SafetyVerdict {
        verdict(for: rawPath, standardHomeFolderAllowed: true)
    }

    private func verdict(for rawPath: String, standardHomeFolderAllowed: Bool) -> SafetyVerdict {
        let path = DiskScanner.standardize(rawPath)
        if !isConfined(rawPath, standardized: path) { return .blocked(Self.outsideConfinement) }
        let direct = Self.verdict(path: path, home: homePath, standardHomeFolderAllowed: standardHomeFolderAllowed)
        // A link on the way can lead somewhere protected, such as `link/Documents` when `link` points home.
        guard !direct.isBlocked, let real = Self.resolved(rawPath), real != path || resolvedHomePath != homePath else {
            return direct
        }
        return Self.stricter(direct, Self.verdict(path: real, home: resolvedHomePath,
                                                  standardHomeFolderAllowed: standardHomeFolderAllowed))
    }

    /// True when there is no confinement, or when the path lies inside the confining folder both as written and
    /// with its links followed. The folder itself is not inside it.
    func isConfined(_ rawPath: String, standardized path: String) -> Bool {
        guard let root = confinedTo, let realRoot = resolvedConfinement else { return true }
        func inside(_ p: String, _ folder: String) -> Bool { p.lowercased().hasPrefix(folder.lowercased() + "/") }
        guard inside(path, root) || inside(path, realRoot) else { return false }
        guard let real = Self.resolved(rawPath) else { return true }
        return inside(real, realRoot)
    }

    /// Judges the path as written. Letters are compared without case, as APFS does by default. `original` keeps the
    /// case the path was given in, for the few checks that ask the disk.
    static func verdict(path original: String, home rawHome: String, standardHomeFolderAllowed: Bool = false) -> SafetyVerdict {
        let path = original.lowercased()
        let home = rawHome.lowercased()
        func inside(_ folder: String) -> Bool { isSameOrInside(path, folder.lowercased()) }

        if path == "/" { return .blocked(String(localized: "This is the whole disk.")) }
        if Self.isVolumeRoot(path) { return .blocked(String(localized: "This is the root of a disk.")) }
        if path == home { return .blocked(String(localized: "This is your home folder.")) }
        if home.hasPrefix(path + "/") { return .blocked(String(localized: "This folder contains your home folder.")) }

        let inException = systemExceptions.contains { inside($0) }
        if !inException, systemPrefixes.contains(where: { inside($0) }) {
            return .blocked(String(localized: "macOS needs this to run."))
        }
        // A folder that holds system files, such as /private or /Library.
        if systemPrefixes.contains(where: { $0.lowercased().hasPrefix(path + "/") }) {
            return .blocked(String(localized: "macOS needs this to run."))
        }
        if topLevelFolders.contains(where: { $0.lowercased() == path }) {
            return .blocked(String(localized: "macOS expects this folder to exist. Clean up what is inside it instead."))
        }

        if inside(home + "/Library/Keychains") {
            return .blocked(String(localized: "Keychains hold your passwords."))
        }
        if inside(home + "/Library/Mobile Documents") {
            return .blocked(String(localized: "This is iCloud Drive. Removing it here removes it from all your devices."))
        }
        if inside(home + "/Library/CloudStorage") {
            return .blocked(String(localized: "This is a cloud drive. Removing it here can remove it from the cloud too."))
        }
        if let verdict = libraryVerdict(path, home: home) { return verdict }
        if inside(home + "/Library/Mail") {
            return .blocked(String(localized: "This is Mail's own store. Removing files here can damage Mail; remove attachments in Mail instead."))
        }
        if let verdict = messagesVerdict(path, original: original, home: home) { return verdict }
        if let verdict = musicFilesVerdict(path, home: home) { return verdict }
        if let verdict = tvDownloadsVerdict(path, home: home) { return verdict }
        if let verdict = mobileSyncVerdict(path, home: home) { return verdict }
        if !standardHomeFolderAllowed {
            for folder in standardHomeFolders where path == home + "/" + folder.lowercased() {
                return .blocked(String(localized: "macOS expects this folder to exist. Clean up what is inside it instead."))
            }
        }

        if path.hasSuffix(".photoslibrary") {
            return .caution(String(localized: "This is a whole Photos library."))
        }
        if [".musiclibrary", ".tvlibrary", ".imovielibrary", ".fcpbundle"].contains(where: { path.hasSuffix($0) }) {
            return .caution(String(localized: "This is a whole media library. Remove it inside its app instead."))
        }
        if otherLibraryExtensions.contains(where: { path.hasSuffix($0) }) || path == home + "/pictures/photo booth library" {
            return .caution(String(localized: "This is a whole library or project. Remove it inside its app instead."))
        }
        if inside(home + "/Library") {
            return .caution(String(localized: "Apps keep settings and data in Library. Only remove this if you know what it is."))
        }
        if inside("/Library") || inside("/Applications") {
            return .caution(String(localized: "This is shared by all users and may need an administrator password."))
        }
        if path.hasSuffix("/.git") {
            return .caution(String(localized: "This is a Git repository's history."))
        }
        return .allowed
    }

    /// Library packages and projects of other photo, music and audio apps (iPhoto, Aperture, Lightroom, Logic, GarageBand).
    static let otherLibraryExtensions = [".photolibrary", ".aplibrary", ".lrlibrary", ".lrdata", ".logicx", ".band"]
    /// Folders inside these are the apps' own stores, which only the apps change.
    static let otherLibraryFolders = [".photolibrary/", ".aplibrary/", ".lrlibrary/", ".lrdata/", ".logicx/", ".band/"]

    /// Library packages of the photo, music, TV and video apps. Their contents are only ever changed by their own app,
    /// so nothing inside them may be selected. Letters are compared without case, so `.MusicLibrary/` counts too.
    ///
    /// A Photos library that was renamed to a plain folder is not caught here: checking every path for it would cost a
    /// disk check per path. The finders skip such folders instead (see `isPhotosLibraryFolder`).
    static func libraryVerdict(_ path: String, home: String) -> SafetyVerdict? {
        if path.contains(".photoslibrary/") {
            return .blocked(String(localized: "This is inside a Photos library. Delete photos in the Photos app instead."))
        }
        if path.contains(".musiclibrary/") {
            return .blocked(String(localized: "This is in your Music library. Remove songs in the Music app instead."))
        }
        if path.contains(".tvlibrary/") {
            return .blocked(String(localized: "This is in your TV library. Remove shows in the TV app instead."))
        }
        if path.contains(".imovielibrary/") || path.contains(".fcpbundle/") {
            return .blocked(String(localized: "Remove projects and render files in iMovie / Final Cut Pro instead."))
        }
        if otherLibraryFolders.contains(where: { path.contains($0) }) {
            return .blocked(String(localized: "This is inside a photo, music or project library. Remove it inside its app instead."))
        }
        if path.hasPrefix(home + "/pictures/photo booth library/") {
            return .blocked(String(localized: "This is inside your Photo Booth library. Remove photos in Photo Booth instead."))
        }
        return nil
    }

    /// True for a folder that holds a Photos library's database and its originals or masters, whatever it is named.
    /// Finders use it to skip libraries renamed to plain folders, which the name checks above cannot see.
    public static func isPhotosLibraryFolder(_ path: String) -> Bool {
        guard DirectoryReader.entry(atPath: path + "/database/Photos.sqlite")?.kind == .file else { return false }
        return DirectoryReader.entry(atPath: path + "/originals") != nil || DirectoryReader.entry(atPath: path + "/Masters") != nil
    }

    /// True for a path inside a renamed Photos library (see `isPhotosLibraryFolder`). This checks every folder above
    /// the path, so it is for the few files a finder has chosen, not for every path.
    public static func isInsideRenamedPhotosLibrary(_ path: String) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1 {
            if isPhotosLibraryFolder(folder) { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    /// The TV app keeps the downloads its library points at. They are only removed inside the TV app, so nothing in
    /// its media folders may be removed here, the folders included.
    static func tvDownloadsVerdict(_ path: String, home: String) -> SafetyVerdict? {
        let folders = [home + "/movies/tv/media", home + "/movies/tv/media.localized"]
        guard folders.contains(where: { isSameOrInside(path, $0) }) else { return nil }
        return .blocked(String(localized: "This is a download kept by the TV app. Remove it in the TV app instead."))
    }

    /// The Music app's media folders. Songs there belong to the library, so none of them may be removed here.
    ///
    /// Only the folders in the home folder are checked. A Music media folder moved to another disk is not detected,
    /// so its songs are judged like any other file.
    static func musicFilesVerdict(_ path: String, home: String) -> SafetyVerdict? {
        let folders = [home + "/Music/Music/Media.localized", home + "/Music/Music/Media", home + "/Music/iTunes/iTunes Media"]
        guard folders.contains(where: { isSameOrInside(path, $0.lowercased()) }) else { return nil }
        return .blocked(String(localized: "This is in your Music library. Remove songs in the Music app instead."))
    }

    /// Messages keeps its conversations in ~/Library/Messages. Only the attachments may be removed, one file at a
    /// time, and a removed attachment leaves its message behind as missing. The database and everything else there
    /// stay out of reach.
    static func messagesVerdict(_ path: String, original: String, home: String) -> SafetyVerdict? {
        let messages = home + "/library/messages"
        guard isSameOrInside(path, messages) else { return nil }
        let attachments = messages + "/attachments"
        if isSameOrInside(path, attachments) {
            // The folder and its subfolders are Messages' own layout; only a plain file inside may go.
            guard path != attachments, let entry = DirectoryReader.entry(atPath: original), entry.kind == .file else {
                return .blocked(String(localized: "Messages keeps its attachment folders here. Remove single attachment files instead."))
            }
            return .caution(String(localized: "Removing an attachment here leaves the message but shows the file as missing. To remove whole conversations, use Messages."))
        }
        if path.hasPrefix(messages + "/chat.db") {
            return .blocked(String(localized: "This is the Messages database. Removing it deletes your conversations."))
        }
        return .blocked(String(localized: "Messages keeps your conversations here. Remove them in Messages instead."))
    }

    /// iPhone and iPad backups may only go to the Trash whole, one backup folder at a time.
    static func mobileSyncVerdict(_ rawPath: String, home: String) -> SafetyVerdict? {
        let path = rawPath.lowercased()
        let mobileSync = (home + "/Library/Application Support/MobileSync").lowercased()
        guard isSameOrInside(path, mobileSync) else { return nil }
        let backups = mobileSync + "/backup"
        if path.hasPrefix(backups + "/") {
            let rest = path.dropFirst(backups.count + 1)
            if !rest.contains("/") {
                return .caution(String(localized: "This is an iPhone or iPad backup. Without it you cannot restore the device to this point."))
            }
            return .blocked(String(localized: "This is part of an iPhone or iPad backup. Removing part of a backup breaks it."))
        }
        return .blocked(String(localized: "Finder keeps iPhone and iPad backups here. Remove single backups instead."))
    }

    static func isSameOrInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder + "/")
    }

    static func isVolumeRoot(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count == 2 && parts[0].lowercased() == "volumes"
    }

    static func stricter(_ a: SafetyVerdict, _ b: SafetyVerdict) -> SafetyVerdict {
        func rank(_ v: SafetyVerdict) -> Int {
            switch v {
            case .allowed: return 0
            case .caution: return 1
            case .blocked: return 2
            }
        }
        return rank(b) > rank(a) ? b : a
    }

    /// Where a path really leads, with links followed the way the system follows them. A link that is the
    /// item itself is kept, because the Trash moves the link and never what it points to.
    static func resolved(_ rawPath: String) -> String? {
        var path = (rawPath as NSString).expandingTildeInPath
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty else { return nil }
        if let entry = DirectoryReader.entry(atPath: path), entry.kind != .symlink {
            return realPath(path)
        }
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else { return realPath(path) }
        guard let folder = realPath(parent.isEmpty ? "." : parent) else { return nil }
        return DiskScanner.join(folder, name)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = FileNameBytes.withPath(path, { realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        return FileNameBytes.name(resolved)
    }
}

public enum Selection {
    /// Each path once, leaving out anything inside another selected path.
    public static func normalized(_ paths: [String]) -> [String] {
        // Shorter paths first, so a folder is always kept before what is inside it.
        let unique = Set(paths.map(DiskScanner.standardize)).sorted { ($0.count, $0) < ($1.count, $1) }
        var kept = Set<String>()
        for path in unique {
            var folder = path
            var nested = false
            while folder != "/", !folder.isEmpty, !nested {
                folder = (folder as NSString).deletingLastPathComponent
                nested = kept.contains(folder)
            }
            if !nested { kept.insert(path) }
        }
        return kept.sorted()
    }
}
