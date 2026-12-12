import AppKit
import Observation
import RoomyCore

/// State for Auto Clean: the rules, the preview of each one, the record of runs, and Run Now. A rule turns on only
/// after its preview was shown and confirmed. Plans and runs happen off the main thread.
@MainActor
@Observable
final class AutoCleanModel {
    enum Section: String, CaseIterable, Identifiable {
        case rules, history
        var id: Self { self }
    }

    private(set) var rules: [AutoCleanRule] = []
    /// The runs, newest first.
    private(set) var entries: [AutoCleanLogEntry] = []
    /// The latest preview of each rule, by id.
    private(set) var previews: [UUID: AutoCleanPlan] = [:]
    /// The rules being previewed.
    private(set) var previewingNow: Set<UUID> = []
    /// The rules being run by Run Now. Kept apart from previews, so a preview that ends during a run (after a
    /// setting changed) does not mark the rule idle while its run still goes.
    private(set) var running: Set<UUID> = []
    /// The rules being previewed or run: their buttons and settings wait.
    var busy: Set<UUID> { previewingNow.union(running) }
    /// The rule whose preview is open in its card.
    var previewing: UUID?
    /// The rule waiting for the person to confirm turning it on, after its preview.
    private(set) var confirmingEnable: UUID?
    /// The rule waiting for the confirmation of Run Now.
    var confirmingRun: UUID?
    /// The last Run Now, shown in the card of its rule.
    private(set) var lastManualRun: AutoCleanLogEntry?
    var section: Section = .rules
    /// The rule whose "Delete permanently" sheet is open, and the folders ticked in it.
    var confirmingDelete: UUID?
    var deleteTicks: Set<String> = []
    /// Said when a folder could not be added; shown in an alert.
    var refusal: String?

    @ObservationIgnored let store: AutoCleanStore
    @ObservationIgnored let log: AutoCleanLog
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored var policy: SafetyPolicy = AppEnvironment.policy
    @ObservationIgnored var trasher: any Trasher = SystemTrasher()
    /// Bumped by each preview, so a preview of older settings that finishes late is dropped.
    @ObservationIgnored private var generation: [UUID: Int] = [:]

    init(store: AutoCleanStore = AppEnvironment.autoCleanStore, log: AutoCleanLog = AppEnvironment.autoCleanLog) {
        self.store = store
        self.log = log
        rules = store.load()
        if store.isDamaged {
            refusal = String(localized: "The Auto Clean rules file could not be read. A copy of it is kept next to it when you next change a rule.")
        }
        reloadLog()
    }

    func rule(_ id: UUID) -> AutoCleanRule? { rules.first { $0.id == id } }
    var isBusy: Bool { !busy.isEmpty }
    var activeCount: Int { rules.filter(\.isActive).count }
    /// The runs that moved or left out something, newest first.
    var shownEntries: [AutoCleanLogEntry] { entries.filter { !$0.isEmpty } }
    var freedTotal: Int64 { entries.reduce(0) { $0 + $1.freedBytes } }

    /// The last run of a rule, of any kind.
    func lastRun(_ id: UUID) -> AutoCleanLogEntry? { entries.first { $0.ruleID == id } }

    /// The next time a rule runs by itself, or nil when it is off or waits for a launch.
    func nextRun(_ rule: AutoCleanRule) -> Date? {
        guard rule.isActive else { return nil }
        let last = AutoCleanLog.lastRuns(in: entries, now: now())[rule.id]
        return rule.schedule.nextRun(after: last, now: now())
    }

    func reloadLog() {
        entries = log.load().reversed()
    }

    // MARK: Rules

    /// Adds a rule of `preset`. Build artifacts and old files ask for folders first; the others use their usual folder.
    /// Returns the new rule, or nil when nothing was added.
    @discardableResult
    func add(_ preset: AutoCleanPreset, folders chosen: [String]? = nil) -> AutoCleanRule? {
        var rule = AutoCleanRule.make(preset, home: AppEnvironment.home)
        if let chosen {
            rule.folders = chosen.map(DiskScanner.standardize)
        } else if preset == .buildArtifacts || preset == .oldFiles {
            // The person picks the folders; the usual project folder, when there is one, is where the panel opens.
            guard let picked = AutoCleanFolderChooser.choose(preset: preset, startingAt: rule.folders.first),
                  !picked.isEmpty else { return nil }
            rule.folders = picked.map(DiskScanner.standardize)
        }
        let refused = rule.folders.compactMap { folder in
            AutoCleanRule.validate(folder: folder, preset: preset, policy: policy).map { (folder, $0) }
        }
        rule.folders.removeAll { folder in refused.contains { $0.0 == folder } }
        var kept: [String] = []
        for folder in rule.folders {
            if let reason = AutoCleanRule.nestingProblem(folder: folder, others: kept) { refusal = reason } else { kept.append(folder) }
        }
        rule.folders = kept
        if let first = refused.first, rule.folders.isEmpty {
            refusal = first.1
            return nil
        }
        if preset != .buildArtifacts && preset != .oldFiles,
           rules.contains(where: { $0.preset == preset && $0.folders == rule.folders }) {
            refusal = String(localized: "There is already a rule like this one. Change it below instead.")
            return nil
        }
        rules.append(rule)
        save()
        previewing = rule.id
        preview(rule.id)
        return rule
    }

