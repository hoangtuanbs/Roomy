import Foundation
import RoomyCore
import WidgetKit

/// Keeps the desktop widget in step with the startup disk while RoomyDisk runs. Every clean, an emptied Trash, an Auto
/// Clean run or space freed by another app changes the free space, so instead of hooking each one, it reads the free
/// space every half minute and asks the widget for a fresh reading when it moved by half a gigabyte or more.
@MainActor
enum WidgetRefresher {
    /// The widget's kind, as RoomyWidget declares it.
    static let kind = "FreeSpace"
    static let interval: TimeInterval = 30

    private static var ticker: Task<Void, Never>?
    private static var lastFree: Int64?

    static func start() {
        guard ticker == nil, !AppEnvironment.isScreenTour, !AppEnvironment.isFlowTest else { return }
        ticker = Task { @MainActor in
            while !Task.isCancelled {
                check()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// Reloads the widget when the startup disk's free space moved enough since the last reload.
    static func check() {
        guard let free = DiskSpace.read(forPath: "/", scanned: 0)?.availableForImportantUsage else { return }
        if FreeSpaceGlance.shouldRefresh(lastShown: lastFree, now: free) {
            if lastFree != nil { reload() }
            lastFree = free
        }
    }

    /// Asks the widget for a fresh reading now, such as at the end of the background check.
    static func reload() {
        guard !AppEnvironment.isScreenTour, !AppEnvironment.isFlowTest else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
}
