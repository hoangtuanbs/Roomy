import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Notes each shrink in progress in a small file, so what a crash or a forced quit leaves behind can be cleaned up at
/// the next launch: the unfinished new file is removed, and an original that was already swapped out goes to the
/// Trash. Each entry carries the process id, so a second copy of RoomyDisk never touches work that is still running.
public struct ShrinkJournal: Sendable {
    public enum Phase: String, Codable, Sendable {
        /// The private folder holds only the new file, which is not kept.
        case encoding
        /// The swap happened: the private folder holds the original.
        case swapped
        /// The original was moved next to the video (`keptAside`), on its way to the Trash.
        case keptAside
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var pid: Int32
        /// The `RoomyShrink-…` folder inside the item replacement folder.
        public var folder: String
        public var original: String
        public var phase: Phase
        public var keptAside: String?

        public init(pid: Int32, folder: String, original: String, phase: Phase, keptAside: String? = nil) {
            self.pid = pid
            self.folder = folder
            self.original = original
            self.phase = phase
            self.keptAside = keptAside
        }
    }

    public let directory: String

    public init(directory: String) {
        self.directory = directory
    }

    public static var standard: ShrinkJournal {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return ShrinkJournal(directory: base.appendingPathComponent("Roomy/ShrinkInProgress").path)
    }

    public func write(_ entry: Entry, id: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: URL(fileURLWithPath: directory + "/" + id + ".json"), options: .atomic)
    }

    public func remove(id: String) {
        try? FileManager.default.removeItem(atPath: directory + "/" + id + ".json")
    }

    public func entries() -> [(id: String, entry: Entry)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().compactMap { name in
            guard let data = FileManager.default.contents(atPath: directory + "/" + name),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return nil }
            return (String(name.dropLast(5)), entry)
        }
    }

    /// True while the process that wrote an entry is still running.
    public static func isRunning(_ pid: Int32) -> Bool {
        #if canImport(Darwin)
        return kill(pid, 0) == 0 || errno == EPERM
        #else
        return false
        #endif
    }

    /// What the sweep did, for tests and the log.
    public struct SweepReport: Sendable, Equatable {
        public var removed: [String] = []
        public var trashed: [String] = []
    }

    /// Cleans up after shrinks of processes that are gone, going by the journal alone: macOS does not let apps list
    /// its `TemporaryItems` folders, so leftovers cannot be found by their `RoomyShrink-` name. That is why an entry is
    /// written before its folder is made. Only `RoomyShrink-` folders are ever touched.
    @discardableResult
    public func sweep(trasher: Trasher, isRunning: (Int32) -> Bool = ShrinkJournal.isRunning) -> SweepReport {
        let fm = FileManager.default
        var report = SweepReport()
        func isOurs(_ folder: String) -> Bool {
            (folder as NSString).lastPathComponent.hasPrefix(ShrinkVideosService.temporaryPrefix)
        }
        func trashContents(of folder: String, originalName: String?) {
            for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] {
                var item = DiskScanner.join(folder, name)
                // Give an original its own name back before it goes to the Trash.
                if let originalName, name != originalName {
                    let named = DiskScanner.join(folder, originalName)
                    if (try? ShrinkVideosService.renameFile(item, named)) != nil { item = named }
                }
                if (try? trasher.moveToTrash(path: item)) != nil { report.trashed.append(item) }
            }
        }
        func removeIfEmpty(_ folder: String) {
            if (try? fm.contentsOfDirectory(atPath: folder))?.isEmpty == true {
                try? fm.removeItem(atPath: folder)
                report.removed.append(folder)
            }
            let parent = (folder as NSString).deletingLastPathComponent
            if (parent as NSString).lastPathComponent.hasPrefix("NSIRD_"),
               (try? fm.contentsOfDirectory(atPath: parent))?.isEmpty == true {
                try? fm.removeItem(atPath: parent)
            }
        }

        for (id, entry) in entries() {
            guard !isRunning(entry.pid) else { continue }
            if isOurs(entry.folder) {
                switch entry.phase {
                case .encoding:
                    // Only the unfinished new file is there.
                    if fm.fileExists(atPath: entry.folder) {
                        try? fm.removeItem(atPath: entry.folder)
                        report.removed.append(entry.folder)
                    }
                case .swapped:
                    trashContents(of: entry.folder, originalName: (entry.original as NSString).lastPathComponent)
                case .keptAside:
                    // The original is visible beside the video; it is left for the person to see.
                    break
                }
                removeIfEmpty(entry.folder)
            }
            remove(id: id)
        }

        return report
    }
}

/// Asks `lsof` whether another process has a file open.
public enum OpenFileCheck {
    /// Processes that open files only to look at them (Finder, Quick Look, Spotlight) and never write.
    static func isHarmless(_ command: String) -> Bool {
        command == "Finder" || command.hasPrefix("QuickLook") || command.hasPrefix("com.apple.quicklook")
            || command == "mds" || command.hasPrefix("mdworker") || command == "mds_stores"
    }

    /// The processes in `lsof -F pc` output, apart from this one and the harmless ones.
    static func others(inOutput output: String, me: Int32) -> [String] {
        var pid: Int32?
        var found: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            if tag == "p" { pid = Int32(value) }
            if tag == "c", let pid, pid != me, !isHarmless(value) { found.append(value) }
        }
        return found
    }

    /// True when another app may have the file open: lsof lists one, or lsof did not answer within `timeout`.
    /// (`lsof -b`, which avoids calls that can block, cannot look files up by name on macOS, so a timeout guards it.)
    public static func mayBeOpenElsewhere(_ path: String, timeout: TimeInterval = 5) -> Bool {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-w", "+c", "0", "-F", "pc", "--", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return false }
        let box = DataBox()
        let read = DispatchGroup()
        read.enter()
        DispatchQueue.global(qos: .utility).async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            read.leave()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return true
        }
        _ = read.wait(timeout: .now() + 1)
        return !others(inOutput: String(decoding: box.data, as: UTF8.self),
                       me: ProcessInfo.processInfo.processIdentifier).isEmpty
        #else
        return false
        #endif
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

extension DirectoryReader {
    /// The clone attributes of one file, or nil when it shares no blocks (or the disk is not APFS).
    static func cloneAttributes(atPath path: String, allocated: Int64) -> CloneAttributes? {
        #if canImport(Darwin)
        let folder = (path as NSString).deletingLastPathComponent
        let fd = FileNameBytes.withPath(folder) { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard isAPFS(fd) else { return nil }
        return cloneAttributes(fd: fd, name: (path as NSString).lastPathComponent, allocated: allocated)
        #else
        return nil
        #endif
    }
}
