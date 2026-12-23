import AppKit
import RoomyCore
import SwiftUI

/// The "Files | Folders" switch at the top of Duplicates.
struct DuplicatesModePicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var dups = model.duplicates
        Picker("Show", selection: $dups.mode) {
            Text("Files").tag(DuplicatesModel.Mode.files)
            Text("Folders").tag(DuplicatesModel.Mode.folders)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 220)
        .disabled(dups.phase == .cleaning || dups.folders.phase == .cleaning)
        .accessibilityLabel(String(localized: "Look for duplicate files or folders"))
        .padding(.top, 12)
        .padding(.bottom, 2)
    }
}

/// The Folders side of Duplicates: folders whose whole contents match another folder.
struct DuplicateFoldersContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var folders = model.duplicates.folders
        ZStack {
            switch folders.phase {
            case .idle:
                DuplicateFoldersStart()
                    .transition(.opacity)
            case .scanning, .ready, .cleaning:
                DuplicateFoldersResults()
                    .transition(.opacity)
            case .done:
                DuplicateFoldersDone()
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Motion.smooth.unless(reduceMotion), value: folders.phase)
        .sheet(isPresented: $folders.showReview) {
            DuplicateFoldersReview().environment(model)
        }
    }
}

/// The buttons under the Folders side.
struct DuplicateFoldersFooter: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void

    var body: some View {
        let dups = model.duplicates
        let folders = dups.folders
        HStack(spacing: 10) {
            switch folders.phase {
            case .idle:
                Spacer()
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
            case .scanning:
                Text("Groups appear as they are found.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    dups.cancelScan()
                    close()
                }
                .keyboardShortcut(.cancelAction)
            case .ready:
                Text("One copy of each folder is always kept.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Choose Folder…") { dups.chooseFolder() }
                if model.tree != nil {
                    Button("Scan Again") { model.findDuplicates() }
                }
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
                Button {
                    folders.showReview = true
                } label: {
                    Label("Review and Move to Trash…", systemImage: "trash").padding(.horizontal, 6)
                }
                .buttonStyle(.primaryAction(.duplicates))
                .disabled(folders.removablePairs.isEmpty)
            case .cleaning:
                Spacer()
                Text("Please wait…").foregroundStyle(.secondary)
            case .done:
                Button("Open Trash") { model.duplicates.openTrash() }
                Spacer()
                if !folders.groups.isEmpty {
                    Button("Show Remaining") { folders.showRemaining() }
                }
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// The selected total at the top right of the header, for the Folders side.
struct DuplicateFoldersHeaderTotal: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let folders = model.duplicates.folders
        let count = folders.selectedFolders.count
        VStack(alignment: .trailing, spacing: 2) {
            Text(folders.selectedBytes.bytes)
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(folders.selectedBytes)))
                .animation(Motion.quick.unless(reduceMotion), value: folders.selectedBytes)
            Text("\(count) \(Plural.word(count, "folder", "folders")) selected")
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
                .animation(Motion.quick.unless(reduceMotion), value: count)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: String(localized: "%@ selected in %lld %@"), folders.selectedBytes.bytes,
                                   count, Plural.word(count, "folder", "folders")))
    }
}

private struct DuplicateFoldersStart: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("Choose where to look", systemImage: "folder.badge.questionmark")
        } description: {
            Text("Scan a folder or disk in the main window first, or choose a folder here.")
        } actions: {
            Button("Choose Folder…") { model.duplicates.chooseFolder() }
                .buttonStyle(.primaryAction(.duplicates))
        }
    }
}

private struct DuplicateFoldersResults: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let folders = model.duplicates.folders
        if let message = folders.errorMessage {
            ContentUnavailableView("Could not look for duplicate folders", systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        } else if folders.phase == .ready && folders.groups.isEmpty {
            ContentUnavailableView(
                "No duplicate folders",
                systemImage: "checkmark.seal",
                description: Text("No folders of 1 MB or more hold exactly the same files as another folder. Packages, libraries, cloud-only folders and protected places are not checked.")
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if folders.phase == .scanning {
                        DuplicateFoldersSearching()
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    } else if !folders.groups.isEmpty {
                        DuplicateFoldersSummary()
                            .transition(.opacity)
                    }
                    ForEach(Array(folders.groups.enumerated()), id: \.element.id) { index, group in
                        DuplicateFolderCard(group: group, index: index)
                            .transition(reduceMotion ? .opacity : .asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .scale(scale: 0.6, anchor: .top).combined(with: .opacity)))
                    }
                }
                .padding(16)
                .animation(Motion.spring.unless(reduceMotion), value: folders.groups.map(\.id))
                .animation(Motion.smooth.unless(reduceMotion), value: folders.phase)
            }
        }
    }
}

