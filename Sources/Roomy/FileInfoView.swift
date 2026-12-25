import AppKit
import RoomyCore
import SwiftUI

/// The File Info panel: a preview of the selected file, where it is, when it was made, changed and opened, and what
/// can be done with it. It takes the map's place while a file is selected. Show Map, or Esc, brings the map back.
///
/// The header stays put while the details below cross-fade from one file to the next. Only the file the panel opened
/// with rises in piece by piece, so moving through a list with the arrow keys stays calm.
struct FileInfoView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let node: ScanTree.Index
    /// The file the panel opened with. Its details come in staggered; later files just cross-fade.
    @State private var firstNode: ScanTree.Index?

    init(node: ScanTree.Index) {
        self.node = node
        _firstNode = State(initialValue: node)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ZStack(alignment: .top) {
                FileInfoDetails(node: node, staggered: node == firstNode)
                    .id(node)
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(Motion.quick.unless(reduceMotion), value: node)
        }
        // Coming back to the first file later cross-fades too.
        .onChange(of: node) { firstNode = nil }
    }

    private var header: some View {
        HStack {
            Button {
                model.showMap()
            } label: {
                Label("Show Map", systemImage: "chevron.left")
            }
            .buttonStyle(.borderless)
            // Esc is handled by the app's key monitor, so a search field or a sheet keeps its own Esc.
            .help("Back to the map (Esc)")
            Spacer()
            Text("File Info")
                .font(Typo.sectionLabel)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.s)
    }
}

