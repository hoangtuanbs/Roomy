import AppKit
import Observation
import RoomyCore
import SwiftUI

enum ContentTab: String, CaseIterable, Identifiable {
    case folders = "Folders"
    case files = "Biggest Files"
    var id: Self { self }
    var label: String { NSLocalizedString(rawValue, comment: "") }
}

enum MapStyle: String, CaseIterable, Identifiable {
    case treemap = "Treemap"
    case rings = "Rings"
    var id: Self { self }
    var label: String { NSLocalizedString(rawValue, comment: "") }

    var symbol: String { self == .treemap ? "square.grid.2x2" : "circle.circle" }
}

enum ScanState {
    case idle
    case scanning(ScanProgress)
    case ready
    case failed(String)

    var isScanning: Bool {
        if case .scanning = self { return true }
        return false
    }

    /// Which kind of state this is, without the progress, so a view can animate between them.
    var phase: Int {
        switch self {
        case .idle: return 0
        case .scanning: return 1
        case .ready: return 2
        case .failed: return 3
        }
    }
}

enum AgeFilter: String, CaseIterable, Identifiable {
    case any = "Any age"
    case month = "Older than 30 days"
    case halfYear = "Older than 6 months"
    case year = "Older than 1 year"
    var id: Self { self }
    var label: String { NSLocalizedString(rawValue, comment: "") }

    var cutoff: Date? {
        let day: TimeInterval = 86_400
        switch self {
        case .any: return nil
        case .month: return Date().addingTimeInterval(-30 * day)
        case .halfYear: return Date().addingTimeInterval(-182 * day)
        case .year: return Date().addingTimeInterval(-365 * day)
        }
    }
}

struct Location: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let name: String
    let symbol: String
    var total: Int64? = nil
    var available: Int64? = nil
    /// False for a drive that did not answer in time; the sidebar shows it dimmed and does not open it.
    var isAnswering = true
    /// True for a read-only drive with no room on it, such as a simulator runtime or an installer image. It is full
    /// by design, so the sidebar shows its size without the red "almost full" bar.
    var isReadOnly = false
}

/// An item waiting for the user to confirm that it goes to the Trash. It holds the path and the words the user was
/// shown, not a place in the scan, so a scan that changes while the question is up can never send another item.
struct TrashRequest: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let message: String
}

@MainActor
@Observable
final class AppModel {
    /// The mounted drives, read off the main thread; the sidebar's Disks and Drives sections show them.
    let drives = DriveListModel()
    var folders: [Location] = []
    var selectedPath: String?

    var state: ScanState = .idle
    private(set) var tree: ScanTree?
    private(set) var treeVersion = 0
    private var scanTask: Task<Void, Never>?

    var currentFolder: ScanTree.Index = ScanTree.root
    /// The item chosen in a list, the treemap or the rings. Space shows it in Quick Look.
    var selection: ScanTree.Index? {
        didSet {
            guard selection != oldValue else { return }
            mapOverride = nil
            updateQuickLook()
        }
    }
    /// The file whose info the user closed with Show Map. The map stays until the selection changes.
    private(set) var mapOverride: ScanTree.Index?
    /// The selected file whose info the right panel shows, or nil while the map shows.
    var infoNode: ScanTree.Index? {
        _ = treeVersion
        guard let tree, let selection, selection != mapOverride else { return nil }
        let flags = tree.flags(selection)
        return FileInfoPanel.showsInfo(kind: tree.kind(selection), removed: flags.contains(.removed)) ? selection : nil
    }
    /// True while the last move went to an enclosing folder, so the map zooms out instead of in.
    private(set) var zoomingOut = false
    var mapStyle: MapStyle = MapStyle(rawValue: AppEnvironment.defaults.string(forKey: "mapStyle") ?? "") ?? .treemap {
        didSet {
            AppEnvironment.defaults.set(mapStyle.rawValue, forKey: "mapStyle")
            // Picking a map brings the map back over the file info.
            if mapStyle != oldValue { mapOverride = selection }
        }
    }
    var tab: ContentTab = .folders
    var searchText = ""
    /// Find in scan: the toolbar search of the whole scan. See ScanSearchView.swift.
    let find = ScanSearchModel()
    var hovered: ScanTree.Index?
    var categoryFilter: FileCategory?
    var ageFilter: AgeFilter = .any
    private(set) var biggestFiles: [ScanTree.Index] = []

    /// The tray: items collected for cleaning, by dragging, the context menu or the tick boxes.
    var basket: Set<ScanTree.Index> = []
    /// A short note shown in the tray, such as why an item could not be added.
    var trayNotice: String?
    private var trayNoticeTask: Task<Void, Never>?
    var showReview = false
    var lastReport: CleanupReport?
    var isCleaning = false
    /// The item waiting for the user to confirm that it goes to the Trash.
    var trashRequest: TrashRequest?

    var compressTargets: [ScanTree.Index] = []
    var showCompress = false
    var isCompressing = false
    var compressStatus: String?
    /// The items a running compression works through, fixed when it starts.
    private(set) var compressQueue: [ScanTree.Index] = []
    var compressResults: [CompressionResult]?
    private var compressTask: Task<Void, Never>?

    let smartClean = SmartCleanModel()
    let shrinkVideos = ShrinkVideosModel()
    let diskOverview = DiskOverviewModel()
    var showSmartClean = false
    let duplicates = DuplicatesModel()
    var showDuplicates = false
    let uninstaller = UninstallerModel()
    var showUninstaller = false
    /// The Uninstaller's Login Items tab.
    let loginItems = LoginItemsModel()
    /// The Uninstaller's Installers tab.
    let receipts = ReceiptsModel()
    /// The Uninstaller's Updates tab.
    let appUpdates = AppUpdatesModel()
    let spaceHunters = SpaceHuntersModel()
    var showSpaceHunters = false
    let cloudSpace = CloudSpaceModel()
    var showCloudSpace = false
    let cloudBackup = CloudBackupModel()
    var showCloudBackup = false
    /// Folders kept under a size limit, and the plan for each.
    let folderLimits = FolderLimitsModel()
    var showFolderLimits = false
    let autoClean = AutoCleanModel()
    var showAutoClean = false
    let developerSpace = DeveloperSpaceModel()
    var showDeveloperSpace = false
    /// What each disk reports about its own health, shown in Disk Health and as dots in the menu bar.
    let diskHealth = DiskHealthModel()
    var showDiskHealth = false
    /// What RoomyDisk freed over time, from the cleanup history.
    let history = HistoryModel()
    var showHistory = false
    /// Space Changes: what grew and shrank in the scanned folder since about a week ago.
    let spaceChanges = SpaceChangesModel()
    var showSpaceChanges = false
    /// Usage History: the daily disk usage of every volume, as charts.
    let usageHistory = UsageHistoryModel()
    var showUsageHistory = false
    /// What Is This? for the chosen item.
    let explain = ExplainModel()
    var showExplain = false
    /// The background junk check behind the menu bar's Quick Clean.
    let autoCheck = AutoCheckModel()

