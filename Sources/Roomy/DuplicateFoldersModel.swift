import AppKit
import Observation
import RoomyCore

/// State for the Folders side of Duplicates: finding folders whose contents match, choosing which copy to keep, and
/// moving the others to the Trash after a review.
@MainActor
@Observable
final class DuplicateFoldersModel {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case cleaning
        case done
    }

    var phase: Phase = .idle
    private(set) var progress = DuplicateFolderProgress(stage: .listing)
    /// Groups in the order they were found, largest folders first.
    private(set) var groups: [DuplicateFolderGroup] = []
    var selection = DuplicateFolderSelection()
    var expanded: Set<String> = []
    private(set) var errorMessage: String?
    /// Whether the review of what goes to the Trash is open.
    var showReview = false

    private(set) var cleanTotal = 0
    private(set) var cleanedCount = 0
    private(set) var cleanedBytes: Int64 = 0
    private(set) var report: CleanupReport?
    /// Folders that went to the Trash in the clean that is running, so their rows can fold away.
    private(set) var collapsing: Set<String> = []

    /// Called with the folders that went to the Trash, so the main scan and the file duplicates can drop them.
    @ObservationIgnored var onRemoved: (([String]) -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Tells the results of a search from those of an earlier one that was replaced.
    @ObservationIgnored private var generation = 0
    /// What the last search looked in, so switching back and forth does not search again.
    @ObservationIgnored private var searched: (tree: ObjectIdentifier?, folder: String?)?

    var isBusy: Bool { phase == .scanning || phase == .cleaning }
    var selectedFolders: [DuplicateFolder] { selection.selectedFolders(in: groups) }
    var selectedBytes: Int64 { selection.selectedBytes(in: groups) }
    var wastedBytes: Int64 { groups.reduce(0) { $0 + $1.wastedBytes } }
    var cleanFraction: Double { cleanTotal == 0 ? 0 : Double(cleanedCount) / Double(cleanTotal) }
    /// What a clean would move now, with the copy each one matches. Whether each kept copy still exists is asked
    /// once per search, not on every redraw; the clean itself asks again.
    var removablePairs: [(copy: DuplicateFolder, original: DuplicateFolder)] {
        selection.removablePairs(in: groups, fileExists: cachedExists)
    }
    @ObservationIgnored private var existsCache: [String: Bool] = [:]

    private func cachedExists(_ path: String) -> Bool {
        if let known = existsCache[path] { return known }
        let found = FileNameBytes.exists(path)
        existsCache[path] = found
        return found
    }

    /// Searches the scan when there is one, otherwise scans `folder` first, unless the last search looked there.
    func searchIfNeeded(tree: ScanTree?, folder: String?) {
        guard !isBusy else { return }
        if let searched, phase != .idle, searched.tree == tree.map(ObjectIdentifier.init), searched.folder == folder { return }
        scan(tree: tree, folder: folder)
    }

    func scan(tree: ScanTree?, folder: String?) {
        guard phase != .cleaning else { return }
        task?.cancel()
        generation += 1
        groups = []
        selection = DuplicateFolderSelection()
        existsCache = [:]
        expanded = []
        report = nil
        errorMessage = nil
        collapsing = []
        progress = DuplicateFolderProgress(stage: tree == nil ? .listing : .comparing)
        guard tree != nil || folder != nil else {
            searched = nil
            phase = .idle
            return
        }
        searched = (tree.map(ObjectIdentifier.init), folder)
        phase = .scanning

        let finder = DuplicateFolderFinder(policy: AppEnvironment.policy)
        let current = generation
        task = Task {
            let report: @Sendable (DuplicateFolderProgress) -> Void = { step in
                Task { @MainActor in
                    guard self.generation == current, self.phase == .scanning else { return }
                    self.progress = step
                }
            }
            let found: @Sendable (DuplicateFolderGroup) -> Void = { group in
                Task { @MainActor in self.add(group, generation: current) }
            }
            do {
                let all: [DuplicateFolderGroup]
                if let tree {
                    all = try await finder.find(in: tree, progress: report, onGroup: found)
                } else {
                    all = try await finder.find(folder: folder ?? "", progress: report, onGroup: found)
                }
                guard !Task.isCancelled, self.generation == current else { return }
                // Groups usually arrived one by one already; this only adds any that did not yet.
                for group in all { self.add(group, generation: current) }
                self.phase = .ready
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self.generation == current else { return }
                self.errorMessage = error.localizedDescription
                self.phase = .ready
            }
        }
    }

    private func add(_ group: DuplicateFolderGroup, generation current: Int) {
        guard generation == current, phase == .scanning, !groups.contains(where: { $0.id == group.id }) else { return }
        groups.append(group)
        selection.adopt(group)
        // The first group starts open, so its folders are visible right away.
        if groups.count == 1 { expanded = [group.id] }
    }

    func cancelScan() {
        task?.cancel()
        task = nil
        generation += 1
        if phase == .scanning {
            phase = .idle
            searched = nil
        }
    }

    func toggleExpanded(_ group: DuplicateFolderGroup) {
        if expanded.contains(group.id) { expanded.remove(group.id) } else { expanded.insert(group.id) }
    }

    /// Moves the ticked folders to the Trash through the safety policy, after checking on disk that each one still
    /// holds the same files as the copy that is kept. Folders that changed are left alone and reported.
    func clean() {
        guard phase == .ready else { return }
        existsCache = [:]
        let pairs = selection.removablePairs(in: groups)
        guard !pairs.isEmpty else { return }
        showReview = false
        cleanTotal = pairs.count
        cleanedCount = 0
        cleanedBytes = 0
        collapsing = []
        phase = .cleaning

        Task.detached {
            var skipped: [CleanupResult] = []
            var paths: [String] = []
            var sizes: [String: Int64] = [:]
            for (copy, original) in pairs {
                if DuplicateFolderFinder.stillMatches(copy, original) {
                    paths.append(copy.path)
                    sizes[copy.path] = copy.bytes
                } else {
                    let reason = String(localized: "This folder or the copy that is kept changed since the search, so it was left alone.")
                    skipped.append(CleanupResult(path: copy.path, bytes: copy.bytes, trashedTo: nil, error: reason))
                }
            }
            for result in skipped {
                await MainActor.run { self.advance(result) }
            }
            var results = skipped
            var date = Date()
            if !paths.isEmpty {
                let service = AppEnvironment.cleanupService(.duplicates)
                let plan = service.plan(paths: paths, sizeOf: { sizes[$0] ?? 0 })
                let report = service.execute(plan) { result in
                    Task { @MainActor in self.advance(result) }
                }
                results = report.results + skipped
                date = report.date
            }
            // Let the last rows fold away before the groups do.
            try? await Task.sleep(for: .milliseconds(600))
            await self.finishClean(CleanupReport(date: date, results: results, tool: .duplicates))
        }
    }

    private func advance(_ result: CleanupResult) {
        cleanedCount += 1
        if result.succeeded {
            cleanedBytes += result.bytes
            collapsing.insert(result.path)
        }
    }

    private func finishClean(_ report: CleanupReport) async {
        self.report = report
        existsCache = [:]
        cleanedCount = cleanTotal
        cleanedBytes = report.freedBytes
        let removed = report.succeeded.map(\.path)
        // The cleaned groups fold away first, then the result appears.
        drop(Set(removed))
        collapsing = []
        onRemoved?(removed)
        if !removed.isEmpty { try? await Task.sleep(for: .milliseconds(450)) }
        phase = .done
    }

    /// Takes folders that are gone (or that hold a file that is gone) out of the groups.
    func drop(_ removed: Set<String>) {
        guard !removed.isEmpty else { return }
        groups = groups.compactMap { $0.removing(removed) }
        selection.remove(removed)
    }

    /// Takes out the folders that held files the file duplicates moved: they no longer match.
    func dropFolders(holding files: [String]) {
        guard !files.isEmpty else { return }
        let affected = groups.flatMap(\.folders).map(\.path).filter { folder in
            files.contains { $0.hasPrefix(folder + "/") }
        }
        drop(Set(affected))
    }

    /// Back to the list after a clean, with what is left.
    func showRemaining() {
        guard phase == .done else { return }
        phase = .ready
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}
