import AppKit
import Observation
import RoomyCore
import SwiftUI

/// A disk listed in the menu bar popover.
struct MenuBarDisk: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let name: String
    let isStartup: Bool
    let space: DiskSpace
}

/// The disks the menu bar popover shows. Reads them every minute while the app runs.
@MainActor
@Observable
final class MenuBarDiskModel {
    private(set) var disks: [MenuBarDisk] = []
    private var loop: Task<Void, Never>?

    init() {
        start()
    }

    private func start() {
        loop = Task {
            while !Task.isCancelled {
                self.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Reads the disks again, so a share that does not answer cannot stall the menu bar. Bars move with a spring
    /// unless Reduce Motion is on.
    func refresh() {
        Task {
            let fresh = await Self.readDisks()
            withAnimation(Motion.spring.unless(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) { disks = fresh }
            if let startup = fresh.first(where: \.isStartup) {
                await LowSpaceNotifier.checkStartupDisk(free: startup.space.availableForImportantUsage)
            }
        }
    }

    /// The startup disk first, then the drives mounted under /Volumes that answer. Reads them through the same lister
    /// as the sidebar, so the flow test sees the made-up drives and a share that does not answer is left out.
    nonisolated static func readDisks() async -> [MenuBarDisk] {
        let volumes = await AppEnvironment.volumeLister.list()
        return volumes
            .filter { $0.isResponding && ($0.kind == .startup || $0.path.hasPrefix("/Volumes/")) }
            .map { volume in
                MenuBarDisk(path: volume.path, name: volume.name, isStartup: volume.kind == .startup,
                            space: DiskSpace(total: volume.totalBytes, available: volume.freeBytes,
                                             availableForImportantUsage: volume.freeBytes, scanned: 0))
            }
    }
}
