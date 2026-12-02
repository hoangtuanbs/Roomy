import AppKit
import Observation
import RoomyCore

/// State for the Uninstaller window: the installed apps, the leftovers of the chosen app, the leftovers of apps that
/// are gone, and moving what is ticked to the Trash.
@MainActor
@Observable
final class UninstallerModel {
    enum Phase: Equatable {
        case idle
        case loading
        case ready
        case removing
        case done
    }

    enum SortOrder: String, CaseIterable, Identifiable {
        case size = "Size"
        case name = "Name"
        case lastUsed = "Last Used"
        var id: String { rawValue }
        var label: String { NSLocalizedString(rawValue, comment: "") }
    }

    /// The tabs of the Uninstaller.
    enum Section: String, CaseIterable, Identifiable {
        case apps = "Apps"
        case loginItems = "Login Items"
        case installers = "Installers"
        case updates = "Updates"
        var id: String { rawValue }
        var label: String { NSLocalizedString(rawValue, comment: "") }
        var symbol: String {
            switch self {
            case .apps: return "square.grid.2x2"
            case .loginItems: return "power"
            case .installers: return "shippingbox"
            case .updates: return "arrow.triangle.2.circlepath"
            }
        }
    }

    /// What the detail panel shows.
    enum Focus: Equatable {
        case app(String)
        case orphans
    }

    var phase: Phase = .idle
    /// Apps that can be listed: everything but the apps that come with macOS.
    private(set) var apps: [InstalledApp] = []
    /// Every bundle found, Apple's too, so their files never count as leftovers.
    @ObservationIgnored private var allApps: [InstalledApp] = []
    /// The apps of macOS in /System/Applications: never listed, but their files are theirs.
    @ObservationIgnored private var ownerApps: [InstalledApp] = []
    private(set) var measured: Set<String> = []
    var searchText = ""
    var sort: SortOrder = .size
    var focus: Focus?
    var section: Section = .apps

    private(set) var leftovers: [Leftover] = []
    private(set) var isFindingLeftovers = false
    /// The chosen app's translations for languages you do not use.
    private(set) var languages: LanguageFinding?
    var ticked: Set<String> = []

    private(set) var orphans: [OrphanGroup] = []
    private(set) var isFindingOrphans = false
    private(set) var orphansLoaded = false
    var orphanTicked: Set<String> = []

    private(set) var runningPaths: Set<String> = []
    private(set) var errorMessage: String?

    private(set) var cleanTotal = 0
    private(set) var cleanedCount = 0
    private(set) var cleanedBytes: Int64 = 0
    private(set) var report: CleanupReport?
    /// The app that is being removed, for the flying icon and the result.
    private(set) var removingApp: InstalledApp?
    /// Set when the app bundle itself could not be moved.
    private(set) var appFailure: String?

    @ObservationIgnored var onRemoved: (([String]) -> Void)?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    /// Watches the app folders, so an app removed or added elsewhere (dragged to the Trash in Finder, installed)
    /// shows in the list without pressing Refresh.
    @ObservationIgnored private var watchers: [DispatchSourceFileSystemObject] = []
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var hasListed = false
    @ObservationIgnored let uninstaller = AppUninstaller(homePath: AppEnvironment.home, appFolders: AppEnvironment.appFolders)
    @ObservationIgnored let languageFinder = LanguageFinder(checker: AppEnvironment.signatureChecker, policy: AppEnvironment.policy)

    var isBusy: Bool { phase == .loading || phase == .removing }

    /// Every app found in the app folders, Apple's too.
    var installedApps: [InstalledApp] { allApps }

    var selectedApp: InstalledApp? {
        guard case .app(let path) = focus else { return nil }
        return apps.first { $0.path == path }
    }

