import Foundation

/// A self-contained HTML page about what is using space on a disk: the disk's space, the biggest folders and files,
/// the size by kind and, when an earlier scan is saved, what grew and shrank.
///
/// The page has inline CSS and SVG only: no scripts, no images, no links and no URLs at all. Every name and path is
/// escaped, so a file name cannot add markup.
public enum SpaceReport {
    public struct Options: Sendable, Equatable {
        /// Shows the home folder as `~`, and replaces the user's name wherever it appears as a whole word with `…`.
        public var hideUserName: Bool
        /// The real home folder, such as `/Users/<name>`. Its `/System/Volumes/Data` and `/private` forms match too.
        public var homePath: String
        /// The short user name (`NSUserName()`).
        public var userName: String
        /// The full name (`NSFullUserName()`), or empty when unknown.
        public var fullName: String
        /// The page's language, such as "en" or "zh-Hans". Sets the `lang` attribute.
        public var language: String

        public init(hideUserName: Bool = true, homePath: String, userName: String, fullName: String = "",
                    language: String = "en") {
            self.hideUserName = hideUserName
            self.homePath = homePath
            self.userName = userName
            self.fullName = fullName
            self.language = language
        }
    }

    public struct Input: Sendable {
        public var tree: ScanTree
        /// The disk the scanned folder is on, or nil when macOS does not say.
        public var disk: DiskSpace?
        public var diskName: String
        /// The scan covers the whole disk, so what it did not find is hidden; otherwise it is the rest of the disk.
        public var isWholeDisk: Bool
        /// When the scan was made, when known.
        public var scannedAt: Date?
        /// What changed since an earlier scan of the same folder, when one is saved.
        public var changes: ScanDiff?
        /// When the report itself is made.
        public var madeAt: Date
        public var options: Options
        /// False when some folders did not answer, so the sizes are short.
        public var scanIsComplete: Bool
        /// How many folders did not answer in time.
        public var unansweredFolders: Int

        public init(tree: ScanTree, disk: DiskSpace?, diskName: String, isWholeDisk: Bool = false,
                    scannedAt: Date?, changes: ScanDiff?, madeAt: Date, options: Options,
                    scanIsComplete: Bool = true, unansweredFolders: Int = 0) {
            self.tree = tree
            self.disk = disk
            self.diskName = diskName
            self.isWholeDisk = isWholeDisk
            self.scannedAt = scannedAt
            self.changes = changes
            self.madeAt = madeAt
            self.options = options
            self.scanIsComplete = scanIsComplete
            self.unansweredFolders = unansweredFolders
        }
    }

    /// How many folders and how many files the report lists.
    public static let listLimit = 20
    /// How many grown and how many shrunk folders the changes list shows.
    public static let changeLimit = 10
    /// A folder is left out of the biggest folders when one of its subfolders holds this share of its size or more,
    /// so the list shows where the space is rather than one chain of nested folders.
    public static let dominantShare = 0.8

    /// The changes of `tree` since the saved scan that is about a week old (or the oldest one kept), read from `store`.
    /// The new side is `tree` itself, so the comparison is with the scan the report is about. Nil when there is no
    /// older record, or the record is not older than `scannedAt`.
    public static func changes(in store: ScanHistoryStore, tree: ScanTree, scannedAt: Date,
                               now: Date = Date()) -> ScanDiff? {
        guard let baseline = store.weekAgo(for: tree.rootPath, now: now), baseline.record.date < scannedAt else {
            return nil
        }
        return ScanDiff(old: baseline.record, new: FolderSizes(tree: tree, date: scannedAt))
    }