/// The progress ring shown above the groups while folders are compared.
private struct DuplicateFoldersSearching: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false
    @State private var stacked = false

    var body: some View {
        let progress = model.duplicates.folders.progress
        HStack(spacing: 16) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.08), lineWidth: 6)
                Circle()
                    .trim(from: 0, to: max(0.02, progress.fraction))
                    .stroke(LinearGradient.duplicates, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(Motion.smooth.unless(reduceMotion), value: progress.fraction)
                Circle()
                    .trim(from: 0, to: 0.12)
                    .stroke(Color.white.opacity(0.5), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .padding(-7)
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .opacity(reduceMotion ? 0 : 1)
                // Two folders sliding over each other, like copies being compared.
                ZStack {
                    Image(systemName: "folder.fill")
                        .offset(x: stacked ? -6 : 0, y: stacked ? -4 : 0)
                        .opacity(0.55)
                    Image(systemName: "folder.fill")
                        .offset(x: stacked ? 6 : 0, y: stacked ? 4 : 0)
                }
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(LinearGradient.duplicates)
            }
            .frame(width: 64, height: 64)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title(progress))
                    .font(.headline)
                    .contentTransition(.opacity)
                Text(detail(progress))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                Text("Folders are only read and compared. Nothing is moved yet.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if progress.found > 0 {
                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(progress.found)")
                        .font(.title2.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(progress.found)))
                        .animation(Motion.bouncy.unless(reduceMotion), value: progress.found)
                    Text(progress.found == 1 ? String(localized: "group found") : String(localized: "groups found"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.accentColor.opacity(0.06)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title(progress))
        .accessibilityValue(String(format: String(localized: "%lld percent, %lld groups found"),
                                   Int(progress.fraction * 100), progress.found))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { spinning = true }
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { stacked = true }
        }
    }

    private func title(_ progress: DuplicateFolderProgress) -> String {
        switch progress.stage {
        case .listing: return String(localized: "Reading the folder…")
        case .comparing: return String(localized: "Comparing folders…")
        }
    }

    private func detail(_ progress: DuplicateFolderProgress) -> String {
        switch progress.stage {
        case .listing:
            return String(format: String(localized: "%@ files found"), progress.done.formatted())
        case .comparing:
            return String(format: String(localized: "%@ of %@ folders · %@ read"), progress.done.formatted(),
                          progress.total.formatted(), progress.bytesRead.bytes)
        }
    }
}

