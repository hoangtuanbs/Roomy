import AppKit
import RoomyCore
import SwiftUI

extension FolderCleaningStrategy {
    /// The SF Symbol shown with the strategy's name.
    var symbol: String {
        switch self {
        case .oldestTopLevelFirst: return "calendar.badge.clock"
        case .oldestFilesFirst: return "doc.badge.clock"
        case .largestFilesFirst: return "scalemass"
        case .largestTopLevelFirst: return "shippingbox"
        }
    }

    /// One line on what the strategy moves, shown under its name.
    var explanation: String {
        switch self {
        case .oldestTopLevelFirst:
            return String(localized: "Moves whole folders and files, starting with the one used longest ago. A folder counts by its newest file.")
        case .oldestFilesFirst:
            return String(localized: "Moves single files from anywhere inside, starting with the oldest. Folders stay in place.")
        case .largestFilesFirst:
            return String(localized: "Moves single files from anywhere inside, starting with the biggest. Folders stay in place.")
        case .largestTopLevelFirst:
            return String(localized: "Moves whole folders and files, starting with the biggest.")
        }
    }
}

extension FolderLimitAction {
    /// The SF Symbol shown with the action's name.
    var symbol: String {
        switch self {
        case .trash: return "trash"
        case .deletePermanently: return "xmark.bin"
        case .compress: return "archivebox"
        }
    }

    /// One line on what the action does, shown under its picker.
    var explanation: String {
        switch self {
        case .trash:
            return String(localized: "Moves items to the Trash. Put Back restores them.")
        case .deletePermanently:
            return String(localized: "Removes items at once. The space is freed right away, but nothing can be put back.")
        case .compress:
            return String(localized: "Zips each item next to itself and checks the archive. The original then goes to the Trash, or is deleted if you choose.")
        }
    }
}

/// Picks a folder with the system's open panel. Nil when the person cancels.
@MainActor
enum FolderChooser {
    static func chooseFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Add Limit")
        panel.message = String(localized: "Choose a folder to give a size limit. Only what is inside it is ever moved.")
        panel.directoryURL = URL(fileURLWithPath: AppEnvironment.home)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }
}

