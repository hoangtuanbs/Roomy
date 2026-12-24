import XCTest
@testable import RoomyCore

final class SpaceReportTests: XCTestCase {
    private let mb: Int64 = 1_000_000
    private let madeAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    private func options(hide: Bool = true, home: String = "/Users/tuan", user: String = "tuan",
                         full: String = "Tuan Vu") -> SpaceReport.Options {
        SpaceReport.Options(hideUserName: hide, homePath: home, userName: user, fullName: full)
    }

    private func report(_ tree: ScanTree, disk: DiskSpace? = nil, diskName: String = "Macintosh HD",
                        isWholeDisk: Bool = false, changes: ScanDiff? = nil, hide: Bool = true,
                        complete: Bool = true, unanswered: Int = 0) -> String {
        SpaceReport.html(SpaceReport.Input(tree: tree, disk: disk, diskName: diskName, isWholeDisk: isWholeDisk,
                                           scannedAt: madeAt, changes: changes, madeAt: madeAt,
                                           options: options(hide: hide), scanIsComplete: complete,
                                           unansweredFolders: unanswered))
    }

    private func diskSpace() -> DiskSpace {
        DiskSpace(total: 1_000 * mb, available: 200 * mb, availableForImportantUsage: 250 * mb, scanned: 422 * mb)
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
        let html = report(sampleTree(), disk: diskSpace())
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE html>"))
        XCTAssertTrue(html.contains("<title>Space report</title>"))
        XCTAssertTrue(html.contains("Biggest folders"))
        XCTAssertTrue(html.contains("Biggest files"))
        XCTAssertTrue(html.contains("Size by kind"))
        XCTAssertTrue(html.contains("Found by the scan"))
        XCTAssertTrue(html.contains("<bdi>~</bdi>/<bdi>Projects</bdi>/<bdi>app</bdi>/<bdi>clip.mov</bdi></td>"), html)
        XCTAssertTrue(html.contains("<bdi>node_modules</bdi></td>"), html)
        XCTAssertTrue(html.contains("<svg viewBox=\"0 0 1000 26\""))
        XCTAssertTrue(html.contains("prefers-color-scheme: dark"))
        XCTAssertTrue(html.contains("@media print"))
        XCTAssertFalse(html.contains("Changes since"), "no changes section without a comparison")
    }

    func testSizesByKindCountsEachByteOnce() {
        let kinds = SpaceReport.sizesByKind(sampleTree())
        XCTAssertEqual(kinds.reduce(Int64(0)) { $0 + $1.bytes }, 422 * mb)
        XCTAssertEqual(kinds.first?.category, .video, "biggest kind first")
        XCTAssertEqual(kinds.first(where: { $0.category == .developer })?.bytes, 120 * mb,
                       "node_modules counts whole as a developer folder")
        XCTAssertEqual(kinds.first(where: { $0.category == .document })?.bytes, 2 * mb)
    }

    func testEscapesHostileNames() {
        let tree = ScanTree(rootPath: "/Users/tuan/Projects", size: 0, modified: 1000)
        tree.append(name: "<script>alert(1)<.txt", parent: ScanTree.root, kind: .file, size: 5 * mb, modified: 1000, flags: [])
        tree.append(name: "say \"hi\" & 'bye'.mov", parent: ScanTree.root, kind: .file, size: 4 * mb, modified: 1000, flags: [])
        tree.append(name: "\u{202E}gpj.exe", parent: ScanTree.root, kind: .file, size: 3 * mb, modified: 1000, flags: [])
        // As the scan names it: each byte that is not UTF-8 is kept as a private-use character.
        let broken = FileNameBytes.name([0x62, 0xFF, 0xFE, 0x61] as [UInt8])
        XCTAssertTrue(FileNameBytes.hasEscapes(broken))
        tree.append(name: broken + ".zip", parent: ScanTree.root, kind: .file, size: 2 * mb, modified: 1000, flags: [])
        tree.append(name: "line\nbreak\u{7}.doc", parent: ScanTree.root, kind: .file, size: 1 * mb, modified: 1000, flags: [])
        tree.finalize()

        let html = report(tree)
        XCTAssertFalse(html.contains("<script"), "a file name must not add a script")
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;.txt"))
        XCTAssertTrue(html.contains("say &quot;hi&quot; &amp; &#39;bye&#39;.mov"))
        XCTAssertFalse(html.contains("\u{202E}"), "a bidirectional control must not reach the page")
        XCTAssertTrue(html.contains("[U+202E]gpj.exe"))
        XCTAssertTrue(html.contains("b\u{FFFD}\u{FFFD}a.zip"), "invalid UTF-8 is shown as replacement characters")
        XCTAssertFalse(html.unicodeScalars.contains { $0.value >= 0x10FF80 }, "escaped bytes must not reach the page")
        XCTAssertFalse(html.contains("line\nbreak"), "a line break in a name must not split the page")
        XCTAssertTrue(html.contains("line\u{FFFD}break\u{FFFD}.doc"))
    }

