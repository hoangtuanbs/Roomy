import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A process told apart from a later one that got the same id: its id and when it started.
public struct ProcessIdentity: Codable, Sendable, Equatable {
    public var pid: Int32
    /// Start time in microseconds since 1970; 0 when it could not be read.
    public var started: Int64

    public init(pid: Int32, started: Int64) {
        self.pid = pid
        self.started = started
    }

    public static var current: ProcessIdentity {
        let pid = ProcessInfo.processInfo.processIdentifier
        return ProcessIdentity(pid: pid, started: startTime(of: pid) ?? 0)
    }

    /// When the process started, from the kernel's process table; nil when there is no such process.
    static func startTime(of pid: Int32) -> Int64? {
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
        #else
        return nil
        #endif
    }

    /// True while this very process runs: the id exists and started at the same time.
    public var isRunning: Bool {
        guard let start = Self.startTime(of: pid) else { return false }
        return started == 0 || start == started
    }
}

/// Notes each shrink while it runs, written (and flushed to disk) before each step, so that what a crash, a forced
/// quit or an unplugged disk leaves behind can be finished later: encoded leftovers are removed from the work folder,
/// and a "Name (original).mov" whose new file is in place goes to the Trash. With the order the service follows, the
/// original is always at its path or visible beside it, so the sweep never has to bring anything back from hiding.
public struct ShrinkJournal: Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public var process: ProcessIdentity
        public var video: String
        /// The video's device, to tell whether its disk is mounted.
        public var device: UInt64
        public var originalInode: UInt64
        /// The `RoomyShrink-…` folder inside the item replacement folder.
        public var workFolder: String
        /// The encoded file's device and inode, once it exists: the only file this feature ever deletes.
        public var encodedDevice: UInt64?
        public var encodedInode: UInt64?
        /// "Name (original).mov", noted before the original is renamed to it.
        public var aside: String?

        public init(process: ProcessIdentity, video: String, device: UInt64, originalInode: UInt64, workFolder: String,
                    encodedDevice: UInt64? = nil, encodedInode: UInt64? = nil, aside: String? = nil) {
            self.process = process
            self.video = video
            self.device = device
            self.originalInode = originalInode
            self.workFolder = workFolder
            self.encodedDevice = encodedDevice
            self.encodedInode = encodedInode
            self.aside = aside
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

    /// Writes the entry to a new file, flushes it to disk, then renames it over the old one.
    public func write(_ entry: Entry, id: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(entry)
        let temp = directory + "/." + id + ".writing"
        guard fm.createFile(atPath: temp, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: temp))
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(atPath: temp)
            throw error
        }
        #if canImport(Darwin)
        if rename(temp, directory + "/" + id + ".json") != 0 {
            try? fm.removeItem(atPath: temp)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fd = open(directory, O_RDONLY)
        if fd >= 0 { _ = fsync(fd); close(fd) }
        #else
        _ = try fm.replaceItemAt(URL(fileURLWithPath: directory + "/" + id + ".json"), withItemAt: URL(fileURLWithPath: temp))
        #endif
    }

    public func remove(id: String) {
        try? FileManager.default.removeItem(atPath: directory + "/" + id + ".json")
    }

    public func entries() -> [(id: String, entry: Entry)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().compactMap { name in
            guard let data = FileManager.default.contents(atPath: directory + "/" + name),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return nil }
            return (String(name.dropLast(5)), entry)
        }
    }

    /// What the sweep did, for tests and the log.
    public struct SweepReport: Sendable, Equatable {
        public var deleted: [String] = []
        public var trashed: [String] = []
        public var restored: [String] = []
        /// Entries kept because their disk is not mounted or something could not be finished.
        public var kept: [String] = []
    }

    /// Finishes the entries of processes that are gone (and, with `includingOwn`, this process's own entries, which
    /// are only left behind when something could not be finished). Entries whose disk is not mounted are kept, and so
    /// is any entry whose cleanup is not confirmed.
    @discardableResult
    public func sweep(trasher: Trasher, includingOwn: Bool = false,
                      isRunning: (ProcessIdentity) -> Bool = { $0.isRunning }) -> SweepReport {
        var report = SweepReport()
        let me = ProcessIdentity.current
        for (id, entry) in entries() {
            let own = entry.process.pid == me.pid && (entry.process.started == me.started || entry.process.started == 0)
            if own ? !includingOwn : isRunning(entry.process) { continue }
            if Self.finish(entry, trasher: trasher, report: &report) {
                remove(id: id)
            } else {
                report.kept.append(id)
            }
        }
        return report
    }

    /// Finishes one entry. True when nothing is left to do.
    static func finish(_ entry: Entry, trasher: Trasher, report: inout SweepReport) -> Bool {
        // The video's disk must be the one noted; otherwise it is not mounted (or a different one is), so wait.
        let folder = (entry.video as NSString).deletingLastPathComponent
        guard let disk = FileIdentity(path: folder), disk.device == entry.device else { return false }
        var done = true
        if let aside = entry.aside {
            let atPath = FileIdentity(path: entry.video)
            let original = FileIdentity(path: aside)
            let originalAside = original.map { $0.device == entry.device && $0.inode == entry.originalInode } ?? false
            let newInPlace = atPath.map { $0.device == entry.encodedDevice && $0.inode == entry.encodedInode } ?? false
            if atPath == nil && originalAside {
                // Stopped between renaming the original and putting the new file in place: rename it back.
                if (try? ShrinkVideosService.renameFile(aside, entry.video)) != nil {
                    report.restored.append(entry.video)
                } else {
                    done = false
                }
            } else if newInPlace && originalAside {
                // Stopped before the original went to the Trash.
                if (try? trasher.moveToTrash(path: aside)) != nil {
                    report.trashed.append(aside)
                } else {
                    done = false
                }
            }
        }
        if !cleanWorkFolder(of: entry, trasher: trasher, report: &report) { done = false }
        return done
    }

    /// Empties the entry's work folder: the recorded encoded file is deleted, anything else goes to the Trash, and
    /// the empty folders are removed. True when the folder is gone.
    @discardableResult
    static func cleanWorkFolder(of entry: Entry, trasher: Trasher) -> Bool {
        var report = SweepReport()
        return cleanWorkFolder(of: entry, trasher: trasher, report: &report)
    }

    static func cleanWorkFolder(of entry: Entry, trasher: Trasher, report: inout SweepReport) -> Bool {
        let fm = FileManager.default
        let folder = entry.workFolder
        guard (folder as NSString).lastPathComponent.hasPrefix(ShrinkVideosService.temporaryPrefix) else { return true }
        guard FileIdentity(path: folder) != nil else {
            removeEmptyFolder((folder as NSString).deletingLastPathComponent)
            return true
        }
        for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] {
            let item = DiskScanner.join(folder, name)
            let id = FileIdentity(path: item)
            let isEncoded = id != nil && entry.encodedInode != nil && id?.device == entry.encodedDevice
                && id?.inode == entry.encodedInode && DirectoryReader.entry(atPath: item)?.kind == .file
            if isEncoded, (try? fm.removeItem(atPath: item)) != nil {
                report.deleted.append(item)
            } else if (try? trasher.moveToTrash(path: item)) != nil {
                report.trashed.append(item)
            }
        }
        removeEmptyFolder(folder)
        removeEmptyFolder((folder as NSString).deletingLastPathComponent)
        return FileIdentity(path: folder) == nil
    }

    /// Removes a folder only when it is empty (`rmdir`), so nothing in it can be lost.
    public static func removeEmptyFolder(_ folder: String) {
        #if canImport(Darwin)
        _ = FileNameBytes.withPath(folder) { rmdir($0) }
        #endif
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
