import XCTest
@testable import RoomyCore

final class SpaceReportTests: XCTestCase {
    private let mb: Int64 = 1_000_000
    private let madeAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func options(hide: Bool = true, user: String = "tuan") -> SpaceReport.Options {
        SpaceReport.Options(hideUserName: hide, userName: user)
    }

    private func report(_ tree: ScanTree, disk: DiskSpace? = nil, changes: ScanDiff? = nil,
                        hide: Bool = true) -> String {
        SpaceReport.html(SpaceReport.Input(tree: tree, disk: disk, diskName: "Macintosh HD",
                                           scannedAt: madeAt, changes: changes, madeAt: madeAt,
                                           options: options(hide: hide)))
    }

    /// A small scan: a folder with a movie and a developer folder, plus a loose file.
    private func sampleTree(root: String = "/Users/tuan/Projects") -> ScanTree {
        let tree = ScanTree(rootPath: root, size: 0, modified: 1000)
        let app = tree.append(name: "app", parent: ScanTree.root, kind: .directory, size: 0, modified: 1000, flags: [])
        tree.append(name: "clip.mov", parent: app, kind: .file, size: 300 * mb, modified: 1000, flags: [])
        let modules = tree.append(name: "node_modules", parent: app, kind: .directory, size: 0, modified: 1000, flags: [])
        tree.append(name: "lib.js", parent: modules, kind: .file, size: 120 * mb, modified: 1000, flags: [])
        tree.append(name: "notes.txt", parent: ScanTree.root, kind: .file, size: 2 * mb, modified: 1000, flags: [])
        tree.finalize()
        return tree
    }

    func testContentsArePresent() {
        let tree = sampleTree()
        let html = report(tree, disk: DiskSpace(total: 1_000 * mb, available: 200 * mb,
                                                availableForImportantUsage: 250 * mb, scanned: 422 * mb))
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE html>"))
        XCTAssertTrue(html.contains("<title>"))
        XCTAssertTrue(html.contains("Biggest folders"))
        XCTAssertTrue(html.contains("Biggest files"))
        XCTAssertTrue(html.contains("Size by kind"))
        XCTAssertTrue(html.contains("Found by the scan"))
        XCTAssertTrue(html.contains("~/Projects/app/clip.mov"), html)
        XCTAssertTrue(html.contains("~/Projects/app/node_modules"), html)
        XCTAssertTrue(html.contains("<svg viewBox=\"0 0 1000 26\""))
        XCTAssertTrue(html.contains("prefers-color-scheme: dark"))
        XCTAssertTrue(html.contains("@media print"))
        XCTAssertFalse(html.contains("Changes since"), "no changes section without a saved scan")
    }

    func testSizesByKindCountsEachByteOnce() {
        let tree = sampleTree()
        let kinds = SpaceReport.sizesByKind(tree)
        let total = kinds.reduce(Int64(0)) { $0 + $1.bytes }
        XCTAssertEqual(total, 422 * mb)
        XCTAssertEqual(kinds.first?.category, .video, "biggest kind first")
        XCTAssertEqual(kinds.first(where: { $0.category == .developer })?.bytes, 120 * mb,
                       "node_modules counts whole as a developer folder")
        XCTAssertEqual(kinds.first(where: { $0.category == .video })?.bytes, 300 * mb)
        XCTAssertEqual(kinds.first(where: { $0.category == .document })?.bytes, 2 * mb)
    }

