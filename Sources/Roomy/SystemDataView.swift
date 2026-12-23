import AppKit
import RoomyCore
import SwiftUI

// MARK: Names, colours and words for each piece

extension SystemDataKind {
    var title: String {
        switch self {
        case .swap: return String(localized: "Swap files and sleep image")
        case .snapshots: return String(localized: "Local snapshots")
        case .purgeable: return String(localized: "Purgeable space")
        case .deviceBackups: return String(localized: "iPhone and iPad backups")
        case .installers: return String(localized: "iOS software and macOS installers")
        case .onDeviceAssets: return String(localized: "Apple Intelligence and on-device assets")
        case .logs: return String(localized: "Logs and diagnostic reports")
        case .userCaches: return String(localized: "Caches")
        case .developer: return String(localized: "Developer data")
        case .virtualMachines: return String(localized: "Docker and virtual machines")
        case .mail: return String(localized: "Mail")
        }
    }

    var explanation: String {
        switch self {
        case .swap:
            return String(localized: "Memory macOS moved to disk, and the copy of memory it keeps for waking from sleep. macOS sizes them itself; swap shrinks after a restart.")
        case .snapshots:
            return String(localized: "Time Machine and macOS updates keep these to restore files. macOS only tells their size to administrators; most of it is counted in purgeable space.")
        case .purgeable:
            return String(localized: "Snapshots, iCloud files and caches macOS frees on its own when an app needs room.")
        case .deviceBackups:
            return String(localized: "Backups Finder made of your iPhone and iPad.")
        case .installers:
            return String(localized: "iPhone and iPad software Finder downloaded, macOS updates waiting to install, and Install macOS apps. They download again when needed.")
        case .onDeviceAssets:
            return String(localized: "Models, voices, dictionaries and fonts macOS downloads on its own. Part of it only macOS can read.")
        case .logs:
            return String(localized: "Records apps and macOS keep of what they did, and reports of crashes.")
        case .userCaches:
            return String(localized: "Files apps keep to start faster. They are made again when needed.")
        case .developer:
            return String(localized: "Xcode build data, simulators and device support files.")
        case .virtualMachines:
            return String(localized: "Docker Desktop's disk image and the virtual machines of UTM, Parallels, VMware, VirtualBox and the Android emulator.")
        case .mail:
            return String(localized: "Mail's messages and attachments, and copies of attachments you opened.")
        }
    }

    var symbol: String {
        switch self {
        case .swap: return "memorychip"
        case .snapshots: return "clock.arrow.circlepath"
        case .purgeable: return "wand.and.sparkles"
        case .deviceBackups: return "iphone"
        case .installers: return "arrow.down.app"
        case .onDeviceAssets: return "sparkles"
        case .logs: return "doc.text.magnifyingglass"
        case .userCaches: return "archivebox"
        case .developer: return "hammer"
        case .virtualMachines: return "shippingbox"
        case .mail: return "envelope"
        }
    }

    var color: Color {
        switch self {
        case .swap: return Color(red: 0.42, green: 0.40, blue: 0.86)
        case .snapshots: return Color(red: 0.20, green: 0.66, blue: 0.68)
        case .purgeable: return DiskPart.purgeable.color
        case .deviceBackups: return Color(red: 0.23, green: 0.52, blue: 0.93)
        case .installers: return Color(red: 0.66, green: 0.38, blue: 0.86)
        case .onDeviceAssets: return Color(red: 0.92, green: 0.38, blue: 0.62)
        case .logs: return Color(red: 0.95, green: 0.56, blue: 0.22)
        case .userCaches: return Color(red: 0.88, green: 0.72, blue: 0.20)
        case .developer: return Color(red: 0.18, green: 0.70, blue: 0.86)
        case .virtualMachines: return Color(red: 0.30, green: 0.72, blue: 0.42)
        case .mail: return Color(red: 0.90, green: 0.36, blue: 0.32)
        }
    }
}