    /// When the shown results were scanned. Older than now when they came from the cache.
    private(set) var scannedAt: Date?
    /// True while a fresh scan runs behind results that are already shown.
    private(set) var isRefreshing = false
    private(set) var refreshProgress: ScanProgress?
    private(set) var refreshError: String?
    /// Paths removed while a fresh scan ran; they are dropped from its result too.
    private var removedDuringRefresh: [String] = []
    /// The folder being scanned again on its own.
    private(set) var rescanningNode: ScanTree.Index?
    private var subtreeTask: Task<Void, Never>?
    let scanCache = AppEnvironment.scanCache
    private var keyMonitor: Any?

    var hasFullDiskAccess = FullDiskAccess.isGranted()
    /// The welcome sheet's pages and which of them it shows; see `presentOnboardingAtLaunch`.
    let onboarding = OnboardingModel()
    var showOnboarding = false
    /// The "What's new" sheet: the version's notes it shows, and whether it is open; see `presentWhatsNewAtLaunch`.
    var whatsNewEntry: ReleaseNotes.Entry?
    var showWhatsNew = false
    /// True while the screen tour shows the welcome as a preview; closing it then saves no setting.
    var welcomeIsPreview = false
    /// Notes due after the welcome closes, so the two sheets never open together.
    private var whatsNewWaitingForWelcome: ReleaseNotes.Entry?
    /// The version the app last started at, so "What's new" opens once after an update.
    static let lastSeenVersionKey = "lastSeenVersion"
    /// The launch sheets (welcome and What's new) are left out in the flow test and in the developer options that
    /// take a folder or save screenshots, so they never change the saved settings.
    static var presentsLaunchSheets: Bool {
        let developerOptions = ["--scan", "--tour", "--snapshot", "--background-check"]
        return !AppEnvironment.isFlowTest && !developerOptions.contains { CommandLine.arguments.contains($0) }
    }

    let policy = AppEnvironment.policy
    let home = AppEnvironment.home

    init() {
        MainWindow.model = self
        refreshLocations()
        smartClean.onRemoved = { [weak self] paths in self?.applyRemoved(paths) }
        duplicates.onRemoved = { [weak self] paths in self?.applyRemoved(paths) }
        uninstaller.onRemoved = { [weak self] paths in
            self?.applyRemoved(paths)
            self?.receipts.removed(paths)
        }
        receipts.onFound = { [weak self] apps in self?.uninstaller.removedByReceipts = apps }
        loginItems.onRemoved = { [weak self] paths in self?.applyRemoved(paths) }
        spaceHunters.onRemoved = { [weak self] paths in self?.applyRemoved(paths) }
        spaceHunters.onShowAccessHelp = { [weak self] in self?.showAccessHelpFromHunters() }
        autoCheck.onRemoved = { [weak self] paths in self?.applyRemoved(paths) }
        shrinkVideos.onShrunk = { [weak self] result in
            self?.applyShrunkVideo(result)
            self?.spaceHunters.applyShrunkVideo(result)
        }
        if Self.presentsLaunchSheets {
            migrateEarlierInstall()
            presentOnboardingAtLaunch()
            presentWhatsNewAtLaunch()
        }

        // The background check (`--background-check`) runs its own check and never shows this window's state.
        if AppEnvironment.isBackgroundCheck { return }
        installKeyMonitor()
        QuickLook.shared.onMove = { [weak self] delta in self?.moveSelection(by: delta) }

        // `RoomyDisk --scan <folder>` starts scanning that folder right away.
        let args = CommandLine.arguments
        if AppEnvironment.isFlowTest {
            // `--flow-test <sandbox>` drives the app's flows itself, starting from an empty window.
            FlowTest.start(model: self)
            return
        }
        if let i = args.firstIndex(of: "--scan"), i + 1 < args.count {
            showOnboarding = false
            scan(path: (args[i + 1] as NSString).expandingTildeInPath, useCache: false)
        } else if let last = AppEnvironment.defaults.string(forKey: "lastScanPath"),
                  FileManager.default.fileExists(atPath: scanCache.filePath(forRoot: last)) {
            // Show the last scan at once from the cache while a fresh one runs.
            scan(path: last)
        }
        // Developer option for the README screenshot: `--snapshot <file.png>` (with --scan) waits for the
        // scan, ticks the two largest items, saves the window as a PNG and quits. Nothing is moved or changed.
        // `--snapshot-about <file.png>` does the same for the About panel.
        if let i = args.firstIndex(of: "--snapshot-about"), i + 1 < args.count {
            let output = (args[i + 1] as NSString).expandingTildeInPath
            Task {
                try? await Task.sleep(for: .seconds(1))
                About.show()
                try? await Task.sleep(for: .seconds(1))
                if let panel = NSApplication.shared.windows.first(where: { $0.isVisible && $0 is NSPanel }) {
                    Self.saveSnapshot(of: panel, to: output)
                }
                NSApplication.shared.terminate(nil)
            }
        }
        // `--snapshot-donate <file.png>` does the same for the Donate window.
        if let i = args.firstIndex(of: "--snapshot-donate"), i + 1 < args.count {
            let output = (args[i + 1] as NSString).expandingTildeInPath
            Task {
                try? await Task.sleep(for: .seconds(1))
                let window = NSWindow(contentViewController: NSHostingController(rootView: DonateView()))
                window.title = String(localized: "Donate")
                window.makeKeyAndOrderFront(nil)
                try? await Task.sleep(for: .seconds(1))
                Self.saveSnapshot(of: window, to: output)
                NSApplication.shared.terminate(nil)
            }
        }
        if let i = args.firstIndex(of: "--tour"), i + 1 < args.count {
            AppEnvironment.keepCheckRunsAtFullSpeed()
            ScreenTour.run(model: self, into: (args[i + 1] as NSString).expandingTildeInPath)
        } else if !args.contains("--snapshot") {
            // The tour runs its own check; snapshots don't need one.
            autoCheck.start()
            startAutoClean()
            UsageMonitor.shared.start()
            WidgetRefresher.start()
        }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let output = (args[i + 1] as NSString).expandingTildeInPath
            Task { [weak self] in
                while let self, self.state.isScanning || self.isRefreshing { try? await Task.sleep(for: .milliseconds(200)) }
                guard let self, let tree = self.tree else { return }
                NSApplication.shared.appearance = NSAppearance(named: .aqua)
                for node in tree.children(ScanTree.root).prefix(2) { self.toggleBasket(node) }
                try? await Task.sleep(for: .seconds(2))
                if let window = NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView != nil }) {
                    Self.saveSnapshot(of: window, to: output)
                }
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private static func saveSnapshot(of window: NSWindow, to path: String) {
        let rep: NSBitmapImageRep
        // CGWindowListCreateImage is hidden from Swift in newer SDKs but still works for the app's own window,
        // and unlike cacheDisplay it includes the sidebar and toolbar materials.
        typealias CreateImage = @convention(c) (CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption) -> Unmanaged<CGImage>?
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
           let image = unsafeBitCast(symbol, to: CreateImage.self)(
               .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]
           )?.takeRetainedValue() {
            rep = NSBitmapImageRep(cgImage: image)
        } else {
            guard let frameView = window.contentView?.superview,
                  let cached = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.cacheDisplay(in: frameView.bounds, to: cached)
            rep = cached
        }
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func refreshLocations() {
        // The drives are read in the background: a share that does not answer must not hold up the main thread.
        drives.refresh()
        let fm = FileManager.default
        let standard: [(String, String)] = [
            ("Desktop", "menubar.dock.rectangle"), ("Documents", "doc"), ("Downloads", "arrow.down.circle"),
            ("Pictures", "photo"), ("Movies", "film"), ("Developer", "hammer"), ("Development", "hammer"),
        ]
        var list = [Location(path: home, name: (home as NSString).lastPathComponent, symbol: "house")]
        for (name, symbol) in standard where fm.fileExists(atPath: home + "/" + name) {
            list.append(Location(path: home + "/" + name, name: name, symbol: symbol))
        }
        for path in pinnedPaths where !list.contains(where: { $0.path == path }) {
            list.append(Location(path: path, name: (path as NSString).lastPathComponent, symbol: "folder"))
        }
        folders = list
    }

