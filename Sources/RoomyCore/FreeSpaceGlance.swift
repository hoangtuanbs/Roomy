import Foundation

/// How a disk's free space reads at a glance: what the desktop widget shows for each drive.
public struct FreeSpaceGlance: Sendable, Equatable, Codable, Identifiable {
    /// How worried to be about a drive's free space.
    public enum Level: String, Sendable, Equatable, Codable, CaseIterable {
        case plenty, low, critical
    }

    public var id: String { path }
    public let path: String
    public let name: String
    public let isStartup: Bool
    public let totalBytes: Int64
    /// What Finder calls available: free now, plus what macOS frees on its own when an app needs room.
    public let freeBytes: Int64

    public init(path: String, name: String, isStartup: Bool, totalBytes: Int64, freeBytes: Int64) {
        self.path = path
        self.name = name
        self.isStartup = isStartup
        self.totalBytes = max(0, totalBytes)
        self.freeBytes = min(max(0, freeBytes), self.totalBytes)
    }

    public var usedBytes: Int64 { totalBytes - freeBytes }

    /// The used part of the disk, 0 to 1. An empty or unknown disk counts as unused.
    public var usedFraction: Double {
        totalBytes > 0 ? Double(usedBytes) / Double(totalBytes) : 0
    }

    public var level: Level { Self.level(free: freeBytes, total: totalBytes) }

    /// A disk of 200 GB or more is low below 25 GB free and critical below 10 GB, what macOS needs for updates and
    /// swap whatever the disk's size. A smaller drive (a USB stick) is judged by its share: low below 10%, critical
    /// below 5%, so 3 GB free on a 16 GB stick is not called critical.
    public static func level(free: Int64, total: Int64) -> Level {
        guard total > 0 else { return .plenty }
        let gb: Int64 = 1_000_000_000
        if total >= 200 * gb {
            if free < 10 * gb { return .critical }
            return free < 25 * gb ? .low : .plenty
        }
        let share = Double(free) / Double(total)
        if share < 0.05 { return .critical }
        return share < 0.10 ? .low : .plenty
    }

    /// The drives the widget shows: the startup disk first, then up to `limit - 1` other local drives that answer,
    /// largest first. Network shares and disk images are left out: they come and go, and a share can be slow to read.
    public static func pick(from volumes: [MountedVolume], limit: Int) -> [FreeSpaceGlance] {
        guard limit > 0 else { return [] }
        let shown = volumes.filter { volume in
            volume.isResponding && volume.totalBytes > 0 && volume.kind != .network && volume.kind != .diskImage
        }
        let startup = shown.filter { $0.kind == .startup }
        let others = shown.filter { $0.kind != .startup }.sorted { a, b in
            a.totalBytes != b.totalBytes ? a.totalBytes > b.totalBytes : a.path < b.path
        }
        return (startup + others).prefix(limit).map { volume in
            FreeSpaceGlance(path: volume.path, name: volume.name, isStartup: volume.kind == .startup,
                            totalBytes: volume.totalBytes, freeBytes: volume.freeBytes)
        }
    }

    /// How far free space must move before the app asks the widget for a fresh reading.
    public static let refreshStep: Int64 = 500_000_000

    /// True when the widget should read again: the first reading, or free space moved by `refreshStep` or more
    /// either way since the one the widget last showed.
    public static func shouldRefresh(lastShown: Int64?, now: Int64) -> Bool {
        guard let lastShown else { return true }
        return abs(now - lastShown) >= refreshStep
    }

    /// Sample drives, for the widget gallery and previews.
    public static let samples: [FreeSpaceGlance] = [
        FreeSpaceGlance(path: "/", name: "Macintosh HD", isStartup: true,
                        totalBytes: 994_662_584_320, freeBytes: 312_400_000_000),
        FreeSpaceGlance(path: "/Volumes/Backup", name: "Backup", isStartup: false,
                        totalBytes: 2_000_000_000_000, freeBytes: 140_000_000_000),
        FreeSpaceGlance(path: "/Volumes/Photos", name: "Photos", isStartup: false,
                        totalBytes: 1_000_000_000_000, freeBytes: 18_000_000_000),
    ]
}