private struct DuplicateFoldersSummary: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        let folders = model.duplicates.folders
        let copies = folders.groups.reduce(0) { $0 + $1.folders.count }
        HStack(spacing: 16) {
            stat(value: "\(folders.groups.count)", label: folders.groups.count == 1
                 ? String(localized: "folder with copies") : String(localized: "folders with copies"))
            stat(value: "\(copies)", label: String(localized: "copies in all"))
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                CountingBytes(appeared ? folders.wastedBytes : 0)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(LinearGradient.duplicates)
                Text("taken by extra copies").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.accentColor.opacity(0.06)))
        .onAppear {
            guard !appeared else { return }
            withAnimation(Motion.smooth.unless(reduceMotion)) { appeared = true }
        }
    }

    private func stat(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct DuplicateFolderCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: DuplicateFolderGroup
    let index: Int
    @State private var appeared = false
    @Namespace private var keepHighlight

    private static let color = Color(red: 0.20, green: 0.66, blue: 0.70)

    var body: some View {
        let folders = model.duplicates.folders
        let state = folders.selection.state(of: group)
        let isExpanded = folders.expanded.contains(group.id)
        let kept = folders.selection.keptPath(in: group)
        let keptName = (kept as NSString).lastPathComponent
        let selectedBytes = folders.selection.selectedBytes(in: [group])
        let selected = folders.selection.selectedFolders(in: group)
        let cleaned = folders.phase == .cleaning && !selected.isEmpty
            && selected.allSatisfy { folders.collapsing.contains($0.path) }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                SelectionBox(state: state, color: Self.color, name: keptName) {
                    withAnimation(Motion.quick.unless(reduceMotion)) {
                        folders.selection.setAll(group, selected: state != .all)
                    }
                }
                .disabled(folders.phase != .ready)
                ZStack {
                    FileThumbnail(path: kept, size: 40)
                        .opacity(cleaned ? 0 : 1)
                    if cleaned {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.green)
                            .symbolEffect(.bounce, value: cleaned)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .frame(width: 40, height: 40)
                .animation(Motion.bouncy.unless(reduceMotion), value: cleaned)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(keptName)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !group.looksLikeCopies(keeping: kept) {
                            Badge(text: "Review first", color: .orange)
                                .help("These folders are not named like copies of each other. They may only happen to hold the same files, so nothing is ticked until you choose.")
                        }
                        if group.sharedBytes > 0 {
                            Badge(text: "Shares space", color: .blue)
                                .help("Some copies share their space on disk with each other (APFS clones or hard links), so moving them to the Trash frees less than their size.")
                        }
                    }
                    Text("\(group.folders.count) copies · \(group.fileCount) \(Plural.word(group.fileCount, "file", "files")) · \(group.length.bytes) each")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityTitle(keptName))
                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 3) {
                    CountingBytes(appeared ? selectedBytes : 0)
                        .font(.title3.weight(.semibold))
                    Text(state == .all ? "can be freed" : "of \(group.wastedBytes.bytes) can be freed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .animation(Motion.quick.unless(reduceMotion), value: selectedBytes)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(state == .all
                    ? "\(selectedBytes.bytes) can be freed"
                    : "\(selectedBytes.bytes) of \(group.wastedBytes.bytes) can be freed")

                Button {
                    withAnimation(Motion.spring.unless(reduceMotion)) { folders.toggleExpanded(group) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? String(localized: "Hide the copies") : String(localized: "Show the copies"))
                .help(isExpanded ? "Hide the copies" : "Show the copies")
            }
            .padding(14)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(Motion.spring.unless(reduceMotion)) { folders.toggleExpanded(group) }
            }

            if isExpanded {
                Divider().padding(.horizontal, 14)
                VStack(spacing: 2) {
                    ForEach(group.folders.filter { !folders.collapsing.contains($0.path) }) { folder in
                        DuplicateFolderRow(folder: folder, group: group, highlight: keepHighlight)
                            .transition(reduceMotion ? .opacity : .asymmetric(
                                insertion: .opacity,
                                removal: .scale(scale: 0.3, anchor: .trailing).combined(with: .opacity)))
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
                .animation(Motion.spring.unless(reduceMotion), value: folders.collapsing)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.card))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(cleaned ? Color.green.opacity(0.6)
                              : state == .none ? Color.primary.opacity(0.08) : Self.color.opacity(0.55), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .scaleEffect(cleaned && !reduceMotion ? 0.98 : 1)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 16)
        .scaleEffect(appeared ? 1 : 0.97)
        .animation(Motion.spring.unless(reduceMotion), value: cleaned)
        .onAppear {
            guard !appeared else { return }
            withAnimation(Motion.stagger(index).unless(reduceMotion)) { appeared = true }
        }
    }

    private func accessibilityTitle(_ name: String) -> String {
        var label = String(format: String(localized: "%@, %lld copies, %lld files, %@ each"), name, group.folders.count,
                           group.fileCount, group.length.bytes)
        if !group.looksLikeCopies(keeping: model.duplicates.folders.selection.keptPath(in: group)) {
            label += ". " + String(localized: "Review first")
        }
        if group.sharedBytes > 0 { label += ". " + String(localized: "Shares space") }
        return label
    }
}

