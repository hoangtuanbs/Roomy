import AppKit
import Observation
import RoomyCore

/// State for Space Hunters: seven hunts for big, forgotten things (old device backups, old downloads, Mail
/// attachments, similar photos, chat attachments, big videos and Photos or sound libraries), what is ticked, and
/// moving the ticked items to the Trash. The libraries are only measured, never ticked.
@MainActor
@Observable
final class SpaceHuntersModel {
    enum Phase: Equatable {
        case idle
        case hunting
        case ready
        case cleaning
        case done
    }

    enum Hunter: String, CaseIterable, Identifiable, Sendable {
        case backups, downloads, mail, photos, chats, videos, libraries
        var id: String { rawValue }
    }

    var phase: Phase = .idle
    private(set) var finished: Set<Hunter> = []
    private(set) var backups: [DeviceBackup] = []
    private(set) var backupsNeedAccess = false
    private(set) var downloads: [OldDownload] = []
    private(set) var mail = MailAttachmentsFinder.Findings()
    private(set) var photoGroups: [SimilarPhotoGroup] = []
    /// Where Similar photos looked.
    private(set) var photoScope = ""
    private(set) var photosChecked = 0
    private(set) var photosToCheck = 0
    /// True when there were more pictures than Similar photos compares.
    private(set) var photosCapped = false
    /// One entry per chat app that is installed, in `ChatApp` order.
    private(set) var chatResults: [ChatAppResult] = []
    private(set) var videoGroups: [VideoGroup] = []
    /// Look only: Photos libraries are changed by Photos alone.
    private(set) var photosLibraries: [PhotosLibrary] = []
    /// Every conversation with attachments, in every chat app. Kept up to date by each finding and clean, not rebuilt
    /// on each redraw.
    private(set) var conversations: [ChatConversation] = []
    /// What each hunter may move to the Trash, kept up to date like `conversations`.
    private(set) var removableItems: [Hunter: [RemovableItem]] = [:]
    /// Look only: sound libraries are removed inside their apps.
    private(set) var soundLibraries: [SoundLibrary] = []
    var selected: Set<String> = []
    var expanded: Set<Hunter> = []
    /// The chat conversations that are open, by conversation ID.
    var expandedConversations: Set<String> = []

    private(set) var cleanTotal = 0
    private(set) var cleanedCount = 0
    private(set) var cleanedBytes: Int64 = 0
    private(set) var report: CleanupReport?

    /// Called with the paths that went to the Trash, so the main scan can drop them.
    @ObservationIgnored var onRemoved: (([String]) -> Void)?
    /// Opens the Full Disk Access guide.
    @ObservationIgnored var onShowAccessHelp: (() -> Void)?
    @ObservationIgnored private var huntTask: Task<Void, Never>?
    /// The folder the hunt looks in instead of the home folder. The screen tour sets it to its sample folder, so it
    /// never reads the real Messages, Photos or Movies folders.
    @ObservationIgnored var homeOverride: String?
    var home: String { homeOverride ?? AppEnvironment.home }
    /// The time the hunt counts ages from. The flow test moves it ahead, so the files it just made count as old.
    @ObservationIgnored var now: () -> Date = { Date() }

    var isBusy: Bool { phase == .hunting || phase == .cleaning }

    /// The screen tour logs how long each hunt takes, so slow build machines can be told apart from hangs.
    @ObservationIgnored private let logs = CommandLine.arguments.contains("--tour")
    @ObservationIgnored private var huntStart = Date()