/// Folder Limits: each folder with a size limit, how full it is, what cleaning would move, and the clean.
struct FolderLimitsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let limits = model.folderLimits
        ToolSheet {
            FolderLimitsHeader()
        } content: {
            contentArea
        } footer: {
            footer
        }
        .frame(minWidth: 800, idealWidth: 880, minHeight: 600, idealHeight: 720)
        .interactiveDismissDisabled(limits.isBusy)
        .alert(String(localized: "This folder can't have a limit"),
               isPresented: Binding(get: { limits.addRefusal != nil }, set: { if !$0 { limits.addRefusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(limits.addRefusal ?? "")
        }
        .alert(confirmTitle,
               isPresented: Binding(get: { limits.confirming != nil }, set: { if !$0 { limits.confirming = nil } })) {
            Button(confirmButtonTitle, role: confirmRole) {
                if let id = limits.confirming { limits.clean(id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    private var confirmingPlan: FolderLimitPlan? {
        guard let id = model.folderLimits.confirming else { return nil }
        return model.folderLimits.plans[id]
    }

    private var confirmTitle: String {
        let count = confirmingPlan?.picked.count ?? 0
        let noun = Plural.word(count, "item", "items")
        switch confirmingPlan?.rule.action ?? .trash {
        case .trash: return String(format: String(localized: "Move %lld %@ to the Trash?"), count, noun)
        case .deletePermanently: return String(format: String(localized: "Delete %lld %@ now?"), count, noun)
        case .compress: return String(format: String(localized: "Compress %lld %@?"), count, noun)
        }
    }

    private var confirmButtonTitle: String {
        let count = confirmingPlan?.picked.count ?? 0
        let noun = Plural.word(count, "item", "items")
        switch confirmingPlan?.rule.action ?? .trash {
        case .trash: return String(localized: "Move to Trash")
        case .deletePermanently: return String(format: String(localized: "Delete %lld %@"), count, noun)
        case .compress: return String(format: String(localized: "Compress %lld %@"), count, noun)
        }
    }

    /// Destructive for the actions that move to the Trash or remove items for good; a plain button for a compress that
    /// keeps the originals in the Trash.
    private var confirmRole: ButtonRole? {
        guard let rule = confirmingPlan?.rule else { return .destructive }
        return rule.action == .compress && !rule.compressThenDeleteOriginal ? nil : .destructive
    }

    private var confirmMessage: String {
        guard let plan = confirmingPlan else { return "" }
        let name = (plan.rule.folderPath as NSString).lastPathComponent
        switch plan.rule.action {
        case .trash:
            return String(format: String(localized: "About %@ will be freed from %@. Anything can be put back from the Trash. Nothing else in the folder is touched."),
                          ByteFormat.string(plan.pickedBytes), name)
        case .deletePermanently:
            return String(format: String(localized: "About %@ will be freed from %@. Deleted items can't be put back. Nothing else in the folder is touched."),
                          ByteFormat.string(plan.pickedBytes), name)
        case .compress:
            if plan.rule.compressThenDeleteOriginal {
                return String(format: String(localized: "Each item is zipped next to itself and checked. Then its original is deleted, so about %@ is freed from %@."),
                              ByteFormat.string(plan.estimatedFreedBytes), name)
            }
            return String(format: String(localized: "Each item is zipped next to itself and checked. Then its original goes to the Trash, so about %@ is saved in %@."),
                          ByteFormat.string(plan.estimatedFreedBytes), name)
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        let limits = model.folderLimits
        ZStack {
            switch limits.cleanPhase {
            case .cleaned:
                cleanedView
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            case .cleaning:
                cleaningView
                    .transition(.opacity)
            case .idle:
                if limits.rules.isEmpty {
                    FolderLimitsEmpty()
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                } else {
                    ruleList
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Motion.smooth.unless(reduceMotion), value: limits.cleanPhase)
    }

    private var ruleList: some View {
        let limits = model.folderLimits
        return ScrollView {
            LazyVStack(spacing: 14) {
                // Iterates the rules themselves: indexing the array in the body can read a stale index
                // when a rule is removed while the sheet is still on screen.
                ForEach(limits.rules) { rule in
                    FolderLimitCard(rule: rule)
                        .entrance(index: limits.rules.firstIndex { $0.id == rule.id } ?? 0, offset: 12)
                }
            }
            .padding(Space.xl)
        }
    }

    private var cleaningView: some View {
        let limits = model.folderLimits
        let total = max(1, limits.cleaningTotal)
        return VStack(spacing: 14) {
            ProgressView(value: Double(limits.cleanedCount), total: Double(total))
                .progressViewStyle(.linear)
                .frame(maxWidth: 320)
                .animation(Motion.smooth.unless(reduceMotion), value: limits.cleanedCount)
            Text(String(format: String(localized: "Moving %lld of %lld…"), min(limits.cleanedCount + 1, total), total))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(32)
    }

    @ViewBuilder
    private var cleanedView: some View {
        let limits = model.folderLimits
        let report = limits.cleanReport
        let count = report?.succeeded.count ?? 0
        let folderName = limits.cleanedFolderName
        VStack(spacing: 14) {
            FreedSpaceCelebration(
                bytes: limits.cleanedBytes,
                message: cleanedMessage(count: count, folderName: folderName),
                failed: report?.failed ?? [],
                succeeded: count > 0 || (report?.failed.isEmpty ?? true),
                suffix: cleanedSuffix,
                extra: { EmptyView() }
            )
            if let shortfall = limits.cleanedShortfall, shortfall > 0 {
                Label(String(format: String(localized: "Still %@ over the limit: the items allowed were not enough."),
                             ByteFormat.string(shortfall)),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// The action that ran last, from the rule as it was when the clean ran.
    private var cleanedAction: FolderLimitAction {
        model.folderLimits.cleanedRule?.action ?? .trash
    }

    private func cleanedMessage(count: Int, folderName: String) -> String {
        let noun = Plural.word(count, "item", "items")
        switch cleanedAction {
        case .trash:
            return String(format: String(localized: "Moved %lld %@ from %@ to the Trash. Put Back restores any of them."), count, noun, folderName)
        case .deletePermanently:
            return String(format: String(localized: "Deleted %lld %@ from %@. They can't be put back."), count, noun, folderName)
        case .compress:
            let deleted = model.folderLimits.cleanedRule?.compressThenDeleteOriginal ?? false
            if deleted {
                return String(format: String(localized: "Compressed %lld %@ in %@. The originals were deleted."), count, noun, folderName)
            }
            return String(format: String(localized: "Compressed %lld %@ in %@. The originals are in the Trash, where Put Back restores them."), count, noun, folderName)
        }
    }

    private var cleanedSuffix: String {
        switch cleanedAction {
        case .trash: return String(localized: " moved to the Trash")
        case .deletePermanently: return String(localized: " deleted")
        case .compress: return String(localized: " saved by compressing")
        }
    }

    /// What the sheet says before a clean, by action.
    private func hint(_ action: FolderLimitAction) -> String {
        switch action {
        case .trash:
            return String(localized: "Nothing moves until you confirm. Items go to the Trash, where Put Back restores them.")
        case .deletePermanently:
            return String(localized: "Nothing is deleted until you confirm. Deleted items can't be put back.")
        case .compress:
            return String(localized: "Nothing changes until you confirm. Each archive is checked before its original is moved or deleted.")
        }
    }

    private func buttonTitle(_ plan: FolderLimitPlan) -> String {
        let count = plan.picked.count
        let noun = Plural.word(count, "item", "items")
        switch plan.rule.action {
        case .trash: return String(format: String(localized: "Move %lld %@ to Trash"), count, noun)
        case .deletePermanently: return String(format: String(localized: "Delete %lld %@"), count, noun)
        case .compress: return String(format: String(localized: "Compress %lld %@"), count, noun)
        }
    }

    @ViewBuilder
    private var footer: some View {
        let limits = model.folderLimits
        HStack(spacing: 10) {
            switch limits.cleanPhase {
            case .cleaned:
                Spacer()
                Button("Back to Limits") { limits.showList() }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            case .cleaning:
                Spacer()
                Text("Please wait…").foregroundStyle(.secondary)
            case .idle:
                if let id = limits.reviewing, let plan = limits.plans[id], !plan.picked.isEmpty {
                    Label(hint(plan.rule.action), systemImage: plan.rule.action.symbol)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Close") { limits.reviewing = nil }
                    Button {
                        limits.confirming = id
                    } label: {
                        Label(buttonTitle(plan), systemImage: plan.rule.action.symbol)
                            .padding(.horizontal, 6)
                            .contentTransition(.numericText())
                    }
                    .buttonStyle(.primaryAction(.folderLimits))
                    .disabled(limits.isBusy)
                } else {
                    if !limits.rules.isEmpty {
                        Label(String(localized: "Limits are checked when RoomyDisk runs and in the background."),
                              systemImage: "clock.arrow.2.circlepath")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button("Add Folder…") { addFolder() }
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    private func addFolder() {
        guard let path = FolderChooser.chooseFolder() else { return }
        model.folderLimits.add(folder: path)
    }
}

// MARK: Header

private struct FolderLimitsHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let limits = model.folderLimits
        let count = limits.rules.count
        ToolSheetHeader(title: "Folder Limits",
                        subtitle: Text("Keep folders such as Downloads under a size you choose."),
                        gradient: .folderLimits) {
            Image(systemName: "gauge.with.dots.needle.67percent")
        } accessory: {
            if count > 0 {
                ToolSheetTotal(value: Text(ByteFormat.string(limits.totalUsage)),
                               caption: Text(String(format: String(localized: "in %lld %@"), count, Plural.word(count, "folder", "folders"))),
                               color: limits.overCount > 0 ? .red : .primary)
            }
        }
    }
}

// MARK: Empty

private struct FolderLimitsEmpty: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(LinearGradient.folderLimits.opacity(0.14))
                    .frame(width: 160, height: 160)
                Circle()
                    .strokeBorder(LinearGradient.folderLimits.opacity(0.35), style: StrokeStyle(lineWidth: 2, dash: [4, 6]))
                    .frame(width: 190, height: 190)
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 70, weight: .semibold))
                    .foregroundStyle(LinearGradient.folderLimits)
                    .symbolRenderingMode(.hierarchical)
            }
            .entrance(index: 0, offset: 8)
            Text("Give a folder a size limit")
                .font(.title2.weight(.semibold))
                .entrance(index: 1, offset: 8)
            Text("Pick Downloads, a recordings folder or a build folder. When it grows past its limit, RoomyDisk shows what to move to the Trash, oldest or largest first. Nothing moves until you confirm.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480)
                .entrance(index: 2, offset: 8)
            Button {
                guard let path = FolderChooser.chooseFolder() else { return }
                model.folderLimits.add(folder: path)
            } label: {
                Label("Add Folder…", systemImage: "plus.circle.fill")
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.primaryAction(.folderLimits))
            .entrance(index: 3, offset: 8)
        }
        .padding(32)
    }
}

// MARK: Card

/// One folder with its limit: its usage, the strategy and the limit, the cleaning options, and the plan when it is open.
private struct FolderLimitCard: View {
    @Environment(AppModel.self) private var model
    let rule: FolderLimitRule

    var body: some View {
        let limits = model.folderLimits
        let plan = limits.plans[rule.id]
        VStack(alignment: .leading, spacing: 16) {
            CardHeader(rule: rule)
            if let problem = limits.problems[rule.id] {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if let used = limits.usage[rule.id] {
                UsageSection(used: used, limit: rule.limitBytes)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, alignment: .leading)
            }

            ActionSection(rule: rule)
            HStack(alignment: .top, spacing: 22) {
                StrategySection(rule: rule)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LimitSection(rule: rule)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .top, spacing: 22) {
                KeepSection(rule: rule)
                    .frame(maxWidth: .infinity, alignment: .leading)
                DatesSection(rule: rule)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            AutoCleanSection(rule: rule)

            if limits.reviewing == rule.id {
                PlanSection(rule: rule, plan: plan, checking: limits.checking.contains(rule.id))
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            HStack(spacing: 12) {
                Button {
                    if limits.reviewing == rule.id {
                        limits.reviewing = nil
                    } else {
                        limits.reviewing = rule.id
                        limits.replan(rule.id)
                    }
                } label: {
                    Label(limits.reviewing == rule.id ? "Hide Plan" : "Check Folder",
                          systemImage: limits.reviewing == rule.id ? "chevron.up" : "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .disabled(limits.checking.contains(rule.id))
                Spacer()
                Toggle("Enabled", isOn: Binding(get: { rule.enabled }, set: { value in edit { $0.enabled = value } }))
                    .toggleStyle(.switch)
                Button(role: .destructive) {
                    limits.remove(rule.id)
                } label: {
                    Label("Remove Limit", systemImage: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Removes the limit. Nothing in the folder is moved.")
            }
        }
        .padding(18)
        .card(radius: Radius.card)
        .opacity(rule.enabled ? 1 : 0.65)
    }

    /// Changes one setting of the rule and saves it; the folder is planned again.
    private func edit(_ change: (inout FolderLimitRule) -> Void) {
        var copy = rule
        change(&copy)
        model.folderLimits.update(copy)
    }
}

private struct CardHeader: View {
    let rule: FolderLimitRule

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "folder.fill", gradient: .tile(.teal), size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text((rule.folderPath as NSString).lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                Text(displayPath(rule.folderPath))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rule.folderPath)])
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
        }
    }

    /// The path with the home folder written as ~.
    private func displayPath(_ path: String) -> String {
        let home = AppEnvironment.home
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

// MARK: Usage

private struct UsageSection: View {
    let used: Int64
    let limit: Int64

    private var over: Int64 { max(0, used - limit) }
    private var ratio: Double { limit > 0 ? Double(used) / Double(limit) : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            UsageBar(used: used, limit: limit)
            HStack(alignment: .firstTextBaseline) {
                Text(String(format: String(localized: "%@ of %@"), ByteFormat.string(used), ByteFormat.string(limit)))
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Spacer()
                if over > 0 {
                    Text(String(format: String(localized: "%@ over the limit"), ByteFormat.string(over)))
                        .foregroundStyle(.red)
                } else if ratio >= 0.8 {
                    Text("Close to the limit").foregroundStyle(.orange)
                } else {
                    Text("Within the limit").foregroundStyle(.green)
                }
            }
            .font(.callout)
        }
    }
}

/// A bar that fills with a spring when it first shows. Green under 80% of the limit, orange near it. Over the limit,
/// the part up to the limit stays orange and the overflow past the dashed marker is red with moving stripes, so it is
/// plain how much has to go. The bar is drawn to 125% of the limit, so the marker is inside it even when the folder
/// is over.
struct UsageBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let used: Int64
    let limit: Int64
    @State private var shown = false

    private var ratio: Double { limit > 0 ? Double(used) / Double(limit) : 0 }
    private var color: Color { ratio >= 0.8 ? .orange : .green }

    var body: some View {
        GeometryReader { geometry in
            let scale = max(Double(limit) * 1.25, Double(used), 1)
            let width = geometry.size.width
            let height = geometry.size.height
            let fill = shown ? width * min(1, Double(used) / scale) : 0
            let marker = width * Double(limit) / scale
            let inside = min(fill, marker)
            let overflow = max(0, fill - marker)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Rectangle()
                    .fill(color.gradient)
                    .frame(width: max(0, inside))
                if overflow > 0 {
                    // Only over the limit: the stripes redraw 30 times a second while they show.
                    Rectangle()
                        .fill(Color.red.gradient)
                        .overlay(OverflowStripes(animated: !reduceMotion).opacity(0.28))
                        .frame(width: overflow)
                        .offset(x: marker)
                }
                Path { path in
                    path.move(to: CGPoint(x: marker, y: 0))
                    path.addLine(to: CGPoint(x: marker, y: height))
                }
                .stroke(Color.primary.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
            }
            .clipShape(Capsule())
            .shadow(color: overflow > 0 ? Color.red.opacity(0.35) : .clear, radius: 6)
        }
        .frame(height: 12)
        .animation(Motion.spring.unless(reduceMotion), value: shown)
        .animation(Motion.spring.unless(reduceMotion), value: used)
        .animation(Motion.spring.unless(reduceMotion), value: limit)
        .onAppear { shown = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: String(localized: "%lld percent of the limit used"), Int(min(ratio, 9.99) * 100)))
    }
}

/// Diagonal white stripes that slowly slide, drawn over the part of a bar past its limit.
private struct OverflowStripes: View {
    let animated: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animated)) { context in
            let phase = animated ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) : 0
            Canvas { canvas, size in
                let gap: CGFloat = 8
                var x = -size.height - gap + CGFloat(phase) * gap
                var path = Path()
                while x < size.width + size.height {
                    path.move(to: CGPoint(x: x, y: size.height))
                    path.addLine(to: CGPoint(x: x + size.height, y: 0))
                    x += gap
                }
                canvas.stroke(path, with: .color(.white), lineWidth: 3)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: Settings

/// What happens to the items over the limit: the action, a line on what it does and, for the actions that remove items
/// for good, a warning. Compress also has its option to delete the original.
private struct ActionSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rule: FolderLimitRule
    /// A change that would make an automatic clean remove items for good, waiting for the person to confirm it.
    @State private var pending: FolderLimitRule?

    /// Saves `copy`, but asks first when "clean automatically" is on and the change makes the background clean
    /// remove items for good, so nothing is ever deleted in the background without the person having said yes.
    private func apply(_ copy: FolderLimitRule) {
        if copy.autoClean && copy.removesForGood && !rule.removesForGood {
            pending = copy
        } else {
            model.folderLimits.update(copy)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingLabel("When over the limit")
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Picker("When over the limit", selection: Binding(get: { rule.action }, set: { value in
                    var copy = rule
                    copy.action = value
                    apply(copy)
                })) {
                    ForEach(FolderLimitAction.allCases, id: \.self) { action in
                        Label(action.label, systemImage: action.symbol).tag(action)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Text(rule.action.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if rule.action == .deletePermanently {
                Label(String(localized: "Items are deleted right away and can't be put back."), systemImage: "exclamationmark.octagon.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.red)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if rule.action == .compress {
                compressOptions
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(Motion.smooth.unless(reduceMotion), value: rule.action)
        .alert(String(localized: "Turn on automatic deleting?"),
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button(String(localized: "Turn On"), role: .destructive) {
                if let pending { model.folderLimits.update(pending) }
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text(String(localized: "Whenever the folder goes over its limit, RoomyDisk deletes items by itself, right away. Deleted items can't be put back."))
        }
    }

    private var compressOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { rule.compressThenDeleteOriginal }, set: { value in
                var copy = rule
                copy.compressThenDeleteOriginal = value
                apply(copy)
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Delete the original after compressing")
                        .font(.callout.weight(.medium))
                    if !rule.compressThenDeleteOriginal {
                        Text(String(localized: "The original goes to the Trash, where Put Back restores it."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)
            if rule.compressThenDeleteOriginal {
                Label(String(localized: "The original is deleted once its archive checks out, so the space is freed. It can't be put back."),
                      systemImage: "exclamationmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
        .animation(Motion.smooth.unless(reduceMotion), value: rule.compressThenDeleteOriginal)
    }
}

private struct StrategySection: View {
    @Environment(AppModel.self) private var model
    let rule: FolderLimitRule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Clean by")
            Picker("Clean by", selection: Binding(get: { rule.strategy }, set: { value in
                var copy = rule
                copy.strategy = value
                model.folderLimits.update(copy)
            })) {
                ForEach(FolderCleaningStrategy.allCases, id: \.self) { strategy in
                    Label(strategy.label, systemImage: strategy.symbol).tag(strategy)
                }
            }
            .labelsHidden()
            .fixedSize()
            Text(rule.strategy.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct LimitSection: View {
    @Environment(AppModel.self) private var model
    let rule: FolderLimitRule
    @State private var text = ""
    @State private var unit: LimitUnit = .gb
    @FocusState private var fieldFocused: Bool

    enum LimitUnit: String, CaseIterable, Identifiable {
        case mb, gb
        var id: String { rawValue }
        var bytes: Int64 { self == .mb ? 1_000_000 : 1_000_000_000 }
        var label: String { self == .mb ? "MB" : "GB" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Limit")
            HStack(spacing: 8) {
                TextField("Limit", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 96)
                    .focused($fieldFocused)
                    .onSubmit(commit)
                    // Clicking or tabbing away saves too, so a typed limit is not lost.
                    .onChange(of: fieldFocused) { _, focused in
                        if !focused { commit() }
                    }
                Picker("Unit", selection: $unit) {
                    ForEach(LimitUnit.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .onChange(of: unit) { _, _ in commit() }
            }
            Text("Sizes are decimal, as in Finder: 1 GB is 1,000 MB.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear(perform: show)
        // Closing the sheet while typing does not always end the focus first.
        .onDisappear { if fieldFocused { commit() } }
        .onChange(of: rule.limitBytes) { _, _ in show() }
    }

    /// Shows the limit in the unit it fits best.
    private func show() {
        let gigabytes = Double(rule.limitBytes) / 1_000_000_000
        unit = gigabytes >= 1 ? .gb : .mb
        let value = Double(rule.limitBytes) / Double(unit.bytes)
        text = value == value.rounded() ? String(Int(value)) : String(format: "%.2f", value)
    }

    /// Saves the typed limit when it is a number above zero; otherwise the old one comes back.
    private func commit() {
        let normalized = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(normalized), value > 0 else {
            show()
            return
        }
        let bytes = Int64((value * Double(unit.bytes)).rounded())
        guard bytes != rule.limitBytes else { return }
        var copy = rule
        copy.limitBytes = bytes
        model.folderLimits.update(copy)
    }
}

private struct KeepSection: View {
    @Environment(AppModel.self) private var model
    let rule: FolderLimitRule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Keep newer items")
            Stepper(value: Binding(get: { rule.keepNewerThanDays }, set: { value in
                var copy = rule
                copy.keepNewerThanDays = value
                model.folderLimits.update(copy)
            }), in: 0...365) {
                Text(keepText)
                    .monospacedDigit()
            }
            Text("Items newer than this are never moved, however far over the limit the folder is.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var keepText: String {
        let days = rule.keepNewerThanDays
        if days == 0 { return String(localized: "Off") }
        return String(format: String(localized: "Newer than %lld %@"), days, Plural.word(days, "day", "days"))
    }
}

private struct DatesSection: View {
    @Environment(AppModel.self) private var model
    let rule: FolderLimitRule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Ages come from")
            Picker("Ages come from", selection: Binding(get: { rule.dateBasis }, set: { value in
                var copy = rule
                copy.dateBasis = value
                model.folderLimits.update(copy)
            })) {
                ForEach(FolderDateBasis.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Stepper(value: Binding(get: { rule.cleanDownToPercent }, set: { value in
                var copy = rule
                copy.cleanDownToPercent = value
                model.folderLimits.update(copy)
            }), in: 50...100, step: 5) {
                Text(String(format: String(localized: "Clean down to %lld%%"), rule.cleanDownToPercent))
                    .monospacedDigit()
            }
            Text("100% goes exactly to the limit. Less leaves room, so the folder does not go over again at once.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AutoCleanSection: View {
    @Environment(AppModel.self) private var model
    let rule: FolderLimitRule
    /// Asked before "clean automatically" turns on for an action that removes items for good.
    @State private var askingDelete = false

    var body: some View {
        Toggle(isOn: Binding(get: { rule.autoClean }, set: { value in
            if value && rule.removesForGood {
                askingDelete = true
            } else {
                setAutoClean(value)
            }
        })) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Clean automatically")
                    .font(.callout.weight(.medium))
                Label(automaticNote, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(rule.removesForGood ? Color.red : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
        .alert(String(localized: "Turn on automatic deleting?"), isPresented: $askingDelete) {
            Button(String(localized: "Turn On"), role: .destructive) { setAutoClean(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(String(localized: "Whenever the folder goes over its limit, RoomyDisk deletes items by itself, right away. Deleted items can't be put back."))
        }
    }

    /// What the automatic clean does with this rule's action.
    private var automaticNote: String {
        switch rule.action {
        case .trash:
            return String(localized: "When the folder goes over, RoomyDisk moves items to the Trash by itself and tells you what moved. Nothing is deleted for good.")
        case .deletePermanently:
            return String(localized: "When the folder goes over, RoomyDisk deletes items by itself, right away, and tells you what was deleted.")
        case .compress:
            if rule.compressThenDeleteOriginal {
                return String(localized: "When the folder goes over, RoomyDisk compresses items by itself, deletes the originals, and tells you what changed.")
            }
            return String(localized: "When the folder goes over, RoomyDisk compresses items by itself and tells you what changed. The originals go to the Trash.")
        }
    }

    private func setAutoClean(_ value: Bool) {
        var copy = rule
        copy.autoClean = value
        model.folderLimits.update(copy)
    }
}

private struct SettingLabel: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(Typo.sectionLabel)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }
}

// MARK: Plan

/// What cleaning would move: the summary, the shortfall, what was left alone, and the items, which animate in one by
/// one. Space shows the selected item in Quick Look.
private struct PlanSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rule: FolderLimitRule
    let plan: FolderLimitPlan?
    let checking: Bool
    @State private var selected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if let plan {
                summary(plan)
                if !plan.picked.isEmpty {
                    itemList(plan)
                }
            } else if checking {
                ProgressView("Checking…").controlSize(.small)
            }
        }
        .focusable()
        .onKeyPress(.space) {
            previewSelected()
            return .handled
        }
    }

    @ViewBuilder
    private func summary(_ plan: FolderLimitPlan) -> some View {
        if !plan.isOverLimit {
            Label("Within the limit. Nothing to clean.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(overText(plan))
                    .font(.callout.weight(.medium))
                if plan.picked.isEmpty {
                    Label("Nothing can be moved.", systemImage: "xmark.circle")
                        .foregroundStyle(.red)
                } else {
                    Text(pickedText(plan))
                        .foregroundStyle(.secondary)
                }
                if plan.skippedAlreadyCompressed > 0 {
                    Text(String(format: String(localized: "%lld left alone: already compressed."), plan.skippedAlreadyCompressed))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if plan.shortfall > 0 {
                    Label(String(format: String(localized: "Short by %@: the items allowed are not enough to reach the limit."),
                                 ByteFormat.string(plan.shortfall)),
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if plan.skippedBlocked > 0 {
                    Text(String(format: String(localized: "%lld left alone: the safety rules block them."), plan.skippedBlocked))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if plan.skippedProtected > 0 {
                    Text(String(format: String(localized: "%lld left alone: newer than %lld days."),
                                plan.skippedProtected, rule.keepNewerThanDays))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "Over by…" for the plan, with what cleaning frees (for compress, what it saves).
    private func overText(_ plan: FolderLimitPlan) -> String {
        let over = ByteFormat.string(plan.overBy)
        let target = ByteFormat.string(plan.targetBytes)
        let needed = ByteFormat.string(plan.bytesToFree)
        if plan.rule.action == .compress {
            return String(format: String(localized: "Over by %@. Cleaning down to %@ saves about %@."), over, target, needed)
        }
        return String(format: String(localized: "Over by %@. Cleaning down to %@ frees %@."), over, target, needed)
    }

    /// How many items the plan would act on, and how big they are, in the words of its action.
    private func pickedText(_ plan: FolderLimitPlan) -> String {
        let count = plan.picked.count
        let noun = Plural.word(count, "item", "items")
        let bytes = ByteFormat.string(plan.pickedBytes)
        switch plan.rule.action {
        case .trash:
            return String(format: String(localized: "%lld %@, %@, would go to the Trash."), count, noun, bytes)
        case .deletePermanently:
            return String(format: String(localized: "%lld %@, %@, would be deleted."), count, noun, bytes)
        case .compress:
            return String(format: String(localized: "%lld %@, %@, would be compressed. About %@ can be saved."),
                          count, noun, bytes, ByteFormat.string(plan.estimatedFreedBytes))
        }
    }

    private func itemList(_ plan: FolderLimitPlan) -> some View {
        let shownCount = min(plan.picked.count, Motion.listLimit)
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(0..<shownCount, id: \.self) { index in
                row(plan.picked[index], folder: plan.rule.folderPath)
                    .entrance(index: index, offset: 8, scale: 0.99)
            }
            if plan.picked.count > shownCount {
                Text(String(format: String(localized: "and %lld more"), plan.picked.count - shownCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 10)
            }
        }
        .animation(Motion.list(plan.picked.count, reduceMotion), value: plan.picked.count)
    }

    private func row(_ item: FolderLimitCandidate, folder: String) -> some View {
        let isSelected = selected == item.path
        let relative = item.path.hasPrefix(folder + "/") ? String(item.path.dropFirst(folder.count + 1)) : item.path
        return HStack(spacing: 10) {
            Image(systemName: item.isLink ? "link" : (item.isDirectory ? "folder.fill" : "doc.fill"))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(relative)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.date.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // Offered here, but never moved by the automatic clean: say why it needs a look.
                if case .caution(let message) = item.verdict {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            Text(ByteFormat.string(item.bytes))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { selected = item.path }
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            }
        }
        .transition(.opacity.combined(with: .move(edge: .leading)))
    }

    private func previewSelected() {
        if QuickLook.shared.isVisible {
            QuickLook.shared.close()
        } else if let selected {
            QuickLook.shared.show(URL(fileURLWithPath: selected))
        }
    }
}