/// The details of one file under the File Info header. Each file gets its own, so what is read from the disk for one
/// file can never show under another.
private struct FileInfoDetails: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let node: ScanTree.Index
    let staggered: Bool

    /// What was read from the disk. The panel starts loading, then shows the details or that the file is gone.
    private enum Load: Equatable {
        case loading
        case loaded(FileDetails)
        case missing
    }

    @State private var load: Load = .loading
    @State private var copied = false

    var body: some View {
        if let tree = model.tree, tree.contains(node) {
            let path = model.path(of: node)
            let category = model.category(of: node)
            let verdict = model.verdict(for: node)

            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    FileInfoPreview(path: path, tint: category.color)
                        .entrance(staggered, index: 0, scale: 0.96)
                    titleBlock(tree, category: category)
                        .entrance(staggered, index: 1)
                    if case .missing = load {
                        missingNote
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    detailsCard(tree, path: path)
                        .entrance(staggered, index: 2)
                    notesBlock(tree, path: path)
                        .entrance(staggered, index: 3)
                    actions(verdict: verdict)
                        .entrance(staggered, index: 4)
                }
                .padding(.horizontal, Space.l)
                .padding(.bottom, Space.l)
            }
            .task(id: path) {
                let loaded = await Task.detached(priority: .utility) { FileDetails.load(path: path) }.value
                guard !Task.isCancelled else { return }
                withAnimation(Motion.smooth.unless(reduceMotion)) {
                    load = loaded.map(Load.loaded) ?? .missing
                }
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
    }

    /// The name, then the kind with its icon and the size on disk.
    private func titleBlock(_ tree: ScanTree, category: FileCategory) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(tree.name(node))
                .font(.title3.weight(.semibold))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .contentTransition(.opacity)
            HStack(spacing: Space.s) {
                IconTile(symbol: category.symbol, gradient: .tile(category.color), size: 18)
                Text(kindName ?? category.title)
                    .foregroundStyle(.secondary)
                Text(tree.size(node).bytes)
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(tree.size(node))))
            }
            .font(.callout)
        }
    }

    /// Size, dates and the path, one row each. Dates wait for the disk; while they load, the rows are placeholders.
    private func detailsCard(_ tree: ScanTree, path: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            InfoRow(label: "Size on Disk", value: tree.size(node).bytes)
            if let logical = details?.logicalSize, logical > 0 {
                InfoRow(label: "Actual Size", value: logical.bytes)
            }
            InfoRow(label: "Created", value: dateText(details?.created))
            InfoRow(label: "Modified", value: dateText(details?.modified))
            InfoRow(label: "Last Opened", value: dateText(details?.lastOpened))
            pathRow(path)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.border, lineWidth: 1))
        .redacted(reason: isLoading ? RedactionReasons.placeholder : [])
    }

    /// Shown in place of the details when the file was moved or deleted outside the app.
    private var missingNote: some View {
        Label("This file is no longer on disk.", systemImage: "questionmark.folder")
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    /// The path, abbreviated with ~, with a button that copies it.
    private func pathRow(_ path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text("Path")
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(verbatim: (path as NSString).abbreviatingWithTildeInPath)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                model.copyPath(node)
                copied = true
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(copied ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(copied ? String(localized: "Copied") : String(localized: "Copy Path"))
            .accessibilityLabel(String(localized: "Copy Path"))
        }
        .font(.callout)
        .padding(.vertical, 7)
    }

    /// Warnings about the file and the notes about cloud copies, the same ones the caption under the map shows.
    @ViewBuilder
    private func notesBlock(_ tree: ScanTree, path: String) -> some View {
        let flags = tree.flags(node)
        let warnings = model.warnings(for: node)
        if !warnings.isEmpty || flags.contains(.unavailable) || flags.contains(.dataless) {
            VStack(alignment: .leading, spacing: Space.s) {
                ForEach(warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if flags.contains(.unavailable) {
                    Label(CloudGuard.unavailableNote(for: path), systemImage: "icloud.slash")
                        .foregroundStyle(.secondary)
                }
                if flags.contains(.dataless) {
                    Label(SpaceNotes.cloudCaption(node, in: tree), systemImage: "icloud")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    /// Quick Look, Reveal in Finder, What Is This? and Move to Trash, which asks first.
    private func actions(verdict: SafetyVerdict) -> some View {
        VStack(spacing: Space.s) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: Space.s)], spacing: Space.s) {
                Button {
                    model.quickLook(node)
                } label: {
                    Label("Quick Look", systemImage: "eye")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    model.reveal(node)
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    model.explainItem(node)
                } label: {
                    Label("What Is This?", systemImage: "questionmark.circle")
                        .frame(maxWidth: .infinity)
                }
            }
            // Kept apart from the everyday actions, on its own row.
            Button(role: .destructive) {
                model.requestTrash(node)
            } label: {
                Label("Move to Trash", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            .disabled(verdict.isBlocked)
            .tint(.red)
            .help(verdict.message ?? String(localized: "Move this file to the Trash"))
        }
        .buttonStyle(.bordered)
    }

    private var details: FileDetails? {
        if case .loaded(let details) = load { return details }
        return nil
    }

    private var isLoading: Bool {
        if case .loading = load { return true }
        return false
    }

    private var kindName: String? {
        details?.kindName
    }

    private func dateText(_ date: Date?) -> String {
        guard let date else {
            return isLoading ? "—" : String(localized: "Not recorded")
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// The preview card: a Quick Look thumbnail that fades in over the Finder icon, which shows while it is made. Behind
/// the icon of a file with no thumbnail, a soft glow in the colour of its kind, so the card is not an empty grey box.
private struct FileInfoPreview: View {
    let path: String
    let tint: Color
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var icon: NSImage?
    @State private var thumbnail: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(Palette.card)
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(RadialGradient(colors: [tint.opacity(thumbnail == nil ? 0.30 : 0.10), tint.opacity(0)],
                                     center: .center, startRadius: 4, endRadius: 150))
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(Palette.border, lineWidth: 1)
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(Space.l)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            } else if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 96, height: 96)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 200)
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        .accessibilityHidden(true)
        .task(id: path) {
            thumbnail = nil
            icon = NSWorkspace.shared.icon(forFile: path)
            let image = await FileThumbnail.makeThumbnail(path: path, size: 200, scale: displayScale)
            guard !Task.isCancelled, let image else { return }
            withAnimation(Motion.smooth.unless(reduceMotion)) { thumbnail = image }
        }
    }
}

/// One line of the details card: a label, then its value.
private struct InfoRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(verbatim: value)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .contentTransition(.opacity)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.vertical, 7)
    }
}

private extension View {
    /// The panel's staggered rise for the file it opened with; other files come in with the cross-fade alone.
    @ViewBuilder
    func entrance(_ staggered: Bool, index: Int, scale: CGFloat = 0.98) -> some View {
        if staggered {
            entrance(index: index, offset: 10, scale: scale)
        } else {
            self
        }
    }
}
