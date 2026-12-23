import Darwin
import XCTest
@testable import RoomyCore

/// Names that are not valid UTF-8 (possible on SMB and NFS shares and on disks of other systems) used to be read with
/// `String(cString:)`, which swaps the bad bytes for U+FFFD. `fstatat` then looked up a name that does not exist, and
/// the file, or the folder with everything in it, was left out of the scan without a word.
final class FileNameBytesTests: XCTestCase {
    func testValidUTF8NamesAreUnchanged() {
        for name in ["file.txt", "Résumé.pdf", "日本語", "🙂 smile", ""] {
            XCTAssertEqual(FileNameBytes.name(Array(name.utf8)), name)
            XCTAssertEqual(FileNameBytes.bytes(of: name), Array(name.utf8))
        }
    }

    func testInvalidBytesRoundTrip() {
        let cases: [[UInt8]] = [
            Array("bad".utf8) + [0xFF, 0xFE] + Array("name".utf8),
            [0xE9] + Array("t\u{e9}".utf8),          // Latin-1 é next to a UTF-8 é
            [0xC3],                                     // a cut-off two-byte sequence
            [0xE6, 0x97] + Array(".txt".utf8),          // a cut-off three-byte sequence
            [0xED, 0xA0, 0x80],                         // an encoded surrogate
            [0xC0, 0xAF],                               // an overlong slash
            [0x80, 0xBF, 0xF8, 0xFF],
        ]
        for raw in cases {
            let name = FileNameBytes.name(raw)
            XCTAssertFalse(name.contains("\u{FFFD}"), "\(raw)")
            XCTAssertFalse(name.contains("/"), "\(raw)")
            XCTAssertEqual(FileNameBytes.bytes(of: name), raw, "\(raw)")
        }
    }

    /// A real name may hold the characters the escapes use. Those are escaped too, so each name maps back to the bytes
    /// it came from and two different names never become the same string.
    func testNamesHoldingEscapeCharactersStayDistinct() {
        let literal = Array("x\u{10FFFF}".utf8)
        let invalid = Array("x".utf8) + [0xFF]
        XCTAssertNotEqual(FileNameBytes.name(literal), FileNameBytes.name(invalid))
        XCTAssertEqual(FileNameBytes.bytes(of: FileNameBytes.name(literal)), literal)
        XCTAssertEqual(FileNameBytes.bytes(of: FileNameBytes.name(invalid)), invalid)
    }

    func testPathsJoinedFromNamesMapBackToTheirBytes() {
        let raw: [UInt8] = Array("caf".utf8) + [0xE9]
        let path = DiskScanner.join("/Volumes/Share/" + FileNameBytes.name(raw), "inner.txt")
        XCTAssertEqual(FileNameBytes.bytes(of: path), Array("/Volumes/Share/caf".utf8) + [0xE9] + Array("/inner.txt".utf8))
        FileNameBytes.withPath(path) { cPath in
            XCTAssertEqual(strlen(cPath), FileNameBytes.bytes(of: path).count)
        }
        let url = FileNameBytes.fileURL(path) as NSURL
        let urlBytes = Array(UnsafeBufferPointer(start: url.fileSystemRepresentation, count: strlen(url.fileSystemRepresentation)))
        XCTAssertEqual(urlBytes.map { UInt8(bitPattern: $0) }, FileNameBytes.bytes(of: path))
    }

    /// The name `readdir` gives must come back as the bytes on disk, so `fstatat` finds the file.
    func testEntryNameKeepsInvalidBytes() {
        let raw: [UInt8] = Array("bad".utf8) + [0xFF, 0xFE] + Array("name".utf8)
        let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
        let record = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<dirent>.size, alignment: 8)
        defer { record.deallocate() }
        memset(record, 0, MemoryLayout<dirent>.size)
        for (i, byte) in raw.enumerated() { record.storeBytes(of: byte, toByteOffset: nameOffset + i, as: UInt8.self) }
        let ent = record.bindMemory(to: dirent.self, capacity: 1)

        let name = DirectoryReader.entryName(ent)
        XCTAssertFalse(name.contains("\u{FFFD}"))
        XCTAssertEqual(FileNameBytes.bytes(of: name), raw)
    }

    /// Finder is asked through AppleScript, which only takes valid text, so such a path cannot be handed to it.
    func testFinderTrashSkipsPathsItCannotName() {
        let path = "/tmp/" + FileNameBytes.name([0xFF])
        XCTAssertTrue(FileNameBytes.hasEscapes(path))
        XCTAssertFalse(FileNameBytes.hasEscapes("/tmp/Résumé.pdf"))
        let outcome = FinderTrasher().moveToTrash(paths: [path])
        XCTAssertTrue(outcome.moved.isEmpty)
    }

    /// The Trash hands back a URL; its path must keep the bytes so History can still find the item there.
    func testPathOfURLKeepsBytes() {
        let path = "/Users/x/.Trash/" + FileNameBytes.name(Array("caf".utf8) + [0xE9])
        XCTAssertEqual(FileNameBytes.path(of: FileNameBytes.fileURL(path)), path)
        XCTAssertEqual(FileNameBytes.path(of: URL(fileURLWithPath: "/tmp/Résumé.pdf")), "/tmp/Résumé.pdf")
    }

    func testExistsAndOpenForReading() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("roomy-name-\(UUID().uuidString)")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(FileNameBytes.exists(file.path))
        XCTAssertEqual(FileNameBytes.openForReading(file.path)?.readDataToEndOfFile(), Data("hello".utf8))
        XCTAssertFalse(FileNameBytes.exists(file.path + FileNameBytes.name([0xFF])))
        XCTAssertNil(FileNameBytes.openForReading(file.path + FileNameBytes.name([0xFF])))
    }

    /// realpath must get the bytes too, or the link check in the safety policy is skipped for these names.
    func testRealPathTakesEscapedPaths() {
        XCTAssertEqual(SafetyPolicy.realPath("/private/tmp"), "/private/tmp")
        XCTAssertNil(SafetyPolicy.realPath("/private/tmp/" + FileNameBytes.name([0xFF]) + "/x"))
    }
}
