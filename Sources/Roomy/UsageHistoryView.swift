import Charts
import RoomyCore
import SwiftUI

/// Usage History: how full each disk was, day by day. A volume picker and a range, a chart of the used space that
/// draws in from the left, the change over the range and the trend, then the biggest rises. Each rise can be
/// scanned with Find what grew when its disk is connected. Read-only apart from that.
struct UsageHistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let usage = model.usageHistory
        ToolSheet {
            UsageHistoryHeader()
        } content: {
            ZStack {
                if !usage.loaded {
                    ProgressView().controlSize(.large)
                        .transition(.opacity)
                } else if usage.history.isEmpty {
                    ContentUnavailableView {
                        Label("No history yet", systemImage: "chart.xyaxis.line")
                    } description: {
                        Text("RoomyDisk records how full each disk is once a day while it runs. Come back tomorrow to see the first change.")
                    }
                    .transition(.opacity)
                } else {
                    UsageHistoryContent()
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(Motion.smooth.unless(reduceMotion), value: usage.loaded)
        } footer: {
            HStack(spacing: 10) {
                Label("Recorded once a day while RoomyDisk runs, and by the background check.",
                      systemImage: "calendar.badge.clock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(minWidth: 780, idealWidth: 880, minHeight: 620, idealHeight: 740)
    }
}

// MARK: Colours and small helpers

private enum UsageColors {
    static let teal = Color(red: 0.18, green: 0.78, blue: 0.80)
    static let indigo = Color(red: 0.36, green: 0.40, blue: 0.93)
    /// Under the line: the teal fades out to clear.
    static let area = LinearGradient(
        colors: [UsageColors.teal.opacity(0.35), UsageColors.indigo.opacity(0.10), UsageColors.indigo.opacity(0)],
        startPoint: .top, endPoint: .bottom
    )
}

/// Growth is warm and shrinkage green, as on Space Changes.
private enum UsageChangeColor {
    static func of(_ delta: Int64) -> Color {
        delta > 0 ? SpaceChangesView.grewColor : delta < 0 ? SpaceChangesView.shrankColor : .secondary
    }
}

private extension UsageTrend.Range {
    /// The short label on the range picker.
    var shortLabel: LocalizedStringKey {
        switch self {
        case .week: return "7D"
        case .month: return "30D"
        case .quarter: return "90D"
        case .year: return "1Y"
        }
    }

    /// What VoiceOver says for the range picker.
    var spokenLabel: LocalizedStringKey {
        switch self {
        case .week: return "Last 7 days"
        case .month: return "Last 30 days"
        case .quarter: return "Last 90 days"
        case .year: return "Last year"
        }
    }
}

// MARK: Header

private struct UsageHistoryHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let usage = model.usageHistory
        ToolSheetHeader(title: "Usage History",
                        subtitle: Text("How full each disk was, day by day."),
                        gradient: .usageHistory) {
            Image(systemName: "chart.xyaxis.line")
                .accessibilityHidden(true)
        } accessory: {
            if usage.loaded, let latest = usage.volume?.latest {
                ToolSheetTotal(value: Text(latest.used.bytes),
                               caption: Text("used of \(latest.total.bytes)"))
                    .contentTransition(.numericText())
            }
        }
    }
}

// MARK: Content

/// The controls, the chart, the four figures and the biggest jumps, on the well.
private struct UsageHistoryContent: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                UsageControls()
                    .entrance()
                UsageChartCard()
                    .entrance(index: 1)
                UsageStatsRow()
                    .entrance(index: 2)
                UsageJumpsSection()
                    .entrance(index: 3)
            }
            .padding(18)
        }
    }
}