    func testEscapeUnit() {
        XCTAssertEqual(SpaceReport.escape("a<b>&\"'c"), "a&lt;b&gt;&amp;&quot;&#39;c")
        XCTAssertEqual(SpaceReport.escape("\u{200F}x\u{2066}"), "[U+200F]x[U+2066]")
        XCTAssertEqual(SpaceReport.escape("plain text, ünïcode 漢字"), "plain text, ünïcode 漢字")
        XCTAssertEqual(SpaceReport.escape("a\u{200B}b\u{2060}c\u{FEFF}d\u{2028}e\u{200D}f"),
                       "a[U+200B]b[U+2060]c[U+FEFF]d[U+2028]e[U+200D]f")
        XCTAssertEqual(SpaceReport.escape(FileNameBytes.name([0x61, 0x80, 0x62] as [UInt8])), "a\u{FFFD}b")
    }

    func testRenamedAccountHidesTheHomeFolderName() {
        let opts = SpaceReport.Options(hideUserName: true, homePath: "/Users/oldname", userName: "tuan",
                                       fullName: "Tuan Vu")
        XCTAssertEqual(SpaceReport.displayPath("/Users/oldname/Movies", options: opts), "~/Movies")
        XCTAssertEqual(SpaceReport.displayPath("/Volumes/Backup/Users/oldname/Movies", options: opts),
                       "/Volumes/Backup/Users/…/Movies")
        XCTAssertEqual(SpaceReport.displayPath("/Volumes/Backup/oldnamesake", options: opts),
                       "/Volumes/Backup/oldnamesake", "only the whole word is hidden")
        XCTAssertEqual(SpaceReport.displayPath("/Volumes/Tuan/Vu Files", options: opts), "/Volumes/…/Vu Files",
                       "the full name is hidden only whole, not in parts")
    }

    func testDisplayPathRules() {
        let opts = options()
        let cases: [(path: String, shown: String)] = [
            ("/Users/tuan", "~"),
            ("/Users/tuan/Music/a.mp3", "~/Music/a.mp3"),
            ("/users/TUAN/Music", "~/Music"),
            ("/System/Volumes/Data/Users/tuan/x", "~/x"),
            ("/private/Users/tuan/x", "~/x"),
            ("/Users/tuanx/a", "/Users/tuanx/a"),
            ("/Users/other/a", "/Users/other/a"),
            ("/Volumes/Backup/tuan/a", "/Volumes/Backup/…/a"),
            ("/Volumes/Backup/tuan-taxes.pdf", "/Volumes/Backup/…-taxes.pdf"),
            ("/Volumes/Backup/Tuan Vu Docs/a", "/Volumes/Backup/… Docs/a"),
            ("/Volumes/Backup/Tuanjo/a", "/Volumes/Backup/Tuanjo/a"),
        ]
        for c in cases {
            XCTAssertEqual(SpaceReport.displayPath(c.path, options: opts), c.shown, c.path)
        }
        XCTAssertEqual(SpaceReport.displayPath("/Users/tuan/a", options: options(hide: false)), "/Users/tuan/a")
        XCTAssertEqual(SpaceReport.displayPath("/Users/tuan/a", options: options(home: "/Users/tuan/")), "~/a")
    }

    func testHomeFromTheSandboxIsHiddenToo() {
        let sandboxed = options(home: "/private/var/folders/x/T/flow/home", user: "tuan", full: "")
        XCTAssertEqual(SpaceReport.displayPath("/var/folders/x/T/flow/home/Movies", options: sandboxed), "~/Movies")
        XCTAssertEqual(SpaceReport.displayPath("/private/var/folders/x/T/flow/home/Movies", options: sandboxed), "~/Movies")
    }

    func testUserNameIsHiddenEverywhereByDefault() {
        let tree = sampleTree(root: "/Users/tuan")
        let hidden = report(tree)
        XCTAssertFalse(hidden.contains("tuan"), "the user name must not appear")
        XCTAssertTrue(hidden.contains("<bdi>~</bdi>/<bdi>app</bdi>/<bdi>clip.mov</bdi>"))

        let shown = report(tree, hide: false)
        XCTAssertTrue(shown.contains("<bdi>Users</bdi>/<bdi>tuan</bdi>/<bdi>app</bdi>/<bdi>clip.mov</bdi>"))
    }

