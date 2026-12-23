import XCTest
@testable import RoomyCore

/// Every test works in its own temporary folder that stands in for the home folder.
final class DuplicateFoldersTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyDupFolderTests-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    /// Bytes that look random and are the same for the same seed.
    private func content(seed: UInt64, count: Int) -> Data {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                bytes[i] = UInt8(truncatingIfNeeded: state)
            }
        }
        return data
    }

    @discardableResult
    private func file(_ relative: String, _ data: Data, daysOld: Double? = nil) throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
        if let daysOld {
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-daysOld * 86_400)], ofItemAtPath: path)
        }
        return path
    }

    /// A small project: two files at the top, one in a subfolder, and an empty folder.
    private func project(_ folder: String, seed: UInt64 = 1) throws {
        try file(folder + "/main.bin", content(seed: seed, count: 300_000))
        try file(folder + "/notes.txt", content(seed: seed + 1, count: 2_000))
        try file(folder + "/assets/logo.bin", content(seed: seed + 2, count: 200_000))
        try fm.createDirectory(atPath: home + "/" + folder + "/empty", withIntermediateDirectories: true)
    }

    private func finder(minimumSize: Int64 = 1) -> DuplicateFolderFinder {
        DuplicateFolderFinder(homePath: home, minimumSize: minimumSize)
    }

    private func find(minimumSize: Int64 = 1) async throws -> [DuplicateFolderGroup] {
        try await finder(minimumSize: minimumSize).find(folder: home)
    }

    private func names(_ group: DuplicateFolderGroup) -> Set<String> {
        Set(group.folders.map { String($0.path.dropFirst(home.count + 1)) })
    }

    // MARK: Finding

    func testFindsIdenticalFolders() async throws {
        try project("Work/App")
        try project("Work/App copy")
        try project("Other", seed: 9)
        let groups = try await find()
        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(names(group), ["Work/App", "Work/App copy"])
        XCTAssertEqual(group.fileCount, 3)
        XCTAssertEqual(group.length, 502_000)
        XCTAssertEqual(group.suggestedKeep.name, "App", "the copy named like a copy is not the one kept")
        XCTAssertTrue(group.looksLikeCopies)
        XCTAssertGreaterThan(group.wastedBytes, 400_000)

        let selection = DuplicateFolderSelection(groups: groups)
        XCTAssertEqual(selection.selectedFolders(in: groups).map(\.name), ["App copy"])
    }

    func testOneChangedByteIsNotAMatch() async throws {
        // The change is in the middle of a file longer than 128 KB, so only reading the whole file finds it.
        var data = content(seed: 3, count: 400_000)
        try file("A/big.bin", data)
        data[200_000] ^= 0xFF
        try file("B/big.bin", data)
        try file("A/small.txt", content(seed: 4, count: 100))
        try file("B/small.txt", content(seed: 4, count: 100))
        let groups = try await find()
        XCTAssertTrue(groups.isEmpty, "\(groups.map(names))")
    }

    func testAnExtraOrRenamedFileIsNotAMatch() async throws {
        try project("A")
        try project("B")
        try file("B/extra.txt", content(seed: 5, count: 10))
        try project("C")
        try fm.moveItem(atPath: home + "/C/notes.txt", toPath: home + "/C/Notes.md")
        let groups = try await find()
        // Only the subfolders that are still the same match.
        XCTAssertEqual(groups.map(names), [["A/assets", "B/assets", "C/assets"]])
    }

    func testNestedDuplicatesAreReportedOnlyAtTheTop() async throws {
        try project("Photos/Trip")
        try project("Photos/Party", seed: 20)
        try project("Backup/Photos/Trip")
        try project("Backup/Photos/Party", seed: 20)
        let groups = try await find()
        XCTAssertEqual(groups.map(names), [["Photos", "Backup/Photos"]])
        XCTAssertTrue(groups[0].looksLikeCopies, "a folder of the same name inside Backup is a copy")
    }

    func testASubfolderThatMatchesAThirdFolderIsStillFound() async throws {
        try project("Photos/Trip")
        try project("Photos copy/Trip")
        try project("Desk/Trip")
        try file("Desk/todo.txt", content(seed: 30, count: 50))
        let groups = try await find()
        XCTAssertEqual(Set(groups.map(names)), [["Photos", "Photos copy"], ["Photos/Trip", "Photos copy/Trip", "Desk/Trip"]])

        // The Trip inside the kept Photos is the one kept, so the clean never removes every Trip.
        let selection = DuplicateFolderSelection(groups: groups)
        let trips = try XCTUnwrap(groups.first { $0.fileCount == 3 })
        XCTAssertEqual(selection.keptPath(in: trips), home + "/Photos/Trip")
        let removable = selection.removableFolders(in: groups).map { String($0.path.dropFirst(home.count + 1)) }
        XCTAssertFalse(removable.contains("Photos copy/Trip"), "a folder inside a removed folder is not listed twice")
        XCTAssertTrue(removable.contains("Photos copy"))
    }

    func testFinderMetadataIsIgnored() async throws {
        try project("A")
        try project("A backup")
        try file("A/.DS_Store", content(seed: 40, count: 6_148))
        try file("A/assets/.DS_Store", content(seed: 41, count: 6_148))
        try file("A backup/.DS_Store", content(seed: 42, count: 8_196))
        try file("A backup/._main.bin", content(seed: 43, count: 4_096))
        let groups = try await find()
        XCTAssertEqual(groups.map(names), [["A", "A backup"]])
        XCTAssertEqual(groups.first?.fileCount, 3)
    }

    func testEmptyAndSmallFoldersAreNotReported() async throws {
        try fm.createDirectory(atPath: home + "/Empty/inner", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/Empty copy/inner", withIntermediateDirectories: true)
        try file("Only DS/.DS_Store", content(seed: 50, count: 100))
        try file("Only DS copy/.DS_Store", content(seed: 50, count: 100))
        try file("Tiny/a.txt", content(seed: 51, count: 100))
        try file("Tiny copy/a.txt", content(seed: 51, count: 100))
        let groups = try await find(minimumSize: 1)
        XCTAssertEqual(groups.map(names), [["Tiny", "Tiny copy"]], "empty folders match nothing")
        let none = try await find(minimumSize: 1_048_576)
        XCTAssertTrue(none.isEmpty, "folders smaller than the minimum are left out")
    }

    func testCloudOnlyItemsAreNeverRead() async throws {
        try project("A")
        try project("B")
        try project("C", seed: 60)
        try project("D", seed: 60)
        let tree = try await DiskScanner().scan(root: home)
        // B's file is in the cloud only: B must not be compared, and none of its files read.
        let cloud = try XCTUnwrap(tree.index(ofPath: home + "/B/main.bin"))
        tree.insertFlags([.dataless], at: cloud)
        let read = ReadLog()
        var finder = finder()
        finder.onRead = { read.add($0) }
        let groups = try await finder.find(in: tree)
        // B's subfolder is all on this Mac, so it can still match A's.
        XCTAssertEqual(Set(groups.map(names)), [["C", "D"], ["A/assets", "B/assets"]])
        XCTAssertFalse(read.paths.contains { $0.hasPrefix(home + "/B/") && !$0.hasPrefix(home + "/B/assets/") },
                       "read \(read.paths)")
    }

    func testCloudDrivesAndProtectedLibrariesAreSkipped() async throws {
        try project("Library/Mobile Documents/com~apple~CloudDocs/Trip")
        try project("Library/CloudStorage/Dropbox/Trip")
        try project("Pictures/Old.photoslibrary/originals")
        try project("Pictures/Old copy.photoslibrary/originals")
        try project("Albums/Holiday.photoslibrary/originals", seed: 70)
        try project("Albums copy/Holiday.photoslibrary/originals", seed: 70)
        let read = ReadLog()
        var finder = finder()
        finder.onRead = { read.add($0) }
        let groups = try await finder.find(folder: home)
        XCTAssertTrue(groups.isEmpty, "\(groups.map(names))")
        XCTAssertTrue(read.paths.isEmpty, "read \(read.paths)")
    }

    func testAProtectedFolderCanBeKeptButNeverTicked() async throws {
        try project("Library/Application Support/Game/Saves")
        try project("Documents/Saves")
        let groups = try await find()
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(names(group), ["Library/Application Support/Game/Saves", "Documents/Saves"])
        let protected = try XCTUnwrap(group.folders.first { !$0.canBeTrashed })
        XCTAssertEqual(group.suggestedKeep, protected, "the folder that cannot go is the one kept")

        var selection = DuplicateFolderSelection(groups: groups)
        let other = try XCTUnwrap(group.folders.first { $0.canBeTrashed })
        selection.keep(other, in: group)
        XCTAssertTrue(selection.selectedFolders(in: group).isEmpty, "the protected folder was ticked")
        selection.toggle(protected, in: group)
        XCTAssertTrue(selection.selectedFolders(in: group).isEmpty, "the protected folder was ticked")
    }

    func testFoldersThatOnlyShareANameNeedAReview() async throws {
        try project("Projects/One/Resources")
        try file("Projects/One/main.swift", content(seed: 80, count: 10))
        try project("Projects/Two/Resources")
        try file("Projects/Two/main.swift", content(seed: 81, count: 10))
        let groups = try await find()
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(names(group), ["Projects/One/Resources", "Projects/Two/Resources"])
        XCTAssertFalse(group.looksLikeCopies)
        XCTAssertTrue(DuplicateFolderSelection(groups: groups).selectedFolders(in: groups).isEmpty,
                      "nothing is ticked in a group that needs a review")
    }

    func testFoldersToolsManageAreNotOfferedOnTheirOwn() async throws {
        try project("One/node_modules/lib")
        try project("Two/node_modules/lib")
        try file("One/app.js", content(seed: 90, count: 20))
        try file("Two/app.js", content(seed: 91, count: 20))
        let groups = try await find()
        XCTAssertTrue(groups.isEmpty, "\(groups.map(names))")
    }

    func testHardLinkedCopiesFreeNothing() async throws {
        try project("A")
        for name in ["main.bin", "notes.txt"] {
            try fm.createDirectory(atPath: home + "/A link", withIntermediateDirectories: true)
            try fm.linkItem(atPath: home + "/A/" + name, toPath: home + "/A link/" + name)
        }
        try fm.createDirectory(atPath: home + "/A link/assets", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/A link/empty", withIntermediateDirectories: true)
        try fm.linkItem(atPath: home + "/A/assets/logo.bin", toPath: home + "/A link/assets/logo.bin")
        let read = ReadLog()
        var finder = finder()
        finder.onRead = { read.add($0) }
        let groups = try await finder.find(folder: home)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(names(group), ["A", "A link"])
        XCTAssertEqual(group.wastedBytes, 0, "moving a hard-linked copy frees nothing")
        XCTAssertGreaterThan(group.sharedBytes, 0)
        XCTAssertTrue(read.paths.isEmpty, "hard links are the same file and need no reading")
    }

    func testAClonedCopyFreesOnlyItsOwnSpace() async throws {
        try project("A")
        try fm.createDirectory(atPath: home + "/A clone/assets", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/A clone/empty", withIntermediateDirectories: true)
        for name in ["main.bin", "notes.txt", "assets/logo.bin"] {
            guard clonefile(home + "/A/" + name, home + "/A clone/" + name, 0) == 0 else {
                throw XCTSkip("This disk cannot clone files (errno \(errno))")
            }
        }
        let groups = try await find()
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(names(group), ["A", "A clone"])
        let copy = try XCTUnwrap(group.folders.first { $0.name == "A clone" })
        XCTAssertLessThan(copy.bytes, 100_000, "a clone frees only its own blocks")
        XCTAssertTrue(copy.isMostlyShared)
    }

    // MARK: Removing

    func testRemovalMovesOnlyTheTickedCopyToTheTrash() async throws {
        try project("Trip")
        try project("Trip copy")
        let groups = try await find()
        let selection = DuplicateFolderSelection(groups: groups)
        let pairs = selection.removablePairs(in: groups)
        XCTAssertEqual(pairs.map(\.copy.name), ["Trip copy"])
        XCTAssertEqual(pairs.map(\.original), [home + "/Trip"])
        XCTAssertTrue(pairs.allSatisfy { DuplicateFolderFinder.stillMatches($0.copy.path, $0.original) })

        let trash = TestTrasher(folder: home + "/../" + UUID().uuidString)
        defer { try? fm.removeItem(atPath: trash.folder) }
        let service = CleanupService(policy: SafetyPolicy(homePath: home), trasher: trash, history: nil, tool: .duplicates)
        let sizes = Dictionary(uniqueKeysWithValues: pairs.map { ($0.copy.path, $0.copy.bytes) })
        let report = service.execute(service.plan(paths: pairs.map(\.copy.path), sizeOf: { sizes[$0] ?? 0 }))
        XCTAssertEqual(report.succeeded.map(\.path), [home + "/Trip copy"])
        XCTAssertEqual(trash.moved, [home + "/Trip copy"])
        XCTAssertTrue(fm.fileExists(atPath: home + "/Trip/main.bin"), "the kept copy is still there")
        XCTAssertFalse(fm.fileExists(atPath: home + "/Trip copy"))
        XCTAssertEqual(report.freedBytes, groups[0].wastedBytes)
        XCTAssertNil(groups[0].removing([home + "/Trip copy"]), "one copy left is no group")
    }

    func testAFolderThatChangedSinceTheSearchNoLongerMatches() async throws {
        try project("Trip")
        try project("Trip copy")
        XCTAssertTrue(DuplicateFolderFinder.stillMatches(home + "/Trip copy", home + "/Trip"))
        try file("Trip copy/new.txt", content(seed: 100, count: 10))
        XCTAssertFalse(DuplicateFolderFinder.stillMatches(home + "/Trip copy", home + "/Trip"))
        XCTAssertFalse(DuplicateFolderFinder.stillMatches(home + "/Trip", home + "/Trip"), "a folder is no copy of itself")
        XCTAssertFalse(DuplicateFolderFinder.stillMatches(home + "/Trip/assets", home + "/Trip"))
        try fm.removeItem(atPath: home + "/Trip")
        XCTAssertFalse(DuplicateFolderFinder.stillMatches(home + "/Trip copy", home + "/Trip"), "the original is gone")
    }

    func testAKeptFolderInsideARemovedFolderBlocksItsGroup() {
        let date = Date(timeIntervalSince1970: 0)
        func folder(_ path: String) -> DuplicateFolder {
            DuplicateFolder(path: path, fileCount: 1, length: 10, bytes: 10, modified: date)
        }
        let outer = DuplicateFolderGroup(id: "outer", fileCount: 2, length: 20, folders: [folder("/a/Photos"), folder("/a/Photos copy")])
        let inner = DuplicateFolderGroup(id: "inner", fileCount: 1, length: 10,
                                         folders: [folder("/a/Photos copy/Trip"), folder("/b/Trip"), folder("/a/Photos/Trip")])
        var selection = DuplicateFolderSelection(groups: [outer, inner])
        // Keep the Trip inside the copy that goes to the Trash, and tick the others.
        selection.keep(inner.folders.first { $0.path == "/a/Photos copy/Trip" }!, in: inner)
        selection.setAll(inner, selected: true)
        let removable = selection.removableFolders(in: [outer, inner], fileExists: { _ in true }).map(\.path)
        XCTAssertEqual(removable, ["/a/Photos copy"], "the inner group's kept copy would go with the outer copy")
        XCTAssertTrue(selection.removableFolders(in: [outer, inner], fileExists: { $0 != "/a/Photos" })
            .allSatisfy { $0.path.hasPrefix("/b/") || $0.path.hasPrefix("/a/Photos/") }, "a group whose kept copy is gone moves nothing")
    }

    func testCopyNames() {
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/u/Photos copy", of: "Photos"))
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/u/Photos copy 2", of: "Photos"))
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/u/Photos (1)", of: "Photos"))
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/u/Photos 2", of: "Photos"))
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/u/Photos-old", of: "Photos"))
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/u/Photos backup", of: "Photos"))
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/u/Old Mac/Photos", of: "Photos"))
        XCTAssertTrue(DuplicateFolderGroup.isNamedLikeCopy("/Volumes/Backups/Photos", of: "Photos"))
        XCTAssertFalse(DuplicateFolderGroup.isNamedLikeCopy("/u/Two/Resources", of: "Resources"))
        XCTAssertFalse(DuplicateFolderGroup.isNamedLikeCopy("/u/Holiday", of: "Photos"))
        XCTAssertFalse(DuplicateFolderGroup.isNamedLikeCopy("/u/Photoshop", of: "Photos"))
    }

    // MARK: Progress and cancelling

    func testProgressAndGroupsArriveAsTheyAreFound() async throws {
        try project("A")
        try project("A copy")
        try project("B", seed: 110)
        try project("B copy", seed: 110)
        let log = ProgressLog()
        let groups = try await finder().find(folder: home, progress: { log.add($0) }, onGroup: { log.add($0) })
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(log.groups.count, 2, "each group is handed over as it is found")
        let last = try XCTUnwrap(log.steps.last)
        XCTAssertEqual(last.stage, .comparing)
        XCTAssertEqual(last.fraction, 1, accuracy: 0.0001)
        XCTAssertEqual(last.found, 2)
    }

    func testCancellationStopsTheSearch() async throws {
        for i in 0..<20 {
            try project("Set \(i)/A", seed: UInt64(i * 10))
            try project("Set \(i)/A copy", seed: UInt64(i * 10))
        }
        let task = Task { try await finder().find(folder: home) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("the search finished after it was cancelled")
        } catch is CancellationError {
        }
    }
}

private final class ReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var paths: [String] { lock.withLock { list } }
    func add(_ path: String) { lock.withLock { list.append(path) } }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stepList: [DuplicateFolderProgress] = []
    private var groupList: [DuplicateFolderGroup] = []
    var steps: [DuplicateFolderProgress] { lock.withLock { stepList } }
    var groups: [DuplicateFolderGroup] { lock.withLock { groupList } }
    func add(_ step: DuplicateFolderProgress) { lock.withLock { stepList.append(step) } }
    func add(_ group: DuplicateFolderGroup) { lock.withLock { groupList.append(group) } }
}
