import Foundation

/// A self-contained HTML page about what is using space on a disk: the disk's space, the biggest folders and files,
/// the size by kind and, when an earlier scan is saved, what grew and shrank.
///
/// The page has inline CSS and SVG only: no scripts, no images, no links and no URLs at all. Every name and path is
/// escaped, so a file name cannot add markup.
public enum SpaceReport {
    public struct Options: Sendable, Equatable {
        /// Replaces `/Users/<userName>` with `~` in every path shown.
        public var hideUserName: Bool
        public var userName: String
        /// The page's language, such as "en" or "zh-Hans". Sets the `lang` attribute.
        public var language: String

        public init(hideUserName: Bool = true, userName: String, language: String = "en") {
            self.hideUserName = hideUserName
            self.userName = userName
            self.language = language
        }
    }

    public struct Input: Sendable {
        public var tree: ScanTree
        /// The disk the scanned folder is on, or nil when macOS does not say.
        public var disk: DiskSpace?
        public var diskName: String
        /// When the scan was made, when known.
        public var scannedAt: Date?
        /// What changed since an earlier scan of the same folder, when one is saved.
        public var changes: ScanDiff?
        /// When the report itself is made.
        public var madeAt: Date
        public var options: Options

        public init(tree: ScanTree, disk: DiskSpace?, diskName: String, scannedAt: Date?, changes: ScanDiff?,
                    madeAt: Date, options: Options) {
            self.tree = tree
            self.disk = disk
            self.diskName = diskName
            self.scannedAt = scannedAt
            self.changes = changes
            self.madeAt = madeAt
            self.options = options
        }
    }

    /// How many folders and how many files the report lists.
    public static let listLimit = 20
    /// How many grown and how many shrunk folders the changes list shows.
    public static let changeLimit = 10

    /// The changes since the newest saved scan of `root` that is about a week old (or the oldest one kept), read from
    /// `store`. Nil when there are fewer than two records or nothing older than the newest one. Same rule as Space Changes.
    public static func latestChanges(in store: ScanHistoryStore, root: String, now: Date = Date()) -> ScanDiff? {
        let records = store.records(for: root)
        guard records.count >= 2, let newest = records.first,
              let baseline = store.weekAgo(for: root, now: now), baseline.record.date < newest.date else { return nil }
        return ScanDiff(old: baseline.record, new: newest)
    }

    /// The whole page as HTML text.
    public static func html(_ input: Input) -> String {
        let tree = input.tree
        let options = input.options
        let title = String(localized: "Space report")
        let folder = displayPath(tree.rootPath, options: options)

        var body = ""
        body += "<header>\n<h1>\(escape(title))</h1>\n"
        body += "<p class=\"meta\">\(escape(folder))</p>\n"
        if let scannedAt = input.scannedAt {
            body += "<p class=\"meta\">\(escape(String(format: String(localized: "Scanned %@"), dateText(scannedAt))))</p>\n"
        }
        body += "</header>\n"

        if let disk = input.disk {
            body += diskSection(disk, name: input.diskName)
        }
        if let changes = input.changes {
            body += changesSection(changes, options: options)
        }
        body += kindSection(tree)
        body += listSection(title: String(localized: "Biggest folders"),
                            nodes: largestFolders(tree, limit: listLimit), tree: tree, options: options)
        body += listSection(title: String(localized: "Biggest files"),
                            nodes: tree.largestFiles(limit: listLimit), tree: tree, options: options)

        if tree.count <= 1 {
            body += "<p class=\"empty\">\(escape(String(localized: "Nothing was found in this folder.")))</p>\n"
        }

        let footer = String(format: String(localized: "Made with RoomyDisk on %@. Everything in this file is in it; nothing was uploaded."),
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

    // MARK: Escaping and paths

    /// Makes `text` safe inside HTML, both as text and inside a quoted attribute. Characters that would confuse a
    /// reader (bidirectional controls, as in a name that runs backwards on screen) are shown as `[U+202E]`, and other
    /// control characters become U+FFFD.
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
            case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0x061C:
                out += String(format: "[U+%04X]", value)
            case 0x00...0x1F, 0x7F...0x9F:
                out += "\u{FFFD}"
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// The path as shown: with `/Users/<name>` replaced by `~` when the user name is hidden.
    public static func displayPath(_ path: String, options: Options) -> String {
        guard options.hideUserName, !options.userName.isEmpty else { return path }
        let prefix = "/Users/" + options.userName
        if path == prefix { return "~" }
        if path.hasPrefix(prefix + "/") { return "~" + path.dropFirst(prefix.count) }
        return path
    }

    // MARK: Numbers

    /// The biggest folders below the root, biggest first. Removed items and what is inside them are left out.
    static func largestFolders(_ tree: ScanTree, limit: Int) -> [ScanTree.Index] {
        var found: [ScanTree.Index] = []
        var stack = tree.children(ScanTree.root)
        while let node = stack.popLast() {
            guard !tree.flags(node).contains(.removed) else { continue }
            if tree.kind(node).isContainer {
                if tree.size(node) > 0 { found.append(node) }
                stack.append(contentsOf: tree.children(node))
            }
        }
        // Ties keep the scan's order (a parent comes before its children), which is stable and needs no paths.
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
        var stack = tree.children(ScanTree.root)
        while let node = stack.popLast() {
            guard !tree.flags(node).contains(.removed) else { continue }
            let kind = tree.kind(node)
            let category = FileCategory.classify(name: tree.name(node), kind: kind)
            if kind == .directory && category == .folder {
                stack.append(contentsOf: tree.children(node))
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

    static func diskSection(_ disk: DiskSpace, name: String) -> String {
        let parts: [(label: String, bytes: Int64)] = [
            (String(localized: "Found by the scan"), disk.scanned),
            (String(localized: "Hidden"), disk.hidden),
            (String(localized: "Purgeable"), disk.purgeableShown),
            (String(localized: "Free"), disk.free),
        ]
        var out = "<section>\n<h2>\(escape(name.isEmpty ? String(localized: "Disk") : name))</h2>\n"
        out += "<div class=\"stats\">\n"
        out += stat(ByteFormat.string(disk.total), String(localized: "Total"))
        out += stat(ByteFormat.string(disk.used), String(localized: "Used"))
        out += stat(ByteFormat.string(disk.free), String(localized: "Free"))
        out += stat(ByteFormat.string(disk.purgeableShown), String(localized: "Purgeable"))
        out += stat(ByteFormat.string(disk.hidden), String(localized: "Hidden"))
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
            out += "<tr><td class=\"num\">\(escape(amount))</td>"
            out += "<td class=\"path\">\(escape(displayPath(change.path, options: options)))</td></tr>\n"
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
        // Rows of 26 points; the bar is at most 400 wide, the value text follows it.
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
            out += "<td class=\"path\">\(escape(displayPath(tree.path(of: node), options: options)))</td></tr>\n"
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
    .meta { margin: 0; }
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
