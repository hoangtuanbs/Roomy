import AppKit
import Observation
import RoomyCore

/// State for Developer Space: old project folders with rebuildable outputs, Docker's unused data, unavailable and old
/// Xcode simulators, Homebrew's old downloads, and virtual machines. Each section loads on its own. Project outputs and
/// virtual machines go to the Trash through the usual cleanup path. Docker, Xcode and Homebrew remove their data for
/// good, so the clean asks first. Nothing is removed until the person confirms.
@MainActor
@Observable
final class DeveloperSpaceModel {
    /// The parts of the sheet, each loaded on its own.
    enum Section: Hashable, CaseIterable {
        case projects, docker, simulators, homebrew, machines
    }

    enum CleanPhase: Equatable {
        case idle
        case cleaning
        case done
    }

    /// The outputs ticked when the projects load: the ones a build or install writes again without asking. Pods are not
    /// ticked, because some projects commit them.
    static let defaultOutputs: Set<ProjectOutputKind> = [
        .nodeModules, .target, .swiftBuild, .derivedData, .nextBuild, .nuxtBuild, .pycache,
    ]
    /// Docker's data ticked when the sheet opens: unused images and the build cache, which Docker can rebuild. Stopped
    /// containers and volumes are never ticked, because they can hold state and data.
    static let defaultDocker: Set<DockerPruneKind> = [.unusedImages, .buildCache]

    // MARK: Loaded data

    private(set) var loading: Set<Section> = []
    private(set) var projects: [OldProject] = []
    var selectedOutputs: Set<String> = []
    private(set) var docker: DockerUsageState?
    /// The kinds of Docker data ticked. Only counted and removed while Docker is ready (see `activeDocker`).
    var selectedDocker: Set<DockerPruneKind> = DeveloperSpaceModel.defaultDocker
    private(set) var unavailable: ToolQuery<[SimulatorDevice]>?
    private(set) var runtimes: ToolQuery<[SimulatorRuntime]>?
    var removeUnavailable = false
    var selectedRuntimes: Set<String> = []
    private(set) var homebrew: ToolQuery<HomebrewCleanupPreview>?
    /// The bytes Homebrew said it freed in its last clean, shown in its section.
    private(set) var homebrewFreed: Int64?
    private(set) var homebrewCleaning = false
    private(set) var machines: [VirtualMachine] = []
    var selectedMachines: Set<String> = []

    // MARK: Cleaning

    /// True while the Clean Up confirmation is shown. Nothing is removed until it is answered.
    var isConfirming = false
    /// True while the Homebrew confirmation is shown.
    var isConfirmingHomebrew = false
    private(set) var cleanPhase: CleanPhase = .idle
    private(set) var cleanTotal = 0
    private(set) var cleanedCount = 0
    private(set) var freedBytes: Int64 = 0
    private(set) var trashReport: CleanupReport?
    /// What could not be done in the last clean, one line each.
    private(set) var failures: [String] = []

    // MARK: Settings the screen tour and the flow test change

    /// The scan the sheet searches for projects. Nil before a scan, which means the usual folders under home.
    @ObservationIgnored var scanTree: ScanTree?
    /// Folders to search for projects instead of the scan. The flow test and the screen tour point it at a sandbox.
    @ObservationIgnored var rootsOverride: [String]?
    /// The folder the virtual machines are looked for in, instead of home. The screen tour points it at its sample.
    @ObservationIgnored var machinesOverride: String?
    /// The reference point for "untouched for". The flow test moves it on when it needs old files to look older.
    @ObservationIgnored var now: () -> Date = { Date() }

    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    let home = AppEnvironment.home

    var isBusy: Bool { !loading.isEmpty || cleanPhase == .cleaning || homebrewCleaning }

    // MARK: Sizes and counts of what is ticked