    private var pinnedPaths: [String] {
        get { AppEnvironment.defaults.stringArray(forKey: "pinnedFolders") ?? [] }
        set { AppEnvironment.defaults.set(newValue, forKey: "pinnedFolders") }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Scan")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pin(url.path)
        scan(path: url.path)
    }

    func pin(_ path: String) {
        var pins = pinnedPaths
        if !pins.contains(path) {
            pins.append(path)
            pinnedPaths = pins
            refreshLocations()
        }
    }

    func unpin(_ path: String) {
        pinnedPaths = pinnedPaths.filter { $0 != path }
        refreshLocations()
    }

    func isPinned(_ path: String) -> Bool { pinnedPaths.contains(path) }

    /// Shows `path`: its cached scan at once when there is one, while a fresh scan runs.
    func scan(path: String, useCache: Bool = true) {
        scanTask?.cancel()
        subtreeTask?.cancel()
        rescanningNode = nil
        selectedPath = path
        state = .scanning(ScanProgress())
        tree = nil
        basket = []
        biggestFiles = []
        currentFolder = ScanTree.root
        selection = nil
        hovered = nil
        trashRequest = nil
        lastReport = nil
        scannedAt = nil
        isRefreshing = false
        refreshProgress = nil
        refreshError = nil
        removedDuringRefresh = []
        lastRefresh = nil
        AppEnvironment.defaults.set(path, forKey: "lastScanPath")

        let cache = scanCache
        scanTask = Task { [weak self] in
            if useCache {
                let cached = await Task.detached(priority: .userInitiated) { () -> (tree: ScanTree, date: Date)? in
                    cache.load(root: path).map { (tree: ScanTree(snapshot: $0), date: $0.scannedAt) }
                }.value
                guard let self, !Task.isCancelled, self.selectedPath == path else { return }
                if let cached {
                    self.install(cached.tree, scannedAt: cached.date, keepPlace: false)
                    self.isRefreshing = true
                }
            }
            await self?.refresh(path: path)
        }
    }

    /// How the shown results were last brought up to date.
    enum RefreshKind: Equatable {
        /// Only the folders FSEvents says changed were read again.
        case quick(QuickRescanReport)
        /// Everything was scanned; the reason a quick rescan could not be used, if one was tried.
        case full(String?)
    }
    private(set) var lastRefresh: RefreshKind?

    /// Brings the shown results of `path` up to date: a quick rescan of what changed since they were made when the
    /// FSEvents history allows it, otherwise a full scan.
    private func refresh(path: String) async {
        // A tree that did not answer in full is not patched: the full scan replaces it.
        if let shown = tree, shown.isComplete, shown.rootPath == DiskScanner.standardize(path) {
            if await quickRescan(shown) { return }
        }
        guard !Task.isCancelled, selectedPath == path else { return }
        await runScan(path: path)
    }

    /// Patches a copy of `shown` off the main thread and shows it. False when a full scan is needed instead.
    private func quickRescan(_ shown: ScanTree) async -> Bool {
        let snapshot = shown.snapshot(scannedAt: scannedAt ?? Date())
        let outcome = await Task.detached(priority: .userInitiated) { () -> (tree: ScanTree, result: QuickRescanResult)? in
            let copy = ScanTree(snapshot: snapshot)
            guard let result = try? await QuickRescan.run(copy) else { return nil }
            return (copy, result)
        }.value
        guard !Task.isCancelled, tree === shown, let outcome else { return false }
        switch outcome.result {
        case .needsFullScan(let reason):
            print("roomy: full scan of \(shown.rootPath): \(reason)")
            lastRefresh = .full(reason)
            return false
        case .patched(let report):
            print("roomy: quick rescan of \(shown.rootPath): \(report.listedFolders) folders listed, \(report.scannedFolders) scanned")
            for removed in removedDuringRefresh {
                if let node = outcome.tree.index(ofPath: removed) { outcome.tree.detach(node) }
            }
            let date = Date()
            install(outcome.tree, scannedAt: date, keepPlace: true)
            recordHistory(of: outcome.tree, at: date)
            lastRefresh = .quick(report)
            saveCache()
            return true
        }
    }