/// The volume picker (segmented for a few disks, a menu for more) and the range picker.
private struct UsageControls: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let usage = model.usageHistory
        let volumes = usage.history.volumes
        let volumeSelection = Binding<String>(
            get: { usage.volume?.id ?? "" },
            set: { id in withAnimation(Motion.spring.unless(reduceMotion)) { usage.selectedVolumeID = id } }
        )
        let rangeSelection = Binding<UsageTrend.Range>(
            get: { usage.range },
            set: { range in withAnimation(Motion.spring.unless(reduceMotion)) { usage.range = range } }
        )
        HStack(spacing: Space.m) {
            if volumes.count <= 3 {
                Picker("Disk", selection: volumeSelection) {
                    ForEach(volumes) { volume in
                        Text(Self.title(for: volume, usage: usage)).tag(volume.id)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            } else {
                Picker("Disk", selection: volumeSelection) {
                    ForEach(volumes) { volume in
                        Text(Self.title(for: volume, usage: usage)).tag(volume.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }

            Spacer(minLength: Space.m)

            Picker("Range", selection: rangeSelection) {
                ForEach(UsageTrend.Range.allCases) { range in
                    Text(range.shortLabel)
                        .tag(range)
                        .accessibilityLabel(range.spokenLabel)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }

    /// The name, with "(not connected)" after one that is not plugged in now.
    private static func title(for volume: VolumeUsageHistory, usage: UsageHistoryModel) -> String {
        guard !usage.connectedPaths.contains(volume.path) else { return volume.name }
        return String(format: String(localized: "%@ (not connected)"), volume.name)
    }
}

// MARK: Chart

/// The used space over the range. The line draws in from the left, and hovering or dragging across it shows the
/// day under the pointer.
private struct UsageChartCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawProgress: CGFloat = 0
    @State private var hoveredDay: String?

    var body: some View {
        let usage = model.usageHistory
        let volume = usage.volume
        let range = usage.range
        let samples = usage.samples
        let total = volume?.latest?.total ?? 0
        let change: Int64? = volume.flatMap { UsageTrend.change($0.samples, overDays: range.days, now: usage.now()) }
        let drawKey = "\(volume?.id ?? "")|\(range.rawValue)"

        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline) {
                Text("Used space")
                    .font(.headline)
                Spacer()
                if let change {
                    Text(String(format: String(localized: "%@ in %lld days"), SpaceChangeText.signed(change), range.days))
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(UsageChangeColor.of(change))
                        .contentTransition(.numericText(value: Double(change)))
                }
            }

            if samples.count < 2 {
                Text("Not enough days recorded in this range yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 260)
            } else {
                chart(samples: samples, total: total, range: range)
                    .frame(height: 260)
            }
        }
        .padding(Space.l)
        .card(hoverable: false)
        .task(id: drawKey) {
            hoveredDay = nil
            if reduceMotion {
                drawProgress = 1
                return
            }
            var reset = Transaction()
            reset.disablesAnimations = true
            withTransaction(reset) { drawProgress = 0 }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(16))
            withAnimation(.easeOut(duration: 0.9)) { drawProgress = 1 }
        }
    }

    private func chart(samples: [UsageSample], total: Int64, range: UsageTrend.Range) -> some View {
        let used = samples.map { Double($0.used) }
        let low = used.min() ?? 0
        let high = used.max() ?? 0
        let spread = max(high - low, max(high * 0.02, 1))
        let showCapacity = total > 0 && high > 0.7 * Double(total)
        let lower = max(0, low - spread * 0.2)
        var upper = high + spread * 0.12
        if showCapacity { upper = max(upper, Double(total)) }

        let hoveredIndex = hoveredDay.flatMap { day in samples.firstIndex { $0.day == day } }
        let hoveredSample = hoveredIndex.map { samples[$0] }
        let hoveredChange = hoveredIndex.flatMap { index -> Int64? in
            index > 0 ? samples[index].used - samples[index - 1].used : nil
        }
        let axis = Self.xAxis(for: range)

        return Chart {
            ForEach(samples, id: \.day) { sample in
                AreaMark(x: .value("Date", sample.date), y: .value("Used", Double(sample.used)))
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(UsageColors.area)
                LineMark(x: .value("Date", sample.date), y: .value("Used", Double(sample.used)))
                    .interpolationMethod(.catmullRom)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    .foregroundStyle(LinearGradient.usageHistory)
            }

            if showCapacity {
                RuleMark(y: .value("Capacity", Double(total)))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .annotation(position: .top, alignment: .leading) {
                        Text("Capacity")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
            }

            if let sample = hoveredSample {
                RuleMark(x: .value("Date", sample.date))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                PointMark(x: .value("Date", sample.date), y: .value("Used", Double(sample.used)))
                    .symbolSize(120)
                    .foregroundStyle(.white)
                PointMark(x: .value("Date", sample.date), y: .value("Used", Double(sample.used)))
                    .symbolSize(80)
                    .foregroundStyle(UsageColors.teal)
                    .annotation(position: .top, spacing: 10,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        UsageTooltip(sample: sample, change: hoveredChange)
                    }
            }
        }
        .chartYScale(domain: lower...upper)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(Palette.hairline)
                AxisValueLabel {
                    if let bytes = value.as(Double.self) {
                        Text(Int64(bytes).bytes)
                            .font(.caption)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: axis.component, count: axis.count)) { _ in
                AxisValueLabel(format: axis.format)
            }
        }
        .chartPlotStyle { plot in
            plot.mask {
                // Taller than the plot, so the tooltip and the capacity label above the line are not cut off.
                GeometryReader { geo in
                    Rectangle()
                        .frame(width: (geo.size.width + 120) * drawProgress, height: geo.size.height + 160)
                        .offset(x: -60, y: -80)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            pick(x: location.x, proxy: proxy, geo: geo, samples: samples)
                        case .ended:
                            withAnimation(Motion.hover.unless(reduceMotion)) { hoveredDay = nil }
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                pick(x: value.location.x, proxy: proxy, geo: geo, samples: samples)
                            }
                    )
            }
        }
        .accessibilityLabel(Text("Used space"))
    }

    /// Selects the nearest sample to the horizontal position inside the chart overlay.
    private func pick(x: CGFloat, proxy: ChartProxy, geo: GeometryProxy, samples: [UsageSample]) {
        guard let plotFrame = proxy.plotFrame else { return }
        let originX = geo[plotFrame].origin.x
        guard let date: Date = proxy.value(atX: x - originX),
              let nearest = samples.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }),
              hoveredDay != nearest.day else { return }
        withAnimation(Motion.hover.unless(reduceMotion)) { hoveredDay = nearest.day }
    }

    /// The spacing and format of the dates along the bottom, by range.
    private static func xAxis(for range: UsageTrend.Range) -> (component: Calendar.Component, count: Int, format: Date.FormatStyle) {
        switch range {
        case .week:
            return (.day, 1, Date.FormatStyle.dateTime.month(.abbreviated).day())
        case .month:
            return (.weekOfYear, 1, Date.FormatStyle.dateTime.month(.abbreviated).day())
        case .quarter:
            return (.month, 1, Date.FormatStyle.dateTime.month(.abbreviated))
        case .year:
            return (.month, 2, Date.FormatStyle.dateTime.month(.abbreviated))
        }
    }
}

