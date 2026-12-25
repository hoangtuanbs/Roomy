import XCTest
@testable import RoomyCore

/// A list can still hold an index of the tree it showed before a new scan replaced it; `contains` lets a row check it.
final class ScanTreeContainsTests: XCTestCase {
    func testAnIndexOfABiggerOlderTreeIsNotInANewSmallerOne() {
        let old = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        let docs = old.append(name: "docs", parent: ScanTree.root, kind: .directory, size: 0, modified: 2000, flags: [])
        let file = old.append(name: "a.txt", parent: docs, kind: .file, size: 100, modified: 3000, flags: [])
        old.finalize()

        let new = ScanTree(rootPath: "/scan", size: 0, modified: 1000)
        new.append(name: "docs", parent: ScanTree.root, kind: .directory, size: 0, modified: 2000, flags: [])
        new.finalize()

        XCTAssertTrue(old.contains(file))
        XCTAssertTrue(new.contains(ScanTree.root))
        XCTAssertTrue(new.contains(docs))
        XCTAssertFalse(new.contains(file), "an item past the end of the new tree must not be read")
    }
}
