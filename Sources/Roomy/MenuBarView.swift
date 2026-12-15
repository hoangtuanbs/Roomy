import AppKit
import Charts
import RoomyCore
import SwiftUI

/// Whether the menu bar icon is shown. On by default.
enum MenuBarSettings {
    static let key = "showInMenuBar"
    static var isShown: Bool { AppEnvironment.defaults.object(forKey: key) as? Bool ?? true }
}

/// The menu bar icon, with how much junk can be freed next to it when that is worth saying.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AutoCheckSettings.showAmountKey, store: AppEnvironment.defaults) private var showAmount = true
    @AppStorage(AutoCheckSettings.amountThresholdKey, store: AppEnvironment.defaults) private var thresholdGB = 1

    private var amount: String? {
        let bytes = model.autoCheck.reclaimable
        guard showAmount, bytes > 0, bytes >= Int64(thresholdGB) * 1_000_000_000 else { return nil }
        return ByteFormat.short(bytes)
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "internaldrive")
            if let amount {
                Text(amount).monospacedDigit()
            }
        }
    }
}

/// The popover under the menu bar icon: the disks, what can be freed, and a few actions.
struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(MenuBarDiskModel.self) private var disks

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if disks.disks.isEmpty {
                Text("No disks found").foregroundStyle(.secondary)
            }
            ForEach(disks.disks) { disk in
                MenuBarDiskRow(disk: disk, health: model.diskHealth.verdict(forVolume: disk.path))
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            if let startup = model.usageHistory.history.volumes.first(where: \.isStartup), startup.samples.count >= 2 {
                MenuBarUsageRow(volume: startup, live: disks.disks.first(where: \.isStartup)?.space)
            }
            Divider()
            MenuBarQuickClean()
            Divider()
            MenuBarAction(title: "Open RoomyDisk", symbol: "macwindow", tint: .scan) { openMain() }
            MenuBarAction(title: "Smart Clean…", symbol: "sparkles", tint: .smartClean) {
                model.openSmartClean()
                openMain()
            }
            MenuBarAction(title: "Disk Health…", symbol: "stethoscope", tint: .diskHealth) {
                model.openDiskHealth()
                openMain()
            }
            Divider()
            MenuBarAction(title: "Quit", symbol: "power", tint: .tile(Color(red: 0.55, green: 0.57, blue: 0.62))) { NSApplication.shared.terminate(nil) }
        }
        .padding(14)
        .frame(width: 290)
        .onAppear {
            disks.refresh()
            model.diskHealth.refreshIfStale()
            model.autoCheck.checkIfListIsMissing()
            if !model.usageHistory.loaded { model.usageHistory.load() }
        }
    }

    private func openMain() {
        MainWindow.bringForward()
    }
}

/// One disk: its name, a dot for its health, free space, and a bar of how much is used.
struct MenuBarDiskRow: View {
    let disk: MenuBarDisk
    /// The health of the physical disk under this volume, nil before it has been read.
    var health: DiskHealthVerdict?

    private var usedFraction: Double {
        guard disk.space.total > 0 else { return 0 }
        return Double(disk.space.used) / Double(disk.space.total)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(disk.name, systemImage: disk.isStartup ? "internaldrive" : "externaldrive")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                if let health {
                    HealthDot(verdict: health)
                }
                Spacer()
                Text("\(disk.space.available.bytes) free")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(disk.space.available)))
            }
            SizeBar(fraction: usedFraction, color: usedFraction > 0.9 ? FileCategory.video.color : FileCategory.folder.color)
            Text("\(disk.space.used.bytes) used of \(disk.space.total.bytes)")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(disk.space.used)))
        }
    }
}

/// A plain menu row that highlights when hovered.
struct MenuBarAction: View {
    let title: LocalizedStringKey
    let symbol: String
    var tint: LinearGradient? = nil
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    init(title: LocalizedStringKey, symbol: String, tint: LinearGradient? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if let tint {
                    IconTile(symbol: symbol, gradient: tint, size: 22)
                } else {
                    Image(systemName: symbol).frame(width: 22)
                }
                Text(title)
                Spacer(minLength: 0)
            }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovered ? Color.primary.opacity(0.08) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(Motion.hover.unless(reduceMotion)) { hovered = inside }
        }
    }
}