    /// The whole page as HTML text.
    public static func html(_ input: Input) -> String {
        let tree = input.tree
        let options = input.options
        let title = String(localized: "Space report")

        var body = "<header>\n<h1>\(escape(title))</h1>\n"
        body += "<p class=\"meta\" dir=\"ltr\">\(pathMarkup(tree.rootPath, options))</p>\n"
        if let scannedAt = input.scannedAt {
            body += "<p class=\"meta\">\(escape(String(format: String(localized: "Scanned %@"), dateText(scannedAt))))</p>\n"
        }
        if !input.scanIsComplete {
            // The scan can stop because the disk stopped answering before any single folder was given up on.
            let notice = input.unansweredFolders > 0
                ? String(format: String(localized: "This scan is incomplete: %lld folders did not answer."),
                         input.unansweredFolders)
                : String(localized: "This scan is incomplete: the disk stopped answering.")
            body += "<p class=\"warning\">\(escape(notice))</p>\n"
        }
        body += "</header>\n"

        if let disk = input.disk {
            body += diskSection(disk, name: heading(input.diskName, options), isWholeDisk: input.isWholeDisk)
        }
        if let changes = input.changes {
            body += changesSection(changes, options: options)
        }
        body += kindSection(tree)
        body += listSection(title: String(localized: "Biggest folders"),
                            nodes: largestFolders(tree, limit: listLimit), tree: tree, options: options)
        body += listSection(title: String(localized: "Biggest files"),
                            nodes: tree.largestFiles(limit: listLimit), tree: tree, options: options)

        if !hasItems(tree) {
            body += "<p class=\"empty\">\(escape(String(localized: "Nothing was found in this folder.")))</p>\n"
        }

        let footer = String(format: String(localized: "Made with RoomyDisk on %@. This file is self-contained and nothing was uploaded."),
                            dateText(input.madeAt))

        var html = "<!DOCTYPE html>\n<html lang=\"\(escape(options.language))\">\n<head>\n"
        html += "<meta charset=\"utf-8\">\n"
        html += "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
        html += "<meta name=\"color-scheme\" content=\"light dark\">\n"
        html += "<title>\(escape(title))</title>\n"
        html += "<style>\n\(stylesheet)\n</style>\n"
        html += "</head>\n<body>\n<main>\n"
        html += body
        html += "<footer>\(escape(footer))</footer>\n"
        html += "</main>\n</body>\n</html>\n"
        return html
    }

    // MARK: Escaping

    /// Makes `text` safe inside HTML, both as text and inside a quoted attribute. Characters that would confuse a
    /// reader (bidirectional controls, as in a name that runs backwards on screen, and invisible ones such as a
    /// zero-width space) are shown as `[U+202E]`. Other control characters, and the bytes of a name that are not
    /// valid UTF-8 (kept by the scan as private-use characters, see `FileNameBytes`), become U+FFFD.
    public static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x26: out += "&amp;"
            case 0x3C: out += "&lt;"
            case 0x3E: out += "&gt;"
            case 0x22: out += "&quot;"
            case 0x27: out += "&#39;"
            case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0x061C,
                 0x200B...0x200D, 0x2060...0x2064, 0xFEFF, 0x2028, 0x2029:
                out += String(format: "[U+%04X]", value)
            case 0x00...0x1F, 0x7F...0x9F, FileNameBytes.firstEscape...0x10FFFF:
                out += "\u{FFFD}"
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    // MARK: Names and paths

    /// The path as shown. With the user name hidden, the home folder (and its `/System/Volumes/Data` and `/private`
    /// forms, in any letter case) becomes `~`, and any remaining whole-word use of the user's name becomes `…`.
    public static func displayPath(_ path: String, options: Options) -> String {
        guard options.hideUserName else { return path }
        for home in homeVariants(options.homePath) {
            guard let match = path.range(of: home, options: [.caseInsensitive, .anchored]) else { continue }
            if match.upperBound == path.endIndex { return "~" }
            if path[match.upperBound] == "/" {
                return "~" + redactNames(String(path[match.upperBound...]), options)
            }
        }
        return redactNames(path, options)
    }