    private func log(_ text: String) {
        guard logs else { return }
        let line = String(format: "hunters: %.1fs ", Date().timeIntervalSince(huntStart)) + text + "\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
    var cleanFraction: Double { cleanTotal == 0 ? 0 : Double(cleanedCount) / Double(cleanTotal) }

    /// How far the hunt has got, from 0 to 1. Similar photos counts by the pictures it has checked.
    var huntFraction: Double {
        var done = Double(finished.count)
        if !finished.contains(.photos) && photosToCheck > 0 {
            done += 0.9 * Double(photosChecked) / Double(photosToCheck)
        }
        return done / Double(Hunter.allCases.count)
    }

    // MARK: Hunting

    func hunt(tree: ScanTree?) {
        guard phase != .cleaning else { return }
        huntTask?.cancel()
        finished = []
        backups = []
        backupsNeedAccess = false
        downloads = []
        mail = MailAttachmentsFinder.Findings()
        photoGroups = []
        photosChecked = 0
        photosToCheck = 0
        photosCapped = false
        chatResults = []
        videoGroups = []
        photosLibraries = []
        soundLibraries = []
        expandedConversations = []
        selected = []
        report = nil
        refreshLists()
        phase = .hunting
        huntStart = Date()

        let home = self.home
        let sandboxed = homeOverride != nil
        let now = self.now()
        let pictures = home + "/Pictures"
        var scanned: [PhotoSource.File]?
        if let tree { scanned = PhotoSource.files(in: tree) }
        let fromScan = scanned
        photoScope = tree?.rootPath ?? pictures

        huntTask = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    let outcome = BackupFinder(homePath: home).find()
                    await self.finishBackups(outcome, now: now)
                }
                group.addTask {
                    let found = OldDownloadsFinder(downloadsPath: home + "/Downloads", now: now, dates: { SpotlightDates.itemDates($0) }).find()
                    await self.finishDownloads(found)
                }
                group.addTask {
                    let found = MailAttachmentsFinder(homePath: home).find()
                    await self.finishMail(found)
                }
                group.addTask {
                    let groups = await self.findSimilarPhotos(fromScan ?? PhotoSource.files(inFolder: pictures))
                    await self.finishPhotos(groups)
                }
                group.addTask {
                    let results = ChatAttachmentsFinder(homePath: home).findAll()
                    await self.finishChats(results)
                }
                group.addTask {
                    let groups = BigVideoFinder(homePath: home, now: now, thresholds: AppEnvironment.videoThresholds).find()
                    await self.finishVideos(groups)
                }
                group.addTask {
                    let photos = PhotosLibraryInspector(homePath: home).libraries()
                    // A sample home folder has no sound libraries of the real Mac to measure.
                    let sound = SoundLibraryInspector(locations: sandboxed ? [:] : AppEnvironment.soundLibraryLocations,
                                                      applicationsFolder: sandboxed ? home + "/Applications" : AppEnvironment.applicationsFolder).libraries()
                    await self.finishLibraries(photos: photos, sound: sound)
                }
            }
            guard !Task.isCancelled else { return }
            // Let the ring fill before the results appear.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            expanded = Set(Hunter.allCases.filter { !isEmpty($0) })
            phase = .ready
        }
    }

    func cancel() {
        huntTask?.cancel()
        huntTask = nil
        if phase == .hunting { phase = .idle }
    }

    private func finishBackups(_ outcome: BackupFinder.Outcome, now: Date) {
        guard phase == .hunting else { return }
        switch outcome {
        case .found(let found):
            backups = found
            selected.formUnion(BackupRules.preselected(found, now: now))
        case .noAccess:
            backupsNeedAccess = true
        }
        finished.insert(.backups)
        refreshLists()
        log("backups done")
    }

    private func finishDownloads(_ found: [OldDownload]) {
        guard phase == .hunting else { return }
        downloads = found
        finished.insert(.downloads)
        refreshLists()
        log("downloads done, \(found.count) found")
    }

    private func finishMail(_ found: MailAttachmentsFinder.Findings) {
        guard phase == .hunting else { return }
        mail = found
        finished.insert(.mail)
        refreshLists()
        log("mail done")
    }

    private func finishPhotos(_ groups: [SimilarPhotoGroup]) {
        guard phase == .hunting else { return }
        photoGroups = groups
        finished.insert(.photos)
        refreshLists()
        log("photos done, \(groups.count) groups")
    }

    private func finishChats(_ results: [ChatAppResult]) {
        guard phase == .hunting else { return }
        // Apps that are not installed are left out. Nothing here is ticked: the person looks first.
        chatResults = results.filter { $0.state != .notInstalled }
        finished.insert(.chats)
        refreshLists()
        log("chats done, \(conversations.count) conversations")
    }

    private func finishVideos(_ groups: [VideoGroup]) {
        guard phase == .hunting else { return }
        videoGroups = groups
        // Only the groups that may be trashed, and only the items the finder checked by default.
        selected.formUnion(groups.filter(\.canTrash).flatMap { $0.items.filter(\.isPreselected).map(\.path) })
        finished.insert(.videos)
        refreshLists()
        log("videos done, \(groups.count) groups")
    }

    private func finishLibraries(photos: [PhotosLibrary], sound: [SoundLibrary]) {
        guard phase == .hunting else { return }
        photosLibraries = photos
        soundLibraries = sound
        finished.insert(.libraries)
        log("libraries done, \(photos.count) photo, \(sound.count) sound")
    }

    private func setPhotoProgress(checked: Int, total: Int) {
        guard phase == .hunting else { return }
        photosChecked = checked
        photosToCheck = total
        log("photos \(checked) of \(total)")
    }

    private func setPhotosCapped(_ capped: Bool) {
        photosCapped = capped
    }

    /// Makes a feature print of each picture, four at a time, and groups the ones that look alike.
    nonisolated private func findSimilarPhotos(_ files: [PhotoSource.File]) async -> [SimilarPhotoGroup] {
        let (picked, capped) = PhotoSource.capped(files)
        // A scan lists the pictures of a Photos library that was renamed to a plain folder; those are never compared.
        let chosen = picked.filter { !SafetyPolicy.isInsideRenamedPhotosLibrary($0.path) }
        await setPhotosCapped(capped)
        await setPhotoProgress(checked: 0, total: chosen.count)
        guard chosen.count > 1 else { return [] }

        let prints = await withTaskGroup(of: PhotoPrint?.self, returning: [PhotoPrint].self) { group in
            var made: [PhotoPrint] = []
            var next = 0
            while next < min(4, chosen.count) {
                let file = chosen[next]
                next += 1
                group.addTask { await PhotoPrint.makeOffPool(file) }
            }
            var checked = 0
            while let result = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let result { made.append(result) }
                checked += 1
                if checked % 10 == 0 || checked == chosen.count {
                    await setPhotoProgress(checked: checked, total: chosen.count)
                }
                if next < chosen.count {
                    let file = chosen[next]
                    next += 1
                    group.addTask { await PhotoPrint.makeOffPool(file) }
                }
            }
            return made
        }
        guard !Task.isCancelled else { return [] }
        let candidates = prints.map(\.candidate)
        return SimilarPhotoGrouper.group(candidates, isCancelled: { Task.isCancelled }) { i, j in
            prints[i].distance(to: prints[j])
        }
    }

    // MARK: What was found

    /// One item a hunter may move to the Trash.
    struct RemovableItem: Equatable, Sendable {
        let path: String
        let bytes: Int64
    }

    /// Rebuilds the flattened lists the views read. Called whenever a hunter finishes or a clean changes the results.
    private func refreshLists() {
        conversations = chatResults.flatMap { result -> [ChatConversation] in
            if case .found(let found) = result.state { return found }
            return []
        }
        removableItems = [
            .backups: backups.map { RemovableItem(path: $0.path, bytes: $0.bytes) },
            .downloads: downloads.map { RemovableItem(path: $0.path, bytes: $0.bytes) },
            .mail: mail.downloads.map { RemovableItem(path: $0.path, bytes: $0.bytes) },
            .photos: photoGroups.flatMap { group in group.photos.map { RemovableItem(path: $0.path, bytes: $0.bytes) } },
            .chats: conversations.flatMap { conversation in conversation.attachments.map { RemovableItem(path: $0.path, bytes: $0.bytes) } },
            // The TV app's downloads are only listed, so they are never here.
            .videos: videoGroups.filter(\.canTrash).flatMap { group in group.items.map { RemovableItem(path: $0.path, bytes: $0.bytes) } },
            .libraries: [],
        ]
    }

    /// True when an installed chat app could not be read, usually because Roomy has no Full Disk Access.
    var chatsNeedAccess: Bool { chatResults.contains { $0.state == .noAccess } }

    /// True when a hunter could not look at its folder, so it says so instead of finding nothing.
    func needsAccess(_ hunter: Hunter) -> Bool {
        switch hunter {
        case .backups: return backupsNeedAccess
        case .chats: return chatsNeedAccess
        default: return false
        }
    }

    func isEmpty(_ hunter: Hunter) -> Bool {
        switch hunter {
        case .backups: return backups.isEmpty && !backupsNeedAccess
        case .downloads: return downloads.isEmpty
        case .mail: return mail.storeBytes == 0 && mail.downloads.isEmpty && mail.storeReadable
        case .photos: return photoGroups.isEmpty
        case .chats: return conversations.isEmpty && !chatsNeedAccess
        case .videos: return videoGroups.isEmpty
        case .libraries: return photosLibraries.isEmpty && soundLibraries.isEmpty
        }
    }

    /// The space each hunter found, as its card shows it. For Mail this includes the attachments in Mail's store,
    /// which are only shown. For big videos it is what the Trash can give back, since the TV app's downloads are
    /// only shown. For the libraries it is what they take; it can only be freed inside their apps, so it is measured
    /// and not added to `foundBytes`.
    func foundBytes(_ hunter: Hunter) -> Int64 {
        switch hunter {
        case .backups: return backups.reduce(0) { $0 + $1.bytes }
        case .downloads: return downloads.reduce(0) { $0 + $1.bytes }
        case .mail: return mail.storeBytes + mail.downloadBytes
        case .photos: return photoGroups.reduce(0) { $0 + $1.extraBytes }
        case .chats: return conversations.reduce(0) { $0 + $1.totalBytes }
        case .videos: return freeableBytes(.videos)
        case .libraries:
            return photosLibraries.reduce(0) { $0 + $1.bytes } + soundLibraries.reduce(0) { $0 + $1.bytes }
        }
    }

    /// The space a hunter can give back by moving items to the Trash. Look-only items are not counted.
    func freeableBytes(_ hunter: Hunter) -> Int64 {
        removable(hunter).reduce(0) { $0 + $1.bytes }
    }

    /// The total of everything a hunter can free or shows as a file, without the measured libraries, which are
    /// removed inside their apps and are never added to a total.
    var foundBytes: Int64 {
        Hunter.allCases.filter { $0 != .libraries }.reduce(0) { $0 + foundBytes($1) }
    }

    /// Paths and sizes a hunter may move to the Trash. Mail's store, the TV app's downloads and the libraries are
    /// never here.
    func removable(_ hunter: Hunter) -> [RemovableItem] {
        removableItems[hunter] ?? []
    }

    /// Opens or closes one chat conversation's list of files.
    func toggleConversation(_ id: String) {
        if expandedConversations.contains(id) { expandedConversations.remove(id) } else { expandedConversations.insert(id) }
    }

    func selectedBytes(_ hunter: Hunter) -> Int64 {
        removable(hunter).filter { selected.contains($0.path) }.reduce(0) { $0 + $1.bytes }
    }

    /// Every ticked item once. A file can be in two hunters (a screen recording in Downloads that is also a picture
    /// in Messages), so totals are taken over the paths, not over each card.
    private var tickedItems: [String: Int64] {
        var sizes: [String: Int64] = [:]
        for hunter in Hunter.allCases {
            for item in removable(hunter) where selected.contains(item.path) {
                sizes[item.path] = item.bytes
            }
        }
        return sizes
    }

    var selectedBytes: Int64 { tickedItems.values.reduce(0, +) }
    var selectedCount: Int { tickedItems.count }

    func state(_ hunter: Hunter) -> JunkSelection.State {
        let paths = tickable(hunter)
        let count = paths.filter(selected.contains).count
        if count == 0 { return .none }
        return count == paths.count ? .all : .some
    }

    /// The state of one conversation's box: all, some or none of its files ticked.
    func conversationState(_ conversation: ChatConversation) -> JunkSelection.State {
        let paths = conversation.attachments.map(\.path)
        let count = paths.filter(selected.contains).count
        if count == 0 { return .none }
        return count == paths.count ? .all : .some
    }

    /// Ticks or unticks every file of one conversation. Chat files are never ticked as a whole card.
    func setConversation(_ conversation: ChatConversation, selected on: Bool) {
        let paths = conversation.attachments.map(\.path)
        if on { selected.formUnion(paths) } else { selected.subtract(paths) }
    }

    /// What ticking a whole card ticks. For photos that is every picture but the one suggested to keep.
    private func tickable(_ hunter: Hunter) -> [String] {
        if hunter == .photos { return photoGroups.flatMap { $0.others.map(\.path) } }
        return removable(hunter).map(\.path)
    }

    func setAll(_ hunter: Hunter, selected on: Bool) {
        // Chat attachments run to hundreds, mostly out of sight, so they are ticked one conversation at a time.
        guard hunter != .chats else { return }
        if hunter == .photos {
            // Clear the whole card first, so a picture ticked instead of the suggested one is unticked too.
            selected.subtract(removable(.photos).map(\.path))
        }
        let paths = tickable(hunter)
        if on { selected.formUnion(paths) } else { selected.subtract(paths) }
    }

    /// Ticks or unticks one item. A photo can only be ticked while another picture of its group stays unticked.
    func toggle(_ path: String) {
        if selected.contains(path) {
            selected.remove(path)
        } else if canTick(path) {
            selected.insert(path)
        }
    }

    func canTick(_ path: String) -> Bool {
        guard let group = photoGroups.first(where: { $0.photos.contains { $0.path == path } }) else { return true }
        let left = group.photos.filter { $0.path != path && !selected.contains($0.path) }
        return !left.isEmpty
    }

    func toggleExpanded(_ hunter: Hunter) {
        if expanded.contains(hunter) { expanded.remove(hunter) } else { expanded.insert(hunter) }
    }

    // MARK: Cleaning

    /// Moves the ticked items to the Trash through the safety policy. Items in Mail's store are never included.
    func clean() {
        guard phase == .ready else { return }
        let mailPlaces = MailLocations(homePath: home)
        var sizes: [String: Int64] = [:]
        for hunter in Hunter.allCases {
            for item in removable(hunter) where selected.contains(item.path) {
                guard mailPlaces.classify(item.path) != .store, mailPlaces.classify(item.path) != .downloadsFolder else { continue }
                sizes[item.path] = item.bytes
            }
        }
        // Never every picture of a group.
        for group in photoGroups where group.photos.allSatisfy({ sizes[$0.path] != nil }) {
            sizes[group.suggestedKeep.path] = nil
        }
        guard !sizes.isEmpty else { return }
        let paths = Array(sizes.keys)
        cleanTotal = paths.count
        cleanedCount = 0
        cleanedBytes = 0
        phase = .cleaning

        Task.detached {
            let service = AppEnvironment.cleanupService(.spaceHunters)
            let plan = service.plan(paths: paths, sizeOf: { sizes[$0] ?? 0 })
            let report = service.execute(plan) { result in
                Task { @MainActor in self.advance(result) }
            }
            try? await Task.sleep(for: .milliseconds(450))
            await self.finishClean(report)
        }
    }

    private func advance(_ result: CleanupResult) {
        cleanedCount += 1
        if result.succeeded { cleanedBytes += result.bytes }
    }

    private func finishClean(_ report: CleanupReport) {
        self.report = report
        cleanedCount = cleanTotal
        cleanedBytes = report.freedBytes
        let removed = Set(report.succeeded.map(\.path))
        backups.removeAll { removed.contains($0.path) }
        downloads.removeAll { removed.contains($0.path) }
        mail.downloads.removeAll { removed.contains($0.path) }
        photoGroups = photoGroups.compactMap { $0.removing(removed) }
        chatResults = chatResults.map { result in
            guard case .found(let found) = result.state else { return result }
            let kept = found.compactMap { conversation($0, without: removed) }
            return ChatAppResult(app: result.app, state: .found(kept))
        }
        videoGroups = videoGroups.compactMap { group in
            let kept = group.items.filter { !removed.contains($0.path) }
            return kept.isEmpty ? nil : VideoGroup(kind: group.kind, items: kept)
        }
        selected.subtract(removed)
        refreshLists()
        onRemoved?(Array(removed))
        phase = .done
    }

    /// A big video that Shrink Videos re-encoded keeps its path with a smaller size, and is no longer ticked.
    func applyShrunkVideo(_ result: ShrinkResult) {
        guard result.newBytes > 0 else { return }
        videoGroups = videoGroups.map { group in
            VideoGroup(kind: group.kind, items: group.items.map { item in
                guard item.path == result.path else { return item }
                return VideoItem(path: item.path, name: item.name, bytes: result.newBytes, date: item.date,
                                 isPreselected: false)
            })
        }
        selected.remove(result.path)
        refreshLists()
    }

    /// The conversation without the removed files, or nil when none of its files are left.
    private func conversation(_ conversation: ChatConversation, without removed: Set<String>) -> ChatConversation? {
        let kept = conversation.attachments.filter { !removed.contains($0.path) }
        guard !kept.isEmpty else { return nil }
        return ChatConversation(id: conversation.id, name: conversation.name, app: conversation.app, attachments: kept)
    }

    func showRemaining() {
        guard phase == .done else { return }
        phase = .ready
    }

    // MARK: Finder

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openFolder(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func quickLook(_ path: String) {
        QuickLook.shared.show(URL(fileURLWithPath: path))
    }

    func openTrash() {
        NSWorkspace.shared.open(URL(fileURLWithPath: home + "/.Trash"))
    }

    func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(FullDiskAccess.settingsURL)
    }

    func openMail() {
        openApp(bundleIdentifier: "com.apple.mail")
    }

    func openPhotos() {
        openApp(bundleIdentifier: PhotosLibraryInspector.bundleIdentifier)
    }

    /// The TV app keeps the downloads it lists, so its downloads are removed there.
    func openTV() {
        openApp(bundleIdentifier: "com.apple.TV")
    }

    /// Opens a sound library's app, if it is installed in the Applications folder.
    func openSoundApp(_ app: SoundLibraryApp) {
        let installed = app.applicationBundles
            .map { AppEnvironment.applicationsFolder + "/" + $0 }
            .first { FileManager.default.fileExists(atPath: $0) }
        guard let installed else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: installed))
    }

    private func openApp(bundleIdentifier: String) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
