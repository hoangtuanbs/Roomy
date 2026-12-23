import Foundation

// MARK: Plans

/// One item a run would move to the Trash: a build output folder, a DerivedData folder, or an old item.
public struct AutoCleanCandidate: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    /// Bytes on disk, everything inside included.
    public let bytes: Int64
    /// The newest modification date of the item and everything inside it.
    public let newest: Date
    /// True for a folder (build outputs and DerivedData folders always are).
    public let isDirectory: Bool
    /// The build output kind, for build artifacts.
    public let outputKind: ProjectOutputKind?
    /// The project the output belongs to, for build artifacts.
    public let projectPath: String?
    /// The rule folder it was found in.
    public let root: String
    /// Files that go with the item, such as an Android virtual device's .ini beside its .avd folder.
    public let companions: [String]

    public init(path: String, bytes: Int64, newest: Date, isDirectory: Bool, outputKind: ProjectOutputKind? = nil,
                projectPath: String? = nil, root: String, companions: [String] = []) {
        self.companions = companions
        self.path = path
        self.bytes = bytes
        self.newest = newest
        self.isDirectory = isDirectory
        self.outputKind = outputKind
        self.projectPath = projectPath
        self.root = root
    }
}

/// What a run of a rule would move, and what it would leave alone. Nothing has moved when a plan is made.
public struct AutoCleanPlan: Sendable, Equatable {
    public let rule: AutoCleanRule
    public let date: Date
    /// Largest first.
    public let candidates: [AutoCleanCandidate]
    public let skipped: [AutoCleanSkip]

    public init(rule: AutoCleanRule, date: Date, candidates: [AutoCleanCandidate], skipped: [AutoCleanSkip]) {
        self.rule = rule
        self.date = date
        self.candidates = candidates
        self.skipped = skipped
    }

    public var totalBytes: Int64 { candidates.reduce(0) { $0 + $1.bytes } }
    /// True when the plan frees less than the rule's minimum, so a run moves nothing.
    public var isBelowMinimum: Bool { rule.minimumBytes > 0 && totalBytes < rule.minimumBytes }
}

/// What a bounded walk of one item found: its size, the newest date inside it, and whether anything inside makes it
/// unsafe to move by itself.
struct ContentProbe: Equatable {
    var bytes: Int64 = 0
    var newest: Date = .distantPast
    /// Cloud-only content or another disk inside.
    var hasContentLeftOut = false
    /// A folder inside could not be read.
    var isUnreadable = false
    /// The walk stopped at its cap, so the newest date is not known.
    var isTruncated = false
    /// Why something inside must not move: a folder the safety rules block (or mark as caution, when `strict`), or a
    /// Photos library under another name. Nil when nothing inside is protected.
    var protectedReason: String?

    /// Walks `path` without following links, reading at most `cap` entries. Each folder inside is judged by `policy`,
    /// so a folder that holds a protected one (a Music or Photos library, a Git repository) is never taken whole.
    static func walk(_ path: String, cap: Int, policy: SafetyPolicy? = nil, strict: Bool = false) -> ContentProbe? {
        guard let root = DirectoryReader.entry(atPath: path) else { return nil }
        var probe = ContentProbe(bytes: root.allocated, newest: Date(timeIntervalSince1970: TimeInterval(root.modified)))
        let inCloud = CloudPlaceholder.isInCloudFolder(path)
        if CloudPlaceholder.isDataless(flags: root.fileFlags, allocated: root.allocated, length: root.length,
                                       isDirectory: root.kind == .directory, inCloudFolder: inCloud) {
            probe.hasContentLeftOut = true
            return probe
        }
        guard root.kind == .directory else { return probe }
        var seen = Set<InodeKey>()
        var stack = [path]
        var examined = 0
        while let dir = stack.popLast() {
            guard let entries = DirectoryReader.list(path: dir) else {
                probe.isUnreadable = true
                continue
            }
            for entry in entries {
                examined += 1
                if examined > cap {
                    probe.isTruncated = true
                    return probe
                }
                let isFolder = entry.kind == .directory
                if CloudPlaceholder.isDataless(flags: entry.fileFlags, allocated: entry.allocated, length: entry.length,
                                               isDirectory: isFolder, inCloudFolder: inCloud) {
                    probe.hasContentLeftOut = true
                    continue
                }
                if isFolder && entry.device != root.device {
                    probe.hasContentLeftOut = true
                    continue
                }
                probe.newest = max(probe.newest, Date(timeIntervalSince1970: TimeInterval(entry.modified)))
                if isFolder, let policy, probe.protectedReason == nil {
                    let inner = DiskScanner.join(dir, entry.name)
                    switch policy.verdict(for: inner) {
                    case .blocked(let reason): probe.protectedReason = reason
                    case .caution(let reason) where strict: probe.protectedReason = reason
                    default:
                        if strict && SafetyPolicy.isPhotosLibraryFolder(inner) {
                            probe.protectedReason = String(localized: "This is a whole Photos library.")
                        }
                    }
                }
                if !isFolder && entry.linkCount > 1
                    && !seen.insert(InodeKey(device: entry.device, inode: entry.inode)).inserted {
                    continue
                }
                probe.bytes += entry.allocated
                if isFolder { stack.append(DiskScanner.join(dir, entry.name)) }
            }
        }
        return probe
    }
}