    /// The apps that match the search, in the chosen order.
    var visibleApps: [InstalledApp] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let filtered = query.isEmpty ? apps : apps.filter {
            $0.name.localizedCaseInsensitiveContains(query) || ($0.bundleID?.localizedCaseInsensitiveContains(query) ?? false)
        }
        switch sort {
        case .size:
            return filtered.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : Self.byName($0, $1) }
        case .name:
            return filtered.sorted(by: Self.byName)
        case .lastUsed:
            // Longest unused first, so apps you forgot about come to the top. Unknown dates go last.
            return filtered.sorted { a, b in
                switch (a.lastUsed, b.lastUsed) {
                case let (x?, y?): return x != y ? x < y : Self.byName(a, b)
                case (nil, nil): return Self.byName(a, b)
                case (_?, nil): return true
                case (nil, _?): return false
                }
            }
        }
    }

    nonisolated private static func byName(_ a: InstalledApp, _ b: InstalledApp) -> Bool {
        a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    var totalAppBytes: Int64 { apps.reduce(0) { $0 + $1.bytes } }
    var leftoverBytes: Int64 { leftovers.reduce(0) { $0 + $1.bytes } }

    /// Unused language folders that can be removed: only those of apps that are not signed.
    var removableLanguages: [ReceiptFile] { languages.map { $0.canRemove ? $0.folders : [] } ?? [] }

    /// What Uninstall would move to the Trash, with sizes. Language folders inside a ticked app count with the app.
    var tickedBytes: Int64 {
        guard let app = selectedApp else { return 0 }
        if ticked.contains(app.path) { return app.bytes + leftovers.filter { ticked.contains($0.path) }.reduce(0) { $0 + $1.bytes } }
        return leftovers.filter { ticked.contains($0.path) }.reduce(0) { $0 + $1.bytes }
            + removableLanguages.filter { ticked.contains($0.path) }.reduce(0) { $0 + $1.bytes }
    }

    var tickedCount: Int {
        guard let app = selectedApp else { return 0 }
        let rest = leftovers.filter { ticked.contains($0.path) }.count
        if ticked.contains(app.path) { return 1 + rest }
        return rest + removableLanguages.filter { ticked.contains($0.path) }.count
    }

    var orphanBytes: Int64 { orphans.reduce(0) { $0 + $1.bytes } }
    var orphanTickedItems: [Leftover] { orphans.flatMap(\.items).filter { orphanTicked.contains($0.path) } }
    var orphanTickedBytes: Int64 { orphanTickedItems.reduce(0) { $0 + $1.bytes } }

    var cleanFraction: Double { cleanTotal == 0 ? 0 : Double(cleanedCount) / Double(cleanTotal) }

    func blockReason(for app: InstalledApp) -> String? {
        uninstaller.blockReason(for: app, runningPaths: runningPaths)
    }

    // MARK: Loading

    /// Lists the apps, then measures them one by one so their sizes fill in.
    func load() {
        guard phase != .removing else { return }
        loadTask?.cancel()
        detailTask?.cancel()
        phase = .loading
        errorMessage = nil
        report = nil
        focus = nil
        leftovers = []
        orphans = []
        orphansLoaded = false
        orphanTicked = []
        refreshRunning()

        let uninstaller = uninstaller
        loadTask = Task {
            let (list, owners) = await Task.detached { (uninstaller.listApps(), uninstaller.listOwnerApps()) }.value
            guard !Task.isCancelled else { return }
            self.allApps = list
            self.ownerApps = owners
            self.apps = list.filter { !$0.isApple && !$0.path.hasPrefix("/System/") }
            self.measured = []
            self.hasListed = true
            self.phase = .ready
            self.startWatching()
            self.choosePending()
            await self.measureApps()
        }
    }

    // MARK: Keeping the list current

    private func startWatching() {
        guard activeObserver == nil, !AppEnvironment.isScreenTour else { return }
        for folder in uninstaller.appFolders {
            let fd = open(folder, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scheduleSync() } }
            source.setCancelHandler { close(fd) }
            source.resume()
            watchers.append(source)
        }
        // Apps in folders inside the app folders (such as Utilities) are not watched; coming back to RoomyDisk
        // after removing one in Finder looks again.
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleSync() }
        }
    }

    /// Looks at the app folders again shortly, once a burst of changes has settled.
    func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.syncApps()
        }
    }

    /// Drops apps that are no longer on the Mac and adds new ones, keeping the choice, sizes and ticks of the rest.
    func syncApps() async {
        guard hasListed, phase == .ready || phase == .done else { return }
        let uninstaller = uninstaller
        let list = await Task.detached { uninstaller.listApps() }.value
        guard phase == .ready || phase == .done else { return }
        let gone = Set(allApps.map(\.path).filter { !FileManager.default.fileExists(atPath: $0) })
        let known = Set(allApps.map(\.path))
        let added = list.filter { !known.contains($0.path) && !gone.contains($0.path) }
        guard !gone.isEmpty || !added.isEmpty else { return }

        apps.removeAll { gone.contains($0.path) }
        allApps.removeAll { gone.contains($0.path) }
        measured.subtract(gone)
        ticked.subtract(gone)
        if case .app(let path) = focus, gone.contains(path) { closeDetail() }
        allApps += added
        let newApps = added.filter { !$0.isApple && !$0.path.hasPrefix("/System/") }
        apps += newApps
        if !gone.isEmpty {
            // Files of a removed app now count as leftovers of a removed app.
            orphansLoaded = false
            if focus == .orphans { showOrphans() }
            onRemoved?(Array(gone))
        }
        for app in newApps {
            let path = app.path
            Task { [weak self] in
                let bytes = await Self.size(of: path)
                guard let self else { return }
                if let i = self.apps.firstIndex(where: { $0.path == path }) { self.apps[i].bytes = bytes }
                if let i = self.allApps.firstIndex(where: { $0.path == path }) { self.allApps[i].bytes = bytes }
                self.measured.insert(path)
            }
        }
    }

    private func measureApps() async {
        let paths = apps.map(\.path)
        await withTaskGroup(of: (String, Int64).self) { group in
            for path in paths {
                group.addTask { (path, await Self.size(of: path)) }
            }
            for await (path, bytes) in group {
                if Task.isCancelled { break }
                if let i = apps.firstIndex(where: { $0.path == path }) { apps[i].bytes = bytes }
                if let i = allApps.firstIndex(where: { $0.path == path }) { allApps[i].bytes = bytes }
                measured.insert(path)
            }
        }
    }

    nonisolated private static func size(of path: String) async -> Int64 {
        DiskUsage.allocatedSize(atPath: path)
    }

    nonisolated private static func standardize(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Reads which apps are open. When the chosen app was open and has quit, its items are ticked again.
    func refreshRunning() {
        let wasBlocked = selectedApp.map { blockReason(for: $0) != nil } ?? false
        runningPaths = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL.map { Self.standardize($0.path) } })
        if wasBlocked, let app = selectedApp, blockReason(for: app) == nil, ticked.isEmpty {
            ticked = Set([app.path] + leftovers.filter { !$0.needsReview }.map(\.path))
        }
    }

    // MARK: Choosing

    /// Shows an app in the detail panel and looks for its leftovers.
    func select(_ app: InstalledApp) {
        guard phase == .ready else { return }
        if focus == .app(app.path) { return }
        detailTask?.cancel()
        focus = .app(app.path)
        isFindingOrphans = false
        leftovers = []
        languages = nil
        refreshRunning()
        ticked = blockReason(for: app) == nil ? [app.path] : []
        isFindingLeftovers = true

        let uninstaller = uninstaller
        let installed = allApps
        detailTask = Task {
            let found = await Task.detached {
                await AppUninstaller.measure(uninstaller.leftovers(for: app, installed: installed))
            }.value
            guard !Task.isCancelled, self.focus == .app(app.path) else { return }
            self.leftovers = found
            // Items matched only through a dotted child id may belong to another app, so they start unticked.
            if self.blockReason(for: app) == nil { self.ticked.formUnion(found.filter { !$0.needsReview }.map(\.path)) }
            self.isFindingLeftovers = false
            // Unused languages are measured last; they are only ever offered unticked.
            let finder = self.languageFinder
            let languages = await Task.detached { finder.find(app: app).map(LanguageFinder.measure) }.value
            guard !Task.isCancelled, self.focus == .app(app.path) else { return }
            self.languages = languages
        }
    }

    /// The app the Finder service asked for, chosen once the list is read.
    @ObservationIgnored private var pendingPath: String?

    /// Chooses the app at `path` once the apps are listed.
    func choose(path: String) {
        pendingPath = Self.standardize(path)
        section = .apps
        if phase == .ready { choosePending() }
    }

    private func choosePending() {
        guard let path = pendingPath, phase == .ready else { return }
        pendingPath = nil
        if apps.first(where: { $0.path == path }) == nil, let app = AppUninstaller.readApp(at: path) {
            // An app outside the app folders: listed so it can be chosen. Apps of macOS stay out, as in the list.
            guard !app.isApple, !app.path.hasPrefix("/System/") else { return }
            apps.append(app)
            allApps.append(app)
            Task { [weak self] in
                let bytes = await Self.size(of: path)
                guard let self else { return }
                if let i = self.apps.firstIndex(where: { $0.path == path }) { self.apps[i].bytes = bytes }
                self.measured.insert(path)
            }
        }
        if let app = apps.first(where: { $0.path == path }) {
            focus = nil
            select(app)
        }
    }

    /// Shows the leftovers of apps that are gone. Only items named exactly by an app known to be gone start ticked.
    func showOrphans() {
        guard phase == .ready else { return }
        detailTask?.cancel()
        isFindingLeftovers = false
        focus = .orphans
        guard !orphansLoaded else { return }
        isFindingOrphans = true
        refreshRunning()
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let uninstaller = uninstaller
        let installed = allApps + ownerApps
        let extraRemoved = removedByReceipts
        detailTask = Task {
            let groups = await Task.detached { () -> [OrphanGroup] in
                let removed = uninstaller.removedApps() + extraRemoved
                let found = uninstaller.orphans(installed: installed, knownIDs: running, removed: removed,
                                                isRegistered: { Self.isRegistered($0) })
                let measured = await AppUninstaller.measure(found.flatMap(\.items))
                let byPath = Dictionary(measured.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
                return found.map { group in
                    OrphanGroup(bundleID: group.bundleID, appName: group.appName,
                                items: group.items.compactMap { byPath[$0.path] }.sorted { $0.bytes > $1.bytes })
                }
                // Surest first, then largest.
                .sorted { a, b in
                    if a.confidence != b.confidence { return a.confidence > b.confidence }
                    return a.bytes != b.bytes ? a.bytes > b.bytes : a.bundleID < b.bundleID
                }
            }.value
            guard !Task.isCancelled else { return }
            self.orphans = groups
            // Only items named exactly by an app that is gone start ticked.
            self.orphanTicked = Set(groups.flatMap(\.items).filter { $0.confidence == .high }.map(\.path))
            self.orphansLoaded = true
            self.isFindingOrphans = false
        }
    }

    /// Apps whose installer receipt remains though the app is gone, from the Installers tab.
    @ObservationIgnored var removedByReceipts: [RemovedApp] = []

    /// True when Launch Services knows an app with this identifier that is still on the Mac (not in the Trash).
    nonisolated static func isRegistered(_ bundleID: String) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        let path = url.path
        return !path.contains("/.Trash/") && FileManager.default.fileExists(atPath: path)
    }

    func closeDetail() {
        detailTask?.cancel()
        isFindingLeftovers = false
        isFindingOrphans = false
        focus = nil
    }

    func toggle(_ path: String) {
        if ticked.contains(path) { ticked.remove(path) } else { ticked.insert(path) }
    }

    func setAll(_ items: [Leftover], ticked on: Bool) {
        if on { ticked.formUnion(items.map(\.path)) } else { ticked.subtract(items.map(\.path)) }
    }

    func toggleOrphan(_ path: String) {
        if orphanTicked.contains(path) { orphanTicked.remove(path) } else { orphanTicked.insert(path) }
    }

    func setAllOrphans(_ group: OrphanGroup, ticked on: Bool) {
        if on { orphanTicked.formUnion(group.items.map(\.path)) } else { orphanTicked.subtract(group.items.map(\.path)) }
    }

    /// Asks the chosen app to quit, the same as choosing Quit in it.
    func quit(_ app: InstalledApp) {
        for running in NSWorkspace.shared.runningApplications where running.bundleURL.map({ Self.standardize($0.path) }) == app.path {
            running.terminate()
        }
    }

    // MARK: Removing

    /// Moves the ticked bundle and leftovers of the chosen app to the Trash.
    func uninstall() {
        guard phase == .ready, let app = selectedApp else { return }
        refreshRunning()
        if ticked.contains(app.path), let reason = blockReason(for: app) {
            errorMessage = reason
            return
        }
        var sizes: [String: Int64] = [app.path: app.bytes]
        for item in leftovers { sizes[item.path] = item.bytes }
        for folder in removableLanguages { sizes[folder.path] = folder.bytes }
        let languagePaths = ticked.contains(app.path) ? [] : removableLanguages.map(\.path).filter { ticked.contains($0) }
        // Leftovers first, so the app is still there if something goes wrong on the way.
        let paths = leftovers.map(\.path).filter { ticked.contains($0) } + languagePaths
            + (ticked.contains(app.path) ? [app.path] : [])
        start(paths: paths, sizes: sizes, app: app)
    }

    /// Moves the ticked leftovers of removed apps to the Trash.
    func removeOrphans() {
        guard phase == .ready else { return }
        let items = orphanTickedItems
        start(paths: items.map(\.path), sizes: Dictionary(items.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a }), app: nil)
    }

    /// Moves files found by another tab (such as an installer's leftovers) to the Trash, with the same progress
    /// ring and result as an uninstall.
    func removeFiles(_ paths: [String], sizes: [String: Int64]) {
        guard phase == .ready else { return }
        start(paths: paths, sizes: sizes, app: nil)
    }

    private func start(paths: [String], sizes: [String: Int64], app: InstalledApp?) {
        guard !paths.isEmpty else { return }
        errorMessage = nil
        appFailure = nil
        removingApp = app
        cleanTotal = paths.count
        cleanedCount = 0
        cleanedBytes = 0
        phase = .removing

        Task.detached {
            let service = AppEnvironment.cleanupService(.uninstaller)
            // Leftovers go first and the app last. Items that need an administrator go to Finder together after
            // the rest, so a cancelled password prompt can leave a protected leftover behind a removed app; it then
            // shows among the leftovers of removed apps.
            let appPath = app?.path
            let rest = paths.filter { $0 != appPath }
            // One run, so whatever needs an administrator goes to Finder together and the password is asked once.
            var items = service.plan(paths: rest, sizeOf: { sizes[$0] ?? 0 })
            if let appPath, paths.contains(appPath) {
                items += service.plan(paths: [appPath], sizeOf: { sizes[$0] ?? 0 })
            }
            let report = service.execute(items) { result in
                Task { @MainActor in self.advance(result) }
            }
            // Let the icon land in the Trash and the ring finish before the result appears.
            try? await Task.sleep(for: .milliseconds(700))
            await self.finish(report)
        }
    }

    private func advance(_ result: CleanupResult) {
        cleanedCount += 1
        if result.succeeded { cleanedBytes += result.bytes }
    }

    private func finish(_ report: CleanupReport) {
        self.report = report
        cleanedCount = cleanTotal
        cleanedBytes = report.freedBytes
        let removed = Set(report.succeeded.map(\.path))

        if let app = removingApp, let failure = report.failed.first(where: { $0.path == app.path }) {
            let error = failure.error ?? String(localized: "unknown error")
            // Retrying helps when the password prompt was cancelled, not when Finder may not be asked at all.
            appFailure = error.contains(FinderTrasher.automationDenied)
                ? String(format: String(localized: "%@ could not be moved to the Trash: %@"), app.name, error)
                : String(format: String(localized: "%@ could not be moved to the Trash: %@ Press Uninstall again to retry, and allow RoomyDisk to use Finder and enter your password when macOS asks."), app.name, error)
        }
        apps.removeAll { removed.contains($0.path) }
        allApps.removeAll { removed.contains($0.path) }
        leftovers.removeAll { removed.contains($0.path) }
        if var found = languages {
            found.folders.removeAll { removed.contains($0.path) }
            languages = found.folders.isEmpty ? nil : found
        }
        ticked.subtract(removed)
        orphans = orphans.compactMap { group in
            let left = group.items.filter { !removed.contains($0.path) }
            return left.isEmpty ? nil : OrphanGroup(bundleID: group.bundleID, appName: group.appName, items: left)
        }
        orphanTicked.subtract(removed)
        if let app = removingApp, removed.contains(app.path) {
            focus = nil
            // The app is gone, so its leftovers left behind now count as leftovers of a removed app.
            orphansLoaded = false
        }
        onRemoved?(Array(removed))
        phase = .done
    }

    /// Back to the list after removing.
    func showList() {
        guard phase == .done else { return }
        removingApp = nil
        phase = .ready
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openTrash() {
        NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash"))
    }
}