    private var outputsByPath: [String: ProjectOutput] {
        Dictionary(projects.flatMap(\.outputs).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var selectedOutputItems: [ProjectOutput] {
        outputsByPath.values.filter { selectedOutputs.contains($0.path) }.sorted { $0.bytes > $1.bytes }
    }

    var selectedMachineItems: [VirtualMachine] { machines.filter { $0.canTrash && selectedMachines.contains($0.path) } }

    /// Whether Docker answered with its usage, so its section can be cleaned.
    var dockerReady: Bool {
        if case .ready? = docker { return true }
        return false
    }

    /// The Docker kinds that count and get removed: the ticked ones while Docker is ready, none otherwise.
    var activeDocker: Set<DockerPruneKind> { dockerReady ? selectedDocker : [] }

    /// Docker's reclaimable space for the kinds ticked.
    var selectedDockerBytes: Int64 {
        guard case .ready(let usage)? = docker else { return 0 }
        return activeDocker.reduce(0) { total, kind in
            total + (usage.row(kind.usageKind)?.reclaimable ?? 0)
        }
    }

    var unavailableDevices: [SimulatorDevice] {
        if case .ready(let devices) = unavailable { return devices }
        return []
    }

    var selectedRuntimeItems: [SimulatorRuntime] {
        guard case .ready(let all) = runtimes else { return [] }
        return all.filter { selectedRuntimes.contains($0.identifier) && $0.canDelete }
    }

    var selectedSimulatorBytes: Int64 {
        let devices = removeUnavailable ? unavailableDevices.reduce(0) { $0 + $1.bytes } : 0
        return devices + selectedRuntimeItems.reduce(0) { $0 + $1.bytes }
    }

    var selectedBytes: Int64 {
        selectedOutputItems.reduce(0) { $0 + $1.bytes } + selectedMachineItems.reduce(0) { $0 + $1.bytes }
            + selectedDockerBytes + selectedSimulatorBytes
    }

    var selectedCount: Int {
        selectedOutputItems.count + selectedMachineItems.count + activeDocker.count
            + (removeUnavailable && !unavailableDevices.isEmpty ? 1 : 0) + selectedRuntimeItems.count
    }

    /// Whether the Clean Up button has anything to do.
    var canClean: Bool { cleanPhase != .cleaning && !isBusy && selectedCount > 0 }

    /// The paths that go to the Trash: ticked outputs, and ticked virtual machines with the files that go with them.
    private var trashPaths: [String] {
        selectedOutputItems.map(\.path) + selectedMachineItems.flatMap { [$0.path] + $0.companionPaths }
    }

    // MARK: Looking

    /// Looks at every section at once, unless a look or a clean is already running. `usingScan` lets the scan in
    /// memory find the projects; a refresh reads the disk instead, because the scan may be older than the files.
    func find(usingScan: Bool = false) {
        guard !isBusy else { return }
        cancelLoads()
        loading = Set(Section.allCases)
        let tree = usingScan ? scanTree : nil
        let roots = rootsOverride
        let now = now()
        let home = home
        let machinesHome = machinesOverride ?? home
        let runner = AppEnvironment.toolRunner
        let exists = AppEnvironment.toolExists
        let pathExists = AppEnvironment.pathExists
        let linkTarget = AppEnvironment.xcodeSelectLinkTarget

        load(.projects, { () -> [OldProject] in
            let finder = OldProjectFinder(homePath: home, now: now)
            if let roots { return finder.find(roots: roots) }
            if let tree { return finder.find(in: tree) }
            return finder.find(roots: nil)
        }) { found in
            self.projects = found
            self.selectedOutputs = Set(found.flatMap(\.outputs).filter { Self.defaultOutputs.contains($0.kind) }.map(\.path))
        }

        load(.docker, { DockerSpace(home: home, runner: runner, exists: exists).usage() }) { state in
            self.docker = state
            if case .ready = state { self.selectedDocker = Self.defaultDocker } else { self.selectedDocker = [] }
        }

        load(.simulators, { () -> (ToolQuery<[SimulatorDevice]>, ToolQuery<[SimulatorRuntime]>) in
            let xcode = XcodeSimulatorSpace(home: home, runner: runner, exists: pathExists, linkTarget: linkTarget)
            return (xcode.unavailableDevices(), xcode.runtimes())
        }) { result in
            self.unavailable = result.0
            self.runtimes = result.1
            self.removeUnavailable = false
            self.selectedRuntimes = []
        }

        load(.homebrew, { HomebrewCleanup(runner: runner, exists: exists).preview() }) { preview in
            self.homebrew = preview
        }

        load(.machines, { () -> [VirtualMachine] in
            VirtualMachineFinder(homePath: machinesHome, runner: runner).find().sorted { $0.bytes > $1.bytes }
        }) { found in
            self.machines = found
            self.selectedMachines = []
        }
    }

    /// Runs one look in the background and applies its result on the main actor when it finishes.
    private func load<Value: Sendable>(_ section: Section, _ work: @escaping @Sendable () -> Value,
                                       _ apply: @escaping (Value) -> Void) {
        tasks.append(Task {
            let value = await Task.detached(priority: .userInitiated) { work() }.value
            guard !Task.isCancelled else { return }
            apply(value)
            self.loading.remove(section)
        })
    }

    private func cancelLoads() {
        tasks.forEach { $0.cancel() }
        tasks = []
        loading = []
    }

    /// Stops any look still running, such as when the sheet closes.
    func cancel() {
        cancelLoads()
    }

    // MARK: Ticking

    func toggleOutput(_ output: ProjectOutput) {
        guard cleanPhase != .cleaning else { return }
        if selectedOutputs.contains(output.path) { selectedOutputs.remove(output.path) } else { selectedOutputs.insert(output.path) }
    }

    func toggleMachine(_ machine: VirtualMachine) {
        guard machine.canTrash, cleanPhase != .cleaning else { return }
        if selectedMachines.contains(machine.path) { selectedMachines.remove(machine.path) } else { selectedMachines.insert(machine.path) }
    }

    func toggleDocker(_ kind: DockerPruneKind) {
        guard dockerReady, cleanPhase != .cleaning else { return }
        if selectedDocker.contains(kind) { selectedDocker.remove(kind) } else { selectedDocker.insert(kind) }
    }

    func toggleRuntime(_ runtime: SimulatorRuntime) {
        guard runtime.canDelete else { return }
        if selectedRuntimes.contains(runtime.identifier) { selectedRuntimes.remove(runtime.identifier) } else { selectedRuntimes.insert(runtime.identifier) }
    }

    // MARK: Cleaning

    /// Asks before anything is removed.
    func askToClean() {
        guard canClean else { return }
        isConfirming = true
    }

    /// Removes what is ticked: the Trash items first, then Docker, then the simulators. Each step can fail alone.
    /// Does nothing unless the person has confirmed the clean (`askToClean`).
    func clean() {
        guard isConfirming, canClean else { return }
        isConfirming = false
        let paths = trashPaths
        let sizes = Dictionary(
            selectedOutputItems.map { ($0.path, $0.bytes) } + selectedMachineItems.map { ($0.path, $0.bytes) },
            uniquingKeysWith: { first, _ in first })
        let kinds = activeDocker
        let docker = dockerSpace
        let xcode = simulatorSpace
        let devices = removeUnavailable ? unavailableDevices : []
        let runtimeItems = selectedRuntimeItems
        let steps = paths.count + (kinds.isEmpty ? 0 : 1) + (devices.isEmpty ? 0 : 1) + runtimeItems.count
        let history = AppEnvironment.history

        cleanTotal = steps
        cleanedCount = 0
        freedBytes = 0
        trashReport = nil
        failures = []
        cleanPhase = .cleaning

        tasks.append(Task {
            // What the tools removed themselves, noted in Space Freed. The Trash moves are noted by the cleanup service.
            var noted: [CleanupResult] = []
            if !paths.isEmpty {
                let report = await Task.detached {
                    let service = AppEnvironment.cleanupService(.developerSpace)
                    let plan = service.plan(paths: paths, sizeOf: { sizes[$0] ?? 0 })
                    return service.execute(plan)
                }.value
                self.trashReport = report
                self.freedBytes += report.freedBytes
                self.failures += report.failed.map { "\(($0.path as NSString).lastPathComponent): \($0.error ?? "")" }
                self.removeFromList(report.succeeded.map(\.path))
                self.cleanedCount += paths.count
            }
            if !kinds.isEmpty {
                // Docker's state is read again first: it may have stopped since the sheet looked.
                let outcome = await Task.detached { () -> ToolQuery<DockerPruneReport> in
                    guard case .ready = docker.usage() else { return .failed }
                    return docker.prune(kinds)
                }.value
                switch outcome {
                case .ready(let report):
                    self.freedBytes += report.reclaimedBytes
                    for result in report.results {
                        if result.succeeded {
                            noted.append(CleanupResult(path: "Docker/" + result.kind.label, bytes: result.reclaimedBytes,
                                                       trashedTo: nil, error: nil))
                        } else {
                            self.failures.append(String(format: String(localized: "Docker could not remove %@."), result.kind.label))
                        }
                    }
                case .notInstalled, .failed:
                    self.failures.append(String(localized: "Docker could not be cleaned."))
                }
                self.cleanedCount += 1
            }
            if !devices.isEmpty {
                let outcome = await Task.detached { xcode.deleteUnavailable() }.value
                if outcome == .succeeded {
                    self.freedBytes += devices.reduce(0) { $0 + $1.bytes }
                    noted += devices.map { CleanupResult(path: "Xcode simulators/" + $0.name, bytes: $0.bytes, trashedTo: nil, error: nil) }
                } else {
                    self.failures.append(String(localized: "Xcode could not remove the unavailable simulators."))
                }
                self.cleanedCount += 1
            }
            for runtime in runtimeItems {
                let outcome = await Task.detached { xcode.deleteRuntime(runtime.identifier) }.value
                if outcome == .succeeded {
                    self.freedBytes += runtime.bytes
                    noted.append(CleanupResult(path: "Xcode runtimes/" + runtime.name, bytes: runtime.bytes, trashedTo: nil, error: nil))
                    self.loadedRuntimeRemoved(runtime.identifier)
                } else {
                    self.failures.append(String(format: String(localized: "Xcode could not remove %@."), runtime.name))
                }
                self.cleanedCount += 1
            }
            if !noted.isEmpty {
                let report = CleanupReport(date: Date(), results: noted, tool: .developerSpace)
                await Task.detached { try? history?.append(report) }.value
            }
            self.cleanedCount = self.cleanTotal
            self.cleanPhase = .done
        })
    }

    /// Homebrew's own clean, with its own confirmation. It runs by itself because Homebrew decides what it removes.
    func askToCleanHomebrew() {
        guard !isBusy, case .ready(let preview) = homebrew, preview.totalBytes > 0 else { return }
        isConfirmingHomebrew = true
    }

    /// Runs Homebrew's clean once the person has confirmed it. Does nothing without that confirmation.
    func cleanHomebrew() {
        guard isConfirmingHomebrew, !isBusy else { return }
        isConfirmingHomebrew = false
        homebrewCleaning = true
        let brew = HomebrewCleanup(runner: AppEnvironment.toolRunner, exists: AppEnvironment.toolExists)
        let history = AppEnvironment.history
        tasks.append(Task {
            let outcome = await Task.detached { brew.run() }.value
            self.homebrewCleaning = false
            if case .ready(let bytes) = outcome {
                self.homebrewFreed = bytes
                let report = CleanupReport(date: Date(), results: [
                    CleanupResult(path: "Homebrew/old downloads", bytes: bytes, trashedTo: nil, error: nil),
                ], tool: .developerSpace)
                await Task.detached { try? history?.append(report) }.value
            }
            self.homebrew = await Task.detached { brew.preview() }.value
        })
    }

    /// Takes the cleaned outputs and virtual machines off the lists, so the rows can leave with a spring.
    private func removeFromList(_ paths: [String]) {
        let gone = Set(paths)
        projects = projects.compactMap { project in
            let kept = project.outputs.filter { !gone.contains($0.path) }
            guard !kept.isEmpty else { return nil }
            return OldProject(path: project.path, name: project.name, lastTouched: project.lastTouched,
                              markers: project.markers, outputs: kept)
        }
        selectedOutputs.subtract(gone)
        machines.removeAll { gone.contains($0.path) }
        selectedMachines.subtract(gone)
    }

    private func loadedRuntimeRemoved(_ identifier: String) {
        guard case .ready(let all) = runtimes else { return }
        runtimes = .ready(all.filter { $0.identifier != identifier })
        selectedRuntimes.remove(identifier)
    }

    /// Back to the sections after a clean, with what is left, looked at again.
    func showList() {
        guard cleanPhase == .done else { return }
        cleanPhase = .idle
        find()
    }

    private var dockerSpace: DockerSpace {
        DockerSpace(home: home, runner: AppEnvironment.toolRunner, exists: AppEnvironment.toolExists)
    }

    private var simulatorSpace: XcodeSimulatorSpace {
        XcodeSimulatorSpace(home: home, runner: AppEnvironment.toolRunner, exists: AppEnvironment.pathExists)
    }

    // MARK: Text

    /// "Last touched 5 months ago".
    func relative(_ date: Date) -> String {
        RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now())
    }

    /// The Finder, with the Trash.
    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Opens Docker.app, so its engine can start.
    func openDocker() {
        let url = URL(fileURLWithPath: "/Applications/Docker.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }
}

extension DockerPruneKind {
    /// The usage row that shows how much this kind of data takes.
    var usageKind: DockerUsageKind {
        switch self {
        case .unusedImages: return .images
        case .stoppedContainers: return .containers
        case .buildCache: return .buildCache
        case .unusedVolumes: return .localVolumes
        }
    }

    /// The name of this kind of data in the sheet, in the list of what Docker removes.
    var label: String {
        switch self {
        case .unusedImages: return String(localized: "unused images")
        case .stoppedContainers: return String(localized: "stopped containers")
        case .buildCache: return String(localized: "build cache")
        case .unusedVolumes: return String(localized: "unused volumes")
        }
    }
}
