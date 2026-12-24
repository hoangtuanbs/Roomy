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

/// Which volume a folder is on, told apart by its UUID (a device number changes when a disk is plugged in again), and
/// where that volume is mounted now.
public enum ShrinkVolume {
    public struct Info: Sendable, Equatable {
        public var uuid: String
        /// Where the volume was mounted when it was looked at.
        public var root: String
    }

    /// The volume holding this folder, following links all the way (a linked folder counts as where it points).
    public static func info(ofFolder folder: String) -> Info? {
        #if canImport(Darwin)
        guard let real = FileNameBytes.withPath(folder, { realpath($0, nil) }) else { return nil }
        let resolved = String(cString: real)
        free(real)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue,
              let values = try? URL(fileURLWithPath: resolved, isDirectory: true)
                  .resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]),
              let uuid = values.volumeUUIDString, let root = values.volume?.path
        else { return nil }
        return Info(uuid: uuid, root: root)
        #else
        return nil
        #endif
    }

    /// Where the volume with this UUID is mounted now; nil when no mounted volume has it.
    public static func mountPoint(uuid: String) -> String? {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey],
                                                         options: []) ?? []
        for url in urls where (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString == uuid {
            return url.path
        }
        return nil
    }

    /// A path noted under `root`, moved to where the volume is mounted now; nil when it is not mounted.
    static func current(_ path: String, on volume: Info, mountPoint: (String) -> String? = mountPoint(uuid:)) -> String? {
        guard let now = mountPoint(volume.uuid) else { return nil }
        if now == volume.root { return path }
        let root = volume.root.hasSuffix("/") ? volume.root : volume.root + "/"
        guard path.hasPrefix(root) else { return path }
        return DiskScanner.join(now, String(path.dropFirst(root.count)))
    }

    /// True when the file is on that volume and has that inode. A folder is checked by its parent's volume.
    static func holds(_ path: String, inode: UInt64?, on uuid: String) -> Bool {
        guard let inode, let id = FileIdentity(path: path), id.inode == inode,
              info(ofFolder: (path as NSString).deletingLastPathComponent)?.uuid == uuid else { return false }
        return true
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
        /// The video's volume UUID and where it was mounted, to find it again (even mounted elsewhere) or wait for it.
        public var volume: String
        public var volumeRoot: String
        /// The original's inode on that volume.
        public var originalInode: UInt64
        /// The `RoomyShrink-…` folder inside the item replacement folder, and its volume.
        public var workFolder: String
        public var workVolume: String
        public var workVolumeRoot: String
        /// The encoded file's inode on the work folder's volume, once it exists: the only file this feature deletes
        /// (apart from the half-written `encoded.<ext>` an encode stopped by a crash leaves before this is noted).
        public var encodedInode: UInt64?
        /// "Name (original).mov", noted before the original is renamed to it.
        public var aside: String?

        public init(process: ProcessIdentity, video: String, volume: ShrinkVolume.Info, originalInode: UInt64,
                    workFolder: String, workVolume: ShrinkVolume.Info, encodedInode: UInt64? = nil, aside: String? = nil) {
            self.process = process
            self.video = video
            self.volume = volume.uuid
            self.volumeRoot = volume.root
            self.originalInode = originalInode
            self.workFolder = workFolder
            self.workVolume = workVolume.uuid
            self.workVolumeRoot = workVolume.root
            self.encodedInode = encodedInode
            self.aside = aside
        }

        var videoVolume: ShrinkVolume.Info { .init(uuid: volume, root: volumeRoot) }
        var workFolderVolume: ShrinkVolume.Info { .init(uuid: workVolume, root: workVolumeRoot) }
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
            try Self.flush(handle.fileDescriptor)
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

    /// Asks the disk itself to store the file (`F_FULLFSYNC`), falling back to `fsync` where that is not supported.
    static func flush(_ fd: Int32) throws {
        #if canImport(Darwin)
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        if fsync(fd) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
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
    public func sweep(trasher: Trasher, includingOwn: Bool = false, shouldStop: () -> Bool = { false },
                      isRunning: (ProcessIdentity) -> Bool = { $0.isRunning },
                      mountPoint: (String) -> String? = ShrinkVolume.mountPoint(uuid:)) -> SweepReport {
        var report = SweepReport()
        let me = ProcessIdentity.current
        for (id, entry) in entries() {
            // Quitting: what is left waits for the next launch.
            if shouldStop() { report.kept.append(id); continue }
            let own = entry.process.pid == me.pid && (entry.process.started == me.started || entry.process.started == 0)
            if own ? !includingOwn : isRunning(entry.process) { continue }
            if Self.finish(entry, trasher: trasher, report: &report, mountPoint: mountPoint) {
                remove(id: id)
            } else {
                report.kept.append(id)
            }
        }
        return report
    }

    /// Finishes one entry. True when nothing is left to do. The video's side and the work folder are each finished
    /// whenever their own volume is mounted (wherever it is mounted now); a missing volume keeps the entry.
    static func finish(_ entry: Entry, trasher: Trasher, report: inout SweepReport,
                       mountPoint: (String) -> String? = ShrinkVolume.mountPoint(uuid:)) -> Bool {
        var done = true
        if let noted = entry.aside {
            if let video = ShrinkVolume.current(entry.video, on: entry.videoVolume, mountPoint: mountPoint),
               let aside = ShrinkVolume.current(noted, on: entry.videoVolume, mountPoint: mountPoint),
               ShrinkVolume.info(ofFolder: (video as NSString).deletingLastPathComponent)?.uuid == entry.volume {
                let originalAside = ShrinkVolume.holds(aside, inode: entry.originalInode, on: entry.volume)
                let newInPlace = ShrinkVolume.holds(video, inode: entry.encodedInode, on: entry.volume)
                if FileIdentity(path: video) == nil && originalAside {
                    // Stopped between renaming the original and putting the new file in place: rename it back.
                    if (try? ShrinkVideosService.renameFile(aside, video)) != nil {
                        report.restored.append(video)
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
            } else if ShrinkVolume.current(entry.video, on: entry.videoVolume, mountPoint: mountPoint) == nil {
                // The video's disk is not mounted: wait for it.
                done = false
            }
            // A mounted disk whose folder is gone: nothing of the person's is left to finish there.
        }
        if !cleanWorkFolder(of: entry, trasher: trasher, report: &report, mountPoint: mountPoint) { done = false }
        return done
    }

    /// Empties the entry's work folder: the recorded encoded file (or an unfinished encode's) is deleted, anything
    /// else goes to the Trash, and
    /// the empty folders are removed. True only when the work folder is confirmed gone on its own volume: the volume
    /// is mounted and the nearest folder above it that exists is on that volume.
    @discardableResult
    static func cleanWorkFolder(of entry: Entry, trasher: Trasher) -> Bool {
        var report = SweepReport()
        return cleanWorkFolder(of: entry, trasher: trasher, report: &report)
    }

    static func cleanWorkFolder(of entry: Entry, trasher: Trasher, report: inout SweepReport,
                                mountPoint: (String) -> String? = ShrinkVolume.mountPoint(uuid:)) -> Bool {
        let fm = FileManager.default
        guard (entry.workFolder as NSString).lastPathComponent.hasPrefix(ShrinkVideosService.temporaryPrefix) else {
            return true
        }
        guard let folder = ShrinkVolume.current(entry.workFolder, on: entry.workFolderVolume, mountPoint: mountPoint)
        else { return false }
        if ShrinkVolume.info(ofFolder: folder)?.uuid == entry.workVolume {
            for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] {
                let item = DiskScanner.join(folder, name)
                let isEncoded = DirectoryReader.entry(atPath: item)?.kind == .file
                    && ShrinkVolume.holds(item, inode: entry.encodedInode, on: entry.workVolume)
                if isEncoded || isUnfinishedEncode(name: name, at: item, of: entry), (try? fm.removeItem(atPath: item)) != nil {
                    report.deleted.append(item)
                } else if (try? trasher.moveToTrash(path: item)) != nil {
                    report.trashed.append(item)
                }
            }
            removeEmptyFolder(folder)
        }
        if FileIdentity(path: folder) != nil { return false }
        removeEmptyFolder((folder as NSString).deletingLastPathComponent)
        // Gone, but only confirmed if what is above it is on the noted volume (not an empty mount point).
        var above = (folder as NSString).deletingLastPathComponent
        while FileIdentity(path: above) == nil, above != "/" { above = (above as NSString).deletingLastPathComponent }
        return ShrinkVolume.info(ofFolder: above)?.uuid == entry.workVolume
    }

    /// True for the partial file an encode stopped by a crash leaves behind, before its inode could be noted: only
    /// a plain file (no links) named exactly `encoded.<the video's extension>`, directly inside a work folder named
    /// `RoomyShrink-<UUID>`, for an entry whose encode never finished (no encoded inode, nothing renamed yet).
    /// Deleted rather than trashed, so a crash does not leave a large half-written video in the Trash.
    static func isUnfinishedEncode(name: String, at item: String, of entry: Entry) -> Bool {
        guard entry.encodedInode == nil, entry.aside == nil,
              name == "encoded." + (entry.video as NSString).pathExtension else { return false }
        let folderName = (entry.workFolder as NSString).lastPathComponent
        guard folderName.hasPrefix(ShrinkVideosService.temporaryPrefix),
              UUID(uuidString: String(folderName.dropFirst(ShrinkVideosService.temporaryPrefix.count))) != nil,
              let file = DirectoryReader.entry(atPath: item), file.kind == .file, file.linkCount == 1
        else { return false }
        return true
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
    /// It waits for lsof, so callers in a task run it on a dispatch queue (see `ShrinkVideosService.openElsewhere`).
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
        // The output is read only once the reader has finished; a reader still going counts as "may be open".
        if read.wait(timeout: .now() + 1) == .timedOut { return true }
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

/// Quitting while videos are being shrunk: asked once, answered once. A second request while one is pending neither
/// asks again nor replies twice, and the end-of-pass sweep sees that a quit is under way.
public final class ShrinkQuitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var replied = false

    public init() {}

    /// True for the request that should go ahead (ask, then stop); false while another one is pending.
    public func begin() -> Bool {
        lock.withLock {
            if pending { return false }
            pending = true
            replied = false
            return true
        }
    }

    /// The person chose to keep shrinking (or there was nothing to stop).
    public func cancel() {
        lock.withLock { pending = false }
    }

    public var isQuitting: Bool { lock.withLock { pending } }

    /// Runs `reply` the first time only.
    public func reply(_ reply: () -> Void) {
        let first = lock.withLock { () -> Bool in
            if replied { return false }
            replied = true
            return true
        }
        if first { reply() }
    }

    /// Waits for the task, or at most `seconds`; true when it finished in time. The task keeps running either way.
    public static func wait<T: Sendable>(for task: Task<T, Never>, atMost seconds: Double) async -> Bool {
        let once = OnceBox()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task {
                _ = await task.value
                if once.claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                if once.claim() { continuation.resume(returning: false) }
            }
        }
    }
}

private final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } }
}