    /// Scans `path` and shows the result. When results are shown already, they stay until the new ones are in.
    private func runScan(path: String) async {
        do {
            let result = try await DiskScanner().scan(root: path) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.selectedPath == path else { return }
                    if self.isRefreshing {
                        self.refreshProgress = progress
                    } else if self.state.isScanning {
                        self.state = .scanning(progress)
                    }
                }
            }
            guard !Task.isCancelled, selectedPath == path else { return }
            for removed in removedDuringRefresh {
                if let node = result.index(ofPath: removed) { result.detach(node) }
            }
            let date = Date()
            let keep = isRefreshing
            install(result, scannedAt: date, keepPlace: keep)
            recordHistory(of: result, at: date)
            switch lastRefresh {
            case .full?: break
            default: lastRefresh = .full(nil)
            }
            saveCache()
        } catch is CancellationError {
        } catch {
            guard selectedPath == path else { return }
            if isRefreshing {
                refreshError = error.localizedDescription
                isRefreshing = false
                refreshProgress = nil
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// Shows a new tree. With `keepPlace`, the open folder, the selection and the tray carry over by path.
    private func install(_ new: ScanTree, scannedAt date: Date, keepPlace: Bool) {
        subtreeTask?.cancel()
        find.stopSearch()
        rescanningNode = nil
        var folderPath: String?
        var selectionPath: String?
        var trayPaths: [String] = []
        var compressPaths: [String] = []
        var queuePaths: [String] = []
        if let old = tree {
            // The compress sheet can stay open while a refresh lands: its items carry over by path even without
            // keepPlace, so it never shows (or counts) another item of the new tree.
            compressPaths = compressTargets.filter(old.contains).map { old.path(of: $0) }
            queuePaths = compressQueue.filter(old.contains).map { old.path(of: $0) }
        }
        if keepPlace, let old = tree {
            folderPath = old.path(of: currentFolder)
            selectionPath = selection.map { old.path(of: $0) }
            trayPaths = basket.map { old.path(of: $0) }
        }
        tree = new
        biggestFiles = new.largestFiles(limit: 500)
        currentFolder = folderPath.flatMap { new.index(ofPath: $0) } ?? ScanTree.root
        selection = selectionPath.flatMap { new.index(ofPath: $0) }
        basket = Set(trayPaths.compactMap { new.index(ofPath: $0) })
        compressTargets = compressPaths.compactMap { new.index(ofPath: $0) }
        compressQueue = queuePaths.compactMap { new.index(ofPath: $0) }
        if showCompress, compressTargets.isEmpty, !isCompressing, compressResults == nil { showCompress = false }
        hovered = nil
        scannedAt = date
        isRefreshing = false
        refreshProgress = nil
        refreshError = nil
        removedDuringRefresh = []
        treeVersion += 1
        state = .ready
    }

    /// Adds the folder sizes of a finished scan to the size history, built and saved off the main thread. A partial
    /// scan (a drive or folder that did not answer) is not recorded, since its sizes are short.
    private func recordHistory(of scanned: ScanTree, at date: Date) {
        guard scanned.isComplete else { return }
        let snapshot = scanned.snapshot(scannedAt: date)
        let store = AppEnvironment.scanHistory
        Task.detached(priority: .utility) {
            let record = FolderSizes(tree: ScanTree(snapshot: snapshot), date: date,
                                     alwaysInclude: GrowthAlertSettings.watchedPaths)
            _ = await GrowthAlertChecker.record(record, in: store)
        }
    }

    /// Saves the shown tree for next time, off the main thread. A partial tree is not saved: the cache keeps the last
    /// complete one, since a restored scan cannot tell folders that did not answer from empty ones.
    private func saveCache() {
        guard let tree, tree.isComplete, let scannedAt else { return }
        let snapshot = tree.snapshot(scannedAt: scannedAt)
        let cache = scanCache
        Task.detached(priority: .utility) { try? cache.save(snapshot) }
    }

    /// Notes paths that were moved to the Trash, so a fresh scan that is running leaves them out.
    private func noteRemoved(_ paths: [String]) {
        if isRefreshing { removedDuringRefresh.append(contentsOf: paths) }
        saveCache()
    }

    var canRescanSubtree: Bool {
        guard case .ready = state else { return false }
        return !isRefreshing && rescanningNode == nil
    }

    /// Scans one folder again and puts the result in place of what the tree had for it.
    func rescanSubtree(_ node: ScanTree.Index) {
        guard let tree, canRescanSubtree, tree.kind(node).isContainer else { return }
        if node == ScanTree.root {
            rescan()
            return
        }
        let path = tree.path(of: node)
        let families = tree.cloneFamilies(carriedOutside: node)
        rescanningNode = node
        subtreeTask = Task { [weak self] in
            let fresh = try? await DiskScanner().scan(root: path, cloneFamilies: families)
            guard let self, !Task.isCancelled else { return }
            self.rescanningNode = nil
            // Skip it if a new scan replaced the tree meanwhile, or the folder went to the Trash.
            guard let fresh, let current = self.tree, current === tree, !current.flags(node).contains(.removed) else { return }
            find.stopSearch()
            current.replaceSubtree(node, with: fresh)
            self.basket = self.basket.filter { !current.flags($0).contains(.removed) }
            if let selection = self.selection, current.flags(selection).contains(.removed) { self.selection = nil }
            if current.flags(self.currentFolder).contains(.removed) { self.currentFolder = node }
            self.biggestFiles = current.largestFiles(limit: 500)
            self.treeVersion += 1
            self.saveCache()
        }
    }

    /// What the current scan found, minus what was removed since.
    var scannedBytes: Int64 { tree?.size(ScanTree.root) ?? 0 }

    /// Reads the space of the scanned disk again, for the disk overview.
    func refreshDiskOverview() {
        guard let tree else { return }
        diskOverview.refresh(scanRoot: tree.rootPath, scanned: tree.size(ScanTree.root))
    }

    func cancelScan() {
        if isRefreshing {
            // Keep the results that are shown.
            scanTask?.cancel()
            scanTask = nil
            isRefreshing = false
            refreshProgress = nil
            return
        }
        scanTask?.cancel()
        scanTask = nil
        state = .idle
        selectedPath = nil
    }

    /// Scans the shown folder again. The current results stay on screen until the new ones are in.
    func rescan() {
        guard let path = tree?.rootPath ?? selectedPath else { return }
        guard tree != nil, case .ready = state else {
            scan(path: path, useCache: false)
            return
        }
        guard !isRefreshing else { return }
        scanTask?.cancel()
        subtreeTask?.cancel()
        rescanningNode = nil
        isRefreshing = true
        refreshError = nil
        removedDuringRefresh = []
        lastRefresh = nil
        scanTask = Task { [weak self] in await self?.refresh(path: path) }
    }

    func open(_ node: ScanTree.Index) {
        guard let tree, tree.kind(node) == .directory else { return }
        zoomingOut = false
        currentFolder = node
        hovered = nil
    }

    func goUp() {
        guard let tree, let parent = tree.parent(currentFolder) else { return }
        zoomingOut = true
        currentFolder = parent
        hovered = nil
    }

    /// Shows `node`, from the path bar.
    func go(to node: ScanTree.Index) {
        guard let tree, node != currentFolder else { return }
        zoomingOut = tree.isAncestor(node, of: currentFolder)
        currentFolder = node
        hovered = nil
    }

    /// Opens a folder, or opens a file in its app. Double-click and Return do this.
    func activate(_ node: ScanTree.Index) {
        guard let tree else { return }
        if tree.kind(node) == .directory { open(node) } else { openItem(node) }
    }

    var breadcrumb: [ScanTree.Index] {
        tree?.lineage(of: currentFolder) ?? []
    }

    var visibleChildren: [ScanTree.Index] {
        _ = treeVersion
        guard let tree else { return [] }
        let kids = tree.children(currentFolder)
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return kids }
        return kids.filter { tree.name($0).localizedCaseInsensitiveContains(query) }
    }

    var filteredBiggestFiles: [ScanTree.Index] {
        _ = treeVersion
        guard let tree else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let cutoff = ageFilter.cutoff
        return biggestFiles.filter { node in
            if tree.flags(node).contains(.removed) { return false }
            if let categoryFilter, category(of: node) != categoryFilter { return false }
            if let cutoff, tree.modifiedDate(node) > cutoff { return false }
            if !query.isEmpty, !tree.name(node).localizedCaseInsensitiveContains(query) { return false }
            return true
        }
    }

    func category(of node: ScanTree.Index) -> FileCategory {
        guard let tree else { return .other }
        return FileCategory.classify(name: tree.name(node), kind: tree.kind(node))
    }

    func path(of node: ScanTree.Index) -> String {
        tree?.path(of: node) ?? ""
    }

    func verdict(for node: ScanTree.Index) -> SafetyVerdict {
        guard let tree else { return .blocked(String(localized: "No scan")) }
        let flags = tree.flags(node)
        if flags.contains(.otherVolume) { return .blocked(String(localized: "This is another disk.")) }
        if flags.contains(.removed) { return .blocked(String(localized: "Already moved to the Trash.")) }
        if flags.contains(.dataless) {
            return .blocked(String(localized: "It is stored only in the cloud, so removing it frees no space on this Mac."))
        }
        return policy.verdict(for: tree.path(of: node))
    }

    func reveal(_ node: ScanTree.Index) {
        NSWorkspace.shared.activateFileViewerSelecting([FileNameBytes.fileURL(path(of: node))])
    }

    func openItem(_ node: ScanTree.Index) {
        NSWorkspace.shared.open(FileNameBytes.fileURL(path(of: node)))
    }

    func copyPath(_ node: ScanTree.Index) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path(of: node), forType: .string)
    }

    /// Goes back to the map from the file info, until another item is selected.
    func showMap() {
        mapOverride = selection
    }

    // MARK: Moving to the Trash

    /// Asks the user to confirm that an item goes to the Trash. Items the policy blocks are only explained.
    func requestTrash(_ node: ScanTree.Index) {
        guard let tree, !tree.flags(node).contains(.removed) else { return }
        if isCleaning {
            showTrayNotice(String(localized: "Wait for the items being moved to the Trash."))
            return
        }
        let verdict = verdict(for: node)
        if verdict.isBlocked {
            showTrayNotice(String(format: String(localized: "%@ can’t be moved to the Trash. %@"), tree.name(node), verdict.message ?? ""))
            return
        }
        var message = String(format: String(localized: "“%1$@” takes %2$@. It moves to the Trash, where you can still put it back until you empty the Trash."),
                             tree.name(node), tree.size(node).bytes)
        for warning in warnings(for: node) {
            message += "\n\n" + warning
        }
        trashRequest = TrashRequest(path: tree.path(of: node), message: message)
    }

    /// True when ⌘⌫ can ask to move the selection to the Trash.
    var canTrashSelection: Bool {
        guard let tree, let selection, !tree.flags(selection).contains(.removed) else { return false }
        return !verdict(for: selection).isBlocked
    }

    /// File > Move to Trash (⌘⌫): asks to move the selected item to the Trash, as Finder does. While text is being
    /// edited the keys keep deleting to the start of the line, and other windows and sheets are left alone.
    func trashSelection() {
        let window = NSApp.keyWindow
        if let text = window?.firstResponder as? NSTextView {
            text.deleteToBeginningOfLine(nil)
            return
        }
        guard window?.identifier?.rawValue.hasPrefix("main") == true, window?.attachedSheet == nil, !anySheetOpen,
              case .ready = state, let selection else { return }
        requestTrash(selection)
    }

    /// Moves the item the user confirmed to the Trash through the same cleanup the tray uses, and drops it from the
    /// scan. The item is looked up again by its path, so a scan that changed meanwhile can never send another item;
    /// the cleanup checks the safety policy once more right before it moves anything. The tray keeps its other items.
    /// Failures are noted in the tray.
    func moveToTrash(_ request: TrashRequest) {
        trashRequest = nil
        guard let tree, !isCleaning, let node = tree.index(ofPath: request.path), !tree.flags(node).contains(.removed),
              !verdict(for: node).isBlocked else { return }
        isCleaning = true
        let path = request.path
        let bytes = tree.size(node)
        let name = tree.name(node)
        let policy = self.policy

        Task.detached {
            let service = CleanupService(policy: policy, history: AppEnvironment.history, tool: .review)
            let report = service.execute(service.plan(paths: [path], sizeOf: { _ in bytes }))
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishCleanup(report, clearsBasket: false)
                if let failure = report.failed.first {
                    self.showTrayNotice(String(format: String(localized: "Couldn’t move %@ to the Trash. %@"), name, failure.error ?? ""))
                } else {
                    self.showTrayNotice(Plural.movedToTrash(1))
                }
            }
        }
    }

    // MARK: Quick Look

    /// The items the arrow keys move through: the list on screen when it holds the selection, otherwise its siblings.
    private var selectionContext: [ScanTree.Index] {
        guard let tree, let selection else { return [] }
        let list = tab == .folders ? visibleChildren : filteredBiggestFiles
        if list.contains(selection) { return list }
        if let parent = tree.parent(selection) { return tree.children(parent) }
        return [selection]
    }

    func moveSelection(by delta: Int) {
        let list = selectionContext
        guard let selection, let i = list.firstIndex(of: selection) else { return }
        let next = min(max(0, i + delta), list.count - 1)
        if next != i { self.selection = list[next] }
    }

    func quickLook(_ node: ScanTree.Index) {
        selection = node
        QuickLook.shared.show(FileNameBytes.fileURL(path(of: node)))
    }

    func toggleQuickLook() {
        if QuickLook.shared.isVisible {
            QuickLook.shared.close()
        } else if let selection {
            quickLook(selection)
        }
    }

    private func updateQuickLook() {
        guard QuickLook.shared.isVisible, let selection, tree != nil else { return }
        QuickLook.shared.show(FileNameBytes.fileURL(path(of: selection)))
    }

    private var anySheetOpen: Bool {
        showReview || showCompress || showSmartClean || showDuplicates || showUninstaller || showSpaceHunters
            || showCloudSpace || showCloudBackup || showFolderLimits || showAutoClean || showDeveloperSpace || showDiskHealth || showHistory
            || showSpaceChanges || showUsageHistory
            || showExplain || showOnboarding
            || showWhatsNew || shrinkVideos.presentation != nil
    }

    /// Space opens and closes Quick Look for the selection, and Esc goes back from the file info to the map, unless a
    /// text field is being edited or a sheet is open. While Find in scan is active, Esc clears the search first, in
    /// every state of the list, even when the search field has the focus.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, event.keyCode == 49 || event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      let window = event.window, !(window is NSPanel), window.attachedSheet == nil,
                      !self.anySheetOpen else { return false }
                if event.keyCode == 53, self.find.isActive, window.identifier?.rawValue.hasPrefix("main") == true {
                    self.find.clear()
                    return true
                }
                guard !(window.firstResponder is NSText),
                      self.selection != nil, case .ready = self.state else { return false }
                if event.keyCode == 53 {
                    // Esc leaves the file info for the map. A text field or a sheet keeps its own Esc.
                    guard self.infoNode != nil else { return false }
                    self.showMap()
                } else {
                    self.toggleQuickLook()
                }
                return true
            }
            return handled ? nil : event
        }
    }

    // MARK: Tray

    func isInBasket(_ node: ScanTree.Index) -> Bool {
        guard let tree else { return false }
        if basket.contains(node) { return true }
        return basket.contains { tree.isAncestor($0, of: node) }
    }

    func toggleBasket(_ node: ScanTree.Index) {
        guard let tree else { return }
        if basket.contains(node) {
            basket.remove(node)
            return
        }
        if basket.contains(where: { tree.isAncestor($0, of: node) }) { return }
        guard !verdict(for: node).isBlocked else { return }
        basket = basket.filter { !tree.isAncestor(node, of: $0) }
        basket.insert(node)
    }

    /// Adds an item to the tray. Returns false when it is there already or may not be removed.
    @discardableResult
    func addToTray(_ node: ScanTree.Index) -> Bool {
        guard let tree, !isInBasket(node) else { return false }
        let verdict = verdict(for: node)
        if verdict.isBlocked {
            showTrayNotice(String(format: String(localized: "%@ can’t be added. %@"), tree.name(node), verdict.message ?? ""))
            return false
        }
        basket = basket.filter { !tree.isAncestor(node, of: $0) }
        basket.insert(node)
        return true
    }

    /// Adds dropped items to the tray by path. Returns how many were added.
    func addToTray(paths: [String]) -> Int {
        guard let tree else { return 0 }
        return paths.compactMap { tree.index(ofPath: $0) }.filter { addToTray($0) }.count
    }

    private func showTrayNotice(_ text: String) {
        trayNotice = text
        trayNoticeTask?.cancel()
        trayNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.trayNotice = nil
        }
    }

    var basketBytes: Int64 {
        guard let tree else { return 0 }
        return basket.reduce(0) { $0 + tree.size($1) }
    }

    var basketItems: [ScanTree.Index] {
        guard let tree else { return [] }
        return basket.sorted { tree.size($0) > tree.size($1) }
    }

    func warnings(for node: ScanTree.Index) -> [String] {
        guard let tree else { return [] }
        var out: [String] = []
        if let message = verdict(for: node).message { out.append(message) }
        if tree.kind(node).isContainer {
            let cloudOnly = tree.datalessCount(under: node)
            if cloudOnly > 0 {
                out.append(String(format: NSLocalizedString("Holds %lld %@ stored only in the cloud. They would go to the Trash too, but free no space on this Mac.", comment: ""),
                                  cloudOnly, Plural.word(cloudOnly, "item", "items")))
            }
        }
        if tree.flags(node).contains(.clone) {
            out.append(String(localized: "This is a clone that shares space with other files. Moving it to the Trash frees only the space that is its own."))
        }
        if tree.kind(node).isContainer && tree.containsDescendant(named: ".git", under: node) {
            out.append(String(localized: "Contains a Git repository. Check for work you have not pushed."))
        }
        let path = tree.path(of: node)
        let running = NSWorkspace.shared.runningApplications.contains { app in
            guard let bundle = app.bundleURL?.path else { return false }
            return bundle == path || bundle.hasPrefix(path + "/")
        }
        if running { out.append(String(localized: "This app is running. Quit it first.")) }
        return out
    }

    func performCleanup() {
        guard let tree, !basket.isEmpty, !isCleaning else { return }
        isCleaning = true
        let nodes = basketItems
        let paths = nodes.map { tree.path(of: $0) }
        let sizes = Dictionary(uniqueKeysWithValues: nodes.map { (tree.path(of: $0), tree.size($0)) })
        let policy = self.policy

        Task.detached {
            let service = CleanupService(policy: policy, history: AppEnvironment.history, tool: .review)
            let plan = service.plan(paths: paths, sizeOf: { sizes[$0] ?? 0 })
            let report = service.execute(plan)
            await MainActor.run { [weak self] in
                self?.finishCleanup(report)
            }
        }
    }

    /// Drops the moved items from the scan. A full clean empties the tray and shows its result; a single item leaves
    /// the rest of the tray as it was.
    private func finishCleanup(_ report: CleanupReport, clearsBasket: Bool = true) {
        find.stopSearch()
        if let tree {
            for result in report.succeeded {
                if let node = tree.index(ofPath: result.path) { tree.detach(node) }
            }
        }
        if clearsBasket {
            basket = []
            lastReport = report
        } else if let tree {
            basket = basket.filter { !tree.flags($0).contains(.removed) }
        }
        isCleaning = false
        if let selection, tree?.flags(selection).contains(.removed) == true { self.selection = nil }
        biggestFiles = tree?.largestFiles(limit: 500) ?? []
        treeVersion += 1
        noteRemoved(report.succeeded.map(\.path))
        refreshLocations()
    }

    /// Opens Smart Clean and looks for junk again, unless it is busy.
    /// Saves the current folder as CSV. Depth 1 lists its children; larger depths add the folders inside them.
    func exportCSV(depth: Int) {
        guard let tree else { return }
        CSVExporter.save(tree: tree, folder: currentFolder, depth: depth)
    }

    /// Saves the space report of the scan as one HTML file, to send to someone who can help.
    func exportSpaceReport() {
        guard let tree else { return }
        SpaceReportExporter.save(.init(tree: tree, disk: diskOverview.space, diskName: diskOverview.volumeName,
                                       isWholeDisk: diskOverview.isWholeDisk, scannedAt: scannedAt))
    }

    func openSmartClean() {
        showSmartClean = true
        if !smartClean.isBusy { smartClean.scan(tree: state.isScanning ? nil : tree) }
    }

    /// Opens Duplicates and looks in the current scan again, unless it is busy.
    func openDuplicates() {
        showDuplicates = true
        if !duplicates.isBusy { findDuplicates() }
    }

    /// Looks for duplicates in the current scan. Without a finished scan, Duplicates asks for a folder.
    func findDuplicates() {
        duplicates.scan(tree: state.isScanning ? nil : tree, folder: nil)
    }

    /// Opens the Uninstaller and reads the installed apps again, unless it is busy.
    func openUninstaller(section: UninstallerModel.Section? = nil) {
        showUninstaller = true
        if let section { uninstaller.section = section }
        // A result left from the last time is put away, so the list is read again rather than kept from then.
        if uninstaller.phase == .done { uninstaller.showList() }
        if !uninstaller.isBusy {
            uninstaller.load()
            loginItems.reset()
            receipts.reset()
        }
        showUninstallerSection(uninstaller.section)
    }

    /// Opens the Uninstaller with an app chosen, as the Finder service asks. An app outside the app folders is
    /// added to the list.
    func openUninstaller(choosing path: String) {
        openUninstaller(section: .apps)
        uninstaller.choose(path: path)
    }

    /// Reads what a tab of the Uninstaller shows the first time it is opened, once the apps are listed.
    func showUninstallerSection(_ section: UninstallerModel.Section) {
        Task {
            while uninstaller.phase == .loading { try? await Task.sleep(for: .milliseconds(100)) }
            switch section {
            case .apps: break
            case .loginItems: if !loginItems.loaded && !loginItems.isLoading { loginItems.load(installed: uninstaller.installedApps) }
            case .updates: appUpdates.prepare(installed: uninstaller.apps)
            case .installers:
                if !receipts.loaded && !receipts.isLoading { receipts.load(installedNames: Set(uninstaller.installedApps.map(\.name))) }
            }
        }
    }

    /// Opens Space Hunters and hunts again, unless it is busy.
    func openSpaceHunters() {
        showSpaceHunters = true
        if !spaceHunters.isBusy { huntSpace() }
    }

    /// Hunts for old backups, downloads, Mail attachments and similar photos. Photos are looked for in the
    /// finished scan, or in ~/Pictures without one.
    func huntSpace() {
        spaceHunters.hunt(tree: state.isScanning ? nil : tree)
    }

    /// Opens Cloud Space and looks for downloaded cloud files again, unless it is busy.
    func openCloudSpace() {
        showCloudSpace = true
        if !cloudSpace.isBusy { cloudSpace.find() }
    }

    /// Explains what the item is and whether it can go.
    func explainItem(_ node: ScanTree.Index) {
        guard let tree else { return }
        let children = tree.kind(node).isContainer ? tree.children(node).prefix(12).map { tree.name($0) } : []
        explain.show(ExplainModel.Item(path: tree.path(of: node), name: tree.name(node), bytes: tree.size(node),
                                       isFolder: tree.kind(node).isContainer, childNames: Array(children)))
        showExplain = true
    }

    /// Opens the Space Freed history and reads the history file again.
    func openHistory() {
        showHistory = true
        history.load()
    }

    /// Opens Usage History and reads the saved history again. With `volume`, that volume's chart is shown.
    func openUsageHistory(volume: String? = nil) {
        if let volume { usageHistory.selectedVolumeID = volume }
        showUsageHistory = true
        usageHistory.load()
    }

    /// Closes Usage History and scans the volume at `path`, to find what grew.
    func findWhatGrew(onVolumeAt path: String) {
        showUsageHistory = false
        scan(path: path)
    }

    /// Opens Cloud Backup and looks for big, unused files again, unless it is busy.
    func openCloudBackup() {
        showCloudBackup = true
        if !cloudBackup.isBusy { cloudBackup.find() }
    }

    /// Opens Folder Limits and measures and plans every rule again, unless a look or a clean is running.
    func openAutoClean() {
        showAutoClean = true
        autoClean.reloadLog()
    }

    /// Starts Auto Clean's checks. A rule waits while its folder is being scanned, and the sheet catches up after a run.
    func startAutoClean() {
        AutoCleanWatch.busyFolders = { [weak self] in
            guard let self, self.state.isScanning || self.isRefreshing, let path = self.selectedPath else { return [] }
            return [path]
        }
        AutoCleanWatch.onRun = { [weak self] _ in self?.autoClean.reloadLog() }
        AutoCleanWatch.start()
    }

    func openFolderLimits() {
        showFolderLimits = true
        if !folderLimits.isBusy { folderLimits.refreshAll() }
    }

    /// Opens Developer Space and looks at every section again, unless a look or a clean is running. The projects are
    /// listed from the current scan when it covers home; "last touched" is always read from the disk.
    func openDeveloperSpace() {
        showDeveloperSpace = true
        developerSpace.scanTree = tree
        if !developerSpace.isBusy { developerSpace.find(usingScan: true) }
    }

    /// Opens Space Changes for the scanned folder and reads its saved history again.
    func openSpaceChanges() {
        showSpaceChanges = true
        spaceChanges.open(root: tree?.rootPath)
    }

    /// Opens Space Changes at a watched folder, and selects that folder on the map when the scan has it. Nothing closes.
    /// With no scan that holds the folder, Space Changes opens on the saved history that does.
    func openWatchedFolder(_ path: String) {
        var root: String?
        if let tree {
            if DiskScanner.isInside(DiskScanner.standardize(path), folder: tree.rootPath) { root = tree.rootPath }
            if let node = tree.index(ofPath: path) {
                zoomingOut = false
                currentFolder = tree.parent(node) ?? ScanTree.root
                selection = node
            }
        }
        if root == nil { root = historyRoot(containing: path) }
        showSpaceChanges = true
        spaceChanges.open(root: root)
        spaceChanges.drill(into: path)
    }

    /// The folder whose saved history holds `path`: the last scanned folder or another one with history, the most
    /// specific that contains it. Nil when none does.
    private func historyRoot(containing path: String) -> String? {
        var candidates = AppEnvironment.scanHistory.roots()
        if let last = AppEnvironment.defaults.string(forKey: BackgroundCheckSettings.lastScanKey) { candidates.append(last) }
        return ScanHistoryStore.root(containing: path, in: candidates)
    }

    /// Whether the folder at `path` is in the scan on show, so the map can select it.
    func canShowInMap(_ path: String) -> Bool {
        guard let tree else { return false }
        return tree.index(ofPath: path) != nil
    }

    /// Closes Space Changes and selects the folder at `path` on the map, inside the folder that holds it.
    func showInMap(_ path: String) {
        guard let tree, let node = tree.index(ofPath: path) else { return }
        showSpaceChanges = false
        zoomingOut = false
        currentFolder = tree.parent(node) ?? ScanTree.root
        selection = node
        hovered = nil
    }

    /// Opens Disk Health and reads the disks again, unless a read is already running.
    func openDiskHealth() {
        showDiskHealth = true
        diskHealth.refresh()
    }

    /// Closes Space Hunters and shows the Full Disk Access guide; only one sheet can be open at a time.
    private func showAccessHelpFromHunters() {
        showSpaceHunters = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            showFullDiskAccessHelp()
        }
    }

    /// Drops items that Smart Clean, Duplicates or the Uninstaller removed from the current scan.
    private func applyRemoved(_ paths: [String]) {
        autoCheck.drop(paths)
        if let tree, !paths.isEmpty {
            find.stopSearch()
            for path in paths {
                if let node = tree.index(ofPath: path) { tree.detach(node) }
            }
            basket = basket.filter { !tree.flags($0).contains(.removed) }
            if let selection, tree.flags(selection).contains(.removed) { self.selection = nil }
            biggestFiles = tree.largestFiles(limit: 500)
            treeVersion += 1
            noteRemoved(paths)
        }
        refreshLocations()
    }

    /// A video that Shrink Videos re-encoded keeps its path; the scan shows its new size.
    private func applyShrunkVideo(_ result: ShrinkResult) {
        guard let tree, let node = tree.index(ofPath: result.path), let parent = tree.parent(node) else { return }
        let wasSelected = selection == node, wasInBasket = basket.contains(node)
        tree.detach(node)
        let replaced = tree.insertFile(named: tree.name(node), in: parent, size: result.newBytes,
                                       modified: tree.modifiedDate(node))
        basket = basket.filter { !tree.flags($0).contains(.removed) }
        if wasInBasket { basket.insert(replaced) }
        if wasSelected { selection = replaced }
        biggestFiles = tree.largestFiles(limit: 500)
        treeVersion += 1
        saveCache()
        refreshLocations()
    }

    func canCompress(_ node: ScanTree.Index) -> Bool {
        guard let tree, node != ScanTree.root, !isCompressing else { return false }
        let kind = tree.kind(node)
        guard kind == .file || kind.isContainer else { return false }
        let flags = tree.flags(node)
        if flags.contains(.inaccessible) || flags.contains(.removed) || flags.contains(.otherVolume) || flags.contains(.dataless) || flags.contains(.unavailable) { return false }
        return tree.size(node) > 0 && !verdict(for: node).isBlocked
    }

    var canCompressBasket: Bool { basketItems.contains { canCompress($0) } }

    func startCompress(_ node: ScanTree.Index) {
        guard canCompress(node) else { return }
        openCompress([node])
    }

    /// Compresses everything in the cleanup list.
    func startCompressBasket() {
        guard canCompressBasket else { return }
        openCompress(basketItems)
    }

    func dropCompressTarget(_ node: ScanTree.Index) {
        guard !isCompressing else { return }
        compressTargets.removeAll { $0 == node }
    }

    private func openCompress(_ nodes: [ScanTree.Index]) {
        compressTargets = nodes
        compressResults = nil
        compressStatus = nil
        showCompress = true
    }

    func performCompress() {
        guard let tree, !isCompressing else { return }
        let items = compressTargets.filter { canCompress($0) }.map { (node: $0, path: tree.path(of: $0), size: tree.size($0)) }
        guard !items.isEmpty else { return }
        compressQueue = items.map(\.node)
        isCompressing = true
        let policy = self.policy

        compressTask = Task { [weak self] in
            let service = CompressionService(policy: policy, history: AppEnvironment.history)
            var results: [CompressionResult] = []
            for (i, item) in items.enumerated() {
                if Task.isCancelled { break }
                self?.compressStatus = String(format: String(localized: "Compressing %@ (%lld of %lld)…"), (item.path as NSString).lastPathComponent, i + 1, items.count)
                let result = await service.compressAndTrash(path: item.path, originalBytes: item.size)
                results.append(result)
                self?.applyCompression(result, node: item.node, in: tree)
            }
            self?.finishCompress(results)
        }
    }

    func cancelCompress() {
        compressTask?.cancel()
    }

    private func applyCompression(_ result: CompressionResult, node: ScanTree.Index, in scanned: ScanTree) {
        // Skip the tree update if a new scan replaced the tree meanwhile.
        guard let tree, tree === scanned, let archive = result.archivePath, let parent = tree.parent(node) else { return }
        if result.succeeded { tree.detach(node) }
        // On failure the archive is only kept when the original could not be moved to the Trash.
        tree.insertFile(named: (archive as NSString).lastPathComponent, in: parent,
                        size: result.archiveBytes, modified: Date())
        basket = basket.filter { !tree.flags($0).contains(.removed) }
        if let selection, tree.flags(selection).contains(.removed) { self.selection = nil }
        biggestFiles = tree.largestFiles(limit: 500)
        treeVersion += 1
        noteRemoved(result.succeeded ? [tree.path(of: node)] : [])
    }

    private func finishCompress(_ results: [CompressionResult]) {
        compressTask = nil
        isCompressing = false
        compressStatus = nil
        compressResults = results
        refreshLocations()
    }

    func closeCompress() {
        guard !isCompressing else { return }
        showCompress = false
        compressTargets = []
        compressResults = nil
    }

    func revealPath(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([FileNameBytes.fileURL(path)])
    }

    func openTrash() {
        NSWorkspace.shared.open(URL(fileURLWithPath: home + "/.Trash"))
    }

    func refreshAccess() {
        let granted = FullDiskAccess.isGranted()
        if granted != hasFullDiskAccess {
            hasFullDiskAccess = granted
            // The first-run welcome stays open on its last page, where the green check shows.
            if granted, showOnboarding, onboarding.isAccessOnly { showOnboarding = false }
        }
    }

    func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(FullDiskAccess.settingsURL)
    }

    /// Decides what the welcome sheet shows at launch: the three-page welcome on the very first launch, and after
    /// that only the Full Disk Access page, while access is still missing and the user has not closed it.
    func presentOnboardingAtLaunch() {
        let defaults = AppEnvironment.defaults
        if defaults.bool(forKey: OnboardingModel.welcomeSeenKey) {
            onboarding.open(.accessOnly)
            showOnboarding = !hasFullDiskAccess && !defaults.bool(forKey: OnboardingModel.dismissedKey)
        } else {
            onboarding.open(.firstRun)
            // Granting Full Disk Access often relaunches the app, so the welcome comes back on the page it was on.
            if defaults.bool(forKey: OnboardingModel.reachedAccessKey) { onboarding.go(to: .access) }
            showOnboarding = true
        }
    }

    /// Someone who used a version from before "What's New" has no record of the version they last saw, and has
    /// seen the old Full Disk Access sheet, not the welcome. Their record is set to the inferred version and the
    /// welcome is marked seen, so the update shows its notes and no first-run welcome.
    func migrateEarlierInstall() {
        let defaults = AppEnvironment.defaults
        guard defaults.string(forKey: Self.lastSeenVersionKey) == nil else { return }
        let hasEarlierSettings = ReleaseNotes.earlierInstallKeys.contains { defaults.object(forKey: $0) != nil }
        guard let inferred = ReleaseNotes.inferredLastSeen(hasEarlierSettings: hasEarlierSettings) else { return }
        defaults.set(inferred, forKey: Self.lastSeenVersionKey)
        defaults.set(true, forKey: OnboardingModel.welcomeSeenKey)
    }

    /// Opens the Full Disk Access page on its own, from the sidebar, the disk overview or Space Hunters.
    func showFullDiskAccessHelp() {
        onboarding.open(.accessOnly)
        showOnboarding = true
    }

    /// Closes the welcome sheet by any route, and remembers that it has been seen, so it is not shown again.
    func dismissOnboarding() {
        // The tour's preview of the welcome closes without saving anything.
        if welcomeIsPreview {
            welcomeIsPreview = false
            showOnboarding = false
            return
        }
        AppEnvironment.defaults.set(true, forKey: OnboardingModel.dismissedKey)
        AppEnvironment.defaults.set(true, forKey: OnboardingModel.welcomeSeenKey)
        showOnboarding = false
        // Notes that waited for the welcome open once it is gone. A short pause lets the welcome's sheet close first.
        if let entry = whatsNewWaitingForWelcome {
            whatsNewWaitingForWelcome = nil
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                whatsNewEntry = entry
                showWhatsNew = true
            }
        }
    }

    /// Decides whether "What's new" opens at launch, and records the running version as seen. After an update it
    /// opens once, with the notes of the new version; a fresh install, a later launch or a version without notes
    /// shows nothing. While the welcome is open, the notes wait until it closes.
    func presentWhatsNewAtLaunch(current: String = AppEnvironment.appVersion) {
        let defaults = AppEnvironment.defaults
        let lastSeen = defaults.string(forKey: Self.lastSeenVersionKey)
        defaults.set(current, forKey: Self.lastSeenVersionKey)
        guard let entry = ReleaseNotes.toShow(current: current, lastSeen: lastSeen) else { return }
        if showOnboarding {
            whatsNewWaitingForWelcome = entry
        } else {
            whatsNewEntry = entry
            showWhatsNew = true
        }
    }

    /// Opens "What's New in RoomyDisk" from the Help menu: this version's notes, or the newest notes when this
    /// version has none. It does not change the version recorded as seen.
    func openWhatsNew() {
        // Only one sheet at a time: the notes wait until the open one is closed.
        guard !anySheetOpen, let entry = ReleaseNotes.entry(for: AppEnvironment.appVersion) ?? ReleaseNotes.newest else { return }
        whatsNewEntry = entry
        showWhatsNew = true
    }

    /// The welcome's last button: closes it and starts the home folder scan, unless a scan is already running or
    /// has finished.
    func startScanningFromWelcome() {
        dismissOnboarding()
        switch state {
        case .idle, .failed: scan(path: home)
        case .scanning, .ready: break
        }
    }
}
