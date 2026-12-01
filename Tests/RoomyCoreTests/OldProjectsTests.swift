import Foundation
import XCTest
@testable import RoomyCore

/// Old projects: which folders count as projects, which outputs are rebuildable and gated by their marker, how
/// "last touched" is worked out, what is skipped, and that a scan and the disk agree. Everything happens in a
/// temporary folder that stands in for the home folder, with dates set by the test.
final class OldProjectsTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyProjects-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    @discardableResult
    private func file(_ relative: String, bytes: Int = 20_000) throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    /// Sets the modification date of a folder and everything inside it to `days` before `now`.
    private func age(_ relative: String, days: Double) throws {
        let date = now.addingTimeInterval(-days * 86_400)
        let root = home + "/" + relative
        var paths = [root]
        if let walker = fm.enumerator(atPath: root) {
            while let sub = walker.nextObject() as? String { paths.append(root + "/" + sub) }
        }
        for path in paths {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
    }

    private func finder() -> OldProjectFinder {
        OldProjectFinder(homePath: home, now: now)
    }

    private func names(_ projects: [OldProject]) -> [String] {
        projects.map(\.name).sorted()
    }

    func testOldProjectWithNodeModulesIsListed() throws {
        try file("Developer/old-app/package.json")
        try file("Developer/old-app/src/index.js")
        try file("Developer/old-app/node_modules/left-pad/index.js")
        try age("Developer/old-app", days: 200)

        let projects = finder().find(roots: [home + "/Developer"])

        XCTAssertEqual(names(projects), ["old-app"])
        let project = try XCTUnwrap(projects.first)
        XCTAssertEqual(project.markers, [.node])
        XCTAssertEqual(project.outputs.map(\.kind), [.nodeModules])
        XCTAssertEqual(project.outputs.first?.path, home + "/Developer/old-app/node_modules")
        XCTAssertEqual(project.outputs.first?.bytes, DiskUsage.allocatedSize(atPath: home + "/Developer/old-app/node_modules"))
        XCTAssertGreaterThan(project.totalBytes, 0)
        XCTAssertLessThan(project.lastTouched, now.addingTimeInterval(-90 * 86_400))
    }

    func testRecentProjectIsSkipped() throws {
        try file("Developer/old-app/package.json")
        try file("Developer/old-app/node_modules/left-pad/index.js")
        try age("Developer/old-app", days: 200)
        try file("Developer/new-app/package.json")
        try file("Developer/new-app/node_modules/left-pad/index.js")

        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), ["old-app"])
    }

    func testRecentEditInsideAnOldProjectKeepsItRecent() throws {
        try file("Developer/active/package.json")
        try file("Developer/active/node_modules/left-pad/index.js")
        try file("Developer/active/src/index.js")
        try age("Developer/active", days: 200)
        // A file edited today makes the whole project recent.
        try file("Developer/active/src/index.js", bytes: 40)

        XCTAssertTrue(finder().find(roots: [home + "/Developer"]).isEmpty)
    }

    /// Git's object store is left out of the last-touched date, but the index (changed by every `git add`) is not.
    func testGitObjectsDoNotCountButTheIndexDoes() throws {
        try file("Developer/repo/package.json")
        try file("Developer/repo/node_modules/left-pad/index.js")
        try file("Developer/repo/.git/objects/ab")
        try age("Developer/repo", days: 200)
        try file("Developer/repo/.git/objects/cd")
        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), ["repo"])

        try file("Developer/repo/.git/index", bytes: 40)
        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), [])
    }

    func testTargetNeedsRustOrMavenMarker() throws {
        try file("Developer/loose/target/debug/app")
        try age("Developer/loose", days: 200)
        try file("Developer/rust/Cargo.toml")
        try file("Developer/rust/target/debug/app")
        try age("Developer/rust", days: 200)
        try file("Developer/java/pom.xml")
        try file("Developer/java/target/classes/Main.class")
        try age("Developer/java", days: 200)

        let projects = finder().find(roots: [home + "/Developer"])

        XCTAssertEqual(names(projects), ["java", "rust"], "A target folder without Cargo.toml or pom.xml is not an output")
        for project in projects {
            XCTAssertEqual(project.outputs.map(\.kind), [.target])
        }
    }

    func testEachOutputNeedsItsOwnMarker() throws {
        try file("Developer/pods/Podfile")
        try file("Developer/pods/Pods/Target/file.m")
        try file("Developer/pods/vendor/lib.rb")
        try file("Developer/pods/node_modules/left-pad/index.js")
        try age("Developer/pods", days: 200)

        let projects = finder().find(roots: [home + "/Developer"])

        XCTAssertEqual(names(projects), ["pods"])
        XCTAssertEqual(projects.first?.outputs.map(\.kind), [.pods], "vendor and node_modules need Composer or Node markers")
    }

    func testPythonEnvironmentsAreOutputs() throws {
        try file("Developer/py/requirements.txt")
        try file("Developer/py/.venv/lib/site.py")
        try file("Developer/py/__pycache__/mod.pyc")
        try file("Developer/py/pkg/__pycache__/inner.pyc")
        try age("Developer/py", days: 200)

        let project = try XCTUnwrap(finder().find(roots: [home + "/Developer"]).first)

        XCTAssertEqual(project.markers, [.python])
        XCTAssertEqual(Set(project.outputs.map(\.kind)), [.virtualEnv, .pycache])
        XCTAssertEqual(project.outputs.map(\.path).sorted(), [
            home + "/Developer/py/.venv",
            home + "/Developer/py/__pycache__",
        ], "Only the top-level __pycache__ is offered")
    }

    func testNestedNodeModulesAreNotProjects() throws {
        try file("Developer/old/package.json")
        try file("Developer/old/node_modules/left-pad/package.json")
        try file("Developer/old/node_modules/left-pad/index.js")
        try file("Developer/old/node_modules/left-pad/node_modules/inner/package.json")
        try file("Developer/old/node_modules/left-pad/node_modules/inner/index.js")
        try file("Developer/old/node_modules/left-pad/Cargo.toml")
        try age("Developer/old", days: 200)

        let projects = finder().find(roots: [home + "/Developer"])

        XCTAssertEqual(names(projects), ["old"], "Packages inside node_modules are not projects of their own")
        XCTAssertEqual(projects.first?.outputs.count, 1)
    }

    func testNothingInLibraryIsSearched() throws {
        try file("Library/Developer/proj/package.json")
        try file("Library/Developer/proj/node_modules/left-pad/index.js")
        try age("Library", days: 200)

        XCTAssertTrue(finder().find(roots: [home]).isEmpty)
        XCTAssertTrue(finder().find(roots: [home + "/Library/Developer"]).isEmpty)
    }

    func testLooseFoldersAreNotProjects() throws {
        try file("Developer/loose/Gemfile")
        try file("Developer/loose/node_modules/left-pad/index.js")
        try file("Developer/loose/.build/debug/app")
        try age("Developer/loose", days: 200)

        XCTAssertTrue(finder().find(roots: [home + "/Developer"]).isEmpty, "A Gemfile project has no Node or Swift outputs")
    }

    func testProjectsAreSortedBiggestFirst() throws {
        try file("Developer/small/package.json")
        try file("Developer/small/node_modules/a.js", bytes: 20_000)
        try age("Developer/small", days: 200)
        try file("Developer/big/package.json")
        try file("Developer/big/node_modules/a.js", bytes: 400_000)
        try age("Developer/big", days: 200)

        let projects = finder().find(roots: [home + "/Developer"])

        XCTAssertEqual(projects.map(\.name), ["big", "small"])
        XCTAssertGreaterThan(projects[0].totalBytes, projects[1].totalBytes)
    }

    func testDefaultRootsAreTheExistingFolders() throws {
        try file("Developer/keep.txt")
        try fm.createDirectory(atPath: home + "/Sites", withIntermediateDirectories: true)
        try file("Documents/x.txt")

        XCTAssertEqual(OldProjectFinder.defaultRoots(homePath: home), [home + "/Developer", home + "/Sites", home + "/Documents"])
    }

    func testScanAndDiskAgree() async throws {
        try file("Developer/old-app/package.json")
        try file("Developer/old-app/node_modules/left-pad/index.js")
        try file("Developer/old-app/node_modules/left-pad/node_modules/inner/index.js")
        try age("Developer/old-app", days: 200)
        try file("Developer/rust/Cargo.toml")
        try file("Developer/rust/target/debug/app", bytes: 100_000)
        try age("Developer/rust", days: 200)
        try file("Library/Developer/proj/package.json")
        try file("Library/Developer/proj/node_modules/left-pad/index.js")
        try age("Library", days: 200)

        let tree = try await DiskScanner().scan(root: home)
        let fromScan = finder().find(in: tree)
        let fromDisk = finder().find(roots: [home])

        XCTAssertEqual(fromScan.map(\.path), fromDisk.map(\.path))
        XCTAssertEqual(fromScan.map(\.markers), fromDisk.map(\.markers))
        XCTAssertEqual(fromScan.map { $0.outputs.map(\.kind) }, fromDisk.map { $0.outputs.map(\.kind) })
        XCTAssertEqual(names(fromScan), ["old-app", "rust"])
        XCTAssertTrue(fromScan.allSatisfy { $0.totalBytes > 0 })
    }

    func testOutputsAlwaysPassSafetyPolicy() throws {
        try file("Developer/app/package.json")
        try file("Developer/app/node_modules/left-pad/index.js")
        try age("Developer/app", days: 200)

        let policy = SafetyPolicy(homePath: home)
        for project in finder().find(roots: [home + "/Developer"]) {
            for output in project.outputs {
                XCTAssertFalse(policy.verdict(for: output.path).isBlocked, output.path)
            }
        }
    }

    /// A package inside a monorepo that was touched recently is not listed, even when the package itself is old.
    func testNestedProjectInsideRecentProjectIsSkipped() throws {
        try file("Developer/mono/package.json")
        try file("Developer/mono/node_modules/root-dep/index.js")
        try file("Developer/mono/packages/web/package.json")
        try file("Developer/mono/packages/web/node_modules/left-pad/index.js")
        try age("Developer/mono/packages/web", days: 200)
        // Only the root is fresh: its own package.json was just written.
        try file("Developer/mono/package.json", bytes: 200)

        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), [])
    }

    /// The same nested package is listed once nothing above it changed recently.
    func testNestedOldProjectInsideOldProjectIsListed() throws {
        try file("Developer/mono/package.json")
        try file("Developer/mono/node_modules/root-dep/index.js")
        try file("Developer/mono/packages/web/package.json")
        try file("Developer/mono/packages/web/node_modules/left-pad/index.js")
        try age("Developer/mono", days: 200)

        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), ["mono", "web"])
    }

    /// Git's own files count: a fresh `.git/HEAD` or index means the repository was used recently.
    func testRecentGitHeadMakesTheProjectRecent() throws {
        try file("Developer/repo/Cargo.toml")
        try file("Developer/repo/target/debug/app", bytes: 100_000)
        try age("Developer/repo", days: 200)
        try file("Developer/repo/.git/HEAD", bytes: 30)

        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), [])
    }

    /// An output folder's own date counts (a fresh install), but what is inside it is not read.
    func testOutputFolderOwnDateCountsButContentsDoNot() throws {
        try file("Developer/install/package.json")
        try file("Developer/install/node_modules/old/index.js")
        try age("Developer/install", days: 200)
        // A new file inside node_modules changes its own date, so the project is recent.
        try file("Developer/install/node_modules/new.js", bytes: 10)
        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), [])

        // A new file inside an output folder whose own date is old does not make the project recent.
        try file("Developer/quiet/package.json")
        try file("Developer/quiet/node_modules/old/index.js")
        try age("Developer/quiet", days: 200)
        try file("Developer/quiet/node_modules/fresh.js", bytes: 10)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-200 * 86_400)],
                             ofItemAtPath: home + "/Developer/quiet/node_modules")
        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), ["quiet"])
    }

    /// A project too large to read to the end is treated as recently touched and skipped, not listed by a partial date.
    func testProjectPastTheEntryCapIsSkipped() throws {
        try file("Developer/big/package.json")
        try file("Developer/big/node_modules/left-pad/index.js")
        for index in 0..<6 { try file("Developer/big/src/file\(index).js", bytes: 10) }
        try age("Developer/big", days: 200)

        XCTAssertEqual(names(finder().find(roots: [home + "/Developer"])), ["big"], "listed when it fits")
        var capped = finder()
        capped.maxEntriesPerProject = 3
        XCTAssertEqual(names(capped.find(roots: [home + "/Developer"])), [], "skipped past the cap")
    }

    /// A scan can be older than the files. The project is listed from the disk's dates, so a file written since the
    /// scan makes it recent.
    func testScanDoesNotHideRecentChangesOnDisk() async throws {
        try file("Developer/old-app/package.json")
        try file("Developer/old-app/node_modules/left-pad/index.js")
        try age("Developer/old-app", days: 200)
        let tree = try await DiskScanner().scan(root: home)
        XCTAssertEqual(names(finder().find(in: tree)), ["old-app"])

        try file("Developer/old-app/src/changed.js")
        XCTAssertEqual(names(finder().find(in: tree)), [], "the disk says it changed")
    }

    /// A scan of a folder other than home is not used: the default roots are searched instead.
    func testScanOfAnotherFolderFallsBackToTheDefaultRoots() async throws {
        try file("Developer/old-app/package.json")
        try file("Developer/old-app/node_modules/left-pad/index.js")
        try age("Developer/old-app", days: 200)
        let tree = try await DiskScanner().scan(root: home + "/Developer")

        XCTAssertEqual(names(finder().find(in: tree)), names(finder().find(roots: nil)))
        XCTAssertEqual(names(finder().find(in: tree)), ["old-app"])
    }
}