extension SystemDataAction {
    /// The button's title; nil for "managed by macOS", which is a note, not a button.
    var buttonTitle: String? {
        switch self {
        case .freePurgeable: return String(localized: "Free Purgeable Space…")
        case .showSnapshots: return String(localized: "Show Snapshots")
        case .spaceHunters: return String(localized: "Open Space Hunters")
        case .developerSpace: return String(localized: "Open Developer Space")
        case .smartClean: return String(localized: "Open Smart Clean")
        case .showInFinder: return String(localized: "Show in Finder")
        case .fullDiskAccess: return String(localized: "Turn On Full Disk Access…")
        case .managedByMacOS: return nil
        }
    }
}

/// The colour of the unexplained rest.
private let unexplainedColor = Color.secondary.opacity(0.45)

// MARK: The sheet

/// "What's in System Data": an animated stacked bar of the hidden space and a list of its pieces, each with its size,
/// what it is and the tool that handles it. It only reads; nothing is removed from here.
struct SystemDataView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Runs a piece's action. The card closes the sheet first when the action opens another tool.
    let perform: (SystemDataAction, SystemDataPiece?) -> Void
    @State private var grown = false
    /// Changed by Refresh: the sheet's task restarts, which cancels the measuring before it.
    @State private var refreshes = 0
    @State private var hovered: String?

    private var data: SystemDataModel { model.diskOverview.systemData }

    var body: some View {
        let breakdown = data.breakdown
        ToolSheet {
            ToolSheetHeader(title: "What's in System Data",
                            subtitle: Text(subtitle),
                            gradient: .tile(DiskPart.hidden.color)) {
                Image(systemName: "square.stack.3d.up.fill")
            } accessory: {
                VStack(alignment: .trailing, spacing: 2) {
                    CountingBytes(grown ? breakdown?.total ?? 0 : 0)
                        .font(Typo.heroNumber)
                    Text(data.isWholeDisk ? "hidden and purgeable" : "rest of disk and purgeable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let breakdown {
                        summaryCard(breakdown)
                            .entrance(index: 0)
                        VStack(spacing: 8) {
                            ForEach(Array(rows(breakdown).enumerated()), id: \.element.id) { index, row in
                                SystemDataRow(row: row, index: index, hovered: $hovered,
                                              perform: { action in perform(action, row.piece) })
                                    .entrance(index: index + 1)
                            }
                            UnexplainedRow(bytes: breakdown.unexplained, measuring: data.phase == .measuring,
                                           wholeDisk: data.isWholeDisk, fullDiskAccess: data.hasFullDiskAccess,
                                           hovered: $hovered,
                                           turnOnAccess: { perform(.fullDiskAccess, nil) })
                                .entrance(index: rows(breakdown).count + 1)
                        }
                        Label("Sizes are what RoomyDisk could read without admin rights. A folder the scan already found is shown but not counted again. macOS doesn't say which caches it counts as purgeable, so a little may be counted in both.",
                              systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(18)
            }
        } footer: {
            HStack(spacing: 10) {
                Label("Read-only: nothing is removed from here.", systemImage: "lock.shield")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if data.phase == .measuring {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(Text("Measuring…"))
                }
                Button {
                    refreshes += 1
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(data.phase == .measuring)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 560, idealHeight: 700)
        .onAppear {
            if reduceMotion {
                grown = true
            } else {
                withAnimation(Motion.spring.delay(0.15)) { grown = true }
            }
        }
        .task(id: refreshes) {
            // Cancelled when the sheet closes or Refresh restarts it, so only its own measuring is stopped.
            await model.diskOverview.measureSystemData(tree: model.tree, fullDiskAccess: model.hasFullDiskAccess)
        }
    }

    private var subtitle: String {
        data.isWholeDisk
            ? String(localized: "Space macOS counts as used that the scan didn't find, piece by piece.")
            : String(localized: "Space outside the scanned folder, piece by piece.")
    }

    /// One row per piece in the breakdown's order, with rows still being measured shown as such.
    private func rows(_ breakdown: SystemDataBreakdown) -> [SystemDataRowModel] {
        SystemDataKind.allCases.compactMap { kind in
            if let piece = breakdown.pieces.first(where: { $0.kind == kind }) {
                if kind == .purgeable && piece.size.knownBytes == 0 { return nil }
                return SystemDataRowModel(kind: kind, piece: piece, measuring: false)
            }
            return data.isMeasuring(kind) ? SystemDataRowModel(kind: kind, piece: nil, measuring: true) : nil
        }
    }

    private func summaryCard(_ breakdown: SystemDataBreakdown) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            StackedBar(segments: breakdown.segments, grown: grown, hovered: $hovered)
            HStack(spacing: 0) {
                Text("Measured ")
                CountingBytes(grown ? breakdown.explained : 0)
                    .fontWeight(.semibold)
                Text(" of \(breakdown.total.bytes)")
                Spacer(minLength: 8)
                CountingBytes(grown ? breakdown.unexplained : 0)
                    .fontWeight(.semibold)
                Text(" still unexplained")
            }
            .font(.callout)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(format: String(localized: "Measured %@ of %@, %@ still unexplained"),
                                       breakdown.explained.bytes, breakdown.total.bytes, breakdown.unexplained.bytes))
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.border))
        .animation(Motion.spring.unless(reduceMotion), value: breakdown.explained)
    }
}

