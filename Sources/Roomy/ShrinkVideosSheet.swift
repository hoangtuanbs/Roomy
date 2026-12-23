import AVFoundation
import AppKit
import RoomyCore
import SwiftUI

/// The pink-to-violet gradient of Shrink Videos.
extension LinearGradient {
    static let shrinkVideos = LinearGradient(
        colors: [FileCategory.video.color, Color(red: 0.52, green: 0.36, blue: 0.90)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

extension View {
    /// Presents the Shrink Videos sheet on this view when the model is shown from `presentation`.
    func shrinkVideosSheet(_ model: AppModel, from presentation: ShrinkVideosModel.Presentation) -> some View {
        sheet(isPresented: Binding(
            get: { model.shrinkVideos.presentation == presentation },
            set: { shown in if !shown { model.shrinkVideos.close() } }
        )) {
            ShrinkVideosSheet().environment(model)
        }
    }
}

extension AppModel {
    /// True for a MOV, MP4 or M4V file in the scan that may be changed: offers "Shrink Video…".
    func isShrinkableVideo(_ node: ScanTree.Index) -> Bool {
        guard let tree, tree.kind(node) == .file else { return false }
        guard ShrinkVideosService.videoExtensions.contains((tree.name(node) as NSString).pathExtension.lowercased())
        else { return false }
        let flags = tree.flags(node)
        if flags.contains(.removed) || flags.contains(.dataless) || flags.contains(.inaccessible) { return false }
        guard !verdict(for: node).isBlocked else { return false }
        let path = path(of: node)
        // Cloud drives are left alone, and so are editing formats such as ProRes (Spotlight knows the codec).
        return !CloudPlaceholder.isInCloudFolder(path) && !VideoInspector.spotlightSaysEditingFormat(path: path)
    }

    func openShrinkVideo(_ node: ScanTree.Index) {
        guard isShrinkableVideo(node) else { return }
        shrinkVideos.open(paths: [path(of: node)], from: .main)
    }
}

struct ShrinkVideosSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shrink = model.shrinkVideos
        ToolSheet {
            ShrinkVideosHeader()
        } content: {
            ZStack {
                if shrink.phase == .loading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Reading the videos…").foregroundStyle(.secondary)
                    }
                    .transition(.opacity)
                } else if shrink.rows.isEmpty {
                    ContentUnavailableView("No videos to shrink", systemImage: "film.stack")
                        .transition(.opacity)
                } else {
                    VStack(spacing: 0) {
                        ShrinkControls()
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(Array(shrink.rows.enumerated()), id: \.element.id) { index, row in
                                    ShrinkVideoRow(row: row)
                                        .entrance(index: index, offset: 8)
                                }
                            }
                            .padding(Space.l)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .animation(Motion.smooth.unless(reduceMotion), value: shrink.phase)
        } footer: {
            footer
        }
        .frame(width: 660, height: 580)
        .interactiveDismissDisabled(shrink.isWorking)
    }

    @ViewBuilder private var footer: some View {
        let shrink = model.shrinkVideos
        HStack {
            switch shrink.phase {
            case .loading, .ready:
                Text("Originals go to the Trash, so Put Back still works.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { shrink.close() }
                    .keyboardShortcut(.cancelAction)
                let count = shrink.shrinkableRows.count
                Button(count == 0 ? String(localized: "Start")
                       : String(format: String(localized: "Shrink %lld %@"), count, Plural.word(count, "video", "videos"))) {
                    shrink.start()
                }
                // Not the default button: Return alone never starts re-encoding.
                .buttonStyle(.primaryAction(.shrinkVideos))
                .disabled(shrink.phase != .ready || count == 0)
            case .working:
                Spacer()
                Button("Stop") { shrink.cancel() }
                    .help("Stop the current video and skip the rest. Nothing is changed for the videos not finished.")
            case .finished:
                if shrink.shrunkCount > 0 {
                    Button("Open Trash") { model.openTrash() }
                }
                Spacer()
                Button("Done") { shrink.close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct ShrinkVideosHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shrink = model.shrinkVideos
        ToolSheetHeader(title: "Shrink Videos",
                        subtitle: Text("Re-encode big videos in HEVC on this Mac. The originals go to the Trash."),
                        gradient: .shrinkVideos) {
            Image(systemName: "film.stack")
                .symbolEffect(.pulse, isActive: shrink.isWorking && !reduceMotion)
                .accessibilityHidden(true)
        } accessory: {
            switch shrink.phase {
            case .loading:
                EmptyView()
            case .ready:
                ToolSheetTotal(value: Text(String(format: String(localized: "about %@"), shrink.estimatedSaving.bytes)),
                               caption: Text("could be freed"))
                    .contentTransition(.numericText(value: Double(shrink.estimatedSaving)))
                    .animation(Motion.quick.unless(reduceMotion), value: shrink.estimatedSaving)
            case .working, .finished:
                VStack(alignment: .trailing, spacing: 2) {
                    CountingBytes(shrink.savedBytes)
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundStyle(shrink.savedBytes > 0 ? Color.green : Color.primary)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.9), value: shrink.savedBytes)
                    Text("freed when you empty the Trash").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(format: String(localized: "Frees %@ when you empty the Trash"), shrink.savedBytes.bytes))
            }
        }
    }
}

/// The quality picker before the start, and the overall bar while working.
private struct ShrinkControls: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var shrink = model.shrinkVideos
        VStack(alignment: .leading, spacing: 8) {
            switch shrink.phase {
            case .loading, .ready:
                HStack(spacing: 12) {
                    Picker("Quality", selection: $shrink.quality) {
                        ForEach(ShrinkQuality.allCases) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    Text(shrink.quality == .sameSize
                         ? "Keeps the picture size. HEVC needs far less space for the same look."
                         : "Larger videos are scaled down to 1920 × 1080, which saves the most.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .working, .finished:
                let total = shrink.queue.count
                HStack {
                    Text(shrink.phase == .finished
                         ? String(format: String(localized: "Shrank %lld of %lld"), shrink.shrunkCount, total)
                         : String(format: String(localized: "Shrinking %lld of %lld…"), min(shrink.doneCount + 1, total), total))
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Spacer()
                    Text(Int(shrink.overallFraction * 100), format: .percent)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .animation(Motion.quick.unless(reduceMotion), value: shrink.doneCount)
                OverallBar(fraction: shrink.overallFraction)
                    .accessibilityElement()
                    .accessibilityLabel("Overall progress")
                    .accessibilityValue(Text(Int(shrink.overallFraction * 100), format: .percent))
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.l)
    }
}

private struct OverallBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(LinearGradient.shrinkVideos)
                    .frame(width: max(8, geometry.size.width * fraction))
                    .animation(Motion.smooth.unless(reduceMotion), value: fraction)
            }
        }
        .frame(height: 8)
    }
}

/// One video: its picture, its size now and after, and how its shrink went.
private struct ShrinkVideoRow: View {
    @Environment(AppModel.self) private var model
    let row: ShrinkVideosModel.Row

    var body: some View {
        let shrink = model.shrinkVideos
        let candidate = row.candidate
        let skip = candidate.skip(for: shrink.quality)

        HStack(spacing: 12) {
            VideoThumbnail(path: candidate.path, duration: candidate.info?.duration ?? 0)
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.name).lineLimit(1).truncationMode(.middle)
                detail(skip: skip)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            status(skip: skip)
            if shrink.phase == .ready {
                Button {
                    shrink.remove(row)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .help("Leave this video out")
                .accessibilityLabel(String(format: String(localized: "Leave out %@"), candidate.name))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .card()
        .opacity(skip != nil && row.result == nil ? 0.6 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(candidate.name)
        .accessibilityValue(accessibilityValue(skip: skip))
    }

    @ViewBuilder private func detail(skip: ShrinkSkip?) -> some View {
        let candidate = row.candidate
        let quality = model.shrinkVideos.quality
        if let result = row.result {
            if result.succeeded {
                Text(String(format: String(localized: "%@ became %@. Frees %@ when you empty the Trash."),
                            result.originalBytes.bytes, result.newBytes.bytes, result.savedBytes.bytes))
            } else {
                Text(result.message ?? String(localized: "Unknown error"))
            }
        } else if let skip {
            Text(skip.message)
        } else {
            Text(String(format: String(localized: "%@ → about %@"), candidate.bytes.bytes, candidate.estimatedBytes(quality).bytes))
        }
    }

    @ViewBuilder private func status(skip: ShrinkSkip?) -> some View {
        switch row.state {
        case .waiting:
            if skip == nil {
                Text("−\(row.candidate.estimatedSaving(model.shrinkVideos.quality).bytes)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        case .working(let fraction):
            FileProgressRing(fraction: fraction)
        case .done(let result):
            DoneBadge(result: result)
        }
    }

    private func accessibilityValue(skip: ShrinkSkip?) -> String {
        let candidate = row.candidate
        switch row.state {
        case .waiting:
            if let skip { return skip.message }
            return String(format: String(localized: "%@ now, about %@ after shrinking"), candidate.bytes.bytes,
                          candidate.estimatedBytes(model.shrinkVideos.quality).bytes)
        case .working(let fraction):
            return String(format: String(localized: "Shrinking, %lld percent"), Int(fraction * 100))
        case .done(let result):
            if result.succeeded {
                return String(format: String(localized: "Frees %@ when you empty the Trash"), result.savedBytes.bytes)
            }
            return result.message ?? ""
        }
    }
}

/// A small ring that fills as one video is encoded.
private struct FileProgressRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let fraction: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: 4)
            Circle()
                .trim(from: 0, to: max(0.03, fraction))
                .stroke(LinearGradient.shrinkVideos, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(Motion.smooth.unless(reduceMotion), value: fraction)
            Text(Int(fraction * 100), format: .percent)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
        .frame(width: 34, height: 34)
        .transition(.scale.combined(with: .opacity))
        .accessibilityHidden(true)
    }
}

/// The end of one video: the saved size counting up beside a check that pops in, or why it was left alone.
private struct DoneBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let result: ShrinkResult
    @State private var shown = false

    var body: some View {
        Group {
            switch result.outcome {
            case .shrunk:
                HStack(spacing: 6) {
                    CountingBytes(shown ? result.savedBytes : 0)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.green)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.green.gradient)
                        .scaleEffect(shown ? 1 : 0.2)
                        .opacity(shown ? 1 : 0)
                        .symbolEffect(.bounce, value: shown)
                }
            case .alreadyCompact:
                Label("Already compact", systemImage: "checkmark.seal")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .cancelled, .skipped:
                Label("Not changed", systemImage: "minus.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .shrunkOriginalKept:
                Label("Original kept", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .labelStyle(.titleAndIcon)
        .accessibilityHidden(true)
        .onAppear {
            guard !shown else { return }
            if reduceMotion {
                shown = true
            } else {
                withAnimation(.spring(response: 0.9, dampingFraction: 0.75)) { shown = true }
            }
        }
    }
}

/// A frame from the middle of the first second or so, made with AVAssetImageGenerator.
private struct VideoThumbnail: View {
    let path: String
    let duration: Double
    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.08))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: "film").foregroundStyle(.tertiary)
            }
        }
        .frame(width: 64, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
        .task(id: path) {
            let made = await Self.thumbnail(path: path, at: min(1, duration / 2),
                                            size: CGSize(width: 64 * displayScale, height: 40 * displayScale))
            guard !Task.isCancelled, let made else { return }
            withAnimation(.easeOut(duration: 0.25)) { image = made }
        }
    }

    nonisolated static func thumbnail(path: String, at seconds: Double, size: CGSize) async -> NSImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: FileNameBytes.fileURL(path)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: size.width * 2, height: size.height * 2)
        guard let (cgImage, _) = try? await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 600))
        else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
