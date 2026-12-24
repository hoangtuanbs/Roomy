import Foundation
import RoomyCore
import WidgetKit

/// Keeps the desktop widget in step with the startup disk while RoomyDisk runs. Every clean, an emptied Trash, an Auto
/// Clean run or space freed by another app changes the free space, so instead of hooking each one, it reads the free
/// space every half minute and asks the widget for a fresh reading when it moved by half a gigabyte or more, at most
/// once every ten minutes: reloads asked for while the app is in the background count against the widget's daily
/// budget, and a long download would otherwise use it up and leave the widget stale for the rest of the day.
@MainActor
enum WidgetRefresher {
    /// The widget's kind, as RoomyWidget declares it.
    static let kind = "FreeSpace"
    static let interval: TimeInterval = 30
    static let minimumReloadGap: TimeInterval = 10 * 60

    private static var ticker: Task<Void, Never>?
    private static var lastFree: Int64?
    private static var lastReload: Date?

    static func start() {
        guard ticker == nil, !AppEnvironment.isScreenTour, !AppEnvironment.isFlowTest else { return }
        ticker = Task { @MainActor in
            while !Task.isCancelled {
                await check()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// Reloads the widget when the startup disk's free space moved enough since the last reload.
    /// The free space is read off the main thread: macOS may take a moment to work out the purgeable part.
    static func check() async {
        let reading = await Task.detached(priority: .utility) {
            DiskSpace.read(forPath: "/", scanned: 0)?.availableForImportantUsage
        }.value
        guard let free = reading, FreeSpaceGlance.shouldRefresh(lastShown: lastFree, now: free) else { return }
        if lastFree == nil {
            lastFree = free
            return
        }
        if let lastReload, Date().timeIntervalSince(lastReload) < minimumReloadGap { return }
        reload()
        lastFree = free
    }

    /// Asks the widget for a fresh reading now, such as at the end of the background check.
    static func reload() {
        guard !AppEnvironment.isScreenTour, !AppEnvironment.isFlowTest else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
        lastReload = Date()
    }
}