    func testEscapesHostileNames() {
        let tree = ScanTree(rootPath: "/Users/tuan/Projects", size: 0, modified: 1000)
        tree.append(name: "<script>alert(1)</script>.txt", parent: ScanTree.root, kind: .file, size: 5 * mb, modified: 1000, flags: [])
        tree.append(name: "say \"hi\" & 'bye'.mov", parent: ScanTree.root, kind: .file, size: 4 * mb, modified: 1000, flags: [])
        tree.append(name: "\u{202E}gpj.exe", parent: ScanTree.root, kind: .file, size: 3 * mb, modified: 1000, flags: [])
        let broken = String(decoding: [0x62, 0xFF, 0xFE, 0x61], as: UTF8.self)
        tree.append(name: broken + ".zip", parent: ScanTree.root, kind: .file, size: 2 * mb, modified: 1000, flags: [])
        tree.append(name: "line\nbreak\u{7}.doc", parent: ScanTree.root, kind: .file, size: 1 * mb, modified: 1000, flags: [])
        tree.finalize()

        let html = report(tree)
        XCTAssertFalse(html.contains("<script"), "a file name must not add a script")
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;.txt"))
        XCTAssertTrue(html.contains("say &quot;hi&quot; &amp; &#39;bye&#39;.mov"))
        XCTAssertFalse(html.contains("\u{202E}"), "a bidirectional control must not reach the page")
        XCTAssertTrue(html.contains("[U+202E]gpj.exe"))
        XCTAssertTrue(html.contains("b\u{FFFD}\u{FFFD}a.zip"), "invalid UTF-8 is shown as replacement characters")
        XCTAssertFalse(html.contains("line\nbreak"), "a line break in a name must not split the page")
        XCTAssertTrue(html.contains("line\u{FFFD}break\u{FFFD}.doc"))
    }

    func testEscapeUnit() {
        XCTAssertEqual(SpaceReport.escape("a<b>&\"'c"), "a&lt;b&gt;&amp;&quot;&#39;c")
        XCTAssertEqual(SpaceReport.escape("\u{200F}x\u{2066}"), "[U+200F]x[U+2066]")
        XCTAssertEqual(SpaceReport.escape("plain text, ünïcode 漢字"), "plain text, ünïcode 漢字")
    }

    func testUserNameIsHiddenEverywhereByDefault() {
        let tree = sampleTree(root: "/Users/tuan")
        let hidden = report(tree)
        XCTAssertFalse(hidden.contains("/Users/tuan"), "the user name must not appear")
        XCTAssertTrue(hidden.contains("~/app/clip.mov"))

        let shown = report(tree, hide: false)
        XCTAssertTrue(shown.contains("/Users/tuan/app/clip.mov"))
    }

    func testDisplayPathOnlyReplacesTheHomeFolder() {
        let opts = options()
        XCTAssertEqual(SpaceReport.displayPath("/Users/tuan", options: opts), "~")
        XCTAssertEqual(SpaceReport.displayPath("/Users/tuan/Music/a.mp3", options: opts), "~/Music/a.mp3")
        XCTAssertEqual(SpaceReport.displayPath("/Users/tuanx/a", options: opts), "/Users/tuanx/a")
        XCTAssertEqual(SpaceReport.displayPath("/Users/other/a", options: opts), "/Users/other/a")
        XCTAssertEqual(SpaceReport.displayPath("/Users/tuan/a", options: options(hide: false)), "/Users/tuan/a")
        XCTAssertEqual(SpaceReport.displayPath("/Users/tuan/a", options: options(user: "")), "/Users/tuan/a")
    }

    func testNoScriptsNoLinksNoImages() {
        let tree = sampleTree()
        let html = report(tree, disk: DiskSpace(total: 1_000 * mb, available: 200 * mb,
                                                availableForImportantUsage: 200 * mb, scanned: 422 * mb))
        XCTAssertFalse(html.contains("<script"))
        XCTAssertFalse(html.contains("http"), "no URLs at all, not even the SVG namespace")
        XCTAssertFalse(html.contains("<img"))
        XCTAssertFalse(html.contains("<link"))
        XCTAssertFalse(html.contains("url("))
    }

    func testEmptyScan() {
        let tree = ScanTree(rootPath: "/Users/tuan/Empty", size: 0, modified: 1000)
        tree.finalize()
        let html = report(tree)
        XCTAssertTrue(html.contains("Nothing was found in this folder."))
        XCTAssertTrue(html.contains("None found."))
        XCTAssertFalse(html.contains("NaN"))
        XCTAssertFalse(html.contains("inf"))
    }

