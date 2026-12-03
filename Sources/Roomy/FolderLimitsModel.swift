import AppKit
import Observation
import RoomyCore

/// State for Folder Limits: the rules the user set, how full each folder is, the plan that would bring it back under
/// its limit, and the clean. Folders are measured and planned off the main thread. Nothing moves until the user
/// confirms in the view.
@MainActor
@Observable
final class FolderLimitsModel {
    enum CleanPhase: Equatable {
        case idle
        case cleaning
        case cleaned
    }

    /// A limit a new folder starts with: 10 GB, changed in the sheet.
    static let defaultLimitBytes: Int64 = 10_000_000_000

    /// The rules, in the order they were added.
    private(set) var rules: [FolderLimitRule] = []
    /// What is inside each folder now, by rule id.
    private(set) var usage: [UUID: Int64] = [:]
    /// The plan of each rule, made when its folder was last looked at. Nothing has moved when a plan is made.
    private(set) var plans: [UUID: FolderLimitPlan] = [:]
    /// Why a rule cannot be looked at, such as a folder that has gone.
    private(set) var problems: [UUID: String] = [:]
    /// The rules being measured or planned.
    private(set) var checking: Set<UUID> = []
    /// The rule whose plan is open, if any.
    var reviewing: UUID?
    /// The rule whose clean is waiting for the confirmation.
    var confirming: UUID?
    /// Said when a folder could not get a limit; shown in an alert.
    var addRefusal: String?

    private(set) var cleanPhase: CleanPhase = .idle
    private(set) var cleaningRule: UUID?
    private(set) var cleaningTotal = 0
    private(set) var cleanedCount = 0
    private(set) var cleanedBytes: Int64 = 0
    private(set) var cleanReport: CleanupReport?
    /// The folder's name and what was still over after the picks, for the sentence after a clean.
    private(set) var cleanedFolderName = ""
    /// The rule as it was when the last clean ran, so the result speaks of the action that really ran even if the
    /// rule is changed or removed afterwards.
    private(set) var cleanedRule: FolderLimitRule?
    private(set) var cleanedShortfall: Int64?

    @ObservationIgnored let store: FolderLimitStore
    /// The time "keep items newer than" counts back from. Tests move it.
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored var policy: SafetyPolicy = AppEnvironment.policy
    /// Moves items to the Trash. Put Back works for them.
    @ObservationIgnored var trasher: any Trasher = SystemTrasher()

    init(store: FolderLimitStore = AppEnvironment.folderLimitStore) {
        self.store = store
        rules = store.load()
    }

    var isBusy: Bool { !checking.isEmpty || cleanPhase == .cleaning }

    /// The rules that are over their limit now, by their last plan.
    var overCount: Int { rules.filter { plans[$0.id]?.isOverLimit == true }.count }

    /// What the folders hold together.
    var totalUsage: Int64 { rules.reduce(0) { $0 + (usage[$1.id] ?? 0) } }

    func rule(_ id: UUID) -> FolderLimitRule? { rules.first { $0.id == id } }

    // MARK: Looking

    /// Measures and plans every rule again, in the background.
    func refreshAll() {
        look(rules)
    }

    /// Measures and plans one rule again.
    func replan(_ id: UUID) {
        guard let rule = rule(id) else { return }
        look([rule])
    }

    /// The latest look started for each rule. A look that finishes after a newer one started is dropped, so a plan
    /// made with old settings (such as before "keep newer than" was raised) never replaces the current one.
    @ObservationIgnored private var lookGeneration: [UUID: Int] = [:]

    private func look(_ toLook: [FolderLimitRule]) {
        guard !toLook.isEmpty else { return }
        checking.formUnion(toLook.map(\.id))
        var generations: [UUID: Int] = [:]
        for rule in toLook {
            let next = (lookGeneration[rule.id] ?? 0) + 1
            lookGeneration[rule.id] = next
            generations[rule.id] = next
        }
        let planner = FolderLimitPlanner(policy: policy, now: now())
        Task.detached(priority: .userInitiated) {
            for rule in toLook {
                let result = FolderLimitsModel.plan(rule, planner: planner)
                await self.finishLook(rule, generation: generations[rule.id] ?? 0, result)
            }
        }
    }

