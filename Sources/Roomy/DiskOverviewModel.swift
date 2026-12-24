import AppKit
import Observation
import RoomyCore

/// The disk of the current scan: how its space splits up, and its local snapshots.
@MainActor
@Observable
final class DiskOverviewModel {
    enum SnapshotState: Equatable {
        case idle, loading, loaded, failed(String)
    }

    enum PurgeState: Equatable {
        case idle
        case running(before: Int64)
        case done(PurgeOutcome)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    private(set) var space: DiskSpace?
    private(set) var volumeName = ""
    private(set) var volumePath: String?
    /// The scan covers the whole disk, so what it did not find is really hidden.
    private(set) var isWholeDisk = false

    private(set) var snapshots: [LocalSnapshot] = []
    private(set) var snapshotState: SnapshotState = .idle
    private(set) var deleting: Set<String> = []
    /// Where "Free Purgeable Space" is: not started, asking macOS, or what it did.
    private(set) var purge: PurgeState = .idle
    /// What asks macOS to free purgeable space. Replaced by a fake in the flow test and the tour.
    var releaser: PurgeableSpaceReleaser = AppEnvironment.isFlowTest ? RehearsalReleaser() : TimeMachineThinner()
    var errorMessage: String?
    /// Space that became free after the last delete or thin, shown for a moment.
    private(set) var freedBytes: Int64?
    private var freedTask: Task<Void, Never>?

    /// "What's in System Data", opened from the hidden part of the bar.
    let systemData = SystemDataModel()
    var showSystemData = false

    /// The overview shows the startup disk. "What's in System Data" is offered only there: its pieces are folders of
    /// the startup disk, so on another disk they would explain nothing.
    var isStartupDisk: Bool {
        guard let volumePath else { return false }
        return volumePath == "/" || volumePath == "/System/Volumes/Data"
    }

    /// Opens "What's in System Data". The sheet measures the pieces itself, in its own task.
    func openSystemData() {
        guard space != nil, isStartupDisk else { return }
        showSystemData = true
    }

    /// Measures the pieces of System Data for the disk as it is now. Awaited from the sheet's task, which cancels it.
    func measureSystemData(tree: ScanTree?, fullDiskAccess: Bool) async {
        guard let space, isStartupDisk else {
            // The disk can't be read now, or is no longer the startup disk: don't leave old pieces showing.
            systemData.reset()
            showSystemData = false
            return
        }
        await systemData.measure(space: space, isWholeDisk: isWholeDisk,
                                 snapshotCount: snapshotState == .loaded ? snapshots.count : nil,
                                 tree: tree, fullDiskAccess: fullDiskAccess, home: AppEnvironment.home)
    }

    var snapshotMountPoint: String? { volumePath.map(DiskSpace.snapshotMountPoint(forVolume:)) }
    var timeMachineSnapshots: [LocalSnapshot] { snapshots.filter(\.isTimeMachine) }