// MARK: Planner

/// Works out what a rule would move to the Trash. Makes no change. Blocks while it walks, so call it off the main thread.
public struct AutoCleanPlanner: Sendable {
    public let policy: SafetyPolicy
    /// The moment "not changed for N days" counts back from.
    public let now: Date
    /// The most entries read inside one item. Past it the item is left alone, since its newest date is not known.
    public var entryCap = 400_000
    /// The Git asked whether a folder is committed. Nil when none is installed; tests set their own.
    var git: String? = GitTracking.installedGit

    /// Asks which simulators are unused or running. Tests set their own.
    var simulatorStatus: @Sendable () -> SimulatorStatus?
    /// The command lines of the running processes. Tests set their own.
    var processes: @Sendable () -> [String]?
    /// Runs `simctl delete` for a simulator a rule deletes permanently.
    var simulators: XcodeSimulatorSpace

    public init(policy: SafetyPolicy = SafetyPolicy(), now: Date = Date()) {
        self.policy = policy
        self.now = now
        let space = XcodeSimulatorSpace(home: policy.homePath)
        simulators = space
        simulatorStatus = { SimulatorStatus.query(space) }
        processes = { RunningProcesses.commands() }
    }

    /// True for the presets whose items are devices that may be running: they are checked against `simctl` and `ps`.
    static func isDevicePreset(_ preset: AutoCleanPreset) -> Bool {
        preset == .xcodeSimulators || preset == .androidEmulators
    }

    /// What runs now, for a device preset; empty otherwise.
    func snapshot(for rule: AutoCleanRule) -> DeviceSnapshot {
        guard Self.isDevicePreset(rule.preset) else { return DeviceSnapshot() }
        return DeviceSnapshot(simulators: rule.preset == .xcodeSimulators ? simulatorStatus() : nil, processes: processes())
    }

    func cutoff(_ rule: AutoCleanRule) -> Date {
        now.addingTimeInterval(-Double(rule.olderThanDays) * 86_400)
    }

    public func plan(for rule: AutoCleanRule) -> AutoCleanPlan {
        var candidates: [AutoCleanCandidate] = []
        var skipped: [AutoCleanSkip] = []
        var seen = Set<String>()
        let devices = snapshot(for: rule)
        for folder in rule.folders {
            if Task.isCancelled { break }
            if let reason = AutoCleanRule.validate(folder: folder, preset: rule.preset, policy: policy) {
                skipped.append(AutoCleanSkip(path: folder, reason: reason))
                continue
            }
            for found in items(in: folder, rule: rule) where seen.insert(found.path).inserted {
                switch evaluate(found, root: folder, rule: rule, snapshot: devices) {
                case .candidate(let candidate): candidates.append(candidate)
                case .skip(let reason): skipped.append(AutoCleanSkip(path: found.path, reason: reason))
                case .ignore: break
                }
            }
        }
        candidates.sort { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path }
        return AutoCleanPlan(rule: rule, date: now, candidates: candidates, skipped: skipped)
    }

