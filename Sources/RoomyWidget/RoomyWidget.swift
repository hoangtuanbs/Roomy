import RoomyCore
import SwiftUI
import WidgetKit

// The desktop and Notification Center widget: how much room each drive has left, refreshed every 15 minutes and
// right after RoomyDisk frees space. A click opens RoomyDisk. It runs in the App Sandbox and reads free space itself, so it shares no files
// with the app.

/// One moment of the widget: the drives as they were at `date`.
struct FreeSpaceEntry: TimelineEntry {
    let date: Date
    let drives: [FreeSpaceGlance]
}

struct FreeSpaceProvider: TimelineProvider {
    /// How often the widget reads the drives again. WidgetKit may stretch it when the Mac is busy or asleep.
    static let refresh: TimeInterval = 15 * 60
    /// The startup disk and two more: as many as the largest widget has room for.
    static let driveLimit = 3

    func placeholder(in context: Context) -> FreeSpaceEntry {
        FreeSpaceEntry(date: .now, drives: FreeSpaceGlance.samples)
    }

    func getSnapshot(in context: Context, completion: @escaping (FreeSpaceEntry) -> Void) {
        // The gallery shows sample drives until the widget is placed, as Apple's widgets do.
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        Task { completion(await Self.read()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FreeSpaceEntry>) -> Void) {
        Task {
            let entry = await Self.read()
            completion(Timeline(entries: [entry], policy: .after(entry.date.addingTimeInterval(Self.refresh))))
        }
    }

    static func read() async -> FreeSpaceEntry {
        let volumes = await VolumeLister(source: WidgetVolumeSource()).list()
        var drives = FreeSpaceGlance.pick(from: volumes, limit: driveLimit)
        if drives.isEmpty, let space = DiskSpace.read(forPath: "/", scanned: 0) {
            drives = [FreeSpaceGlance(path: "/", name: String(localized: "Startup disk"), isStartup: true,
                                      totalBytes: space.total, freeBytes: space.availableForImportantUsage)]
        }
        return FreeSpaceEntry(date: .now, drives: drives)
    }
}

/// The Mac's drives as the widget reads them. The widget has only a few seconds to answer, so network shares and disk
/// images, which it does not show, are left out before anything is read, and each drive but the startup disk gets a
/// second to answer. A drive that does not (a sleeping hard disk) shows the numbers the kernel already knows.
struct WidgetVolumeSource: VolumeSource {
    static let deadline: TimeInterval = 1
    private let system = SystemVolumeSource()

    func mounts() -> [MountRecord] {
        system.mounts().filter { $0.isLocal && !$0.isDiskImage }
    }

    func properties(ofVolumeAt path: String) -> VolumeProperties? {
        if path == "/" { return system.properties(ofVolumeAt: path) }
        let system = self.system
        return TimeLimit.run(seconds: Self.deadline, stuck: .shared, volume: path) {
            Reading(properties: system.properties(ofVolumeAt: path))
        }?.properties
    }

    /// Not optional itself, since TimeLimit's nil means the read ran out of time.
    private struct Reading: Sendable {
        let properties: VolumeProperties?
    }
}

// MARK: Look

extension FreeSpaceGlance.Level {
    /// Green, amber and red, the hues the app uses for good, warning and danger.
    var tint: Color {
        switch self {
        case .plenty: return Color(red: 0.26, green: 0.75, blue: 0.56)
        case .low: return Color(red: 0.97, green: 0.62, blue: 0.30)
        case .critical: return Color(red: 0.94, green: 0.36, blue: 0.42)
        }
    }

    /// The tint a quarter of the way to white, for the light end of the gradient.
    private var highlight: Color {
        switch self {
        case .plenty: return Color(red: 0.45, green: 0.81, blue: 0.67)
        case .low: return Color(red: 0.98, green: 0.72, blue: 0.48)
        case .critical: return Color(red: 0.96, green: 0.52, blue: 0.57)
        }
    }