/// The startup disk's usage over the last 30 days as a sparkline, and how much it changed since yesterday. Opens
/// Usage History for that disk.
struct MenuBarUsageRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let volume: VolumeUsageHistory
    /// Used space on the startup disk right now, from the live reading; nil before it is known.
    /// The startup disk as read now.
    let live: DiskSpace?
    @State private var hovered = false
    @State private var drawn: CGFloat = 0

    private var recent: [UsageSample] {
        UsageTrend.samples(volume.samples, lastDays: 30, now: model.usageHistory.now())
    }

    /// The change since yesterday's record, when there is one and the live reading is known. After a few days away
    /// the last record is older than yesterday, and nothing is said rather than a wrong "since yesterday".
    private var change: Int64? {
        let now = model.usageHistory.now()
        // A record of a disk of another size is not this disk (the startup disk was replaced or reformatted).
        guard let live, let baseline = UsageTrend.baseline(volume.samples, now: now),
              abs(Double(live.total - baseline.total)) <= Double(baseline.total) * 0.01,
              UsageTrend.isYesterday(baseline, now: now) else { return nil }
        return live.used - baseline.used
    }

    private var changeText: String? {
        guard let change else { return nil }
        if abs(change) < 50_000_000 { return String(localized: "No change since yesterday") }
        let sign = change > 0 ? "+" : "\u{2212}"
        return String(format: String(localized: "%@ since yesterday"), sign + ByteFormat.string(abs(change)))
    }

    private var changeColor: Color {
        guard let change else { return .secondary }
        if change > 1_000_000_000 { return .orange }
        if change < -50_000_000 { return .green }
        return .secondary
    }

    var body: some View {
        Button {
            model.openUsageHistory(volume: volume.id)
            MainWindow.bringForward()
        } label: {
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Usage History")
                        .font(.system(size: 12, weight: .medium))
                    if let changeText {
                        Text(changeText)
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(changeColor)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 0)
                UsageSparkline(samples: recent)
                    .frame(width: 90, height: 26)
                    .mask {
                        // Draws the line in from the left: the mask grows from nothing to the full width.
                        Rectangle().scaleEffect(x: drawn, anchor: .leading)
                    }
                    .accessibilityHidden(true)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovered ? Color.primary.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(Motion.hover.unless(reduceMotion)) { hovered = inside }
        }
        .help("See how full your disks were, day by day")
        .accessibilityLabel(Text("Usage History"))
        .accessibilityValue(changeText ?? "")
        .onAppear {
            if reduceMotion {
                drawn = 1
            } else {
                withAnimation(.easeOut(duration: 0.8)) { drawn = 1 }
            }
        }
    }
}

/// The line and soft area of a sparkline, in the Usage History colours, with no axes.
struct UsageSparkline: View {
    let samples: [UsageSample]

    var body: some View {
        let values = samples.map { Double($0.used) }
        let low = values.min() ?? 0
        let high = max(values.max() ?? 0, low + 1)
        Chart(samples, id: \.day) { sample in
            AreaMark(x: .value("Day", sample.date), y: .value("Used", Double(sample.used)))
                .interpolationMethod(.catmullRom)
                .foregroundStyle(LinearGradient.usageHistory.opacity(0.18))
            LineMark(x: .value("Day", sample.date), y: .value("Used", Double(sample.used)))
                .interpolationMethod(.catmullRom)
                .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .foregroundStyle(LinearGradient.usageHistory)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: low...high)
    }
}

/// A small dot in the colour of a disk's health, which pops in when the health is first known.
struct HealthDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let verdict: DiskHealthVerdict
    @State private var shown = false

    var body: some View {
        Circle()
            .fill(verdict.color)
            .frame(width: 7, height: 7)
            .scaleEffect(shown ? 1 : 0.2)
            .animation(Motion.quick.unless(reduceMotion), value: verdict)
            .onAppear {
                if reduceMotion { shown = true } else { withAnimation(Motion.bouncy) { shown = true } }
            }
            .help("Disk health: \(verdict.title)")
            .accessibilityLabel("Disk health: \(verdict.title)")
    }
}