    private nonisolated static func plan(_ rule: FolderLimitRule, planner: FolderLimitPlanner) -> Result<FolderLimitPlan, Error> {
        Result { try planner.plan(for: rule) }
    }

    private func finishLook(_ looked: FolderLimitRule, generation: Int, _ result: Result<FolderLimitPlan, Error>) {
        let id = looked.id
        // A newer look is still running, or the rule was changed or removed since: this result is stale.
        guard lookGeneration[id] == generation else { return }
        checking.remove(id)
        guard rule(id) == looked else { return }
        switch result {
        case .success(let plan):
            usage[id] = plan.totalBytes
            plans[id] = plan
            problems[id] = nil
        case .failure(let error):
            plans[id] = nil
            problems[id] = error.localizedDescription
        }
    }

    // MARK: Rules

    /// Adds a folder with a default limit. Returns false, with `addRefusal` set, when the folder cannot have a limit.
    @discardableResult
    func add(folder path: String) -> Bool {
        let standard = DiskScanner.standardize(path)
        if rules.contains(where: { $0.folderPath == standard }) {
            addRefusal = String(localized: "This folder already has a limit. Change its limit below instead.")
            return false
        }
        if let reason = FolderLimitRule.validate(folder: standard, policy: policy) {
            addRefusal = reason
            return false
        }
        let rule = FolderLimitRule(folderPath: standard, limitBytes: Self.defaultLimitBytes)
        rules.append(rule)
        save()
        look([rule])
        return true
    }

    /// Saves a changed rule and plans it again.
    func update(_ rule: FolderLimitRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }), rules[index] != rule else { return }
        rules[index] = rule
        save()
        replan(rule.id)
    }

    /// Removes a limit. Nothing in the folder is touched.
    func remove(_ id: UUID) {
        rules.removeAll { $0.id == id }
        checking.remove(id)
        lookGeneration[id] = nil
        usage[id] = nil
        plans[id] = nil
        problems[id] = nil
        if reviewing == id { reviewing = nil }
        if confirming == id { confirming = nil }
        save()
    }

    private func save() {
        try? store.save(rules)
    }

    // MARK: Cleaning

    /// Moves the items of the rule's plan to the Trash. Each is checked again first (see `FolderLimitCleaner`).
    func clean(_ id: UUID) {
        // Only a plan made with the rule as it is now, and not while a newer look is running.
        guard cleanPhase != .cleaning, !checking.contains(id), let plan = plans[id], !plan.picked.isEmpty,
              plan.rule == rule(id) else { return }
        confirming = nil
        cleanPhase = .cleaning
        cleaningRule = id
        cleaningTotal = plan.picked.count
        cleanedCount = 0
        cleanedBytes = 0
        cleanReport = nil
        cleanedFolderName = (plan.rule.folderPath as NSString).lastPathComponent
        cleanedRule = plan.rule
        cleanedShortfall = nil
        let cleaner = FolderLimitCleaner(policy: policy, trasher: trasher, history: AppEnvironment.history, now: now())
        Task.detached(priority: .userInitiated) {
            let report = await cleaner.clean(plan) { result in
                Task { @MainActor in self.advanceClean(result) }
            }
            // Measured again: a compress frees about what was estimated, not exactly that.
            let remaining = cleaner.stillOver(plan.rule)
            try? await Task.sleep(for: .milliseconds(450))
            await self.finishClean(id, report, remaining: remaining)
        }
    }

    private func advanceClean(_ result: CleanupResult) {
        // Progress hops to the main actor one item at a time; one that arrives after the end changes nothing.
        guard cleanPhase == .cleaning else { return }
        cleanedCount = min(cleanedCount + 1, cleaningTotal)
        if result.succeeded { cleanedBytes += result.bytes }
    }

    private func finishClean(_ id: UUID, _ report: CleanupReport, remaining: Int64) {
        cleanReport = report
        cleanedCount = report.results.count
        cleanedBytes = report.freedBytes
        cleanedShortfall = remaining
        cleanPhase = .cleaned
        plans[id] = nil
        replan(id)
    }

    /// Back to the list after a clean.
    func showList() {
        guard cleanPhase == .cleaned else { return }
        cleanPhase = .idle
        cleaningRule = nil
        cleanReport = nil
        reviewing = nil
    }

    // MARK: Finder

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