    func testDiskHeadingNeverShowsTheUserName() {
        let tree = sampleTree(root: "/Users/tuan")
        XCTAssertTrue(report(tree, disk: diskSpace(), diskName: "Macintosh HD").contains("<h2>Macintosh HD</h2>"))
        XCTAssertTrue(report(tree, disk: diskSpace(), diskName: "tuan").contains("<h2>Disk</h2>"))
        XCTAssertTrue(report(tree, disk: diskSpace(), diskName: "Tuan Vu’s SSD").contains("<h2>Disk</h2>"))
        XCTAssertFalse(report(tree, disk: diskSpace(), diskName: "tuan").contains("<h2>tuan</h2>"))
        // The root is the home folder, so the page's first path line is ~.
        XCTAssertTrue(report(tree).contains("<p class=\"meta\" dir=\"ltr\"><bdi>~</bdi></p>"))
    }

    func testHiddenAndRestOfDiskLabels() {
        let tree = sampleTree()
        XCTAssertTrue(report(tree, disk: diskSpace(), isWholeDisk: false).contains("<span>Rest of disk</span>"))
        XCTAssertFalse(report(tree, disk: diskSpace(), isWholeDisk: false).contains("<span>Hidden</span>"))
        XCTAssertTrue(report(tree, disk: diskSpace(), isWholeDisk: true).contains("<span>Hidden</span>"))
        XCTAssertFalse(report(tree, disk: diskSpace(), isWholeDisk: true).contains("Rest of disk"))
    }

    func testIncompleteScanIsSaid() {
        let tree = sampleTree()
        XCTAssertTrue(report(tree, complete: false, unanswered: 2)
            .contains("This scan is incomplete: 2 folders did not answer."))
        XCTAssertFalse(report(tree).contains("incomplete"))
        let stopped = report(tree, complete: false, unanswered: 0)
        XCTAssertTrue(stopped.contains("This scan is incomplete: the disk stopped answering."))
        XCTAssertFalse(stopped.contains("0 folders"))
    }

    func testRightToLeftNamesStayLeftToRight() {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        let folder = tree.append(name: "שלום", parent: ScanTree.root, kind: .directory, size: 0, modified: 1000, flags: [])
        tree.append(name: "תיק שלום.mov", parent: folder, kind: .file, size: 5 * mb, modified: 1000, flags: [])
        tree.finalize()
        let html = report(tree, hide: false)
        XCTAssertTrue(html.contains("<bdi>תיק שלום.mov</bdi></td>"), html)
        XCTAssertTrue(html.contains("<td class=\"path\" dir=\"ltr\">/<bdi>scan</bdi>/<bdi>שלום</bdi></td>"), html)
        XCTAssertEqual(html.components(separatedBy: "<td class=\"path\" dir=\"ltr\">").count - 1, 2)
    }

    func testNoScriptsNoLinksNoImages() {
        let html = report(sampleTree(), disk: diskSpace())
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
    }

    func testEmptyAfterEverythingIsDetached() {
        let tree = sampleTree()
        XCTAssertGreaterThan(tree.count, 1)
        for child in tree.children(ScanTree.root) { tree.detach(child) }
        let html = report(tree)
        XCTAssertTrue(html.contains("Nothing was found in this folder."), "emptiness is about live items, not the count")
    }

    func testListsAreCappedAtTwentyAndSorted() {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        for n in 1...25 {
            let folder = tree.append(name: "f\(n)", parent: ScanTree.root, kind: .directory, size: 0, modified: 1000, flags: [])
            tree.append(name: "file\(n).bin", parent: folder, kind: .file, size: Int64(n) * mb, modified: 1000, flags: [])
        }
        tree.finalize()
        let html = report(tree, hide: false)
        // 20 folder rows and 20 file rows, each a path cell.
        XCTAssertEqual(html.components(separatedBy: "<td class=\"path\"").count - 1, 40)
        XCTAssertTrue(html.contains("<bdi>f25</bdi></td>"))
        XCTAssertFalse(html.contains("<bdi>f5</bdi></td>"), "only the 20 biggest folders are listed")
        XCTAssertFalse(html.contains("<bdi>file5.bin</bdi></td>"), "only the 20 biggest files are listed")
        let biggest = html.range(of: "<bdi>f25</bdi></td>")!.lowerBound
        let smaller = html.range(of: "<bdi>f6</bdi></td>")!.lowerBound
        XCTAssertLessThan(biggest, smaller, "biggest first")
    }

