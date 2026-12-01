import Foundation
#if canImport(Darwin)
import Darwin
import DiskArbitration
#endif

/// What kind of drive a mounted volume is.
public enum VolumeKind: String, Sendable, Equatable, CaseIterable {
    /// The disk macOS starts from (`/`).
    case startup
    /// An internal disk other than the startup disk.
    case internalOther
    /// An external disk, such as a USB or Thunderbolt drive, that is not removable media.
    case external
    /// Removable media, such as a USB stick or an SD card.
    case removable
    /// A network share (SMB, AFP, NFS, WebDAV).
    case network
    /// A mounted disk image (a `.dmg`).
    case diskImage
}

/// A mounted volume, as the drive list shows it.
public struct MountedVolume: Sendable, Equatable, Identifiable {
    public var id: String { path }
    /// The mount point, such as `/` or `/Volumes/Backup`.
    public let path: String
    /// The name macOS gives the volume. Falls back to the folder name when macOS does not say.
    public let name: String
    public let kind: VolumeKind
    /// The file system type as the kernel names it: `apfs`, `hfs`, `exfat`, `msdos`, `smbfs`, `afpfs`, `nfs`, `webdav`.
    public let fileSystem: String
    public let totalBytes: Int64
    /// Space available to the user, counting what macOS can free on its own when it is asked (what Finder shows).
    /// Falls back to plain free space when that is not known.
    public let freeBytes: Int64
    public let isReadOnly: Bool
    public let isEjectable: Bool
    /// False when the volume did not answer in time (typically a network share that is offline). Its name falls
    /// back to the folder name and its numbers are the last ones the kernel knows.
    public let isResponding: Bool
    /// True when the folder can be opened and scanned now. Same as `isResponding`: a volume that does not answer
    /// cannot be read, so the UI should offer it as unavailable.
    public var isBrowsable: Bool { isResponding }

    public init(path: String, name: String, kind: VolumeKind, fileSystem: String, totalBytes: Int64, freeBytes: Int64,
                isReadOnly: Bool, isEjectable: Bool, isResponding: Bool) {
        self.path = path
        self.name = name
        self.kind = kind
        self.fileSystem = fileSystem
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.isReadOnly = isReadOnly
        self.isEjectable = isEjectable
        self.isResponding = isResponding
    }
}

/// One mounted file system as the kernel reports it, without contacting the volume.
public struct MountRecord: Sendable, Equatable {
    public var path: String
    /// What is mounted, such as `/dev/disk3s1` or `//user@server/share`.
    public var device: String
    public var fileSystem: String
    /// False for network shares (the kernel does not set `MNT_LOCAL` for them).
    public var isLocal: Bool
    public var isReadOnly: Bool
    public var totalBytes: Int64
    public var freeBytes: Int64
    /// True for a mounted disk image, as DiskArbitration reports it.
    public var isDiskImage: Bool

    public init(path: String, device: String = "", fileSystem: String = "apfs", isLocal: Bool = true,
                isReadOnly: Bool = false, totalBytes: Int64 = 0, freeBytes: Int64 = 0, isDiskImage: Bool = false) {
        self.path = path
        self.device = device
        self.fileSystem = fileSystem
        self.isLocal = isLocal
        self.isReadOnly = isReadOnly
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.isDiskImage = isDiskImage
    }
}

/// What macOS says about one mounted volume's drive. Reading it can block on a stalled network share.
public struct VolumeProperties: Sendable, Equatable {
    public var name: String?
    public var isInternal: Bool?
    public var isRemovable: Bool?
    public var isEjectable: Bool?
    /// Free space including what macOS can free on its own (`volumeAvailableCapacityForImportantUsage`).
    public var freeBytesForImportantUsage: Int64?

    public init(name: String? = nil, isInternal: Bool? = nil, isRemovable: Bool? = nil, isEjectable: Bool? = nil,
                freeBytesForImportantUsage: Int64? = nil) {
        self.name = name
        self.isInternal = isInternal
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.freeBytesForImportantUsage = freeBytesForImportantUsage
    }
}

/// Where `VolumeLister` gets its facts. The system version reads the real mount table; tests pass a fake.
public protocol VolumeSource: Sendable {
    /// Every mounted file system. Must not contact the volumes themselves, so it returns quickly even when a
    /// network share is offline.
    func mounts() -> [MountRecord]

    /// The name and drive properties of the volume mounted at `path`. May block on a stalled network share.
    func properties(ofVolumeAt path: String) -> VolumeProperties?
}

/// Lists the mounted drives. Volumes that are part of macOS itself (`/System/Volumes/*`), hidden mount points and
/// device or automount file systems are left out.
public struct VolumeLister: Sendable {
    /// How long a network volume may take to answer before it is shown as not responding.
    public var responseTimeout: TimeInterval
    public var source: any VolumeSource
    /// Reads that passed their deadline, per volume. A volume with one still running is not asked again until it returns.
    public var stuckReads: StuckReads

    public init(source: any VolumeSource = SystemVolumeSource(), responseTimeout: TimeInterval = 3,
                stuckReads: StuckReads = .shared) {
        self.source = source
        self.responseTimeout = responseTimeout
        self.stuckReads = stuckReads
    }

