import AppKit
import Observation
import RoomyCore
import SwiftUI

/// The mounted drives the sidebar lists. The startup disk sits under Disks; every other drive (external and USB
/// drives, SD cards, network shares and disk images) under Drives. The volumes are read on a background queue, and
/// again when one mounts, unmounts or is renamed, so a share that does not answer never holds up the window.
@MainActor
@Observable
final class DriveListModel {
    /// The startup disk, once it has been read.
    private(set) var startup: MountedVolume?
    /// Every other drive, in the order the lister gives them.
    private(set) var others: [MountedVolume] = []
    private let lister: VolumeLister
    /// Counts the reads, so a read that finishes after a newer one is dropped.
    private var generation = 0

    init(lister: VolumeLister = AppEnvironment.volumeLister) {
        self.lister = lister
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    /// Reads the drives again off the main thread and shows them. Rows move with a spring unless Reduce Motion is on.
    func refresh() {
        generation += 1
        let current = generation
        let lister = lister
        Task {
            let volumes = await lister.list()
            guard current == generation else { return }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            withAnimation(Motion.spring.unless(reduceMotion)) {
                startup = volumes.first { $0.kind == .startup }
                others = volumes.filter { $0.kind != .startup }
            }
        }
    }

    /// Every drive the sidebar shows: the startup disk, then the others.
    var all: [MountedVolume] { (startup.map { [$0] } ?? []) + others }

    /// The name of the drive that holds `path`, such as "Backup" for `/Volumes/Backup/Photos`.
    func driveName(for path: String) -> String {
        let match = all
            .filter { path == $0.path || path.hasPrefix($0.path == "/" ? "/" : $0.path + "/") }
            .max { $0.path.count < $1.path.count }
        return match?.name ?? (path as NSString).lastPathComponent
    }
}

extension Location {
    /// The sidebar row for a drive: its icon by kind, its name, and how full it is.
    init(drive volume: MountedVolume) {
        self.init(path: volume.path, name: volume.name, symbol: Self.symbol(for: volume.kind),
                  total: volume.totalBytes, available: volume.freeBytes, isAnswering: volume.isResponding,
                  isReadOnly: Self.isFullByDesign(volume))
    }

    /// A read-only volume with (almost) no free space, such as a simulator runtime or an installer image: full by
    /// design, not a disk running out of room. The startup volume is mounted read-only too (the sealed system), but
    /// the space on it is the data volume's, so it keeps its bar, as does a read-only drive with room on it (an NTFS
    /// disk, a locked SD card), whose fullness still matters.
    static func isFullByDesign(_ volume: MountedVolume) -> Bool {
        volume.isReadOnly && volume.kind != .startup && volume.totalBytes > 0 && volume.freeBytes <= volume.totalBytes / 100
    }

    static func symbol(for kind: VolumeKind) -> String {
        switch kind {
        case .startup, .internalOther: return "internaldrive"
        case .external: return "externaldrive"
        case .removable: return "sdcard"
        case .network: return "network"
        case .diskImage: return "opticaldiscdrive"
        }
    }
}
