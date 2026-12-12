import AppKit
import RoomyCore
import SwiftUI

extension AutoCleanPreset {
    /// The SF Symbol shown with the preset.
    var symbol: String {
        switch self {
        case .buildArtifacts: return "hammer.fill"
        case .xcodeDerivedData: return "swift"
        case .oldDownloads: return "arrow.down.circle.fill"
        case .oldFiles: return "folder.fill"
        case .xcodeSimulators: return "iphone"
        case .androidEmulators: return "smartphone"
        }
    }

    var tint: Color {
        switch self {
        case .buildArtifacts: return Color(red: 0.95, green: 0.55, blue: 0.20)
        case .xcodeDerivedData: return Color(red: 0.20, green: 0.55, blue: 0.95)
        case .oldDownloads: return Color(red: 0.25, green: 0.72, blue: 0.55)
        case .oldFiles: return FileCategory.folder.color
        case .xcodeSimulators: return Color(red: 0.45, green: 0.45, blue: 0.95)
        case .androidEmulators: return Color(red: 0.24, green: 0.66, blue: 0.36)
        }
    }

    /// One line on what a rule of this preset cleans, for the add menu and the card.
    var explanation: String {
        switch self {
        case .buildArtifacts:
            return String(localized: "node_modules, .build, Pods, target and other build output, only in projects you haven't touched for a while. A file such as package.json must prove each one is build output.")
        case .xcodeDerivedData:
            return String(localized: "Xcode's build products and indexes for projects you haven't built for a while. Xcode makes them again on the next build.")
        case .oldDownloads:
            return String(localized: "Files and folders in Downloads you haven't used for a while.")
        case .oldFiles:
            return String(localized: "Files and folders directly inside a folder you pick, that haven't changed for a while.")
        case .xcodeSimulators:
            return String(localized: "Simulators Xcode can no longer use, because their iOS version was removed, and simulator caches. Never one that is running, or while Xcode or Simulator is open.")
        case .androidEmulators:
            return String(localized: "Android virtual devices you haven't started for a while, with their settings file, and the emulator's cache. Never one that is running.")
        }
    }
}

extension AutoCleanSchedule {
    var symbol: String {
        switch self {
        case .daily: return "sun.max"
        case .weekly: return "calendar"
        case .onLaunch: return "power"
        }
    }
}

