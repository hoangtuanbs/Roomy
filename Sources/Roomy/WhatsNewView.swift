import RoomyCore
import SwiftUI

/// The "What's new" sheet: the highlights of the version just installed (or of the newest version, from the Help
/// menu). A sparkle at the top, then one row per highlight, each arriving after the one above it. Continue, Return
/// and Escape close it.
struct WhatsNewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The icon colours, taken in turn from the category colours so the rows match the rest of the app.
    private static let tints: [Color] = [
        FileCategory.folder.color, FileCategory.archive.color, FileCategory.image.color,
        FileCategory.application.color, FileCategory.audio.color, FileCategory.developer.color,
    ]

    var body: some View {
        if let entry = model.whatsNewEntry {
            VStack(alignment: .leading, spacing: Space.xl) {
                header(entry)
                VStack(alignment: .leading, spacing: Space.l) {
                    ForEach(Array(entry.highlights.enumerated()), id: \.offset) { index, highlight in
                        HighlightRow(highlight: highlight, tint: Self.tints[index % Self.tints.count])
                            .entrance(index: index, offset: 10)
                    }
                }
                HStack {
                    Spacer()
                    Button("Continue") { model.showWhatsNew = false }
                        .buttonStyle(.primaryAction(.scan))
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.large)
            }
            .padding(Space.xxl)
            .frame(width: 480)
            .fixedSize(horizontal: false, vertical: true)
            .onExitCommand { model.showWhatsNew = false }
        }
    }

    private func header(_ entry: ReleaseNotes.Entry) -> some View {
        HStack(alignment: .center, spacing: Space.l) {
            Image(systemName: "sparkles")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(LinearGradient.scan)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
            Text("What's new in RoomyDisk \(entry.version)")
                .font(Typo.sheetTitle)
                .accessibilityAddTraits(.isHeader)
        }
        .entrance(offset: 8)
    }
}

/// One change: a coloured icon, its title and one line of detail. VoiceOver reads the row as one item.
private struct HighlightRow: View {
    let highlight: ReleaseNotes.Highlight
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            IconTile(symbol: highlight.symbol, gradient: .tile(tint), size: 30)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(highlight.title)
                    .font(.headline)
                Text(highlight.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