    /// A path the preset offers, before it is checked.
    struct Found {
        let path: String
        let outputKind: ProjectOutputKind?
        let projectPath: String?
    }

    /// The items the preset offers in one folder.
    func items(in folder: String, rule: AutoCleanRule) -> [Found] {
        switch rule.preset {
        case .buildArtifacts:
            var finder = OldProjectFinder(homePath: policy.homePath, now: now,
                                          minimumAge: Double(rule.olderThanDays) * 86_400)
            finder.maxDepth = rule.maxDepth
            let kinds = Set(rule.outputKinds)
            return finder.find(roots: [folder]).flatMap { project in
                project.outputs.filter { kinds.contains($0.kind) }.map {
                    Found(path: $0.path, outputKind: $0.kind, projectPath: project.path)
                }
            }
        case .xcodeDerivedData:
            return (DirectoryReader.list(path: folder) ?? [])
                .filter { $0.kind == .directory && !$0.name.hasPrefix(".") }
                .sorted { $0.name < $1.name }
                .map { Found(path: DiskScanner.join(folder, $0.name), outputKind: nil, projectPath: nil) }
        case .xcodeSimulators, .androidEmulators:
            // An Android device is its .avd folder; its .ini goes with it. Elsewhere, what is directly inside.
            let devicesOnly = rule.preset == .androidEmulators && (folder as NSString).lastPathComponent == "avd"
            return (DirectoryReader.list(path: folder) ?? [])
                .filter { !$0.name.hasPrefix(".") && !Self.ignoredNames.contains($0.name) }
                .filter { !devicesOnly || ($0.kind == .directory && $0.name.hasSuffix(".avd")) }
                .sorted { $0.name < $1.name }
                .map { Found(path: DiskScanner.join(folder, $0.name), outputKind: nil, projectPath: nil) }
        case .oldDownloads, .oldFiles:
            return (DirectoryReader.list(path: folder) ?? [])
                .filter { !$0.name.hasPrefix(".") && !Self.ignoredNames.contains($0.name) }
                .sorted { $0.name < $1.name }
                .map { Found(path: DiskScanner.join(folder, $0.name), outputKind: nil, projectPath: nil) }
        }
    }

    /// Names never offered from a plain folder: Finder's own files.
    static let ignoredNames: Set<String> = ["Icon\r", ".DS_Store", ".localized"]

    enum Verdict: Equatable {
        case candidate(AutoCleanCandidate)
        case skip(String)
        /// Not old enough, or empty: not worth a line in the plan. The reason is logged when it happens to a planned
        /// item right before it moves.
        case ignore(String)
    }

