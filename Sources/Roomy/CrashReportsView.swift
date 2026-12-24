import RoomyCore
import SwiftUI

extension LinearGradient {
    /// Crash Reports: a calm indigo, so the window reads as help, not alarm.
    static let crashReports = LinearGradient(
        colors: [Color(red: 0.45, green: 0.47, blue: 0.98), Color(red: 0.36, green: 0.30, blue: 0.86)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

/// The Crash Reports window: the reports on the left, the chosen one on the right with Copy, Report on GitHub, Show
/// in Finder and Delete. When reports are off it explains them and offers to turn them on; with none it says so.
struct CrashReportsView: View {
    @State private var model = CrashReportsModel.shared
    @AppStorage(CrashReportsModel.enabledKey, store: AppEnvironment.defaults) private var enabled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingDeleteAll = false

    var body: some View {
        Group {
            if model.reports.isEmpty {
                CrashReportsEmptyView(enabled: enabled) { model.setEnabled(true) }
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else {
                HStack(spacing: 0) {
                    list
                        .frame(width: 260)
                    Divider()
                    if let report = model.selected {
                        CrashReportDetail(report: report, copied: model.copiedID == report.id)
                            .id(report.id)
                            .transition(.opacity)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(minWidth: 720, minHeight: 440)
        .motion(Motion.smooth, value: model.reports.isEmpty)
        .motion(Motion.smooth, value: model.selected?.id)
        .onAppear { model.reload() }
        .confirmationDialog("Delete every crash report?", isPresented: $confirmingDeleteAll, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) { model.deleteAll() }
        } message: {
            Text("The reports are removed from this Mac. This cannot be undone.")
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            List(selection: Binding(get: { model.selected?.id }, set: { model.selectedID = $0 })) {
                ForEach(Array(model.reports.enumerated()), id: \.element.id) { index, report in
                    CrashReportRow(report: report)
                        .tag(report.id)
                        .entrance(index: index, offset: 8)
                        .contextMenu {
                            Button("Copy Report") { model.copy(report) }
                            Button("Show in Finder") { model.showInFinder(report) }
                            Divider()
                            Button("Delete", role: .destructive) { model.delete(report) }
                        }
                }
            }
            .listStyle(.sidebar)
            .motion(Motion.list(model.reports.count, reduceMotion) ?? Motion.quick, value: model.reports.map(\.id))
            Divider()
            HStack {
                Toggle("Keep crash reports", isOn: Binding(get: { enabled }, set: { model.setEnabled($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .lineLimit(1)
                Spacer(minLength: Space.xs)
                Button("Delete All…") { confirmingDeleteAll = true }
                    .controlSize(.small)
            }
            .padding(Space.s)
        }
    }
}

/// One report in the list: a coloured icon for a crash or a hang, what happened, and when.
private struct CrashReportRow: View {
    let report: CrashReport

    var body: some View {
        HStack(spacing: Space.s) {
            IconTile(symbol: report.kind == .crash ? "bolt.trianglebadge.exclamationmark.fill" : "hourglass",
                     gradient: .tile(report.kind == .crash ? FileCategory.video.color : FileCategory.audio.color), size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(report.kind == .crash ? String(localized: "Crash") : String(localized: "Hang"))
                    .font(.headline)
                Text(report.receivedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !report.appVersion.isEmpty {
                    Text("RoomyDisk \(report.appVersion)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// The chosen report: a header with what happened and the actions, the privacy note, then the whole text.
private struct CrashReportDetail: View {
    let report: CrashReport
    let copied: Bool
    private var model: CrashReportsModel { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .center, spacing: Space.m) {
                IconTile(symbol: report.kind == .crash ? "bolt.trianglebadge.exclamationmark.fill" : "hourglass",
                         gradient: .crashReports, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.summary)
                        .font(Typo.sheetTitle)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    Text([report.appVersion.isEmpty ? nil : "RoomyDisk \(report.appVersion)",
                          report.osVersion.isEmpty ? nil : report.osVersion]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .entrance(offset: 6)

            HStack(spacing: Space.s) {
                Button("Report on GitHub…") { model.reportOnGitHub(report) }
                    .buttonStyle(.primaryAction(.crashReports))
                    .help("Copies the report and opens a new issue on GitHub, where you paste it and decide what to post.")
                Button {
                    model.copy(report)
                } label: {
                    Label(copied ? "Copied" : "Copy Report", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                Button("Show in Finder") { model.showInFinder(report) }
                Spacer()
                Button(role: .destructive) { model.delete(report) } label: { Label("Delete", systemImage: "trash") }
            }
            .controlSize(.large)
            .motion(Motion.quick, value: copied)
            .entrance(index: 1, offset: 6)

            Label("This report stays on this Mac. RoomyDisk sends nothing; you choose what to share. Paths in your home folder show as ~.",
                  systemImage: "lock.shield")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .entrance(index: 2, offset: 6)

            ScrollView(.vertical) {
                Text(report.text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(Space.m)
            }
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            .accessibilityLabel("Report text")
            .entrance(index: 3, offset: 6)
        }
        .padding(Space.xl)
    }
}

/// No reports: an explanation and a button to turn them on, or, when they are on, a calm all-clear.
private struct CrashReportsEmptyView: View {
    let enabled: Bool
    let turnOn: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: Space.l) {
            Image(systemName: enabled ? "checkmark.shield.fill" : "lock.shield.fill")
                .font(.system(size: 54, weight: .semibold))
                .foregroundStyle(LinearGradient.crashReports)
                .symbolEffect(.bounce, value: enabled)
                .symbolEffect(.pulse, options: .repeating, isActive: enabled && !reduceMotion)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
                .entrance(offset: 10, scale: 0.9)
            Text(enabled ? String(localized: "No crashes so far") : String(localized: "Crash reports are off"))
                .font(Typo.heroTitle)
                .entrance(index: 1, offset: 8)
            Text(enabled
                 ? String(localized: "If RoomyDisk ever quits unexpectedly or stops responding, macOS hands the report to RoomyDisk at the next launch, and it shows up here.")
                 : String(localized: "Turn them on to keep the reports macOS makes when RoomyDisk crashes or stops responding. They stay on this Mac. RoomyDisk sends nothing: you read a report and decide whether to post it on GitHub."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .fixedSize(horizontal: false, vertical: true)
                .entrance(index: 2, offset: 8)
            if !enabled {
                Button("Turn On Crash Reports", action: turnOn)
                    .buttonStyle(.primaryAction(.crashReports))
                    .controlSize(.large)
                    .entrance(index: 3, offset: 8)
            }
        }
        .padding(Space.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .motion(Motion.smooth, value: enabled)
    }
}

/// The Settings tab: the switch, what it does, and the way to the reports.
struct CrashReportSettings: View {
    @State private var model = CrashReportsModel.shared
    @AppStorage(CrashReportsModel.enabledKey, store: AppEnvironment.defaults) private var enabled = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section {
                Toggle("Keep crash reports", isOn: Binding(get: { enabled }, set: { model.setEnabled($0) }))
            } footer: {
                Text("macOS records why RoomyDisk crashed or stopped responding. With this on, RoomyDisk keeps those reports on this Mac for 90 days and tells you when there is a new one. Nothing is sent: you read a report and decide whether to post it on GitHub.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Button("Show Crash Reports…") { openWindow(id: CrashReportsModel.windowID) }
                    .badge(model.reports.count)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.reload() }
    }
}