    var gradient: LinearGradient {
        LinearGradient(colors: [highlight, tint], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var label: String {
        switch self {
        case .plenty: return String(localized: "Plenty of room")
        case .low: return String(localized: "Getting full")
        case .critical: return String(localized: "Almost full")
        }
    }

    var symbol: String {
        switch self {
        case .plenty: return "checkmark.circle.fill"
        case .low: return "exclamationmark.circle.fill"
        case .critical: return "exclamationmark.triangle.fill"
        }
    }
}

/// The animations of the widget. WidgetKit plays them when a new reading replaces the last one.
private enum WidgetMotion {
    static let sweep = Animation.spring(response: 0.9, dampingFraction: 0.82)
    static let count = Animation.smooth(duration: 0.6)
}

/// A ring that fills with the used part of the disk, a soft glow behind its end, and the free space in the middle.
struct SpaceRing: View {
    let drive: FreeSpaceGlance
    var lineWidth: CGFloat = 11
    var showsNumber = true

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.015, drive.usedFraction))
                .stroke(drive.level.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: drive.level.tint.opacity(0.35), radius: 4)
                .widgetAccentable()
                .animation(WidgetMotion.sweep, value: drive.usedFraction)
            if showsNumber {
                VStack(spacing: 0) {
                    Text(ByteFormat.string(drive.freeBytes))
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .contentTransition(.numericText(value: Double(drive.freeBytes)))
                        .animation(WidgetMotion.count, value: drive.freeBytes)
                    Text("free")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, lineWidth + 2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(drive.name))
        .accessibilityValue(Text(String(format: String(localized: "%@ free of %@"),
                                        ByteFormat.string(drive.freeBytes), ByteFormat.string(drive.totalBytes))))
    }
}

/// A slim bar for one drive in the medium and large widgets.
struct DriveRow: View {
    let drive: FreeSpaceGlance

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: drive.isStartup ? "internaldrive.fill" : "externaldrive.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(drive.name)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(ByteFormat.string(drive.freeBytes))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(drive.level == .plenty ? Color.secondary : drive.level.tint)
                    .contentTransition(.numericText(value: Double(drive.freeBytes)))
                    .animation(WidgetMotion.count, value: drive.freeBytes)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(drive.level.gradient)
                        .frame(width: max(5, geo.size.width * drive.usedFraction))
                        .widgetAccentable()
                        .animation(WidgetMotion.sweep, value: drive.usedFraction)
                }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(drive.name))
        .accessibilityValue(Text(String(format: String(localized: "%@ free of %@"),
                                        ByteFormat.string(drive.freeBytes), ByteFormat.string(drive.totalBytes))))
    }
}

/// The level of the startup disk in words, with its symbol.
struct LevelChip: View {
    let level: FreeSpaceGlance.Level

    var body: some View {
        Label(level.label, systemImage: level.symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(level.tint)
            .lineLimit(1)
            .contentTransition(.symbolEffect(.replace))
            .transition(.push(from: .bottom))
            .id(level)
    }
}

struct FreeSpaceWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: FreeSpaceEntry

    private var startup: FreeSpaceGlance? { entry.drives.first }
    private var others: [FreeSpaceGlance] { Array(entry.drives.dropFirst()) }

    var body: some View {
        Group {
            if let startup {
                switch family {
                case .systemSmall: small(startup)
                case .systemLarge: large(startup)
                default: medium(startup)
                }
            } else {
                ContentUnavailableView("No drives", systemImage: "internaldrive")
            }
        }
        .containerBackground(for: .widget) {
            LinearGradient(colors: [(startup?.level.tint ?? .gray).opacity(0.10), .clear],
                           startPoint: .top, endPoint: .bottom)
        }
    }

    private func small(_ drive: FreeSpaceGlance) -> some View {
        VStack(spacing: 8) {
            SpaceRing(drive: drive)
            LevelChip(level: drive.level)
        }
    }

    private func medium(_ drive: FreeSpaceGlance) -> some View {
        HStack(spacing: 16) {
            SpaceRing(drive: drive)
                .frame(maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 8) {
                header(drive)
                if others.isEmpty {
                    Spacer(minLength: 0)
                    usedOf(drive)
                } else {
                    Spacer(minLength: 0)
                    ForEach(others.prefix(2)) { DriveRow(drive: $0) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func large(_ drive: FreeSpaceGlance) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            header(drive)
            HStack(spacing: 18) {
                SpaceRing(drive: drive, lineWidth: 16)
                    .frame(width: 130, height: 130)
                VStack(alignment: .leading, spacing: 6) {
                    stat(String(localized: "Free"), drive.freeBytes, tint: drive.level.tint)
                    stat(String(localized: "Used"), drive.usedBytes, tint: .secondary)
                    stat(String(localized: "Size"), drive.totalBytes, tint: .secondary)
                }
            }
            .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
            if others.isEmpty {
                Text("Connect a drive to see its free space here too.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 10) {
                    ForEach(others) { DriveRow(drive: $0) }
                }
            }
            Text(entry.date, style: .time)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func header(_ drive: FreeSpaceGlance) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(drive.name)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .lineLimit(1)
            LevelChip(level: drive.level)
        }
    }

    private func usedOf(_ drive: FreeSpaceGlance) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(Int((drive.usedFraction * 100).rounded()))% used")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .contentTransition(.numericText(value: drive.usedFraction))
                .animation(WidgetMotion.count, value: drive.usedFraction)
            Text(String(format: String(localized: "of %@"), ByteFormat.string(drive.totalBytes)))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private func stat(_ title: String, _ bytes: Int64, tint: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(ByteFormat.string(bytes))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .contentTransition(.numericText(value: Double(bytes)))
                .animation(WidgetMotion.count, value: bytes)
        }
    }
}

struct FreeSpaceWidget: Widget {
    /// Also used by the app to ask for a fresh reading after it frees space.
    static let kind = "FreeSpace"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: FreeSpaceProvider()) { entry in
            FreeSpaceWidgetView(entry: entry)
        }
        .configurationDisplayName("Free space")
        .description("How much room your drives have left.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct RoomyWidgets: WidgetBundle {
    var body: some Widget {
        FreeSpaceWidget()
    }
}