    /// Whether one item may go: it is checked the same way when planned and again right before it moves.
    func evaluate(_ found: Found, root: String, rule: AutoCleanRule, snapshot given: DeviceSnapshot? = nil) -> Verdict {
        let path = found.path
        guard let entry = DirectoryReader.entry(atPath: path) else {
            return .skip(String(localized: "The item is no longer there."))
        }
        if entry.kind == .symlink { return .skip(String(localized: "This is a link, so it is left alone.")) }
        guard entry.kind == .directory || entry.kind == .file else {
            return .ignore(String(localized: "The item changed since it was planned."))
        }
        if found.outputKind != nil || rule.preset == .xcodeDerivedData {
            guard entry.kind == .directory else { return .skip(String(localized: "The item changed since it was planned.")) }
        }
        // It must lie inside the rule's folder once links on the way are followed, on the same disk.
        guard let realRoot = SafetyPolicy.realPath(root), let real = SafetyPolicy.resolved(path),
              real != realRoot, DiskScanner.isInside(real, folder: realRoot) else {
            return .skip(String(localized: "The item is no longer inside the folder."))
        }
        guard let rootEntry = DirectoryReader.entry(atPath: realRoot), rootEntry.device == entry.device else {
            return .skip(String(localized: "This is on another disk."))
        }
        if CloudPlaceholder.isInCloudFolder(real) || CloudPlaceholder.isInCloudFolder(path) || Self.isUbiquitous(path) {
            return .skip(String(localized: "This is in a cloud folder."))
        }
        switch policy.verdict(for: path) {
        case .blocked(let reason):
            return .skip(reason)
        case .caution(let reason):
            // DerivedData and the simulators are in Library, which is caution; only their own folders are allowed, and
            // only for their presets.
            guard rule.preset == .xcodeDerivedData || Self.isDevicePreset(rule.preset) else { return .skip(reason) }
        case .allowed:
            break
        }
        // A simulator or emulator: never one that runs or is in use, and only simulators Xcode can no longer use.
        var companions: [String] = []
        if Self.isDevicePreset(rule.preset) {
            let devices = given ?? snapshot(for: rule)
            let verdict = rule.preset == .xcodeSimulators
                ? DeviceGuard.simulatorVerdict(path: path, root: root, snapshot: devices)
                : DeviceGuard.emulatorVerdict(path: path, root: root, snapshot: devices)
            if let verdict { return verdict }
            if rule.preset == .androidEmulators, let ini = DeviceGuard.iniPath(forAVD: path, root: root) {
                companions = [ini]
            }
        }
        let isBuildOutput = found.outputKind != nil
        if let projectPath = found.projectPath, let kind = found.outputKind {
            guard OldProjectFinder.hasMarker(for: kind, inProject: projectPath) else {
                return .skip(String(localized: "Its project no longer has the file that marks this as build output."))
            }
            // A package in a repository someone works on (a monorepo) is not old just because its own files are.
            let finder = OldProjectFinder(homePath: policy.homePath, now: now, minimumAge: Double(rule.olderThanDays) * 86_400)
            if let active = finder.activeEnclosingProject(of: projectPath) {
                return .skip(String(format: String(localized: "%@, which holds its project, changed recently."),
                                    (active as NSString).lastPathComponent))
            }
            // Committed to Git, it is not throwaway build output (Pods with patches, a build folder of scripts).
            switch GitTracking.tracksFiles(inside: path, home: policy.homePath, git: git) {
            case .tracked:
                return .skip(String(localized: "Git tracks files in this folder, so it is not only build output."))
            // node_modules is committed in some repositories (GitHub Actions, vendored packages), and a rule that
            // deletes permanently takes no folder Git could not vouch for.
            case .unknown where Self.oftenCommitted.contains(kind) || kind == .nodeModules || rule.deletesAnywhere:
                return .skip(String(localized: "This project uses Git, which cannot be asked whether it tracks this folder."))
            default:
                break
            }
        }
        // Folders inside are judged too: a folder holding a library or a Git repository is never taken whole. Inside
        // build output and DerivedData only what is blocked counts (packages carry their own .git folders).
        let strict = !isBuildOutput && rule.preset != .xcodeDerivedData && !Self.isDevicePreset(rule.preset)
        guard var probe = ContentProbe.walk(path, cap: entryCap, policy: policy, strict: strict) else {
            return .skip(String(localized: "The item is no longer there."))
        }
        if probe.hasContentLeftOut {
            return .skip(String(localized: "This holds cloud-only files or another disk."))
        }
        if probe.isUnreadable { return .skip(String(localized: "Part of this cannot be read.")) }
        if probe.isTruncated { return .skip(String(localized: "This holds too many files to check.")) }
        if let reason = probe.protectedReason { return .skip(reason) }
        if rule.preset == .oldDownloads || rule.preset == .oldFiles {
            // Copies, downloads and AirDrop keep the original modification date, so an item that arrived today can
            // look old. It counts by the latest of modified, added to the folder, and last opened.
            probe.newest = max(probe.newest, Self.arrivalOrUse(path))
        }
        if probe.newest > cutoff(rule) { return .ignore(String(localized: "The item was used since it was planned.")) }
        // Right before a move (no snapshot given), the walk above can take a while: ask again what runs now.
        if given == nil, Self.isDevicePreset(rule.preset) {
            let devices = snapshot(for: rule)
            let verdict = rule.preset == .xcodeSimulators
                ? DeviceGuard.simulatorVerdict(path: path, root: root, snapshot: devices)
                : DeviceGuard.emulatorVerdict(path: path, root: root, snapshot: devices)
            if let verdict { return verdict }
        }
        guard probe.bytes > 0 else { return .ignore(String(localized: "The item is empty now.")) }
        return .candidate(AutoCleanCandidate(path: path, bytes: probe.bytes, newest: probe.newest,
                                             isDirectory: entry.kind == .directory, outputKind: found.outputKind,
                                             projectPath: found.projectPath, root: root, companions: companions))
    }