private struct DuplicateFolderRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let folder: DuplicateFolder
    let group: DuplicateFolderGroup
    let highlight: Namespace.ID
    @State private var hovering = false

    var body: some View {
        let folders = model.duplicates.folders
        let isKept = folders.selection.isKept(folder, in: group)
        let isTicked = folders.selection.isTicked(folder, in: group)
        let parent = ((folder.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
        let editable = folders.phase == .ready

        HStack(spacing: 10) {
            Button {
                withAnimation(Motion.spring.unless(reduceMotion)) {
                    folders.selection.keep(folder, in: group)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isKept ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(isKept ? Color.green : Color.secondary)
                        .contentTransition(.symbolEffect(.replace))
                    Text("Keep")
                        .font(.caption.weight(isKept ? .semibold : .regular))
                        .foregroundStyle(isKept ? Color.green : Color.secondary)
                }
            }
            .buttonStyle(.borderless)
            .disabled(!editable)
            .help(isKept ? "This copy is kept" : "Keep this copy instead")
            .accessibilityLabel(String(format: String(localized: "Keep %@"), folder.path))
            .accessibilityAddTraits(isKept ? .isSelected : [])

            FileThumbnail(path: folder.path, size: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(folder.name).lineLimit(1).truncationMode(.middle)
                Text(parent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if folder.sharedBytes > 0 && !isKept {
                    Text(String(format: String(localized: "Frees only %@: it shares %@ with its copies"),
                                folder.bytes.bytes, folder.sharedBytes.bytes))
                        .font(.caption)
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(rowLabel(parent: parent, isKept: isKept))
            Spacer(minLength: 8)
            Text(folder.modified, format: .dateTime.year().month().day())
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Last modified")

            if isKept {
                Badge(text: "Kept", color: .green)
                    .frame(width: 84, alignment: .trailing)
                    .transition(.scale.combined(with: .opacity))
            } else if let protection = folder.protection {
                Badge(text: "Protected", color: .secondary)
                    .frame(width: 84, alignment: .trailing)
                    .help(protection)
                    .accessibilityLabel(String(localized: "Protected") + ": " + protection)
            } else {
                HStack(spacing: 4) {
                    Text("Trash").font(.caption).foregroundStyle(isTicked ? Color.primary : Color.secondary)
                    SelectionBox(state: isTicked ? .all : .none, color: .red, name: folder.path) {
                        withAnimation(Motion.quick.unless(reduceMotion)) {
                            folders.selection.toggle(folder, in: group)
                        }
                    }
                    .disabled(!editable)
                }
                .frame(width: 84, alignment: .trailing)
                .transition(.scale.combined(with: .opacity))
            }

            Button {
                folders.reveal(folder.path)
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel(String(localized: "Show in Finder"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background {
            if isKept {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.green.opacity(0.10))
                    .matchedGeometryEffect(id: "kept", in: highlight)
            } else if hovering {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            }
        }
        .opacity(isTicked ? 0.75 : 1)
        .contentShape(Rectangle())
        .onHover { inside in
            withAnimation(Motion.hover.unless(reduceMotion)) { hovering = inside }
        }
        .contextMenu {
            Button("Keep This Copy") { folders.selection.keep(folder, in: group) }
                .disabled(isKept || !editable)
            Button("Show in Finder") { folders.reveal(folder.path) }
            Button("Open") { folders.open(folder.path) }
        }
    }

    private func rowLabel(parent: String, isKept: Bool) -> String {
        var label = "\(folder.name), \(parent)"
        if folder.sharedBytes > 0 && !isKept {
            label += ". " + String(format: String(localized: "Frees only %@: it shares %@ with its copies"),
                                   folder.bytes.bytes, folder.sharedBytes.bytes)
        }
        return label
    }
}

/// The review before anything moves: each folder that goes to the Trash, the copy that stays, and what it frees.
private struct DuplicateFoldersReview: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let folders = model.duplicates.folders
        let pairs = folders.removablePairs
        let bytes = pairs.reduce(Int64(0)) { $0 + $1.copy.bytes }
        let movable = Set(pairs.map(\.copy.path))
        let leftOut = folders.selectedFolders.filter { !movable.contains($0.path) }.count

        VStack(alignment: .leading, spacing: 14) {
            Text("Move \(pairs.count) \(Plural.word(pairs.count, "folder", "folders")) to the Trash?")
                .font(.title2.weight(.semibold))
            Text("This frees about \(bytes.bytes). One copy of every folder is kept, and you can use Put Back in Finder to restore anything.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List(pairs, id: \.copy.path) { pair in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(LinearGradient.duplicates)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pair.copy.name).lineLimit(1)
                        Text((pair.copy.path as NSString).abbreviatingWithTildeInPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Label(String(format: String(localized: "Same as %@, which is kept"),
                                     (pair.original.path as NSString).abbreviatingWithTildeInPath),
                              systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if pair.copy.isMostlyShared {
                            Label("It shares most of its space with its copy, so moving it frees little.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    Text(pair.copy.bytes.bytes).monospacedDigit()
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
            }
            .listStyle(.bordered)

            if leftOut > 0 {
                Text("\(leftOut) ticked \(Plural.word(leftOut, "folder is", "folders are")) left out, because moving them would take away a copy that is kept.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Just before it moves, each folder and the copy kept are checked again: if a file was added, removed, written or resized since the search, the folder is left alone.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    folders.clean()
                    dismiss()
                } label: {
                    Text("Move to Trash")
                }
                .disabled(pairs.isEmpty || folders.phase != .ready)
                // Not the default button, so Return alone never trashes anything.
            }
        }
        .padding(22)
        .frame(width: 600, height: 500)
    }
}

private struct DuplicateFoldersDone: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let folders = model.duplicates.folders
        let moved = folders.report?.succeeded.count ?? 0
        FreedSpaceCelebration(
            bytes: folders.cleanedBytes,
            message: moved == 0
                ? String(localized: "Nothing could be moved to the Trash.")
                : String(format: String(localized: "Moved %lld %@ to the Trash and kept one copy of each. Empty the Trash to get the space back for good, or use Put Back in Finder to restore anything."),
                         moved, Plural.word(moved, "folder", "folders")),
            failed: folders.report?.failed ?? [],
            succeeded: moved > 0,
            confetti: moved > 0
        )
    }
}