    /// The forms `home` takes in paths: as given, with `/System/Volumes/Data` added or removed, and with `/private`
    /// added or removed. Longest first, so the most specific one matches.
    static func homeVariants(_ home: String) -> [String] {
        var base = home
        while base.count > 1, base.hasSuffix("/") { base.removeLast() }
        guard base.count > 1, base.hasPrefix("/") else { return [] }
        let dataPrefix = "/System/Volumes/Data"
        let variants = [
            base,
            base.hasPrefix(dataPrefix + "/") ? String(base.dropFirst(dataPrefix.count)) : dataPrefix + base,
            base.hasPrefix("/private/") ? String(base.dropFirst("/private".count)) : "/private" + base,
        ]
        var unique: [String] = []
        for variant in variants.sorted(by: { $0.count > $1.count }) where !unique.contains(variant) {
            unique.append(variant)
        }
        return unique
    }

    /// Replaces the user's short and full name, and the name of the home folder, wherever they appear as a whole
    /// word, in any letter case. The home folder's name differs from the short name when the account was renamed
    /// or moved from another Mac.
    static func redactNames(_ text: String, _ options: Options) -> String {
        var out = text
        // The longer name first: "Tuan Vu" must go before its "Tuan" would turn it into "… Vu".
        let names = [options.fullName, options.userName, homeFolderName(options.homePath)]
            .sorted { $0.count > $1.count }
        for name in names where !name.trimmingCharacters(in: .whitespaces).isEmpty {
            out = replaceWholeWord(name, in: out)
        }
        return out
    }

    /// The last part of the home folder path ("tuan" in "/Users/tuan"), or "" when there is none.
    static func homeFolderName(_ home: String) -> String {
        guard home.hasPrefix("/") else { return "" }
        return home.split(separator: "/").last.map(String.init) ?? ""
    }

