import RoomyCore
import SwiftUI

/// Developer Space: old project builds, Docker's unused data, Xcode simulators, Homebrew's old downloads and virtual
/// machines, each in its own section that loads on its own. Nothing is removed until the person confirms.
struct DeveloperSpaceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var space = model.developerSpace

        ToolSheet {
            ToolSheetHeader(title: "Developer Space", subtitle: Text("Old builds, Docker, simulators and virtual machines"),
                            gradient: .developerSpace) {
                Image(systemName: "hammer.fill")
            } accessory: {
                ToolSheetTotal(value: Text(reclaimableTotal.bytes), caption: Text("can be freed"))
            }
        } content: {
            Group {
                if space.cleanPhase == .done {
                    celebration
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else {
                    ScrollView {
                        VStack(spacing: Space.l) {
                            ProjectsSection().entrance(index: 0)
                            DockerSection().entrance(index: 1)
                            SimulatorsSection().entrance(index: 2)
                            HomebrewSection().entrance(index: 3)
                            MachinesSection().entrance(index: 4)
                        }
                        .padding(Space.xl)
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(Motion.smooth.unless(reduceMotion), value: space.cleanPhase)
        } footer: {
            footer
        }
        .frame(minWidth: 760, idealWidth: 840, minHeight: 600, idealHeight: 720)
        .interactiveDismissDisabled(space.isBusy)
        .alert(String(format: String(localized: "Clean up %lld %@?"), space.selectedCount,
                      Plural.word(space.selectedCount, "item", "items")),
               isPresented: $space.isConfirming) {
            Button("Clean Up", role: .destructive) { space.clean() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
        .alert("Clean up Homebrew?", isPresented: $space.isConfirmingHomebrew) {
            Button("Clean Up", role: .destructive) { space.cleanHomebrew() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Homebrew removes old versions and downloads for good. The versions you use stay.")
        }
    }

    /// Everything the sheet can find that could be freed, for the header.
    private var reclaimableTotal: Int64 {
        let space = model.developerSpace
        var total = space.projects.reduce(Int64(0)) { $0 + $1.totalBytes }
        if case .ready(let usage)? = space.docker { total += usage.reclaimable }
        total += space.unavailableDevices.reduce(Int64(0)) { $0 + $1.bytes }
        if case .ready(let all)? = space.runtimes { total += all.filter(\.canDelete).reduce(Int64(0)) { $0 + $1.bytes } }
        if case .ready(let preview)? = space.homebrew { total += preview.totalBytes }
        return total
    }

    private var confirmMessage: String {
        let space = model.developerSpace
        var lines: [String] = []
        if !space.selectedOutputItems.isEmpty || !space.selectedMachineItems.isEmpty {
            lines.append(String(localized: "Project builds and virtual machines move to the Trash, so you can put them back. Rebuild project outputs with npm install, cargo build and similar commands."))
        }
        if !space.selectedDocker.isEmpty {
            lines.append(String(format: String(localized: "Docker deletes its selected data permanently, %@ in all. It can't go to the Trash."),
                                space.selectedDockerBytes.bytes))
            if space.selectedDocker.contains(.unusedVolumes) {
                lines.append(String(localized: "Volumes can hold databases and other data. Docker removes them for good."))
            }
        }
        if space.removeUnavailable || !space.selectedRuntimeItems.isEmpty {
            lines.append(String(localized: "Xcode removes simulators for good. Runtimes can be downloaded again in Xcode › Settings › Components."))
        }
        return lines.joined(separator: "\n\n")
    }

    @ViewBuilder
    private var celebration: some View {
        let space = model.developerSpace
        FreedSpaceCelebration(
            bytes: space.freedBytes,
            message: String(localized: "Done. Project builds and virtual machines are in the Trash. Docker, Xcode and Homebrew removed their own data."),
            failed: space.trashReport?.failed ?? [],
            succeeded: space.failures.isEmpty && (space.trashReport?.failed.isEmpty ?? true)
        ) {
            if !space.failures.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(space.failures, id: \.self) { line in
                        Text(line).font(.caption).foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: 460, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        let space = model.developerSpace
        HStack(spacing: 10) {
            switch space.cleanPhase {
            case .cleaning:
                ProgressView(value: Double(space.cleanedCount), total: Double(max(1, space.cleanTotal)))
                    .progressViewStyle(.linear)
                    .tint(.purple)
                    .frame(maxWidth: 220)
                    .animation(Motion.smooth.unless(reduceMotion), value: space.cleanedCount)
                Text("Please wait…")
                    .foregroundStyle(.secondary)
                Spacer()
            case .done:
                Spacer()
                Button("Show Remaining") { space.showList() }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            case .idle:
                Text(String(format: String(localized: "%lld selected · %@"), space.selectedCount, space.selectedBytes.bytes))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(Motion.quick.unless(reduceMotion), value: space.selectedBytes)
                Spacer()
                Button("Look Again") { space.find() }
                    .disabled(space.isBusy)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    space.askToClean()
                } label: {
                    Label("Clean Up…", systemImage: "sparkles")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.primaryAction(.developerSpace))
                .disabled(!space.canClean)
            }
        }
        .onDisappear { space.cancel() }
    }
}

// MARK: - Shared pieces

/// A section card: the tile, title, a one-line explanation, a trailing accessory and the section's rows.
private struct DevSection<Accessory: View, Content: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let symbol: String
    let loading: Bool
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.m) {
                IconTile(symbol: symbol, gradient: .developerSpace, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Space.s)
                if loading {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Looking…"))
                }
                accessory()
            }
            content()
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// A calm line for a tool that is not there, or a section with nothing to show.
private struct CalmNote: View {
    let symbol: String
    let text: LocalizedStringKey

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A checkbox row with its size on the right.
private struct CheckRow: View {
    let title: Text
    let detail: String?
    let bytes: Int64?
    let isOn: Binding<Bool>
    var enabled = true
    var accessibilityTitle: String

    var body: some View {
        Toggle(isOn: isOn) {
            HStack(spacing: Space.s) {
                title
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Space.s)
                if let bytes {
                    Text(bytes.bytes)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(bytes)))
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!enabled)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(isOn.wrappedValue ? Text("Selected") : Text("Not selected"))
    }
}

// MARK: - Old projects

private struct ProjectsSection: View {
    @Environment(AppModel.self) private var model
    private let shown = 60

    var body: some View {
        let space = model.developerSpace
        DevSection(title: "Old projects",
                   subtitle: "Untouched for 90 days or more. Their build outputs can be rebuilt, so they are safe to move to the Trash.",
                   symbol: "folder.badge.gearshape", loading: space.loading.contains(.projects)) {
            let total = space.projects.reduce(Int64(0)) { $0 + $1.totalBytes }
            if total > 0 {
                Text(total.bytes).font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
            }
        } content: {
            if space.projects.isEmpty {
                if !space.loading.contains(.projects) {
                    CalmNote(symbol: "checkmark.circle", text: "No old projects with build outputs were found.")
                }
            } else {
                VStack(spacing: Space.m) {
                    ForEach(space.projects.prefix(shown)) { project in
                        ProjectCard(project: project)
                            .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }
                    if space.projects.count > shown {
                        Text(String(format: String(localized: "and %lld more projects"), space.projects.count - shown))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .motion(Motion.spring, value: space.projects.map(\.path))
            }
        }
    }
}

private struct ProjectCard: View {
    @Environment(AppModel.self) private var model
    let project: OldProject

    var body: some View {
        let space = model.developerSpace
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                Text(project.name).font(.callout.weight(.semibold)).lineLimit(1)
                ForEach(project.markers, id: \.self) { kind in
                    Text(kind.label)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: Space.s)
                Text(String(format: String(localized: "Last touched %@"), space.relative(project.lastTouched)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(project.outputs) { output in
                CheckRow(title: Text(verbatim: output.name), detail: nil, bytes: output.bytes,
                         isOn: Binding(get: { space.selectedOutputs.contains(output.path) },
                                       set: { _ in space.toggleOutput(output) }),
                         enabled: space.cleanPhase != .cleaning,
                         accessibilityTitle: String(format: String(localized: "%@ in %@, %@"), output.name, project.name,
                                                    output.bytes.bytes))
            }
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.well))
    }
}

// MARK: - Docker

private struct DockerSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let space = model.developerSpace
        DevSection(title: "Docker",
                   subtitle: "Unused images, stopped containers, build cache and volumes. Docker deletes these for good.",
                   symbol: "shippingbox.fill", loading: space.loading.contains(.docker)) {
            EmptyView()
        } content: {
            switch space.docker {
            case nil:
                EmptyView()
            case .notInstalled?:
                CalmNote(symbol: "minus.circle", text: "Docker is not installed.")
            case .notRunning?:
                VStack(alignment: .leading, spacing: Space.s) {
                    CalmNote(symbol: "power", text: "Start Docker to see its space.")
                    HStack(spacing: Space.s) {
                        Button("Open Docker") { space.openDocker() }
                        Button("Try Again") { space.find() }
                            .disabled(space.isBusy)
                    }
                }
            case .ready(let usage)?:
                VStack(alignment: .leading, spacing: Space.s) {
                    dockerRow(usage, kind: .unusedImages, usage: .images, name: String(localized: "Images"))
                    dockerRow(usage, kind: .stoppedContainers, usage: .containers, name: String(localized: "Containers"))
                    dockerRow(usage, kind: .unusedVolumes, usage: .localVolumes, name: String(localized: "Volumes"))
                    Text("Volumes can hold databases and other data. Docker removes them for good.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    dockerRow(usage, kind: .buildCache, usage: .buildCache, name: String(localized: "Build cache"))
                }
            }
        }
    }

    @ViewBuilder
    private func dockerRow(_ usage: DockerUsage, kind: DockerPruneKind, usage rowKind: DockerUsageKind,
                           name: String) -> some View {
        let space = model.developerSpace
        let row = usage.row(rowKind)
        let detail = row.map { String(format: String(localized: "%lld of %lld in use"), $0.activeCount, $0.totalCount) }
        CheckRow(title: Text(verbatim: name), detail: detail, bytes: row?.reclaimable,
                 isOn: Binding(get: { space.selectedDocker.contains(kind) }, set: { _ in space.toggleDocker(kind) }),
                 enabled: space.cleanPhase != .cleaning,
                 accessibilityTitle: String(format: String(localized: "%@, %@ can be freed"), name,
                                            (row?.reclaimable ?? 0).bytes))
    }
}

// MARK: - Xcode simulators

private struct SimulatorsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let space = model.developerSpace
        DevSection(title: "Xcode simulators",
                   subtitle: "Simulators Xcode can no longer use, and old runtimes. Xcode removes them for good.",
                   symbol: "iphone", loading: space.loading.contains(.simulators)) {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: Space.s) {
                switch space.unavailable {
                case nil:
                    EmptyView()
                case .notInstalled?:
                    CalmNote(symbol: "minus.circle", text: "Xcode is not installed.")
                case .failed?:
                    CalmNote(symbol: "exclamationmark.circle", text: "Xcode did not answer, so its simulators were not read.")
                case .ready(let devices)?:
                    if devices.isEmpty {
                        CalmNote(symbol: "checkmark.circle", text: "No unavailable simulators.")
                    } else {
                        let bytes = devices.reduce(Int64(0)) { $0 + $1.bytes }
                        let label = String(format: String(localized: "Remove %lld %@"), devices.count,
                                           Plural.word(devices.count, "unavailable simulator", "unavailable simulators"))
                        CheckRow(title: Text(verbatim: label), detail: nil, bytes: bytes,
                                 isOn: Binding(get: { space.removeUnavailable }, set: { space.removeUnavailable = $0 }),
                                 enabled: space.cleanPhase != .cleaning, accessibilityTitle: label)
                    }
                }
                switch space.runtimes {
                case .ready(let all)?:
                    let old = all.filter(\.isOld)
                    ForEach(old, id: \.identifier) { runtime in
                        CheckRow(title: Text(verbatim: runtime.name), detail: runtime.canDelete ? nil : String(localized: "In use"),
                                 bytes: runtime.bytes,
                                 isOn: Binding(get: { space.selectedRuntimes.contains(runtime.identifier) },
                                               set: { _ in space.toggleRuntime(runtime) }),
                                 enabled: runtime.canDelete && space.cleanPhase != .cleaning,
                                 accessibilityTitle: String(format: String(localized: "Old runtime %@, %@"), runtime.name, runtime.bytes.bytes))
                    }
                    if old.isEmpty {
                        CalmNote(symbol: "checkmark.circle", text: "No old runtimes.")
                    } else {
                        Text("Runtimes can be downloaded again in Xcode › Settings › Components.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                default:
                    EmptyView()
                }
            }
        }
    }
}

// MARK: - Homebrew

private struct HomebrewSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let space = model.developerSpace
        DevSection(title: "Homebrew",
                   subtitle: "Old versions and downloads that Homebrew keeps. Your current versions stay.",
                   symbol: "mug.fill", loading: space.loading.contains(.homebrew) || space.homebrewCleaning) {
            if case .ready(let preview)? = space.homebrew, preview.totalBytes > 0 {
                Text(String(format: String(localized: "%@ to free"), preview.totalBytes.bytes))
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        } content: {
            switch space.homebrew {
            case nil:
                EmptyView()
            case .notInstalled?:
                CalmNote(symbol: "minus.circle", text: "Homebrew is not installed.")
            case .failed?:
                CalmNote(symbol: "exclamationmark.circle", text: "Homebrew did not answer, so it was not read.")
            case .ready(let preview)?:
                if preview.totalBytes == 0 {
                    CalmNote(symbol: "checkmark.circle", text: "Nothing old to clean up.")
                } else {
                    VStack(alignment: .leading, spacing: Space.s) {
                        DisclosureGroup(String(format: String(localized: "%lld %@"), preview.items.count,
                                               Plural.word(preview.items.count, "old item", "old items"))) {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(preview.items) { item in
                                    HStack {
                                        Text((item.path as NSString).lastPathComponent)
                                            .font(.callout)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        Text(item.bytes.bytes).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        }
                        HStack {
                            if let freed = space.homebrewFreed {
                                Text(String(format: String(localized: "Homebrew freed %@ last time."), freed.bytes))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                space.askToCleanHomebrew()
                            } label: {
                                Label("Clean up Homebrew", systemImage: "trash")
                            }
                            .disabled(space.isBusy)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Virtual machines

private struct MachinesSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let space = model.developerSpace
        DevSection(title: "Virtual machines",
                   subtitle: "Never selected for you. Tick only the ones you no longer use; they go to the Trash.",
                   symbol: "desktopcomputer", loading: space.loading.contains(.machines)) {
            EmptyView()
        } content: {
            if space.machines.isEmpty {
                if !space.loading.contains(.machines) {
                    CalmNote(symbol: "checkmark.circle", text: "No virtual machines were found.")
                }
            } else {
                VStack(alignment: .leading, spacing: Space.s) {
                    ForEach(space.machines) { machine in
                        MachineRow(machine: machine)
                    }
                }
                .motion(Motion.spring, value: space.machines.map(\.path))
            }
        }
    }
}

private struct MachineRow: View {
    @Environment(AppModel.self) private var model
    let machine: VirtualMachine

    var body: some View {
        let space = model.developerSpace
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Space.s) {
                Image(systemName: machine.app == .docker ? "shippingbox.fill" : "desktopcomputer")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                if machine.canTrash {
                    CheckRow(title: Text(verbatim: machine.name),
                             detail: machine.app.label,
                             bytes: machine.bytes,
                             isOn: Binding(get: { space.selectedMachines.contains(machine.path) },
                                           set: { _ in space.toggleMachine(machine) }),
                             enabled: space.cleanPhase != .cleaning,
                             accessibilityTitle: String(format: String(localized: "%@, %@, %@"), machine.name,
                                                        machine.app.label, machine.bytes.bytes))
                } else {
                    Text(machine.name).font(.callout)
                    Spacer(minLength: Space.s)
                    Text(machine.bytes.bytes).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            HStack(spacing: Space.s) {
                if let lastUsed = machine.lastUsed {
                    Text(String(format: String(localized: "Last used %@"), space.relative(lastUsed)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let note = machine.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, 26)
        }
    }
}

