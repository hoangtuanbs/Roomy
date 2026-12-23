import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Keeps file names that are not valid UTF-8 as Swift strings without losing their bytes.
///
/// APFS and HFS+ only hold valid names, but a share (SMB, NFS) or a disk of another system can hand back any bytes.
/// `String(cString:)` swaps the bad ones for U+FFFD, and the name can then no longer be found on disk. Here each byte
/// that is not part of valid UTF-8 becomes one character of a private-use block (U+10FF80 to U+10FFFF, one per byte
/// 0x80 to 0xFF; bytes below 0x80 are always valid). A real name that holds one of those characters has its bytes
/// escaped the same way, so every string maps back to exactly the bytes it came from.
///
/// Anything that hands a path from a scan to the file system goes through `withPath`, `bytes(of:)` or `fileURL`.
/// A path from outside (a folder picked in the open panel) is taken as it is: one that itself holds those
/// characters, all in the last private-use plane, would be read as escaped bytes. Paths cannot be escaped on the way
/// in, because a path that came from a scan (a folder scanned again) is already escaped.
public enum FileNameBytes {
    static let escapeBase: UInt32 = 0x10FF00
    static let firstEscape: UInt32 = 0x10FF80

    /// The name for `raw` bytes, read up to the first NUL.
    public static func name(_ cString: UnsafePointer<CChar>) -> String {
        name(UnsafeBufferPointer(start: UnsafeRawPointer(cString).assumingMemoryBound(to: UInt8.self),
                                 count: strlen(cString)))
    }

    public static func name<Bytes: Collection>(_ raw: Bytes) -> String where Bytes.Element == UInt8 {
        // Most names are valid and hold no escape characters: take those as they are.
        if let plain = validUTF8(raw), !hasEscapes(plain) { return plain }
        let bytes = Array(raw)
        var scalars = String.UnicodeScalarView()
        var i = 0
        while i < bytes.count {
            if let (scalar, length) = decodeScalar(bytes, at: i), scalar.value < firstEscape {
                scalars.append(scalar)
                i += length
            } else {
                // Not valid here, or a character the escapes use: escape just this byte and go on with the next.
                let length = decodeScalar(bytes, at: i)?.length ?? 1
                for byte in bytes[i..<(i + length)] { scalars.append(escape(byte)) }
                i += length
            }
        }
        return String(scalars)
    }

    /// The bytes on disk for a name or path made by `name(_:)`.
    public static func bytes(of string: String) -> [UInt8] {
        guard hasEscapes(string) else { return Array(string.utf8) }
        var out: [UInt8] = []
        out.reserveCapacity(string.utf8.count)
        for scalar in string.unicodeScalars {
            if scalar.value >= firstEscape {
                out.append(UInt8(truncatingIfNeeded: scalar.value - escapeBase))
            } else {
                out.append(contentsOf: String(scalar).utf8)
            }
        }
        return out
    }

    /// Calls `body` with the path as the NUL-terminated bytes the file system knows it by.
    public static func withPath<R>(_ path: String, _ body: (UnsafePointer<CChar>) throws -> R) rethrows -> R {
        guard hasEscapes(path) else { return try path.withCString(body) }
        var raw = bytes(of: path).map { CChar(bitPattern: $0) }
        raw.append(0)
        return try raw.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }

    /// A file URL for the path that names the same bytes on disk. Made through Core Foundation, because
    /// `URL(fileURLWithFileSystemRepresentation:)` swaps bytes that are not UTF-8 for U+FFFD; CF keeps them
    /// percent-escaped, and `NSURL.fileSystemRepresentation` gives them back.
    public static func fileURL(_ path: String) -> URL {
        guard hasEscapes(path) else { return URL(fileURLWithPath: path) }
        #if canImport(Darwin)
        let raw = bytes(of: path)
        if let url = CFURLCreateFromFileSystemRepresentation(nil, raw, raw.count, false) { return url as URL }
        #endif
        return URL(fileURLWithPath: path)
    }

    /// True when something is at the path, without following a link at its end.
    public static func exists(_ path: String) -> Bool {
        var st = stat()
        return withPath(path) { lstat($0, &st) } == 0
    }

    /// The file at the path, open for reading, or nil when it cannot be opened.
    public static func openForReading(_ path: String) -> FileHandle? {
        let fd = withPath(path) { open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// The name for a URL's path, read from its file system bytes so that bytes which are not UTF-8 are kept.
    public static func path(of url: URL) -> String {
        name((url as NSURL).fileSystemRepresentation)
    }

    /// True when the string holds bytes that are not valid UTF-8 (or that the escapes use).
    public static func hasEscapes(_ string: String) -> Bool {
        string.unicodeScalars.contains { $0.value >= firstEscape }
    }

    private static func escape(_ byte: UInt8) -> Unicode.Scalar {
        Unicode.Scalar(escapeBase + UInt32(byte))!
    }

    /// The scalar that starts at `i` and how many bytes it takes, or nil when the bytes there are not valid UTF-8.
    private static func decodeScalar(_ bytes: [UInt8], at i: Int) -> (Unicode.Scalar, length: Int)? {
        let lead = bytes[i]
        let length: Int
        switch lead {
        case 0x00...0x7F: return (Unicode.Scalar(lead), 1)
        case 0xC2...0xDF: length = 2
        case 0xE0...0xEF: length = 3
        case 0xF0...0xF4: length = 4
        default: return nil
        }
        guard i + length <= bytes.count else { return nil }
        var iterator = bytes[i..<(i + length)].makeIterator()
        var decoder = Unicode.UTF8()
        guard case .scalarValue(let scalar) = decoder.decode(&iterator), iterator.next() == nil else { return nil }
        return (scalar, length)
    }

    /// The text of `raw` when all of it is valid UTF-8 (no overlong forms or surrogates), else nil.
    private static func validUTF8<Bytes: Collection>(_ raw: Bytes) -> String? where Bytes.Element == UInt8 {
        var iterator = raw.makeIterator()
        var decoder = Unicode.UTF8()
        var scalars = String.UnicodeScalarView()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): scalars.append(scalar)
            case .emptyInput: return String(scalars)
            case .error: return nil
            }
        }
    }
}