/// What a row shows: a measured piece, or a piece still being read.
struct SystemDataRowModel: Identifiable {
    var id: String { kind.rawValue }
    let kind: SystemDataKind
    let piece: SystemDataPiece?
    let measuring: Bool
}

// MARK: The bar

/// The stacked bar: each piece a coloured stretch, then the unexplained rest in gray. The stretches grow in one after
/// another with a spring, and move to their new widths as more pieces are measured.
private struct StackedBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let segments: [SystemDataSegment]
    let grown: Bool
    @Binding var hovered: String?

    private let gap: CGFloat = 2
    private let height: CGFloat = 22

    var body: some View {
        GeometryReader { geo in
            let usable = max(0, geo.size.width - gap * CGFloat(max(0, segments.count - 1)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.06))
                HStack(spacing: gap) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                        let color = segment.kind?.color ?? unexplainedColor
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(LinearGradient(colors: [color.mixed(with: .white, by: 0.2), color],
                                                 startPoint: .top, endPoint: .bottom))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(LinearGradient(colors: [.white.opacity(0.25), .clear], startPoint: .top, endPoint: .center)))
                            .brightness(hovered == segment.id ? 0.08 : 0)
                            .opacity(hovered == nil || hovered == segment.id ? 1 : 0.55)
                            .frame(width: grown ? max(3, usable * segment.fraction) : 0)
                            .animation(reduceMotion ? nil : Self.grow(index), value: grown)
                            .animation(Motion.spring.unless(reduceMotion), value: segment.fraction)
                            .contentShape(Rectangle())
                            .onHover { inside in
                                withAnimation(Motion.hover.unless(reduceMotion)) {
                                    if inside { hovered = segment.id } else if hovered == segment.id { hovered = nil }
                                }
                            }
                            .help(Self.label(segment))
                            .accessibilityElement()
                            .accessibilityLabel(Self.label(segment))
                            .transition(reduceMotion ? .identity : .scale(scale: 0.01, anchor: .leading).combined(with: .opacity))
                    }
                }
                .animation(Motion.bouncy.unless(reduceMotion), value: segments.map(\.id))
                .clipShape(Capsule())
            }
            .scaleEffect(y: hovered == nil || reduceMotion ? 1 : 1.08)
        }
        .frame(height: height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("System Data by piece"))
    }

    /// Each stretch starts a little after the one before it, with a lively spring.
    static func grow(_ index: Int) -> Animation {
        .spring(response: 0.55, dampingFraction: 0.72).delay(0.12 + Double(min(index, 12)) * 0.09)
    }

    static func label(_ segment: SystemDataSegment) -> String {
        let name = segment.kind?.title ?? String(localized: "Still unexplained")
        return String(format: String(localized: "%@: %@"), name, segment.bytes.bytes)
    }
}

// MARK: Rows