    /// Replaces each occurrence of `word` that is not part of a longer word with `…`.
    static func replaceWholeWord(_ word: String, in text: String) -> String {
        var result = ""
        var index = text.startIndex
        while index < text.endIndex,
              let found = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive],
                                     range: index..<text.endIndex) {
            let startsWord = found.lowerBound == text.startIndex
                || !isWordCharacter(text[text.index(before: found.lowerBound)])
            let endsWord = found.upperBound == text.endIndex || !isWordCharacter(text[found.upperBound])
            result += text[index..<found.lowerBound]
            result += (startsWord && endsWord) ? "…" : text[found.lowerBound..<found.upperBound]
            index = found.upperBound
        }
        result += text[index...]
        return result
    }

    static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    /// The name of the scanned disk as a heading: the disk's name with the user's name removed, or "Disk" when nothing
    /// is left to show.
    static func heading(_ diskName: String, _ options: Options) -> String {
        let shown = (options.hideUserName ? redactNames(diskName, options) : diskName)
            .trimmingCharacters(in: .whitespaces)
        if shown.isEmpty || (options.hideUserName && shown.contains("…")) {
            return String(localized: "Disk")
        }
        return shown
    }

    /// A path as markup: each component in its own `<bdi>` (so a right-to-left name cannot reorder the slashes),
    /// joined by `/`.
    static func pathMarkup(_ path: String, _ options: Options) -> String {
        displayPath(path, options: options)
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : "<bdi>\(escape(String($0)))</bdi>" }
            .joined(separator: "/")
    }

    static func pathCell(_ path: String, _ options: Options) -> String {
        "<td class=\"path\" dir=\"ltr\">\(pathMarkup(path, options))</td>"
    }

    // MARK: Numbers

    static func liveChildren(_ tree: ScanTree, of node: ScanTree.Index) -> [ScanTree.Index] {
        tree.children(node).filter { !tree.flags($0).contains(.removed) }
    }

    /// Whether the scan has anything in it: a root with at least one item that is not removed.
    static func hasItems(_ tree: ScanTree) -> Bool {
        !liveChildren(tree, of: ScanTree.root).isEmpty
    }

    /// The biggest folders below the root, biggest first. A package (such as an app) is listed as one item and not
    /// opened. A folder is left out when one of its subfolders holds `dominantShare` of its size, so the list shows
    /// where the space is rather than a chain of nested folders. Removed items are left out.
    static func largestFolders(_ tree: ScanTree, limit: Int) -> [ScanTree.Index] {
        var found: [ScanTree.Index] = []
        var stack = liveChildren(tree, of: ScanTree.root)
        while let node = stack.popLast() {
            guard tree.kind(node).isContainer else { continue }
            let size = tree.size(node)
            guard tree.kind(node) == .directory else {
                if size > 0 { found.append(node) }
                continue
            }
            let children = liveChildren(tree, of: node)
            // Only subfolders count: a folder whose one big item is a file (a movie in Movies) is still listed.
            let dominated = children.contains {
                tree.kind($0).isContainer && Double(tree.size($0)) >= Double(size) * dominantShare
            }
            if size > 0 && !dominated { found.append(node) }
            stack.append(contentsOf: children)
        }
        // Ties keep the scan's order, which is stable and needs no paths.
        let sizes = found.map { tree.size($0) }
        let order = found.indices.sorted { a, b in
            sizes[a] != sizes[b] ? sizes[a] > sizes[b] : a < b
        }
        return order.prefix(limit).map { found[$0] }
    }

    /// The size of every kind of item, biggest first. Each byte is counted once: a developer folder (such as
    /// `node_modules`) or a package (such as an app) counts whole under its kind, and other folders are looked into.
    public static func sizesByKind(_ tree: ScanTree) -> [(category: FileCategory, bytes: Int64)] {
        var totals: [FileCategory: Int64] = [:]
        var stack = liveChildren(tree, of: ScanTree.root)
        while let node = stack.popLast() {
            let kind = tree.kind(node)
            let category = FileCategory.classify(name: tree.name(node), kind: kind)
            if kind == .directory && category == .folder {
                stack.append(contentsOf: liveChildren(tree, of: node))
            } else {
                totals[category, default: 0] += tree.size(node)
            }
        }
        return totals.filter { $0.value > 0 }
            .map { (category: $0.key, bytes: $0.value) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.category.rawValue < $1.category.rawValue }
    }

    static func signed(_ delta: Int64) -> String {
        (delta < 0 ? "\u{2212}" : "+") + ByteFormat.string(Int64(clamping: delta.magnitude))
    }

    static func percent(_ part: Int64, of whole: Int64) -> String {
        guard whole > 0 else { return "0%" }
        return String(format: "%.0f%%", Double(part) / Double(whole) * 100)
    }

    static func dateText(_ date: Date) -> String {
        date.formatted(date: .long, time: .shortened)
    }

    // MARK: Sections

    static let diskColors = ["#3b82f6", "#94a3b8", "#f59e0b", "#22c55e"]

    static func diskSection(_ disk: DiskSpace, name: String, isWholeDisk: Bool) -> String {
        let hiddenLabel = isWholeDisk ? String(localized: "Hidden") : String(localized: "Rest of disk")
        let parts: [(label: String, bytes: Int64)] = [
            (String(localized: "Found by the scan"), disk.scanned),
            (hiddenLabel, disk.hidden),
            (String(localized: "Purgeable"), disk.purgeableShown),
            (String(localized: "Free"), disk.free),
        ]
        var out = "<section>\n<h2>\(escape(name))</h2>\n"
        out += "<div class=\"stats\">\n"
        out += stat(ByteFormat.string(disk.total), String(localized: "Total"))
        out += stat(ByteFormat.string(disk.used), String(localized: "Used"))
        out += stat(ByteFormat.string(disk.free), String(localized: "Free"))
        out += stat(ByteFormat.string(disk.purgeableShown), String(localized: "Purgeable"))
        out += stat(ByteFormat.string(disk.hidden), hiddenLabel)
        out += "</div>\n"

        // One bar, split by the four parts; the viewBox is 1000 wide, so each part is its share of 1000.
        out += "<svg viewBox=\"0 0 1000 26\" preserveAspectRatio=\"none\" height=\"26\" aria-hidden=\"true\">\n"
        var x = 0.0
        for (index, fraction) in disk.fractions.enumerated() {
            let width = fraction * 1000
            if width > 0 {
                out += String(format: "<rect x=\"%.2f\" y=\"0\" width=\"%.2f\" height=\"26\" fill=\"%@\"/>\n",
                              x, width, diskColors[index])
            }
            x += width
        }
        out += "</svg>\n<ul class=\"legend\">\n"
        for (index, part) in parts.enumerated() {
            out += "<li><span class=\"swatch\" style=\"background:\(diskColors[index])\"></span>"
            out += "\(escape(part.label)) <strong>\(ByteFormat.string(part.bytes))</strong>"
            out += " (\(percent(part.bytes, of: disk.total)))</li>\n"
        }
        out += "</ul>\n</section>\n"
        return out
    }

    static func stat(_ value: String, _ label: String) -> String {
        "<div class=\"stat\"><b>\(escape(value))</b><span>\(escape(label))</span></div>\n"
    }

    static func changesSection(_ diff: ScanDiff, options: Options) -> String {
        let since = diff.oldDate.formatted(date: .long, time: .omitted)
        var out = "<section>\n<h2>\(escape(String(format: String(localized: "Changes since %@"), since)))</h2>\n"
        let total = diff.totalDelta
        let cls = total > 0 ? "up" : (total < 0 ? "down" : "")
        out += "<p>\(escape(String(localized: "Total change"))): <strong class=\"\(cls)\">\(signed(total))</strong></p>\n"
        out += changeList(title: String(localized: "Grew"), changes: diff.grew(limit: changeLimit),
                          options: options, empty: String(localized: "Nothing grew."))
        out += changeList(title: String(localized: "Shrank"), changes: diff.shrank(limit: changeLimit),
                          options: options, empty: String(localized: "Nothing shrank."))
        out += "</section>\n"
        return out
    }

    static func changeList(title: String, changes: [SizeChange], options: Options, empty: String) -> String {
        var out = "<h3>\(escape(title))</h3>\n"
        guard !changes.isEmpty else { return out + "<p class=\"empty\">\(escape(empty))</p>\n" }
        out += "<table>\n<thead><tr><th class=\"num\">\(escape(String(localized: "Change")))</th>"
        out += "<th>\(escape(String(localized: "Folder")))</th></tr></thead>\n<tbody>\n"
        for change in changes {
            var amount = signed(change.delta)
            if change.isEstimate { amount = String(format: String(localized: "at least %@"), amount) }
            out += "<tr><td class=\"num\">\(escape(amount))</td>\(pathCell(change.path, options))</tr>\n"
        }
        return out + "</tbody>\n</table>\n"
    }

    static func kindSection(_ tree: ScanTree) -> String {
        let kinds = sizesByKind(tree)
        var out = "<section>\n<h2>\(escape(String(localized: "Size by kind")))</h2>\n"
        guard let largest = kinds.first?.bytes else {
            return out + "<p class=\"empty\">\(escape(String(localized: "None found.")))</p>\n</section>\n"
        }
        let total = kinds.reduce(Int64(0)) { $0 + $1.bytes }
        // Rows of 30 points; the bar is at most 400 wide, the value text follows it.
        let height = kinds.count * 30 + 4
        out += "<svg viewBox=\"0 0 780 \(height)\" role=\"img\">\n"
        for (row, entry) in kinds.enumerated() {
            let y = 4 + row * 30
            let width = max(2.0, Double(entry.bytes) / Double(largest) * 400)
            out += "<text class=\"lab\" x=\"0\" y=\"\(y + 18)\">\(escape(entry.category.title))</text>\n"
            out += String(format: "<rect x=\"200\" y=\"%d\" width=\"%.2f\" height=\"20\" rx=\"3\" fill=\"#3b82f6\"/>\n",
                          y, width)
            out += "<text class=\"val\" x=\"\(Int(200 + width + 8))\" y=\"\(y + 15)\">"
            out += "\(escape(ByteFormat.string(entry.bytes))) · \(percent(entry.bytes, of: total))</text>\n"
        }
        out += "</svg>\n</section>\n"
        return out
    }

    static func listSection(title: String, nodes: [ScanTree.Index], tree: ScanTree, options: Options) -> String {
        var out = "<section>\n<h2>\(escape(title))</h2>\n"
        guard !nodes.isEmpty else {
            return out + "<p class=\"empty\">\(escape(String(localized: "None found.")))</p>\n</section>\n"
        }
        out += "<table>\n<thead><tr><th class=\"num\">\(escape(String(localized: "Size")))</th>"
        out += "<th>\(escape(String(localized: "Path")))</th></tr></thead>\n<tbody>\n"
        for node in nodes {
            out += "<tr><td class=\"num\">\(escape(ByteFormat.string(tree.size(node))))</td>"
            out += "\(pathCell(tree.path(of: node), options))</tr>\n"
        }
        return out + "</tbody>\n</table>\n</section>\n"
    }

    // MARK: Style

    static let stylesheet = """
    :root { color-scheme: light dark; --fg: #1d1d1f; --muted: #6e6e73; --bg: #ffffff; --line: #d2d2d7; --panel: #f5f5f7; --up: #1f7a45; --down: #b4530a; }
    @media (prefers-color-scheme: dark) {
      :root { --fg: #f5f5f7; --muted: #a1a1a6; --bg: #1c1c1e; --line: #3a3a3c; --panel: #2c2c2e; --up: #4ade80; --down: #fb923c; }
    }
    body { margin: 0; background: var(--bg); color: var(--fg); font: 15px/1.45 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; }
    main { max-width: 900px; margin: 0 auto; padding: 32px 24px 48px; }
    h1 { font-size: 28px; margin: 0 0 4px; }
    h2 { font-size: 18px; margin: 32px 0 12px; padding-bottom: 6px; border-bottom: 1px solid var(--line); word-break: break-all; }
    h3 { font-size: 15px; margin: 18px 0 6px; }
    .meta, .empty, footer { color: var(--muted); }
    .meta { margin: 0; word-break: break-all; }
    .warning { color: var(--down); font-weight: 600; }
    .stats { display: grid; grid-template-columns: repeat(auto-fit, minmax(130px, 1fr)); gap: 10px; margin: 14px 0; }
    .stat { background: var(--panel); border-radius: 10px; padding: 10px 14px; }
    .stat b { display: block; font-size: 18px; font-variant-numeric: tabular-nums; }
    .stat span { color: var(--muted); font-size: 13px; }
    svg { display: block; width: 100%; height: auto; margin-top: 8px; }
    text { font-size: 13px; }
    .lab { fill: var(--fg); }
    .val { fill: var(--muted); }
    .legend { list-style: none; padding: 0; margin: 10px 0 0; display: flex; flex-wrap: wrap; gap: 6px 18px; color: var(--muted); }
    .swatch { display: inline-block; width: 10px; height: 10px; border-radius: 2px; margin-right: 6px; }
    .up { color: var(--up); }
    .down { color: var(--down); }
    table { width: 100%; border-collapse: collapse; }
    th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid var(--line); vertical-align: top; }
    th { color: var(--muted); font-weight: 600; font-size: 13px; }
    td.num, th.num { text-align: right; white-space: nowrap; font-variant-numeric: tabular-nums; }
    td.path { word-break: break-all; }
    footer { margin-top: 40px; font-size: 13px; }
    @media print {
      :root { --fg: #000000; --muted: #333333; --bg: #ffffff; --line: #999999; --panel: #ffffff; --up: #000000; --down: #000000; }
      body { font-size: 12pt; }
      main { max-width: none; padding: 0; }
      h2 { break-after: avoid; }
      tr { break-inside: avoid; }
      .stat { border: 1px solid #999999; }
    }
    """
}