    /// Output kinds that are sometimes committed to a repository. When Git cannot be asked, these are left alone.
    static let oftenCommitted: Set<ProjectOutputKind> = [.pods, .gradleBuild, .target, .composerVendor]

    /// When the item was added to its folder (or created) and when it was last opened, whichever is later.
    /// When macOS can't say, it counts as now, so an item whose age is unknown is never taken as old.
    static func arrivalOrUse(_ path: String) -> Date {
        #if canImport(Darwin)
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .creationDateKey, .contentAccessDateKey]
        guard let values = try? FileNameBytes.fileURL(path).resourceValues(forKeys: keys) else { return Date() }
        return [values.addedToDirectoryDate ?? values.creationDate, values.contentAccessDate]
            .compactMap { $0 }.max() ?? Date()
        #else
        return .distantPast
        #endif
    }

    /// True for an item iCloud keeps in sync, such as in Desktop & Documents with iCloud Drive on.
    static func isUbiquitous(_ path: String) -> Bool {
        #if canImport(Darwin)
        return (try? FileNameBytes.fileURL(path).resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
        #else
        return false
        #endif
    }

    /// Why `candidate` must not move now, or nil when it still may. Everything is checked again: the folder, the
    /// item, the safety rules, the marker, the project's own files (for build output) and the newest date inside.
    public func reasonToSkip(_ candidate: AutoCleanCandidate, rule: AutoCleanRule) -> String? {
        if let reason = AutoCleanRule.validate(folder: candidate.root, preset: rule.preset, policy: policy) { return reason }
        guard rule.folders.contains(candidate.root) else {
            return String(localized: "The folder is no longer in the rule.")
        }
        let found = Found(path: candidate.path, outputKind: candidate.outputKind, projectPath: candidate.projectPath)
        switch evaluate(found, root: candidate.root, rule: rule) {
        case .candidate(let now):
            if now.isDirectory != candidate.isDirectory { return String(localized: "The item changed since it was planned.") }
        case .skip(let reason):
            return reason
        case .ignore(let reason):
            return reason
        }
        if let project = candidate.projectPath,
           !OldProjectFinder(homePath: policy.homePath, now: now, minimumAge: Double(rule.olderThanDays) * 86_400)
               .isUntouched(projectPath: project) {
            return String(localized: "Its project changed recently.")
        }
        return nil
    }
}

// MARK: Runner

extension AutoCleanRunner {
    /// The most skipped items one log entry keeps, so the log stays small.
    public static let maximumSkipsLogged = 200

    /// Why the run must stop moving: the saved rule is gone, off (for a run by itself), or not the rule it planned with.
    static func ruleProblem(_ planned: AutoCleanRule, now current: AutoCleanRule??, checked: Bool,
                            trigger: AutoCleanTrigger) -> String? {
        guard checked else { return nil }
        guard let current = current ?? nil else { return String(localized: "The rule was removed.") }
        if (trigger == .schedule || trigger == .launch) && !current.isActive {
            return String(localized: "The rule was turned off.")
        }
        if current != planned { return String(localized: "The rule changed since this run started.") }
        return nil
    }
}

/// Runs a plan: each item is checked again right before it moves. It goes to the Trash, or is deleted permanently
/// only when its rule deletes and the user confirmed its folder for that (`AutoCleanRule.deletesPermanently(_:inRoot:)`). The run is kept in
/// the Auto Clean log and, when anything moved, in the cleanup history.
public struct AutoCleanRunner: Sendable {
    public let planner: AutoCleanPlanner
    public let trasher: Trasher
    public let history: CleanupHistory?
    public let log: AutoCleanLog?

    public init(planner: AutoCleanPlanner, trasher: Trasher = SystemTrasher(), history: CleanupHistory? = .standard,
                log: AutoCleanLog? = .standard) {
        self.planner = planner
        self.trasher = trasher
        self.history = history
        self.log = log
    }