    /// Reads the disk that holds `scanRoot` off the main thread, since a share that does not answer can hold the
    /// read for a long time. Snapshots are listed again only when the disk changes.
    func refresh(scanRoot: String, scanned: Int64) {
        generation += 1
        let current = generation
        Task {
            // Read with a time limit: a share that does not answer must not hold the read, or the window's refresh.
            let reading = await TimeLimit.run(seconds: 5, stuck: StuckReads.shared,
                                              volume: VolumeInfo.mountKey(forPath: scanRoot)) { () -> DiskReading in
                let volume = DiskSpace.volumePath(forPath: scanRoot)
                let url = URL(fileURLWithPath: volume ?? scanRoot)
                return DiskReading(
                    volume: volume,
                    isWholeDisk: DiskSpace.isWholeDisk(scanRoot: scanRoot, volumePath: volume),
                    space: DiskSpace.read(forPath: scanRoot, scanned: scanned),
                    volumeName: (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? url.lastPathComponent
                )
            }
            guard current == generation else { return }
            // No answer: the disk is shown as unknown rather than with the last numbers.
            let changed = reading?.volume != volumePath
            volumePath = reading?.volume
            isWholeDisk = reading?.isWholeDisk ?? false
            space = reading?.space
            volumeName = reading?.volumeName ?? (scanRoot as NSString).lastPathComponent
            if changed || snapshotState == .idle { loadSnapshots() }
        }
    }

    /// What one read of the disk found, gathered off the main thread.
    private struct DiskReading: Sendable {
        let volume: String?
        let isWholeDisk: Bool
        let space: DiskSpace?
        let volumeName: String
    }
    private var generation = 0

    func loadSnapshots() {
        guard let mount = snapshotMountPoint else { return }
        if snapshots.isEmpty { snapshotState = .loading }
        Task {
            do {
                let list = try await LocalSnapshots.list(mountPoint: mount)
                guard mount == snapshotMountPoint else { return }
                snapshots = list
                snapshotState = .loaded
            } catch {
                guard mount == snapshotMountPoint else { return }
                snapshots = []
                snapshotState = .failed(error.localizedDescription)
            }
        }
    }

    /// Deletes one Time Machine snapshot. The view asks first, because this cannot be undone.
    func delete(_ snapshot: LocalSnapshot, scanned: Int64) {
        guard snapshot.canDelete, !deleting.contains(snapshot.id), let path = volumePath else { return }
        deleting.insert(snapshot.id)
        errorMessage = nil
        let before = space?.available ?? 0
        Task {
            do {
                try await LocalSnapshots.delete(snapshot)
                snapshots.removeAll { $0.id == snapshot.id }
                finishChange(path: path, scanned: scanned, availableBefore: before)
            } catch {
                errorMessage = String(format: String(localized: "Could not delete the snapshot. %@"), error.localizedDescription)
            }
            deleting.remove(snapshot.id)
            loadSnapshots()
        }
    }

    /// Asks macOS to release purgeable space (see `TimeMachineThinner` for how and why), then shows free space
    /// before and after. The view asks first. The flow test and the screenshot tour use a fake releaser.
    func freePurgeable(scanned: Int64) {
        guard let mount = snapshotMountPoint, let path = volumePath, !purge.isRunning else { return }
        let before = space?.available ?? 0
        purge = .running(before: before)
        errorMessage = nil
        let freer = PurgeableSpaceFreer(releaser: releaser)
        Task {
            let outcome = await freer.run(volume: path, mountPoint: mount)
            guard path == volumePath else { return }
            space = DiskSpace.read(forPath: path, scanned: scanned) ?? space
            purge = .done(outcome)
            loadSnapshots()
        }
    }

    func dismissPurgeResult() {
        if case .done = purge { purge = .idle }
    }

    private func finishChange(path: String, scanned: Int64, availableBefore: Int64) {
        freedTask?.cancel()
        freedBytes = 0
        freedTask = Task {
            // APFS frees a snapshot's blocks in the background, so look a few times.
            for attempt in 0..<4 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                guard !Task.isCancelled, path == volumePath else { return }
                space = DiskSpace.read(forPath: path, scanned: scanned)
                freedBytes = max(freedBytes ?? 0, (space?.available ?? availableBefore) - availableBefore)
            }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            freedBytes = nil
        }
    }

    static let storageSettingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!

    func openStorageSettings() {
        NSWorkspace.shared.open(Self.storageSettingsURL)
    }
}

/// Pretends to free purgeable space, for the flow test and the screenshot tour: it adds what it "freed" to the free
/// space it reports and never asks macOS for anything.
final class RehearsalReleaser: PurgeableSpaceReleaser, @unchecked Sendable {
    private let lock = NSLock()
    private var freed: Int64 = 0
    let amount: Int64
    private(set) var requests = 0

    init(amount: Int64 = 1_800_000_000) {
        self.amount = amount
    }

    func space(volume: String) -> (available: Int64, purgeable: Int64)? {
        guard let real = DiskSpace.read(forPath: volume, scanned: 0) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return (real.available + freed, max(amount - freed, 0) + real.purgeable)
    }

    func release(mountPoint: String, bytes: Int64) async throws {
        lock.withLock {
            requests += 1
            freed = amount
        }
    }
}