/// The small card that follows the pointer: the day, the used space and the change from the sample before.
private struct UsageTooltip: View {
    let sample: UsageSample
    let change: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(sample.date.formatted(date: .abbreviated, time: .omitted))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(sample.used.bytes)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .monospacedDigit()
            if let change {
                Text(SpaceChangeText.signed(change))
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(UsageChangeColor.of(change))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(Palette.card)
                .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(Palette.border, lineWidth: 1)
        )
    }
}

// MARK: Figures

/// Four cards: the change this week and this month, the average growth per day, and when the disk would be full.
private struct UsageStatsRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let usage = model.usageHistory
        let week = usage.weekChange
        let month = usage.monthChange
        let daily = usage.dailyGrowth.map { Int64($0.rounded()) }
        let sampleCount = usage.volume?.samples.count ?? 0

        HStack(alignment: .top, spacing: Space.m) {
            UsageStatCard(title: "This week",
                          value: week.map { SpaceChangeText.signed($0) } ?? "—",
                          color: week.map { UsageChangeColor.of($0) } ?? .secondary,
                          index: 0)
            UsageStatCard(title: "This month",
                          value: month.map { SpaceChangeText.signed($0) } ?? "—",
                          color: month.map { UsageChangeColor.of($0) } ?? .secondary,
                          index: 1)
            UsageStatCard(title: "Average per day",
                          value: daily.map { String(format: String(localized: "%@ a day"), SpaceChangeText.signed($0)) } ?? "—",
                          color: daily.map { UsageChangeColor.of($0) } ?? .secondary,
                          index: 2)
            fullCard(usage: usage, sampleCount: sampleCount)
        }
    }

    @ViewBuilder
    private func fullCard(usage: UsageHistoryModel, sampleCount: Int) -> some View {
        if let days = usage.daysUntilFull {
            let count = Int(days.rounded(.down))
            UsageStatCard(title: "Full in",
                          value: count <= 1 ? String(localized: "Within a day")
                              : String(format: String(localized: "%lld days"), Int64(count)),
                          color: days <= Double(UsageMonitor.alertSettings.fullWithinDays) ? .red : SpaceChangesView.grewColor,
                          caption: usage.projectedFullDate.map {
                              String(format: String(localized: "around %@"), $0.formatted(date: .abbreviated, time: .omitted))
                          },
                          index: 3)
        } else if let volume = usage.volume, UsageTrend.hasEnoughHistory(volume.samples, now: usage.now()) {
            UsageStatCard(title: "Full in",
                          value: String(localized: "Not filling up"),
                          color: SpaceChangesView.shrankColor,
                          index: 3)
        } else {
            UsageStatCard(title: "Full in",
                          value: String(localized: "Not enough history yet"),
                          color: .secondary,
                          index: 3)
        }
    }
}

