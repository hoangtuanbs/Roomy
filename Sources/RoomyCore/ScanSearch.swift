import Foundation

/// What to look for in a scan: part of the name, a kind, a minimum size, an age and whether folders count.
///
/// The search reads only the scan's in-memory arrays, never the file system. It runs on a `ScanTree.SearchSnapshot`,
/// which is cheap to make on the main thread and can be searched on another while the tree changes.
public struct ScanSearch: Sendable, Equatable {
    /// Part of the name, case and diacritic insensitive. A `*` matches any run of characters and the name must then
    /// match the whole pattern, so `*.pdf` finds every PDF and `report*` every name that starts with "report".
    public var text: String
    /// Only items of this kind (see `FileCategory`).
    public var kind: FileCategory?
    /// Only items at least this many bytes.
    public var minimumSize: Int64
    /// Only items last modified before this date: the "not modified for" age.
    public var modifiedBefore: Date?
    /// Folders are matched too. Without it only files, packages and other items are.
    public var includeFolders: Bool

    public init(text: String = "", kind: FileCategory? = nil, minimumSize: Int64 = 0, modifiedBefore: Date? = nil,
                includeFolders: Bool = false) {
        self.text = text
        self.kind = kind
        self.minimumSize = minimumSize
        self.modifiedBefore = modifiedBefore
        self.includeFolders = includeFolders
    }

    /// The text without the spaces around it.
    public var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// True when any filter narrows the scan. The folder toggle alone does not, since it only widens a search.
    public var isActive: Bool {
        !trimmedText.isEmpty || kind != nil || minimumSize > 0 || modifiedBefore != nil
    }

    /// The most results a search keeps by default. The total is still counted in full.
    public static let defaultLimit = 2_000
}

/// The matches of a search: the largest first, up to a limit, and how many there are in all.
public struct ScanSearchResults: Sendable, Equatable {
    public var matches: [ScanTree.Index]
    public var total: Int

    public init(matches: [ScanTree.Index], total: Int) {
        self.matches = matches
        self.total = total
    }

    /// True when some matches were left out of `matches` because of the limit.
    public var isTruncated: Bool { total > matches.count }
}

extension ScanTree {
    /// The arrays a search reads, copied by reference: Swift copies them only if the tree changes while the snapshot
    /// is alive, so making one is cheap even for millions of items.
    public struct SearchSnapshot: Sendable {
        public let names: [String]
        public let kinds: [NodeKind]
        public let flags: [NodeFlags]
        public let sizes: [Int64]
        public let modified: [Int64]
    }

    public func searchSnapshot() -> SearchSnapshot {
        SearchSnapshot(names: names, kinds: kinds, flags: flags, sizes: sizes, modified: modified)
    }
}

extension ScanSearch {
    /// Searches `snapshot`, skipping the root and anything removed from the scan. Results are ordered by size, largest
    /// first, with equal sizes in scan order.
    ///
    /// Runs in a loop over every item, so it is quick even for millions. It throws `CancellationError` when the calling
    /// task is cancelled, which is how a search that a new query made stale stops early.
    public func run(on snapshot: ScanTree.SearchSnapshot, limit: Int = defaultLimit) throws -> ScanSearchResults {
        let cap = max(1, limit)
        // Matches are kept in a buffer that is trimmed to `cap` whenever it grows to four times that, so memory stays
        // small and the sorting cost stays amortized.
        let trimAt = cap * 4
        let needle = trimmedText.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let hasNeedle = !needle.isEmpty
        let usesWildcard = needle.contains("*")
        let pattern = Array(needle)
        let cutoff = modifiedBefore.map { $0.timeIntervalSince1970 }

        var kept: [(size: Int64, index: ScanTree.Index)] = []
        var total = 0
        try Task.checkCancellation()

        for i in 1..<max(1, snapshot.names.count) {
            if i & 0xFFF == 0 { try Task.checkCancellation() }
            if snapshot.flags[i].contains(.removed) { continue }
            let kind = snapshot.kinds[i]
            if kind == .directory && !includeFolders { continue }
            let size = snapshot.sizes[i]
            if size < minimumSize { continue }
            if let cutoff, Double(snapshot.modified[i]) >= cutoff { continue }
            let name = snapshot.names[i]
            if let kindFilter = self.kind, FileCategory.classify(name: name, kind: kind) != kindFilter { continue }
            if hasNeedle {
                let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                let matches = usesWildcard
                    ? Self.wildcardMatch(pattern, Array(folded))
                    : folded.contains(needle)
                if !matches { continue }
            }

            total += 1
            kept.append((size, ScanTree.Index(i)))
            if kept.count >= trimAt {
                Self.sortLargestFirst(&kept)
                kept.removeSubrange(cap...)
            }
        }

        Self.sortLargestFirst(&kept)
        if kept.count > cap { kept.removeSubrange(cap...) }
        return ScanSearchResults(matches: kept.map(\.index), total: total)
    }

    /// Convenience for a tree on the calling thread. The app searches snapshots off the main thread instead.
    public func run(on tree: ScanTree, limit: Int = defaultLimit) throws -> ScanSearchResults {
        try run(on: tree.searchSnapshot(), limit: limit)
    }

    private static func sortLargestFirst(_ items: inout [(size: Int64, index: ScanTree.Index)]) {
        items.sort { $0.size != $1.size ? $0.size > $1.size : $0.index < $1.index }
    }

    /// Matches a whole name against a pattern whose only wildcard is `*`. Both sides are already folded.
    static func wildcardMatch(_ pattern: [Character], _ name: [Character]) -> Bool {
        var p = 0
        var n = 0
        var star = -1
        var mark = 0
        while n < name.count {
            if p < pattern.count && pattern[p] == "*" {
                star = p
                mark = n
                p += 1
            } else if p < pattern.count && pattern[p] == name[n] {
                p += 1
                n += 1
            } else if star >= 0 {
                p = star + 1
                mark += 1
                n = mark
            } else {
                return false
            }
        }
        while p < pattern.count && pattern[p] == "*" { p += 1 }
        return p == pattern.count
    }
}