    /// Runs `plan`. `currentRule` reads the rule as it is saved now; it is asked before every move, so a rule turned
    /// off, changed or removed while the run goes stops moving at once.
    public func run(_ plan: AutoCleanPlan, trigger: AutoCleanTrigger, currentRule: (() -> AutoCleanRule?)? = nil,
                    progress: ((AutoCleanTrashed?) -> Void)? = nil) -> AutoCleanLogEntry {
        var trashed: [AutoCleanTrashed] = []
        var skipped = plan.skipped
        var results: [CleanupResult] = []
        if plan.isBelowMinimum {
            skipped = []
        } else {
            for candidate in plan.candidates {
                if Task.isCancelled { break }
                // The slow re-check of the item first, then the saved rule, right before the item is acted on: a
                // rule turned off or switched to the Trash during the re-check stops this very item.
                if let reason = planner.reasonToSkip(candidate, rule: plan.rule)
                    ?? Self.ruleProblem(plan.rule, now: currentRule.map { $0() }, checked: currentRule != nil,
                                        trigger: trigger) {
                    skipped.append(AutoCleanSkip(path: candidate.path, reason: reason))
                    progress?(nil)
                    continue
                }
                // The rule as checked above (it matches the saved rule): delete only in the folders confirmed for it.
                let deleting = plan.rule.deletesPermanently(candidate.path, inRoot: candidate.root)
                do {
                    let destination: String?
                    if deleting && plan.rule.preset == .xcodeSimulators
                        && (candidate.root as NSString).lastPathComponent == "Devices" {
                        // A simulator is deleted by simctl, so CoreSimulator forgets it too.
                        guard planner.simulators.delete(udid: (candidate.path as NSString).lastPathComponent) == .succeeded else {
                            throw CleanupError.blocked(String(localized: "Xcode's simulator tool could not delete this simulator."))
                        }
                        destination = nil
                    } else if deleting {
                        // removeItem removes a link inside as the link, never what it points to; the item itself was
                        // just checked not to be a link, to hold no cloud-only files and no other disk.
                        try FileManager.default.removeItem(at: FileNameBytes.fileURL(candidate.path))
                        destination = nil
                    } else {
                        destination = try trasher.moveToTrash(path: candidate.path)
                    }
                    // Files that go with it (an emulator's .ini), only as plain files beside it in the rule's folder.
                    for companion in candidate.companions {
                        guard let entry = DirectoryReader.entry(atPath: companion), entry.kind == .file,
                              (companion as NSString).deletingLastPathComponent == candidate.root else { continue }
                        do {
                            if deleting { try FileManager.default.removeItem(at: FileNameBytes.fileURL(companion)) } else { _ = try trasher.moveToTrash(path: companion) }
                        } catch {
                            skipped.append(AutoCleanSkip(path: companion, reason: error.localizedDescription))
                        }
                    }
                    let moved = AutoCleanTrashed(path: candidate.path, bytes: candidate.bytes, trashedTo: destination,
                                                 deletedPermanently: deleting)
                    trashed.append(moved)
                    results.append(CleanupResult(path: candidate.path, bytes: candidate.bytes, trashedTo: destination, error: nil,
                                                 deletedPermanently: deleting))
                    progress?(moved)
                } catch {
                    skipped.append(AutoCleanSkip(path: candidate.path, reason: error.localizedDescription))
                    results.append(CleanupResult(path: candidate.path, bytes: candidate.bytes, trashedTo: nil,
                                                 error: error.localizedDescription))
                    progress?(nil)
                }            }
        }
        let date = planner.now
        let entry = AutoCleanLogEntry(date: date, ruleID: plan.rule.id, ruleTitle: plan.rule.title,
                                      preset: plan.rule.preset, trigger: trigger, trashed: trashed,
                                      skipped: Array(skipped.prefix(Self.maximumSkipsLogged)))
        if !results.isEmpty {
            try? history?.append(CleanupReport(date: date, results: results, tool: .autoClean))
        }
        try? log?.append(entry, now: date)
        return entry
    }
}
