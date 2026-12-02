import Foundation

/// Apps that keep large sound libraries on this Mac.
public enum SoundLibraryApp: String, CaseIterable, Sendable, Identifiable {
    case garageBand
    case logic
    case mainStage

    public var id: String { rawValue }

    /// The app's name as macOS shows it. Names of apps are not translated.
    public var name: String {
        switch self {
        case .garageBand: return "GarageBand"
        case .logic: return "Logic Pro"
        case .mainStage: return "MainStage"
        }
    }

    /// The app bundle names that count as the app being installed. Logic Pro X was the name before version 10.4.
    public var applicationBundles: [String] {
        switch self {
        case .garageBand: return ["GarageBand.app"]
        case .logic: return ["Logic Pro.app", "Logic Pro X.app"]
        case .mainStage: return ["MainStage.app"]
        }
    }
}

/// The sound library of one app, measured. Roomy never removes these: the app keeps track of what it has installed.
public struct SoundLibrary: Sendable, Identifiable, Equatable {
    public var id: String { app.rawValue }
    public let app: SoundLibraryApp
    /// The folders that exist and were measured.
    public let paths: [String]
    /// Space the folders take on disk.
    public let bytes: Int64
    /// Whether the app is installed in the Applications folder.
    public let installedApp: Bool
    /// True when a walk stopped at its entry cap, so `bytes` is a minimum.
    public let isPartial: Bool

    public init(app: SoundLibraryApp, paths: [String], bytes: Int64, installedApp: Bool, isPartial: Bool) {
        self.app = app
        self.paths = paths
        self.bytes = bytes
        self.installedApp = installedApp
        self.isPartial = isPartial
    }

    /// Always false. Sound libraries are removed from inside their app.
    public var canTrash: Bool { false }

    /// How to remove the library. Shown with the library; Roomy only shows its size.
    public static var removalHint: String {
        String(localized: "Remove this sound library from inside the app, which keeps track of what is installed. Roomy only shows its size.")
    }
}

/// Measures the sound libraries that exist at the known locations. Look only.
public struct SoundLibraryInspector: Sendable {
    public static let defaultLocations: [SoundLibraryApp: [String]] = [
        .garageBand: ["/Library/Application Support/GarageBand"],
        // Apple Loops are shared by Logic and GarageBand; they are listed with Logic.
        .logic: ["/Library/Application Support/Logic", "/Library/Audio/Apple Loops/Apple"],
        .mainStage: ["/Library/Application Support/MainStage"],
    ]

    public let locations: [SoundLibraryApp: [String]]
    public let applicationsFolder: String
    /// Entries counted across one location before its walk stops.
    public let maxEntries: Int

    public init(locations: [SoundLibraryApp: [String]] = SoundLibraryInspector.defaultLocations,
                applicationsFolder: String = "/Applications", maxEntries: Int = 200_000) {
        self.locations = locations
        self.applicationsFolder = applicationsFolder
        self.maxEntries = maxEntries
    }

    /// The libraries that exist, largest first.
    public func libraries() -> [SoundLibrary] {
        SoundLibraryApp.allCases.compactMap { app -> SoundLibrary? in
            let existing = (locations[app] ?? []).filter { DirectoryReader.entry(atPath: $0) != nil }
            guard !existing.isEmpty else { return nil }
            var bytes: Int64 = 0
            var partial = false
            for path in existing {
                let measured = Self.measure(path, maxEntries: maxEntries)
                bytes += measured.bytes
                partial = partial || measured.partial
            }
            let installed = app.applicationBundles.contains {
                DirectoryReader.entry(atPath: applicationsFolder + "/" + $0) != nil
            }
            return SoundLibrary(app: app, paths: existing, bytes: bytes, installedApp: installed, isPartial: partial)
        }
        .sorted { $0.bytes > $1.bytes }
    }

    /// The space a folder takes, stopping after `maxEntries` entries. Symbolic links are not followed.
    static func measure(_ path: String, maxEntries: Int) -> (bytes: Int64, partial: Bool) {
        guard let root = DirectoryReader.entry(atPath: path) else { return (0, false) }
        var total = root.allocated
        guard root.kind == .directory else { return (total, false) }
        var counted = 0
        var stack = [path]
        while let dir = stack.popLast() {
            if Task.isCancelled { return (total, true) }
            guard let entries = DirectoryReader.list(path: dir) else { continue }
            for entry in entries {
                counted += 1
                if counted > maxEntries { return (total, true) }
                total += entry.allocated
                if entry.kind == .directory { stack.append(DiskScanner.join(dir, entry.name)) }
            }
        }
        return (total, false)
    }
}
