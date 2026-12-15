import Foundation

/// What changed in each version of RoomyDisk. The "What's new" sheet shows the entry for the version just
/// installed, once; the Help menu shows it again on request. Entries are keyed by version, such as "0.2.0".
public enum ReleaseNotes {
    /// One change worth telling people about: an SF Symbol, a short title and one line of detail.
    public struct Highlight: Equatable, Sendable {
        public let symbol: String
        public let title: String
        public let detail: String

        public init(symbol: String, title: String, detail: String) {
            self.symbol = symbol
            self.title = title
            self.detail = detail
        }
    }

    /// The highlights of one version.
    public struct Entry: Equatable, Sendable {
        public let version: String
        public let highlights: [Highlight]

        public init(version: String, highlights: [Highlight]) {
            self.version = version
            self.highlights = highlights
        }
    }

    /// Every version that has notes, in any order. Titles and details are localized where they are read.
    public static var entries: [Entry] {
        [
            Entry(version: "0.2.0", highlights: [
                Highlight(symbol: "chart.xyaxis.line",
                          title: String(localized: "Daily disk usage history"),
                          detail: String(localized: "See how full each disk was day by day, when it would be full at this pace, and get an alert when it grows quickly.")),
                Highlight(symbol: "icloud.and.arrow.up",
                          title: String(localized: "Back up old files to the cloud"),
                          detail: String(localized: "Find big files you have not used in a while, move them to a cloud folder, and bring them back any time.")),
                Highlight(symbol: "cloud",
                          title: String(localized: "Cloud Space for every cloud drive"),
                          detail: String(localized: "See the space that iCloud, Dropbox, OneDrive and Google Drive keep on your Mac.")),
                Highlight(symbol: "chart.bar.xaxis",
                          title: String(localized: "Space Freed history"),
                          detail: String(localized: "See how much space you have freed over time, by month and by tool.")),
                Highlight(symbol: "questionmark.circle",
                          title: String(localized: "What Is This?"),
                          detail: String(localized: "Ask about any item to see what it is and whether it is safe to remove.")),
                Highlight(symbol: "power",
                          title: String(localized: "Login Items"),
                          detail: String(localized: "See which apps start when you log in, and turn off the ones you do not need.")),
                Highlight(symbol: "square.stack.3d.up",
                          title: String(localized: "Shortcuts actions"),
                          detail: String(localized: "Scan a folder, check free space, or find and clean junk from the Shortcuts app.")),
            ]),
        ]
    }

    /// The entry for `version`, comparing version numbers by their parts (so "0.10.0" is newer than "0.9.0"), or nil.
    public static func entry(for version: String) -> Entry? {
        entries.first { compare($0.version, version) == .orderedSame }
    }

    /// The entry with the highest version, or nil when there are none.
    public static var newest: Entry? {
        entries.max { compare($0.version, $1.version) == .orderedAscending }
    }

    /// The entry to show after the app has started at `current`, or nil when there is nothing to show.
    /// Nothing is shown on a fresh install (`lastSeen` nil: the welcome covers that). Otherwise this is the newest
    /// entry with a version after `lastSeen` and no later than `current`, so someone who jumps from 0.1.x to 0.2.1
    /// still sees 0.2.0's notes. Nil when no version falls in that range.
    public static func toShow(current: String, lastSeen: String?) -> Entry? {
        guard let lastSeen else { return nil }
        return entries
            .filter { compare($0.version, lastSeen) == .orderedDescending && compare($0.version, current) != .orderedDescending }
            .max { compare($0.version, $1.version) == .orderedAscending }
    }

    /// Settings that versions before 0.2.0 left behind. Any one of them means RoomyDisk has run before, so an
    /// upgrade from those versions gets the notes and not the first-run welcome. Sparkle's "SUHasLaunchedBefore" is
    /// left out on purpose: Sparkle writes it on the very first launch, so it would mark a fresh install as an upgrade.
    public static let earlierInstallKeys = ["onboardingDismissed", "lastScanPath", "pinnedFolders", "mapStyle"]

    /// The version to treat as seen when the app has no record of one. Versions before "What's New" existed are
    /// recorded as 0.1.0, so the update to the current version shows its notes. Nil on a fresh install.
    public static func inferredLastSeen(hasEarlierSettings: Bool) -> String? {
        hasEarlierSettings ? "0.1.0" : nil
    }

    /// Compares two dotted version numbers part by part as numbers. Missing parts count as zero, and a part that is
    /// not a number counts as zero too.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = parts(lhs)
        let right = parts(rhs)
        for i in 0..<max(left.count, right.count) {
            let a = i < left.count ? left[i] : 0
            let b = i < right.count ? right[i] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private static func parts(_ version: String) -> [Int] {
        version.split(separator: ".", omittingEmptySubsequences: false).map {
            Int($0.trimmingCharacters(in: .whitespaces)) ?? 0
        }
    }
}