    /// Saves a changed rule. A change of folders or of what is cleaned turns the rule off until it is previewed again.
    func update(_ changed: AutoCleanRule) {
        guard let index = rules.firstIndex(where: { $0.id == changed.id }), rules[index] != changed else { return }
        let old = rules[index]
        var rule = changed
        let widened = rule.folders != old.folders || rule.preset != old.preset
            || !Set(rule.outputKinds).isSubset(of: Set(old.outputKinds)) || rule.olderThanDays < old.olderThanDays
            || rule.maxDepth > old.maxDepth
        if widened && old.confirmedAt != nil {
            rule = rule.needingConfirmation()
        }
        // Deleting permanently is confirmed folder by folder, and again after the folders, the action or what is
        // taken changed.
        rule = rule.clearingDeleteConfirmations(from: old)
        rules[index] = rule
        guard save() else { return }
        previews[rule.id] = nil
        if previewing == rule.id { preview(rule.id) }
    }

    /// Adds folders to a rule, after the chooser.
    func addFolders(to id: UUID) {
        guard var rule = rule(id), let picked = AutoCleanFolderChooser.choose(preset: rule.preset, startingAt: nil) else { return }
        for folder in picked.map(DiskScanner.standardize) where !rule.folders.contains(folder) {
            if let reason = AutoCleanRule.validate(folder: folder, preset: rule.preset, policy: policy)
                ?? AutoCleanRule.nestingProblem(folder: folder, others: rule.folders) {
                refusal = reason
            } else {
                rule.folders.append(folder)
            }
        }
        update(rule)
    }

    func removeFolder(_ folder: String, from id: UUID) {
        guard var rule = rule(id) else { return }
        rule.folders.removeAll { $0 == folder }
        update(rule)
    }

    /// Removes a rule. Nothing is moved.
    func remove(_ id: UUID) {
        rules.removeAll { $0.id == id }
        previews[id] = nil
        previewingNow.remove(id)
        generation[id] = nil
        if previewing == id { previewing = nil }
        if confirmingEnable == id { confirmingEnable = nil }
        if confirmingRun == id { confirmingRun = nil }
        if confirmingDelete == id { confirmingDelete = nil }
        _ = save()
    }

    /// Saves the rules. When that fails, the rules are read back from the file, so what the cards show is what the
    /// background runs use (a rule switched to the Trash or turned off must not keep deleting unseen), and it is said.
    @discardableResult
    private func save() -> Bool {
        do {
            if let backup = try store.save(rules) {
                print("roomy: auto clean: the rules file could not be read; kept a copy at \(backup)")
            }
            return true
        } catch {
            rules = store.load()
            refusal = String(format: String(localized: "The change could not be saved, so the rule is as it was: %@"),
                             error.localizedDescription)
            return false
        }
    }

    // MARK: Turning on

    /// Turns a rule on. The first time (and after its folders changed) the preview is made and shown first, and the
    /// rule turns on only when the person confirms it.
    func setEnabled(_ id: UUID, _ on: Bool) {
        guard var rule = rule(id) else { return }
        if !on {
            // Turned off, it shows its preview again before it next turns on.
            rule = rule.needingConfirmation()
            if confirmingEnable == id { confirmingEnable = nil }
            update(rule)
            return
        }
        if rule.confirmedAt != nil {
            rule.enabled = true
            update(rule)
            return
        }
        confirmingEnable = id
        previewing = id
        previews[id] = nil
        preview(id)
    }

    /// The person saw the preview and said yes.
    func confirmEnable() {
        guard let id = confirmingEnable, !busy.contains(id), var rule = rule(id), previews[id]?.rule == rule else { return }
        rule.enabled = true
        // Whole seconds, as the rules file keeps dates, so the saved rule equals this one.
        rule.confirmedAt = Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
        confirmingEnable = nil
        // Saved directly: the plan just seen is for this rule, so it needs no new confirmation.
        if let index = rules.firstIndex(where: { $0.id == id }) {
            rules[index] = rule
            save()
        }
        previews[id] = previews[id].map { AutoCleanPlan(rule: rule, date: $0.date, candidates: $0.candidates, skipped: $0.skipped) }
    }

    func cancelEnable() {
        confirmingEnable = nil
    }

    // MARK: Deleting permanently

    /// Sets what the rule does with what it takes. Back to the Trash happens at once; deleting permanently opens the
    /// sheet where each folder is confirmed after a fresh preview, and changes nothing until then.
    func setAction(_ id: UUID, _ action: AutoCleanAction) {
        guard var rule = rule(id) else { return }
        switch action {
        case .trash:
            if confirmingDelete == id { confirmingDelete = nil }
            guard rule.action != .trash else { return }
            rule.action = .trash
            rule.deleteConfirmedFolders = []
            update(rule)
        case .deletePermanently:
            deleteTicks = []
            confirmingDelete = id
            previews[id] = nil
            preview(id)
        }
    }

