import XCTest
@testable import RoomyCore

final class FileDetailsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("FileDetailsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testLoadsNameSizeAndDatesOfAFile() throws {
        let file = folder.appendingPathComponent("notes.txt")
        try Data(repeating: 7, count: 2_048).write(to: file)

        let details = try XCTUnwrap(FileDetails.load(path: file.path))

        XCTAssertEqual(details.name, "notes.txt")
        XCTAssertEqual(details.path, file.path)
        XCTAssertEqual(details.logicalSize, 2_048)
        XCTAssertNotNil(details.modified)
        XCTAssertNotNil(details.created)
        XCTAssertNotNil(details.kindName)
    }

    func testReturnsNilWhenTheFileIsGone() {
        XCTAssertNil(FileDetails.load(path: folder.appendingPathComponent("missing.bin").path))
    }

    func testOnlyFilesThatAreStillInTheScanGetTheInfoPanel() {
        XCTAssertTrue(FileInfoPanel.showsInfo(kind: .file, removed: false))
        XCTAssertTrue(FileInfoPanel.showsInfo(kind: .symlink, removed: false))
        XCTAssertFalse(FileInfoPanel.showsInfo(kind: .directory, removed: false))
        XCTAssertFalse(FileInfoPanel.showsInfo(kind: .package, removed: false))
        XCTAssertFalse(FileInfoPanel.showsInfo(kind: .file, removed: true))
    }
}