    func testListsAreCappedAtTwentyAndSorted() {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        for n in 1...25 {
            let folder = tree.append(name: "f\(n)", parent: ScanTree.root, kind: .directory, size: 0, modified: 1000, flags: [])
            tree.append(name: "file\(n).bin", parent: folder, kind: .file, size: Int64(n) * mb, modified: 1000, flags: [])
        }
        tree.finalize()
        let html = report(tree)
        // 20 folder rows and 20 file rows, each a path cell.
        XCTAssertEqual(html.components(separatedBy: "<td class=\"path\">").count - 1, 40)
        XCTAssertTrue(html.contains("/scan/f25"))
        XCTAssertFalse(html.contains("/scan/f5<"), "only the 20 biggest folders are listed")
        XCTAssertFalse(html.contains("file5.bin<"), "only the 20 biggest files are listed")
        let biggest = html.range(of: "/scan/f25<")!.lowerBound
        let smaller = html.range(of: "/scan/f6<")!.lowerBound
        XCTAssertLessThan(biggest, smaller, "biggest first")
    }

    func testChangesSectionWhenThereIsAnEarlierScan() {
        let day: TimeInterval = 86_400
        let old = FolderSizes(rootPath: "/Users/tuan/Projects", date: madeAt.addingTimeInterval(-7 * day),
                              sizes: ["/Users/tuan/Projects": 100 * mb, "/Users/tuan/Projects/app": 90 * mb,
                                      "/Users/tuan/Projects/cache": 50 * mb], minimumBytes: 1)
        let new = FolderSizes(rootPath: "/Users/tuan/Projects", date: madeAt,
                              sizes: ["/Users/tuan/Projects": 160 * mb, "/Users/tuan/Projects/app": 90 * mb,
                                      "/Users/tuan/Projects/cache": 10 * mb], minimumBytes: 1)
        let diff = ScanDiff(old: old, new: new, minimumChange: 1, minimumShare: 0)
        let html = report(sampleTree(), changes: diff)
        XCTAssertTrue(html.contains("Changes since"))
        XCTAssertTrue(html.contains("Grew"))
        XCTAssertTrue(html.contains("Shrank"))
        XCTAssertTrue(html.contains("~/Projects/cache"), html)
        XCTAssertTrue(html.contains("\u{2212}40.0 MB"), "a shrink uses a minus sign")
    }

    func testLatestChangesReadsTheSavedHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScanHistoryStore(directory: directory.path)
        let root = "/Users/tuan/Projects"
        XCTAssertNil(SpaceReport.latestChanges(in: store, root: root, now: madeAt))

        let day: TimeInterval = 86_400
        try store.append(FolderSizes(rootPath: root, date: madeAt.addingTimeInterval(-8 * day),
                                     sizes: [root: 100 * mb], minimumBytes: 1))
        XCTAssertNil(SpaceReport.latestChanges(in: store, root: root, now: madeAt), "one record is not a comparison")
        try store.append(FolderSizes(rootPath: root, date: madeAt, sizes: [root: 140 * mb], minimumBytes: 1))
        let diff = SpaceReport.latestChanges(in: store, root: root, now: madeAt)
        XCTAssertEqual(diff?.totalDelta, 40 * mb)
    }

    func testLanguageAndTitleAreEscaped() {
        let tree = sampleTree()
        let html = SpaceReport.html(SpaceReport.Input(
            tree: tree, disk: nil, diskName: "", scannedAt: nil, changes: nil, madeAt: madeAt,
            options: SpaceReport.Options(hideUserName: true, userName: "tuan", language: "zh-Hans\"><script>")))
        XCTAssertTrue(html.contains("<html lang=\"zh-Hans&quot;&gt;&lt;script&gt;\">"))
        XCTAssertFalse(html.contains("<script"))
    }
}