    /// The volumes, startup disk first. Runs the blocking work on a background queue.
    public func list() async -> [MountedVolume] {
        let lister = self
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: lister.listNow())
            }
        }
    }

    /// The blocking version of `list()`. Don't call it on the main thread: a network share that does not answer
    /// holds the call for up to `responseTimeout` per share.
    public func listNow() -> [MountedVolume] {
        let volumes = source.mounts().filter(Self.isShown).map { record -> MountedVolume in
            let properties: VolumeProperties?
            let responding: Bool
            if record.isLocal {
                properties = source.properties(ofVolumeAt: record.path)
                responding = true
            } else {
                // A read from a share that is offline can take minutes, so it gets a deadline of its own.
                let source = self.source, path = record.path
                let read = TimeLimit.run(seconds: responseTimeout, stuck: stuckReads, volume: record.path) {
                    Reading(properties: source.properties(ofVolumeAt: path))
                }
                properties = read?.properties
                responding = read != nil
            }
            return MountedVolume(
                path: record.path,
                name: properties?.name ?? Self.fallbackName(for: record.path),
                kind: Self.kind(of: record, properties: properties),
                fileSystem: record.fileSystem,
                totalBytes: record.totalBytes,
                freeBytes: properties?.freeBytesForImportantUsage ?? record.freeBytes,
                isReadOnly: record.isReadOnly,
                isEjectable: properties?.isEjectable ?? false,
                isResponding: responding
            )
        }
        return volumes.sorted { a, b in
            if (a.kind == .startup) != (b.kind == .startup) { return a.kind == .startup }
            return a.path.localizedStandardCompare(b.path) == .orderedAscending
        }
    }

    /// The kind of a volume. Network mounts are known from the mount record alone, so they are not read first.
    static func kind(of record: MountRecord, properties: VolumeProperties?) -> VolumeKind {
        if record.path == "/" { return .startup }
        if !record.isLocal { return .network }
        if record.isDiskImage { return .diskImage }
        if properties?.isRemovable == true { return .removable }
        if properties?.isInternal == false { return .external }
        return .internalOther
    }

    /// Whether a mounted file system belongs in the drive list.
    static func isShown(_ record: MountRecord) -> Bool {
        if ["devfs", "autofs", "map"].contains(record.fileSystem) { return false }
        if record.path.hasPrefix("/System/Volumes/") { return false }
        // Hidden mount points, such as those under a dot folder.
        return !record.path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    static func fallbackName(for path: String) -> String {
        if path == "/" { return String(localized: "Startup disk") }
        return (path as NSString).lastPathComponent
    }

    /// Wraps the properties so that nil from `TimeLimit.run` means "did not answer" and not "no properties".
    private struct Reading: Sendable {
        let properties: VolumeProperties?
    }
}

/// Reads the real mount table and each volume's drive properties.
public struct SystemVolumeSource: VolumeSource {
    public init() {}

    public func mounts() -> [MountRecord] {
        #if canImport(Darwin)
        var table: UnsafeMutablePointer<statfs>?
        // MNT_NOWAIT: answer from what the kernel already knows, without asking any volume.
        let count = getmntinfo(&table, MNT_NOWAIT)
        guard count > 0, let table else { return [] }
        return (0..<Int(count)).map { i in
            let info = table[i]
            let path = Self.string(info.f_mntonname)
            let device = Self.string(info.f_mntfromname)
            let flags = UInt32(info.f_flags)
            let block = Int64(info.f_bsize)
            return MountRecord(
                path: path,
                device: device,
                fileSystem: Self.string(info.f_fstypename),
                isLocal: flags & UInt32(MNT_LOCAL) != 0,
                isReadOnly: flags & UInt32(MNT_RDONLY) != 0,
                totalBytes: Int64(info.f_blocks) * block,
                freeBytes: Int64(info.f_bavail) * block,
                isDiskImage: Self.isDiskImage(device: device)
            )
        }
        #else
        return []
        #endif
    }

    public func properties(ofVolumeAt path: String) -> VolumeProperties? {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsInternalKey, .volumeIsRemovableKey,
                                         .volumeIsEjectableKey, .volumeAvailableCapacityForImportantUsageKey,
                                         .volumeAvailableCapacityKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys) else { return nil }
        let important = values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init)
        return VolumeProperties(name: values.volumeName, isInternal: values.volumeIsInternal,
                                isRemovable: values.volumeIsRemovable, isEjectable: values.volumeIsEjectable,
                                freeBytesForImportantUsage: important)
    }

    #if canImport(Darwin)
    private static func string<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// True when DiskArbitration describes the device as a disk image. False for anything else, or when it is unknown.
    static func isDiskImage(device: String) -> Bool {
        guard device.hasPrefix("/dev/"), let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, String(device.dropFirst(5))),
              let description = DADiskCopyDescription(disk) as? [String: Any]
        else { return false }
        return description[kDADiskDescriptionDeviceModelKey as String] as? String == "Disk Image"
    }
    #endif
}

/// Asks the kernel about a path's volume.
public enum VolumeInfo {
    /// The mount point of the volume that holds `path`, found in the mount table. The table is read without contacting
    /// any volume, so this is safe to call for a share that does not answer. Used as the key for stuck reads.
    public static func mountKey(forPath path: String) -> String {
        #if canImport(Darwin)
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&table, MNT_NOWAIT)
        guard count > 0, let table else { return "/" }
        var best = "/"
        for i in 0..<Int(count) {
            let mount = withUnsafeBytes(of: table[i].f_mntonname) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            let inside = path == mount || path.hasPrefix(mount == "/" ? "/" : mount + "/")
            if inside && mount.count > best.count { best = mount }
        }
        return best
        #else
        return "/"
        #endif
    }

    /// True when the volume holding `path` is local (`MNT_LOCAL`). False for network shares, and when the answer
    /// is not known. Can block on a stalled share, so callers that cannot wait should use `TimeLimit`.
    public static func isLocal(path: String) -> Bool {
        #if canImport(Darwin)
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        return UInt32(info.f_flags) & UInt32(MNT_LOCAL) != 0
        #else
        return false
        #endif
    }
}