    func testNestedChainIsNotListed() {
        // A holds B (95 of 100), B holds C (90 of 95): A and B are left out, C is the place the space is.
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        let a = tree.append(name: "A", parent: ScanTree.root, kind: .directory, size: 0, modified: 1000, flags: [])
        tree.append(name: "loose.bin", parent: a, kind: .file, size: 5 * mb, modified: 1000, flags: [])
        let b = tree.append(name: "B", parent: a, kind: .directory, size: 0, modified: 1000, flags: [])
        let c = tree.append(name: "C", parent: b, kind: .directory, size: 0, modified: 1000, flags: [])
        tree.append(name: "big.bin", parent: c, kind: .file, size: 90 * mb, modified: 1000, flags: [])
        tree.append(name: "small.bin", parent: b, kind: .file, size: 5 * mb, modified: 1000, flags: [])
        tree.finalize()
        let names = SpaceReport.largestFolders(tree, limit: 20).map { tree.name($0) }
        XCTAssertEqual(names, ["C"])
    }

    func testFoldersWithTwoBigSubfoldersAreBothListed() {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        let x = tree.append(name: "X", parent: ScanTree.root, kind: .directory, size: 0, modified: 1000, flags: [])
        for name in ["P", "Q"] {
            let sub = tree.append(name: name, parent: x, kind: .directory, size: 0, modified: 1000, flags: [])
            tree.append(name: "\(name).bin", parent: sub, kind: .file, size: 50 * mb, modified: 1000, flags: [])
        }
        tree.finalize()
        let names = SpaceReport.largestFolders(tree, limit: 20).map { tree.name($0) }
        XCTAssertEqual(names.count, 3)
        XCTAssertEqual(names.first, "X", "the biggest comes first")
        XCTAssertEqual(Set(names), ["X", "P", "Q"])
    }

    func testAFolderWithOneBigFileIsStillListed() {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        let movies = tree.append(name: "Movies", parent: ScanTree.root, kind: .directory, size: 0, modified: 1000, flags: [])
        tree.append(name: "holiday.mov", parent: movies, kind: .file, size: 90 * mb, modified: 1000, flags: [])
        tree.finalize()
        XCTAssertEqual(SpaceReport.largestFolders(tree, limit: 20).map { tree.name($0) }, ["Movies"])
    }

    func testPackagesAreListedAsOneItem() {
        let tree = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        let app = tree.append(name: "Foo.app", parent: ScanTree.root, kind: .package, size: 0, modified: 1000, flags: [])
        let contents = tree.append(name: "Contents", parent: app, kind: .directory, size: 0, modified: 1000, flags: [])
        tree.append(name: "bin", parent: contents, kind: .file, size: 300 * mb, modified: 1000, flags: [])
        tree.finalize()
        XCTAssertEqual(SpaceReport.largestFolders(tree, limit: 20).map { tree.name($0) }, ["Foo.app"])
    }

    func testChangesSectionWhenThereIsAnEarlierScan() {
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
        XCTAssertTrue(html.contains("<bdi>cache</bdi></td>"), html)
        XCTAssertTrue(html.contains("\u{2212}40.0 MB"), "a shrink uses a minus sign")
    }

    func testChangesAreComparedWithTheCurrentTree() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScanHistoryStore(directory: directory.path)
        let root = "/Users/tuan/Projects"
        let tree = sampleTree()
        XCTAssertNil(SpaceReport.changes(in: store, tree: tree, scannedAt: madeAt), "no history yet")

        try store.append(FolderSizes(rootPath: root, date: madeAt.addingTimeInterval(-8 * day),
                                     sizes: [root: 100 * mb], minimumBytes: 1))
        // The baseline is about a week old; the new side is the tree as it is now (422 MB), not a saved record.
        let diff = SpaceReport.changes(in: store, tree: tree, scannedAt: madeAt)
        XCTAssertEqual(diff?.totalDelta, 322 * mb)
        XCTAssertNil(SpaceReport.changes(in: store, tree: tree, scannedAt: madeAt.addingTimeInterval(-30 * day)),
                     "a scan older than the baseline has nothing to compare")
    }

    func testLanguageAndTitleAreEscaped() {
        let tree = sampleTree()
        let html = SpaceReport.html(SpaceReport.Input(
            tree: tree, disk: nil, diskName: "", scannedAt: nil, changes: nil, madeAt: madeAt,
            options: SpaceReport.Options(hideUserName: true, homePath: "/Users/tuan", userName: "tuan",
                                         language: "zh-Hans\"><script>")))
        XCTAssertTrue(html.contains("<html lang=\"zh-Hans&quot;&gt;&lt;script&gt;\">"))
        XCTAssertFalse(html.contains("<script"))
    }
}