private struct UsageStatCard: View {
    let title: LocalizedStringKey
    let value: String
    let color: Color
    var caption: String?
    let index: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(Space.l)
        .card(hoverable: false)
        .entrance(index: index)
    }
}

// MARK: Jumps

/// The biggest rises in the range, largest first, each with the option to scan the disk when it is connected.
private struct UsageJumpsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let jumps = model.usageHistory.jumps
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Biggest jumps")
                .font(Typo.sectionLabel)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .padding(.leading, 4)
                .padding(.top, 4)
            if jumps.isEmpty {
                Text("No rises in this period.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            } else {
                ForEach(Array(jumps.enumerated()), id: \.element.id) { index, jump in
                    UsageJumpRow(jump: jump)
                        .entrance(index: index, offset: 8, scale: 0.99)
                }
            }
        }
    }
}

private struct UsageJumpRow: View {
    @Environment(AppModel.self) private var model
    let jump: UsageTrend.Jump

    var body: some View {
        let usage = model.usageHistory
        let volume = usage.volume
        let connected = usage.isConnected
        let gapDays = Calendar.current.dateComponents(
            [.day],
            from: Calendar.current.startOfDay(for: jump.previousDate),
            to: Calendar.current.startOfDay(for: jump.date)
        ).day ?? 0

        HStack(spacing: 12) {
            IconTile(symbol: "arrow.up.right", gradient: .tile(SpaceChangesView.grewColor), size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(jump.date.formatted(.dateTime.month(.abbreviated).day()))
                    .font(.body.weight(.medium))
                if gapDays > 1 {
                    Text(String(format: String(localized: "since %@"),
                                jump.previousDate.formatted(date: .abbreviated, time: .omitted)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Text(SpaceChangeText.signed(jump.delta))
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(SpaceChangesView.grewColor)
            if connected, let volume {
                Button("Find what grew") {
                    model.findWhatGrew(onVolumeAt: volume.path)
                }
                .controlSize(.small)
                .help(String(localized: "Scan this disk to see which folders are largest now"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .card(radius: Radius.control + 2, hoverable: false)
    }
}
