import Charts
import RoomyCore
import SwiftUI

extension LinearGradient {
    /// Amber to rose, for Space Changes.
    static let spaceChanges = LinearGradient(
        colors: [Color(red: 0.99, green: 0.66, blue: 0.25), Color(red: 0.91, green: 0.36, blue: 0.52)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

/// Space Changes: how the scanned folder's size moved since about a week ago. A total at the top, a trend of the
/// folder's size over the saved records, then the folders that grew and the ones that shrank. Read-only.
struct SpaceChangesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Colours for growth (a warm red) and shrinkage (a green).
    static let grewColor = Color(red: 0.93, green: 0.42, blue: 0.20)
    static let shrankColor = Color(red: 0.20, green: 0.66, blue: 0.38)

    var body: some View {
        let spaceChanges = model.spaceChanges
        ToolSheet {
            SpaceChangesHeader()
        } content: {
            ZStack {
                if !spaceChanges.loaded {
                    ProgressView().controlSize(.large)
                        .transition(.opacity)
                } else if let comparison = spaceChanges.comparison {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.l) {
                            if spaceChanges.isDrilled, let focus = spaceChanges.focus {
                                FocusBar(folder: focus)
                                    .entrance()
                            }
                            TrendCard(comparison: comparison)
                                .entrance(index: 1)
                            ChangeSection(title: "Grew", changes: spaceChanges.grew, growing: true)
                                .entrance(index: 2)
                            ChangeSection(title: "Shrank", changes: spaceChanges.shrank, growing: false)
                                .entrance(index: 3)
                        }
                        .padding(18)
                        .motion(Motion.spring, value: spaceChanges.focus)
                    }
                    .transition(.opacity)
                } else if spaceChanges.root == nil {
                    ContentUnavailableView {
                        Label("Scan a folder to see what changed", systemImage: "chart.line.uptrend.xyaxis")
                    }
                    .transition(.opacity)
                } else {
                    ContentUnavailableView {
                        Label("Nothing to compare yet", systemImage: "chart.line.uptrend.xyaxis")
                    } description: {
                        Text(spaceChanges.recordCount == 0
                             ? "Nothing saved yet. Each scan is kept, so a later scan can show what changed."
                             : "Scan again in a few days to see what changed.")
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(Motion.smooth.unless(reduceMotion), value: spaceChanges.loaded)
        } footer: {
            HStack(spacing: 10) {
                if let comparison = spaceChanges.comparison {
                    Text(String(format: String(localized: "Changes under %@ are left out."),
                                comparison.diff.threshold.bytes))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 600, idealHeight: 720)
    }
}

/// The text for a change in size: "+3.2 GB", "−1.1 GB", or "No change".
enum SpaceChangeText {
    static func signed(_ delta: Int64) -> String {
        if delta > 0 { return String(format: String(localized: "+%@"), delta.bytes) }
        if delta < 0 { return String(format: String(localized: "−%@"), (-delta).bytes) }
        return String(localized: "No change")
    }

    /// The same, for a change that is only known to be at least this big (one side was too small to be recorded).
    static func signed(_ change: SizeChange) -> String {
        guard change.isEstimate else { return signed(change.delta) }
        if change.delta > 0 { return String(format: String(localized: "at least +%@"), change.delta.bytes) }
        return String(format: String(localized: "at least −%@"), (-change.delta).bytes)
    }

    /// The period the comparison covers, such as "since last week" or "since 3 Nov 2026" when no record is a week old.
    static func period(_ comparison: SpaceChangesModel.Comparison) -> String {
        if comparison.baseline.isFallback {
            return String(format: String(localized: "since %@"),
                          comparison.baseline.record.date.formatted(date: .abbreviated, time: .omitted))
        }
        return String(localized: "since last week")
    }
}

private struct SpaceChangesHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let spaceChanges = model.spaceChanges
        ToolSheetHeader(title: "Space Changes",
                        subtitle: Text(verbatim: (spaceChanges.root.map { ($0 as NSString).abbreviatingWithTildeInPath }) ?? ""),
                        gradient: .spaceChanges) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .accessibilityHidden(true)
        } accessory: {
            if let comparison = spaceChanges.comparison, let total = spaceChanges.totalDelta {
                ToolSheetTotal(value: Text(SpaceChangeText.signed(total)),
                               caption: Text(SpaceChangeText.period(comparison)),
                               color: total > 0 ? SpaceChangesView.grewColor : total < 0 ? SpaceChangesView.shrankColor : .secondary)
                    .contentTransition(.numericText(value: Double(total)))
            }
        }
    }
}

/// The line above the lists when they show the changes inside one folder, with a way back to the whole folder.
private struct FocusBar: View {
    @Environment(AppModel.self) private var model
    let folder: String

    var body: some View {
        HStack(spacing: Space.s) {
            Button {
                model.spaceChanges.showAll()
            } label: {
                Label("Back to all changes", systemImage: "chevron.left")
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            Text(String(format: String(localized: "Changes inside %@"), (folder as NSString).lastPathComponent))
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }
}

/// The size of the scanned folder over its saved records. The area fills in under the line.
private struct TrendCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let comparison: SpaceChangesModel.Comparison

    var body: some View {
        let points = comparison.trend.points
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Size over time").font(.headline)
                Spacer()
                if let first = points.first, let last = points.last {
                    Text(String(format: String(localized: "%@ to %@"), first.bytes.bytes, last.bytes.bytes))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Chart(points) { point in
                AreaMark(x: .value("Date", point.date), y: .value("Size", Double(point.bytes)))
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(LinearGradient(colors: [SpaceChangesView.grewColor.opacity(0.28), SpaceChangesView.grewColor.opacity(0.02)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Date", point.date), y: .value("Size", Double(point.bytes)))
                    .interpolationMethod(.catmullRom)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .foregroundStyle(LinearGradient.spaceChanges)
                PointMark(x: .value("Date", point.date), y: .value("Size", Double(point.bytes)))
                    .symbolSize(30)
                    .foregroundStyle(point.id == points.last?.id ? Color.pink : Color.clear)
            }
            .chartYScale(domain: .automatic(includesZero: false))
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                }
            }
            .frame(height: 150)
            .animation(Motion.smooth.unless(reduceMotion), value: points.map(\.bytes))
            .accessibilityLabel(String(localized: "Size over time"))
            .accessibilityValue(points.isEmpty ? "" : String(format: String(localized: "%@ to %@"),
                                                              points.first?.bytes.bytes ?? "", points.last?.bytes.bytes ?? ""))
        }
        .padding(Space.l)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.border, lineWidth: 1))
    }
}

/// "Grew" or "Shrank": a heading, then a row for each folder with its change and a bar sized by it.
private struct ChangeSection: View {
    @Environment(AppModel.self) private var model
    let title: LocalizedStringKey
    let changes: [SizeChange]
    let growing: Bool

    var body: some View {
        let color = growing ? SpaceChangesView.grewColor : SpaceChangesView.shrankColor
        let largest = changes.map { abs($0.delta) }.max() ?? 1
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: 6) {
                Text(title).font(.headline)
                Text("\(changes.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            if changes.isEmpty {
                Text(growing ? "Nothing grew noticeably here." : "Nothing shrank noticeably here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, Space.s)
            } else {
                ForEach(Array(changes.enumerated()), id: \.element.id) { index, change in
                    ChangeRow(change: change, largest: largest, color: color)
                        .entrance(index: index, offset: 8, scale: 0.99)
                }
            }
        }
        .motion(Motion.spring, value: changes.map(\.path))
    }
}

/// One folder in a change list. Its name, change and bar drill into it; the buttons beside it show it on the map or
/// in Finder.
private struct ChangeRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let change: SizeChange
    let largest: Int64
    let color: Color
    @State private var hovering = false

    var body: some View {
        let name = (change.path as NSString).lastPathComponent
        let parent = (change.path as NSString).deletingLastPathComponent
        let onMap = model.canShowInMap(change.path)
        let signed = SpaceChangeText.signed(change)
        HStack(spacing: 10) {
            Button {
                model.spaceChanges.drill(into: change.path)
            } label: {
                HStack(spacing: 10) {
                    IconTile(symbol: "folder.fill", gradient: .tile(color), size: 26)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(name)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 6)
                            Text(signed)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(color)
                                .contentTransition(.numericText(value: Double(change.delta)))
                        }
                        SizeBar(fraction: Double(abs(change.delta)) / Double(max(largest, 1)), color: color, height: 5)
                        Text(verbatim: (parent as NSString).abbreviatingWithTildeInPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Show the changes inside this folder"))
            .accessibilityLabel(String(format: String(localized: "%@, %@"), name, signed))
            .accessibilityHint(String(localized: "Opens the changes inside this folder"))

            HStack(spacing: 2) {
                Button {
                    model.showInMap(change.path)
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!onMap)
                .help(onMap ? String(localized: "Show in Map") : String(localized: "This folder is not in the current scan."))
                .accessibilityLabel(String(localized: "Show in Map"))

                Button {
                    model.revealPath(change.path)
                } label: {
                    Image(systemName: "magnifyingglass")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Reveal in Finder"))
                .accessibilityLabel(String(localized: "Reveal in Finder"))
            }
            .foregroundStyle(hovering ? Color.accentColor : Color.secondary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .fill(Palette.card)
            .shadow(color: .black.opacity(hovering ? 0.10 : 0.04), radius: hovering ? 6 : 2, y: 1))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.border, lineWidth: 1))
        .onHover { inside in
            withAnimation(Motion.hover.unless(reduceMotion)) { hovering = inside }
        }
        .contextMenu {
            Button("Show in Map") { model.showInMap(change.path) }.disabled(!onMap)
            Button("Reveal in Finder") { model.revealPath(change.path) }
        }
    }
}