    /// The person ticked `deleteTicks` in the sheet, after its preview, and said yes. Only those folders delete
    /// permanently; the rule's other folders keep going to the Trash.
    func confirmDelete() {
        guard let id = confirmingDelete, !busy.contains(id), var rule = rule(id), previews[id]?.rule == rule else { return }
        let folders = rule.folders.filter { deleteTicks.contains($0) }
        guard !folders.isEmpty else { return }
        rule.action = .deletePermanently
        rule.deleteConfirmedFolders = folders
        confirmingDelete = nil
        deleteTicks = []
        // Saved directly: update() would clear the confirmations this sheet just gave.
        if let index = rules.firstIndex(where: { $0.id == id }) {
            rules[index] = rule
            save()
        }
        previews[id] = previews[id].map { AutoCleanPlan(rule: rule, date: $0.date, candidates: $0.candidates, skipped: $0.skipped) }
    }

    func cancelDelete() {
        confirmingDelete = nil
        deleteTicks = []
    }

    // MARK: Preview and Run Now

    /// Makes the rule's plan again, off the main thread. Nothing moves.
    func preview(_ id: UUID) {
        guard let rule = rule(id) else { return }
        let next = (generation[id] ?? 0) + 1
        generation[id] = next
        previewingNow.insert(id)
        let planner = AutoCleanPlanner(policy: policy, now: now())
        Task.detached(priority: .userInitiated) {
            let plan = planner.plan(for: rule)
            await self.finishPreview(plan, generation: next)
        }
    }

    private func finishPreview(_ plan: AutoCleanPlan, generation next: Int) {
        let id = plan.rule.id
        guard generation[id] == next else { return }
        previewingNow.remove(id)
        guard rule(id) == plan.rule else { return }
        previews[id] = plan
    }

    /// Runs the rule now, after the confirmation: the preview's items are checked again and moved to the Trash.
    func runNow(_ id: UUID) {
        guard let rule = rule(id), !busy.contains(id), let plan = previews[id], plan.rule == rule,
              !plan.candidates.isEmpty else { return }
        confirmingRun = nil
        if rule.folders.contains(where: { AutoCleanWatch.overlaps($0, AutoCleanWatch.busyFolders()) }) {
            refusal = String(localized: "RoomyDisk is scanning this folder. Run the rule again when the scan is done.")
            return
        }
        running.insert(id)
        let planner = AutoCleanPlanner(policy: policy, now: now())
        let runner = AutoCleanRunner(planner: planner, trasher: trasher, history: AppEnvironment.history, log: log)
        let store = self.store
        let log = self.log
        Task.detached(priority: .userInitiated) {
            // The same lock as the scheduled runs, in the app and in the background check: never two runs at once.
            guard let lock = log.lock() else {
                await self.refuseRun(id)
                return
            }
            let entry = runner.run(plan, trigger: .manual, currentRule: { store.load().first { $0.id == id } })
            log.unlock(lock)
            try? await Task.sleep(for: .milliseconds(350))
            await self.finishRun(entry)
        }
    }

    private func refuseRun(_ id: UUID) {
        running.remove(id)
        refusal = String(localized: "Auto Clean is already running its rules. Run this rule again when that is done.")
    }

    private func finishRun(_ entry: AutoCleanLogEntry) {
        running.remove(entry.ruleID)
        lastManualRun = entry
        reloadLog()
        previews[entry.ruleID] = nil
        if previewing == entry.ruleID { preview(entry.ruleID) }
    }

    func dismissManualRun() {
        lastManualRun = nil
    }

    // MARK: Finder

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Shows where an item went in the Trash, or the Trash itself when that is not known or it is gone from there.
    func revealInTrash(_ item: AutoCleanTrashed) {
        if let place = item.trashedTo, FileManager.default.fileExists(atPath: place) {
            reveal(place)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: AppEnvironment.home + "/.Trash"))
        }
    }
}

/// Picks the folders for a rule with the system's open panel. Nil when the person cancels.
@MainActor
enum AutoCleanFolderChooser {
    static func choose(preset: AutoCleanPreset, startingAt start: String?) -> [String]? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = preset == .buildArtifacts
        panel.prompt = String(localized: "Choose")
        panel.message = preset == .buildArtifacts
            ? String(localized: "Choose the folders that hold your projects, such as Developer. Only build output inside projects is ever moved.")
            : String(localized: "Choose a folder. Only items inside it that were not used for a while are moved to the Trash.")
        panel.directoryURL = URL(fileURLWithPath: start ?? AppEnvironment.home)
        guard panel.runModal() == .OK else { return nil }
        return panel.urls.map(\.path)
    }
}