/// One piece: a coloured dot and icon, its name and what it is, its size (counting up), and its button.
private struct SystemDataRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: SystemDataRowModel
    let index: Int
    @Binding var hovered: String?
    let perform: (SystemDataAction) -> Void

    var body: some View {
        let kind = row.kind
        HStack(alignment: .center, spacing: 12) {
            Circle().fill(kind.color).frame(width: 9, height: 9)
                .shadow(color: kind.color.opacity(0.5), radius: hovered == row.id ? 4 : 0)
                .accessibilityHidden(true)
            IconTile(symbol: kind.symbol, gradient: .tile(kind.color), size: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.system(size: 13, weight: .semibold))
                Text(kind.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 5) {
                sizeView
                actionView
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(hovered == row.id ? kind.color.opacity(0.10) : Palette.card)
        )
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Palette.border))
        .onHover { inside in
            withAnimation(Motion.hover.unless(reduceMotion)) {
                if inside { hovered = row.id } else if hovered == row.id { hovered = nil }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityText)
    }

    private var piece: SystemDataPiece? { row.piece }

    /// Why the piece adds less than its size: the scan or an earlier piece already counts it.
    private var note: String? {
        let notes = [overlapNote, purgeableNote].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private var overlapNote: String? {
        guard let piece, piece.size.knownBytes > 0 else { return nil }
        if piece.isAllFoundElsewhere {
            return piece.foundByScan > 0 ? String(localized: "Found by the scan, so not counted again here.")
                                         : String(localized: "Already counted in a piece above.")
        }
        if piece.foundByScan > 0 {
            return String(format: String(localized: "%@ of it found by the scan, not counted twice."), piece.foundByScan.bytes)
        }
        return nil
    }

    /// macOS counts some caches as purgeable, and does not say which, so the two can overlap.
    private var purgeableNote: String? {
        guard row.kind == .userCaches, let piece, piece.countedBytes > 0 else { return nil }
        return String(localized: "Part of this may already be in purgeable space.")
    }

    @ViewBuilder
    private var sizeView: some View {
        if row.measuring {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Measuring…").font(.callout).foregroundStyle(.secondary)
            }
        } else if let piece {
            switch piece.size {
            case .bytes(let bytes):
                counting(bytes, prefix: nil)
            case .atLeast(let bytes, let access):
                VStack(alignment: .trailing, spacing: 1) {
                    counting(bytes, prefix: String(localized: "At least"))
                    accessLabel(access, small: true)
                }
            case .timedOut(let bytes):
                VStack(alignment: .trailing, spacing: 1) {
                    counting(bytes, prefix: String(localized: "At least"))
                    Text("Took too long to read").font(.caption2).foregroundStyle(.secondary)
                }
            case .denied(let access):
                accessLabel(access, small: false)
            case .unknown:
                VStack(alignment: .trailing, spacing: 1) {
                    Text("Size unknown").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    if let count = piece.itemCount {
                        Text("\(count) \(Plural.word(count, "snapshot", "snapshots"))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func counting(_ bytes: Int64, prefix: String?) -> some View {
        HStack(spacing: 4) {
            if let prefix { Text(prefix).font(.caption).foregroundStyle(.secondary) }
            DelayedCountUp(bytes: bytes, delay: 0.1 + Double(min(index, 10)) * 0.05)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(piece?.countedBytes == 0 ? .secondary : .primary)
        }
    }

    private func accessLabel(_ access: FolderAccess, small: Bool) -> some View {
        Label(access == .needsFullDiskAccess ? String(localized: "Needs Full Disk Access") : String(localized: "Not readable"),
              systemImage: access == .needsFullDiskAccess ? "lock.fill" : "eye.slash")
            .font(small ? .caption2 : .callout.weight(.medium))
            .foregroundStyle(access == .needsFullDiskAccess ? Color.orange : Color.secondary)
            .help(access == .needsFullDiskAccess
                  ? String(localized: "macOS protects this folder. Turn on Full Disk Access to measure it.")
                  : String(localized: "Only macOS or an administrator can read this. RoomyDisk never asks for admin rights."))
    }

    @ViewBuilder
    private var actionView: some View {
        if let piece, !row.measuring {
            let action = piece.action
            if let title = action.buttonTitle, showsButton(piece) {
                Button(title) { perform(action) }
                    .controlSize(.small)
                    .fixedSize()
            } else if action == .managedByMacOS {
                Label("Managed by macOS", systemImage: "apple.logo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
            }
        }
    }

    /// A button only where there is something for it to do.
    private func showsButton(_ piece: SystemDataPiece) -> Bool {
        switch piece.action {
        case .fullDiskAccess, .showSnapshots: return true
        case .managedByMacOS: return false
        default: return piece.size.knownBytes > 0
        }
    }

    private var accessibilityText: String {
        let kind = row.kind
        var parts = [kind.title]
        if row.measuring {
            parts.append(String(localized: "Measuring…"))
        } else if let piece {
            switch piece.size {
            case .bytes(let b): parts.append(b.bytes)
            case .atLeast(let b, let access):
                parts.append(String(format: String(localized: "At least %@"), b.bytes))
                parts.append(access == .needsFullDiskAccess ? String(localized: "Needs Full Disk Access") : String(localized: "Not readable"))
            case .timedOut(let b):
                parts.append(String(format: String(localized: "At least %@"), b.bytes))
                parts.append(String(localized: "Took too long to read"))
            case .denied(let access):
                parts.append(access == .needsFullDiskAccess ? String(localized: "Needs Full Disk Access") : String(localized: "Not readable"))
            case .unknown:
                parts.append(String(localized: "Size unknown"))
            }
            if let note { parts.append(note) }
            if piece.action == .managedByMacOS { parts.append(String(localized: "Managed by macOS")) }
        }
        parts.append(kind.explanation)
        return parts.joined(separator: ", ")
    }
}

/// The last row: what the pieces do not explain.
private struct UnexplainedRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let bytes: Int64
    let measuring: Bool
    let wholeDisk: Bool
    let fullDiskAccess: Bool
    @Binding var hovered: String?
    let turnOnAccess: () -> Void

    private let id = "unexplained"

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(unexplainedColor).frame(width: 9, height: 9).accessibilityHidden(true)
            IconTile(symbol: "questionmark", gradient: .tile(Color(red: 0.55, green: 0.57, blue: 0.62)), size: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Still unexplained").font(.system(size: 13, weight: .semibold))
                Text(explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 5) {
                DelayedCountUp(bytes: bytes, delay: 0.3)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                if measuring {
                    Text("Still measuring").font(.caption2).foregroundStyle(.secondary)
                } else if !fullDiskAccess {
                    Button("Turn On Full Disk Access…", action: turnOnAccess)
                        .controlSize(.small)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(hovered == id ? Color.primary.opacity(0.06) : Palette.card.opacity(0.7))
        )
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(Palette.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .onHover { inside in
            withAnimation(Motion.hover.unless(reduceMotion)) {
                if inside { hovered = id } else if hovered == id { hovered = nil }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel([String(localized: "Still unexplained"), bytes.bytes, explanation].joined(separator: ", "))
    }

    private var explanation: String {
        var text = wholeDisk
            ? String(localized: "The rest: the macOS system volume, the recovery system, APFS's own records and files RoomyDisk could not read.")
            : String(localized: "Everything on the disk outside the scanned folder, plus files RoomyDisk could not read. Scan the whole disk to explain more.")
        if !fullDiskAccess {
            text += " " + String(localized: "Full Disk Access would let RoomyDisk read more of it.")
        }
        return text
    }
}

/// Like `CountUpBytes`, but each row starts a little after the one above it. With Reduce Motion
/// it just shows the number.
private struct DelayedCountUp: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let bytes: Int64
    var delay: Double = 0
    @State private var shown = false

    var body: some View {
        CountingBytes(shown || reduceMotion ? bytes : 0)
            .animation(reduceMotion ? nil : .smooth(duration: 0.7), value: bytes)
            .onAppear {
                guard !shown else { return }
                if reduceMotion {
                    shown = true
                } else {
                    withAnimation(.smooth(duration: 0.9).delay(delay)) { shown = true }
                }
            }
    }
}
