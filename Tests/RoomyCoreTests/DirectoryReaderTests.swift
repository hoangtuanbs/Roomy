import Darwin
import XCTest
@testable import RoomyCore

final class DirectoryReaderTests: XCTestCase {
    /// A `readdir` record is only `d_reclen` bytes long. This puts a short record so it ends exactly where an
    /// inaccessible page starts, which is the layout that crashed scans on Intel Macs when the name was read through
    /// `ent.pointee.d_name` (a copy of the whole 1024-byte array). `entryName` must read only up to the NUL.
    func testEntryNameDoesNotReadPastTheRecord() throws {
        let pageSize = Int(getpagesize())
        guard let base = mmap(nil, pageSize * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              base != MAP_FAILED else {
            throw XCTSkip("mmap failed")
        }
        defer { munmap(base, pageSize * 2) }
        XCTAssertEqual(mprotect(base.advanced(by: pageSize), pageSize, PROT_NONE), 0)

        let name = "file.txt"
        let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
        let recordLength = (nameOffset + name.utf8.count + 1 + 3) & ~3
        let record = base.advanced(by: pageSize - recordLength)
        memset(record, 0, recordLength)
        let ent = record.bindMemory(to: dirent.self, capacity: 1)
        UnsafeMutableRawPointer(ent).storeBytes(of: UInt16(recordLength),
                                                toByteOffset: MemoryLayout<dirent>.offset(of: \dirent.d_reclen)!,
                                                as: UInt16.self)
        name.withCString { strcpy(record.advanced(by: nameOffset).assumingMemoryBound(to: CChar.self), $0) }

        XCTAssertEqual(DirectoryReader.entryName(ent), name)
    }
}