/// Auto Clean: rules that move build output and old files to the Trash by themselves, their previews, and the record
/// of what each run moved.
struct AutoCleanView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let auto = model.autoClean
        ToolSheet {
            AutoCleanHeader()
        } content: {
            VStack(spacing: 0) {
                if !auto.rules.isEmpty || !auto.shownEntries.isEmpty {
                    Picker("Section", selection: Binding(get: { auto.section }, set: { auto.section = $0 })) {
                        Text("Rules").tag(AutoCleanModel.Section.rules)
                        Text("History").tag(AutoCleanModel.Section.history)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    .padding(.top, Space.l)
                }
                ZStack {
                    switch auto.section {
                    case .rules:
                        if auto.rules.isEmpty {
                            AutoCleanEmpty()
                                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                        } else {
                            ruleList.transition(.opacity.combined(with: .move(edge: .leading)))
                        }
                    case .history:
                        AutoCleanHistory()
                            .transition(.opacity.combined(with: .move(edge: .trailing)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(Motion.smooth.unless(reduceMotion), value: auto.section)
                .animation(Motion.smooth.unless(reduceMotion), value: auto.rules.isEmpty)
            }
        } footer: {
            footer
        }
        .frame(minWidth: 800, idealWidth: 880, minHeight: 600, idealHeight: 720)
        .onAppear { auto.reloadLog() }
        .alert(String(localized: "This folder can't be cleaned automatically"),
               isPresented: Binding(get: { auto.refusal != nil }, set: { if !$0 { auto.refusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(auto.refusal ?? "")
        }
        .alert(runTitle, isPresented: Binding(get: { auto.confirmingRun != nil }, set: { if !$0 { auto.confirmingRun = nil } })) {
            Button(runDeletes ? String(localized: "Clean") : String(localized: "Move to Trash"), role: .destructive) {
                if let id = auto.confirmingRun { auto.runNow(id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(runDeletes
                 ? String(localized: "Each item is checked again first. Items in the folders you confirmed for it are deleted permanently and cannot be put back; the rest go to the Trash.")
                 : String(localized: "Each item is checked again first. Everything goes to the Trash, where Put Back restores it."))
        }
        .sheet(isPresented: Binding(get: { auto.confirmingDelete != nil }, set: { if !$0 { auto.cancelDelete() } })) {
            if let id = auto.confirmingDelete, let rule = auto.rule(id) {
                DeleteConfirmSheet(rule: rule).environment(model)
            }
        }
    }

    /// True when the rule waiting for Run Now deletes some of its items permanently.
    private var runDeletes: Bool {
        let auto = model.autoClean
        guard let id = auto.confirmingRun, let rule = auto.rule(id), let plan = auto.previews[id] else { return false }
        return plan.candidates.contains { rule.deletesPermanently($0.path, inRoot: $0.root) }
    }

    private var runTitle: String {
        let auto = model.autoClean
        guard let id = auto.confirmingRun, let plan = auto.previews[id] else { return "" }
        let count = plan.candidates.count
        if runDeletes {
            return String(format: String(localized: "Clean %lld %@ (%@)? Some are deleted permanently."), count,
                          Plural.word(count, "item", "items"), ByteFormat.string(plan.totalBytes))
        }
        return String(format: String(localized: "Move %lld %@ (%@) to the Trash?"), count, Plural.word(count, "item", "items"),
                      ByteFormat.string(plan.totalBytes))
    }

    private var ruleList: some View {
        let auto = model.autoClean
        return ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(auto.rules) { rule in
                    AutoCleanCard(rule: rule)
                        .entrance(index: auto.rules.firstIndex { $0.id == rule.id } ?? 0, offset: 12)
                }
            }
            .padding(Space.xl)
        }
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 10) {
            Label(model.autoClean.rules.contains(where: \.deletesAnywhere)
                  ? String(localized: "Items go to the Trash, except in folders you confirmed for deleting permanently. Rules run while RoomyDisk is open and in the background check.")
                  : String(localized: "Auto Clean only ever moves items to the Trash. Rules run while RoomyDisk is open and in the background check."),
                  systemImage: model.autoClean.rules.contains(where: \.deletesAnywhere) ? "exclamationmark.triangle" : "trash")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            AddRuleMenu()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }
}

// MARK: Header

private struct AutoCleanHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let auto = model.autoClean
        ToolSheetHeader(title: "Auto Clean",
                        subtitle: Text("Clean build folders and old files by themselves, on a schedule."),
                        gradient: .autoClean) {
            Image(systemName: "wand.and.sparkles")
        } accessory: {
            if auto.freedTotal > 0 {
                ToolSheetTotal(value: Text(ByteFormat.string(auto.freedTotal)),
                               caption: Text(String(localized: "freed in the last 90 days")), color: .green)
            } else if !auto.rules.isEmpty {
                ToolSheetTotal(value: Text(String(auto.activeCount)),
                               caption: Text(String(format: String(localized: "of %lld %@ on"), auto.rules.count,
                                                    Plural.word(auto.rules.count, "rule", "rules"))))
            }
        }
    }
}

// MARK: Add

private struct AddRuleMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu {
            ForEach(AutoCleanPreset.allCases, id: \.self) { preset in
                Button {
                    withAnimation(Motion.spring) { _ = model.autoClean.add(preset) }
                } label: {
                    Label(preset.label, systemImage: preset.symbol)
                }
            }
        } label: {
            Label("Add Rule", systemImage: "plus")
        }
        .fixedSize()
    }
}

// MARK: Empty

private struct AutoCleanEmpty: View {
    @Environment(AppModel.self) private var model
    @State private var spin = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(LinearGradient.autoClean.opacity(0.14))
                        .frame(width: 150, height: 150)
                    Circle()
                        .strokeBorder(LinearGradient.autoClean.opacity(0.35), style: StrokeStyle(lineWidth: 2, dash: [4, 6]))
                        .frame(width: 180, height: 180)
                        .rotationEffect(.degrees(spin ? 360 : 0))
                    Image(systemName: "wand.and.sparkles")
                        .font(.system(size: 64, weight: .semibold))
                        .foregroundStyle(LinearGradient.autoClean)
                        .symbolRenderingMode(.hierarchical)
                }
                .entrance(index: 0, offset: 8)
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.linear(duration: 40).repeatForever(autoreverses: false)) { spin = true }
                }
                Text("Keep build folders from piling up")
                    .font(.title2.weight(.semibold))
                    .entrance(index: 1, offset: 8)
                Text("Pick a preset. RoomyDisk shows what it would clean before it turns on, checks every item again right before it moves, and only ever moves to the Trash.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 500)
                    .entrance(index: 2, offset: 8)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(Array(AutoCleanPreset.allCases.enumerated()), id: \.element) { index, preset in
                        PresetTile(preset: preset)
                            .entrance(index: 3 + index, offset: 10)
                    }
                }
                .frame(maxWidth: 620)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct PresetTile: View {
    @Environment(AppModel.self) private var model
    let preset: AutoCleanPreset

    var body: some View {
        Button {
            withAnimation(Motion.spring) { _ = model.autoClean.add(preset) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: preset.symbol, gradient: .tile(preset.tint), size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(preset.label).font(.headline)
                    Text(preset.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .card()
    }
}

// MARK: Card

/// One rule: its switch, folders, settings, last run, and its preview when open.
private struct AutoCleanCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rule: AutoCleanRule

    var body: some View {
        let auto = model.autoClean
        let busy = auto.busy.contains(rule.id)
        VStack(alignment: .leading, spacing: 14) {
            header
            FoldersSection(rule: rule)
            HStack(alignment: .top, spacing: 22) {
                DaysSection(rule: rule).frame(maxWidth: .infinity, alignment: .leading)
                ScheduleSection(rule: rule).frame(maxWidth: .infinity, alignment: .leading)
            }
            if rule.preset == .buildArtifacts {
                KindsSection(rule: rule)
            }
            ActionSection(rule: rule)
            StatusLine(rule: rule)

            if auto.confirmingEnable == rule.id {
                ConfirmPanel(rule: rule)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if auto.previewing == rule.id {
                PreviewSection(rule: rule, plan: auto.previews[rule.id], busy: busy)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            HStack(spacing: 12) {
                Button {
                    if auto.previewing == rule.id && auto.confirmingEnable != rule.id {
                        auto.previewing = nil
                    } else {
                        auto.previewing = rule.id
                        auto.preview(rule.id)
                    }
                } label: {
                    Label(auto.previewing == rule.id ? "Hide Preview" : "Preview Now",
                          systemImage: auto.previewing == rule.id ? "chevron.up" : "eye")
                }
                .buttonStyle(.bordered)
                .disabled(busy || auto.confirmingEnable == rule.id)
                Button {
                    if let plan = auto.previews[rule.id], plan.rule == rule, !plan.candidates.isEmpty {
                        auto.confirmingRun = rule.id
                    } else {
                        auto.previewing = rule.id
                        auto.preview(rule.id)
                    }
                } label: {
                    Label("Run Now", systemImage: "play.fill")
                }
                .buttonStyle(.bordered)
                .disabled(busy || auto.confirmingEnable == rule.id || rule.folders.isEmpty)
                .help(rule.action == .deletePermanently
                      ? "Shows the preview first, then cleans its items after you confirm."
                      : "Shows the preview first, then moves its items to the Trash after you confirm.")
                if busy {
                    ProgressView().controlSize(.small).transition(.opacity)
                }
                Spacer()
                Button(role: .destructive) {
                    withAnimation(Motion.spring.unless(reduceMotion)) { auto.remove(rule.id) }
                } label: {
                    Label("Remove Rule", systemImage: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Removes the rule. Nothing is moved.")
            }
        }
        .padding(18)
        .card(radius: Radius.card, tint: rule.isActive ? rule.preset.tint : nil)
        .animation(Motion.smooth.unless(reduceMotion), value: auto.previewing)
        .animation(Motion.smooth.unless(reduceMotion), value: auto.confirmingEnable)
        .animation(Motion.smooth.unless(reduceMotion), value: busy)
    }

    private var header: some View {
        let auto = model.autoClean
        return HStack(spacing: 12) {
            IconTile(symbol: rule.preset.symbol, gradient: .tile(rule.preset.tint), size: 34)
                .scaleEffect(rule.isActive ? 1.06 : 1)
                .animation(Motion.bouncy.unless(reduceMotion), value: rule.isActive)
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.preset.label).font(.headline)
                Text(rule.preset.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Toggle(isOn: Binding(get: { rule.enabled && rule.confirmedAt != nil },
                                 set: { auto.setEnabled(rule.id, $0) })) {
                Text(rule.isActive ? "On" : "Off")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(rule.isActive ? Color.green : Color.secondary)
                    .contentTransition(.opacity)
            }
            .toggleStyle(.switch)
            .disabled(rule.folders.isEmpty || auto.busy.contains(rule.id))
        }
    }
}

private struct SettingLabel: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(Typo.sectionLabel)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }
}

/// The path with the home folder written as ~.
private func displayPath(_ path: String) -> String {
    let home = AppEnvironment.home
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}

private struct FoldersSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rule: AutoCleanRule

    private var editable: Bool { rule.preset == .buildArtifacts || rule.preset == .oldFiles }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel(rule.preset == .buildArtifacts ? "Project folders" : "Folder")
            FlowChips(items: rule.folders) { folder in
                HStack(spacing: 5) {
                    Image(systemName: "folder.fill").foregroundStyle(rule.preset.tint)
                    Text(displayPath(folder)).lineLimit(1).truncationMode(.middle)
                    if editable && rule.folders.count > 1 {
                        Button {
                            withAnimation(Motion.spring.unless(reduceMotion)) { model.autoClean.removeFolder(folder, from: rule.id) }
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Stops looking in this folder.")
                    }
                }
                .font(.callout)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(rule.preset.tint.opacity(0.12)))
                .contextMenu {
                    Button("Show in Finder") { model.autoClean.reveal(folder) }
                }
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            } trailing: {
                if editable {
                    Button {
                        model.autoClean.addFolders(to: rule.id)
                    } label: {
                        Label("Add Folder…", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                }
            }
            if rule.folders.isEmpty {
                Text("Add a folder to look in.").font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

/// Chips that wrap onto new lines, with an extra view at the end.
private struct FlowChips<Item: Hashable, Chip: View, Trailing: View>: View {
    let items: [Item]
    @ViewBuilder var chip: (Item) -> Chip
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(items, id: \.self) { chip($0) }
            trailing()
        }
    }
}

/// Lays its views out left to right, wrapping onto new lines.
private struct WrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += line + spacing
                x = 0
                line = 0
            }
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += line + spacing
                x = bounds.minX
                line = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            line = max(line, size.height)
        }
    }
}

private struct DaysSection: View {
    @Environment(AppModel.self) private var model
    let rule: AutoCleanRule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Not changed for")
            Stepper(value: Binding(get: { rule.olderThanDays }, set: { value in
                var copy = rule
                copy.olderThanDays = max(1, value)
                model.autoClean.update(copy)
            }), in: 1...365) {
                Text(String(format: String(localized: "%lld %@"), rule.olderThanDays, Plural.word(rule.olderThanDays, "day", "days")))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            Text(rule.preset == .buildArtifacts
                 ? String(localized: "A project is left alone when any of its files changed more recently.")
                 : String(localized: "A folder counts by the newest file inside it."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ScheduleSection: View {
    @Environment(AppModel.self) private var model
    let rule: AutoCleanRule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Runs")
            Picker("Runs", selection: Binding(get: { rule.schedule }, set: { value in
                var copy = rule
                copy.schedule = value
                model.autoClean.update(copy)
            })) {
                ForEach(AutoCleanSchedule.allCases, id: \.self) { schedule in
                    Label(schedule.label, systemImage: schedule.symbol).tag(schedule)
                }
            }
            .labelsHidden()
            .fixedSize()
            Text("A run missed while the Mac was off happens the next time RoomyDisk opens.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct KindsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rule: AutoCleanRule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Build folders")
            WrapLayout(spacing: 6) {
                ForEach(ProjectOutputKind.allCases, id: \.self) { kind in
                    let on = rule.outputKinds.contains(kind)
                    Button {
                        var copy = rule
                        if on { copy.outputKinds.removeAll { $0 == kind } } else { copy.outputKinds.append(kind) }
                        copy = AutoCleanRule(id: copy.id, preset: copy.preset, folders: copy.folders,
                                             olderThanDays: copy.olderThanDays, schedule: copy.schedule, enabled: copy.enabled,
                                             confirmedAt: copy.confirmedAt, maxDepth: copy.maxDepth,
                                             outputKinds: copy.outputKinds, minimumBytes: copy.minimumBytes,
                                             action: copy.action, deleteConfirmedFolders: copy.deleteConfirmedFolders)
                        withAnimation(Motion.quick.unless(reduceMotion)) { model.autoClean.update(copy) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            Text(kind.folderName).font(.callout.monospaced())
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(on ? Color.white : Color.primary)
                        .background(Capsule().fill(on ? AnyShapeStyle(rule.preset.tint.gradient) : AnyShapeStyle(Color.primary.opacity(0.07))))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(kind.help)
                }
            }
            Text("Turning on a new kind of folder shows the preview again before the rule runs.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

extension ProjectOutputKind {
    /// Which project file proves the folder is build output.
    var help: String {
        switch self {
        case .nodeModules, .nextBuild, .nuxtBuild: return String(localized: "Only next to package.json.")
        case .target: return String(localized: "Only next to Cargo.toml or pom.xml.")
        case .swiftBuild: return String(localized: "Only next to Package.swift.")
        case .gradleBuild, .gradleCache: return String(localized: "Only next to build.gradle.")
        case .virtualEnv, .venv, .pycache: return String(localized: "Only in a Python project.")
        case .pods: return String(localized: "Only next to Podfile.")
        case .derivedData: return String(localized: "Only next to an Xcode project.")
        case .composerVendor: return String(localized: "Only next to composer.json.")
        case .dartTool: return String(localized: "Only next to pubspec.yaml.")
        }
    }
}

/// When the rule last ran and what it freed, or when it runs next.
private struct StatusLine: View {
    @Environment(AppModel.self) private var model
    let rule: AutoCleanRule

    var body: some View {
        let auto = model.autoClean
        HStack(spacing: 14) {
            if let last = auto.lastRun(rule.id) {
                Label(String(format: String(localized: "Last run %@, freed %@"),
                             last.date.formatted(.relative(presentation: .named)), ByteFormat.string(last.freedBytes)),
                      systemImage: "clock.arrow.circlepath")
            } else {
                Label(String(localized: "Has not run yet"), systemImage: "clock")
            }
            if let next = auto.nextRun(rule) {
                Label(String(format: String(localized: "Next run %@"),
                             next <= Date() ? String(localized: "soon") : next.formatted(.relative(presentation: .named))),
                      systemImage: "calendar.badge.clock")
            } else if rule.isActive {
                Label(String(localized: "Next run when RoomyDisk opens"), systemImage: "power")
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .contentTransition(.opacity)
    }
}

// MARK: Preview

/// What a run would move now, and what it leaves alone.
private struct PreviewSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rule: AutoCleanRule
    let plan: AutoCleanPlan?
    let busy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if let run = model.autoClean.lastManualRun, run.ruleID == rule.id {
                ManualRunResult(entry: run)
                    .transition(.scale(scale: 0.95).combined(with: .opacity))
            }
            if let plan, plan.rule == rule {
                PlanList(plan: plan)
            } else if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking…").foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ManualRunResult: View {
    @Environment(AppModel.self) private var model
    let entry: AutoCleanLogEntry

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: entry.id)
            VStack(alignment: .leading, spacing: 2) {
                CountUpBytes(bytes: entry.freedBytes,
                             suffix: entry.deletedCount > 0 ? String(localized: " freed") : String(localized: " moved to the Trash"))
                    .font(.headline)
                Text(entry.deletedCount > 0
                     ? String(format: String(localized: "%lld deleted permanently, %lld moved to the Trash"),
                              entry.deletedCount, entry.trashed.count - entry.deletedCount)
                     : Plural.movedToTrash(entry.trashed.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("OK") { model.autoClean.dismissManualRun() }
                .buttonStyle(.borderless)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Color.green.opacity(0.10)))
    }
}

/// The plan's summary and items, which slide in one by one.
private struct PlanList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let plan: AutoCleanPlan

    private var summary: String {
        let count = plan.candidates.count
        let deleting = plan.candidates.filter { plan.rule.deletesPermanently($0.path, inRoot: $0.root) }
        if deleting.isEmpty {
            return String(format: String(localized: "%lld %@, %@, would go to the Trash."), count,
                          Plural.word(count, "item", "items"), ByteFormat.string(plan.totalBytes))
        }
        return String(format: String(localized: "%lld %@, %@, would be cleaned: %lld deleted permanently, the rest to the Trash."),
                      count, Plural.word(count, "item", "items"), ByteFormat.string(plan.totalBytes), deleting.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if plan.candidates.isEmpty {
                Label("Nothing to clean right now.", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            } else {
                Text(summary)
                    .font(.callout.weight(.medium))
                    .contentTransition(.numericText())
                if plan.isBelowMinimum {
                    Text(String(format: String(localized: "Less than the %@ this rule waits for, so a run moves nothing yet."),
                                ByteFormat.string(plan.rule.minimumBytes)))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                let shown = min(plan.candidates.count, Motion.listLimit)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(0..<shown, id: \.self) { index in
                        CandidateRow(candidate: plan.candidates[index], total: plan.totalBytes,
                                     deletes: plan.rule.deletesPermanently(plan.candidates[index].path, inRoot: plan.candidates[index].root))
                            .entrance(index: index, offset: 8, scale: 0.99)
                    }
                    if plan.candidates.count > shown {
                        Text(String(format: String(localized: "and %lld more"), plan.candidates.count - shown))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 10)
                    }
                }
                .animation(Motion.list(plan.candidates.count, reduceMotion), value: plan.candidates.count)
            }
            if !plan.skipped.isEmpty {
                DisclosureGroup(String(format: String(localized: "%lld left alone"), plan.skipped.count)) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(plan.skipped) { skip in
                            SkipRow(skip: skip)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

private struct CandidateRow: View {
    @Environment(AppModel.self) private var model
    let candidate: AutoCleanCandidate
    let total: Int64
    /// True when a run deletes this item permanently instead of moving it to the Trash.
    var deletes = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: candidate.isDirectory ? "folder.fill" : "doc.fill")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(displayPath(candidate.path))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(String(format: String(localized: "Last changed %@"),
                                candidate.newest.formatted(date: .abbreviated, time: .omitted)))
                        .foregroundStyle(.secondary)
                    if deletes {
                        Label("Deleted permanently", systemImage: "xmark.bin.fill")
                            .foregroundStyle(.red)
                    }
                }
                .font(.caption)
            }
            Spacer(minLength: 12)
            // A small bar of the item's share of the plan.
            Capsule()
                .fill(Color.primary.opacity(0.08))
                .frame(width: 60, height: 5)
                .overlay(alignment: .leading) {
                    Capsule().fill(LinearGradient.autoClean)
                        .frame(width: total > 0 ? max(3, 60 * CGFloat(candidate.bytes) / CGFloat(total)) : 0, height: 5)
                }
            Text(ByteFormat.string(candidate.bytes))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 64, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? Color.primary.opacity(0.05) : .clear))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Show in Finder") { model.autoClean.reveal(candidate.path) }
        }
        .transition(.opacity.combined(with: .move(edge: .leading)))
    }
}

private struct SkipRow: View {
    let skip: AutoCleanSkip

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(displayPath(skip.path)).lineLimit(1).truncationMode(.middle)
                Text(skip.reason).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}

/// Shown when a rule is turned on for the first time: the preview, and Turn On or Cancel.
private struct ConfirmPanel: View {
    @Environment(AppModel.self) private var model
    let rule: AutoCleanRule

    var body: some View {
        let auto = model.autoClean
        let plan = auto.previews[rule.id].flatMap { $0.rule == rule ? $0 : nil }
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Label("Turn on Auto Clean for this rule?", systemImage: "wand.and.sparkles")
                .font(.headline)
            Text(rule.deletesAnywhere
                 ? String(format: String(localized: "From now on, %@ RoomyDisk cleans what this rule finds by itself: items in %@ are deleted permanently and cannot be put back, the rest go to the Trash. Here is what it would clean today:"),
                          rule.schedule.label.lowercased(), rule.deleteConfirmedFolders.map(displayPath).joined(separator: ", "))
                 : String(format: String(localized: "From now on, %@ RoomyDisk moves what this rule finds to the Trash by itself and tells you what moved. Here is what it would move today:"),
                          rule.schedule.label.lowercased()))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let plan {
                PlanList(plan: plan)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking…").foregroundStyle(.secondary)
                }
            }
            Label(String(localized: "Later runs also move what becomes old in these folders after today, by the same rules."),
                  systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { auto.cancelEnable() }
                Button {
                    withAnimation(Motion.bouncy) { auto.confirmEnable() }
                } label: {
                    Label("Turn On", systemImage: "checkmark")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.primaryAction(.autoClean))
                .disabled(plan == nil || auto.busy.contains(rule.id))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(rule.preset.tint.opacity(0.08)))
    }
}

// MARK: Deleting permanently

/// What a run does with what it takes: the Trash, or, in folders confirmed one by one, deleting permanently.
private struct ActionSection: View {
    @Environment(AppModel.self) private var model
    let rule: AutoCleanRule

    var body: some View {
        let auto = model.autoClean
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Cleaned items")
            Picker("Cleaned items", selection: Binding(get: { rule.action }, set: { auto.setAction(rule.id, $0) })) {
                Label(AutoCleanAction.trash.label, systemImage: "trash").tag(AutoCleanAction.trash)
                Label(AutoCleanAction.deletePermanently.label, systemImage: "xmark.bin").tag(AutoCleanAction.deletePermanently)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(rule.folders.isEmpty || auto.busy.contains(rule.id))
            if rule.action == .deletePermanently {
                let confirmed = rule.deleteConfirmedFolders
                Label(String(format: String(localized: "Deleted permanently in %@. Anything found elsewhere still goes to the Trash."),
                             confirmed.map(displayPath).joined(separator: ", ")),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Change Folders…") { auto.setAction(rule.id, .deletePermanently) }
                    .buttonStyle(.link)
                    .font(.caption)
            } else {
                Text("Put Back in the Trash restores anything a run moved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Asked before a rule deletes permanently: today's preview per folder, the words that it cannot be undone, and a
/// tick for each folder. Only ticked folders delete; nothing changes until Delete Permanently is pressed.
private struct DeleteConfirmSheet: View {
    @Environment(AppModel.self) private var model
    let rule: AutoCleanRule

    var body: some View {
        let auto = model.autoClean
        let plan = auto.previews[rule.id].flatMap { $0.rule == rule ? $0 : nil }
        let busy = auto.busy.contains(rule.id)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Delete permanently instead of moving to the Trash?").font(.title3.weight(.semibold))
                    Text("This cannot be undone. Items deleted this way are not in the Trash and Put Back cannot restore them. Tick only the folders whose items you never need back.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if rule.preset == .oldDownloads || rule.preset == .oldFiles {
                Label("These are your own files, not build output that can be made again.", systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
            }
            Divider()
            if let plan {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(rule.folders, id: \.self) { folder in
                            folderRow(folder, plan: plan)
                        }
                    }
                }
                .frame(maxHeight: 320)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking…").foregroundStyle(.secondary)
                }
            }
            Text("Later runs delete what becomes old in the ticked folders after today, by the same rules. Changing the rule's folders or what it cleans asks again.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { auto.cancelDelete() }
                    .keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    auto.confirmDelete()
                } label: {
                    Text(String(format: String(localized: "Delete Permanently in %lld %@"), auto.deleteTicks.count,
                                Plural.word(auto.deleteTicks.count, "folder", "folders")))
                }
                .disabled(plan == nil || busy || auto.deleteTicks.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
    }

    private func folderRow(_ folder: String, plan: AutoCleanPlan) -> some View {
        let auto = model.autoClean
        let items = plan.candidates.filter { $0.root == folder }
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { auto.deleteTicks.contains(folder) }, set: { on in
                if on { auto.deleteTicks.insert(folder) } else { auto.deleteTicks.remove(folder) }
            })) {
                HStack {
                    Text(displayPath(folder)).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(String(format: String(localized: "%lld %@, %@ today"), items.count, Plural.word(items.count, "item", "items"),
                                ByteFormat.string(bytes)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            ForEach(items.prefix(5), id: \.path) { item in
                HStack {
                    Text(displayPath(item.path)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(ByteFormat.string(item.bytes)).monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 22)
            }
            if items.count > 5 {
                Text(String(format: String(localized: "and %lld more"), items.count - 5))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 22)
            }
        }
    }
}

// MARK: History

/// The runs that moved or left out anything, newest first, each with its items.
private struct AutoCleanHistory: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let entries = model.autoClean.shownEntries
        if entries.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text("No runs yet").font(.title3.weight(.semibold))
                Text("Each run is kept here for 90 days, with what moved and what was left alone.")
                    .foregroundStyle(.secondary)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        HistoryEntryCard(entry: entry)
                            .entrance(index: index, offset: 10)
                    }
                }
                .padding(Space.xl)
            }
        }
    }
}

private struct HistoryEntryCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entry: AutoCleanLogEntry
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(Motion.smooth.unless(reduceMotion)) { open.toggle() }
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: entry.preset.symbol, gradient: .tile(entry.preset.tint), size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.ruleTitle).font(.callout.weight(.semibold)).lineLimit(1)
                        Text(entry.date.formatted(date: .abbreviated, time: .shortened) + " · " + triggerText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ByteFormat.string(entry.freedBytes))
                            .font(.callout.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(entry.trashed.isEmpty ? Color.secondary : Color.green)
                        Text(entry.deletedCount > 0
                             ? String(format: String(localized: "%lld cleaned (%lld deleted permanently) · %lld left alone"),
                                      entry.trashed.count, entry.deletedCount, entry.skipped.count)
                             : String(format: String(localized: "%lld moved · %lld left alone"), entry.trashed.count, entry.skipped.count))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(entry.trashed) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.deletedPermanently ? "xmark.bin.fill" : "trash.fill")
                                .foregroundStyle(item.deletedPermanently ? Color.red : Color.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(displayPath(item.path)).lineLimit(1).truncationMode(.middle)
                                if item.deletedPermanently {
                                    Text("Deleted permanently, not in the Trash")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }
                            Spacer()
                            Text(ByteFormat.string(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                            if !item.deletedPermanently {
                                Button {
                                    model.autoClean.revealInTrash(item)
                                } label: {
                                    Image(systemName: "arrow.up.forward.app")
                                }
                                .buttonStyle(.borderless)
                                .help("Show in the Trash")
                            }
                        }
                        .font(.callout)
                    }
                    ForEach(entry.skipped) { skip in
                        SkipRow(skip: skip)
                    }
                }
                .padding(.leading, 40)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(14)
        .card()
    }

    private var triggerText: String {
        switch entry.trigger {
        case .schedule: return String(localized: "on schedule")
        case .launch: return String(localized: "at launch")
        case .manual: return String(localized: "Run Now")
        case .commandLine: return String(localized: "Command Line")
        }
    }
}
