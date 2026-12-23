import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// How big the re-encoded video is: the same size as the original, or at most 1920 × 1080.
public enum ShrinkQuality: String, CaseIterable, Sendable, Identifiable {
    case sameSize
    case hd1080

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sameSize: return String(localized: "Same size")
        case .hd1080: return String(localized: "1080p")
        }
    }

    /// The AVFoundation export preset for this choice.
    public var presetName: String {
        switch self {
        case .sameSize: return "AVAssetExportPresetHEVCHighestQuality"
        case .hd1080: return "AVAssetExportPresetHEVC1920x1080"
        }
    }
}

/// What a video file holds, read with AVFoundation.
public struct VideoInfo: Sendable, Equatable {
    /// Length in seconds.
    public var duration: Double
    /// Picture size as shown (rotation applied).
    public var width: Int
    public var height: Int
    /// The video codec as a four-character code, such as "avc1" or "hvc1".
    public var codec: String
    /// The video track's data rate in bits per second; 0 when unknown.
    public var videoBitsPerSecond: Double
    public var frameRate: Double
    public var hasAudio: Bool

    public init(duration: Double, width: Int, height: Int, codec: String, videoBitsPerSecond: Double,
                frameRate: Double, hasAudio: Bool) {
        self.duration = duration
        self.width = width
        self.height = height
        self.codec = codec
        self.videoBitsPerSecond = videoBitsPerSecond
        self.frameRate = frameRate
        self.hasAudio = hasAudio
    }

    public var isHEVC: Bool { ["hvc1", "hev1", "dvh1", "dvhe"].contains(codec) }
}

/// Guesses of what HEVC needs, used to pick videos and show what shrinking may save before anything is encoded.
public enum ShrinkEstimate {
    /// The video bit rate HEVC is expected to need for a 1080p, 30 fps picture at the export's high quality.
    static let referenceBitsPerSecond: Double = 5_000_000
    static let referencePixels: Double = 1920 * 1080
    static let audioBitsPerSecond: Double = 160_000

    /// The picture size the export makes: unchanged, or scaled down to fit 1920 × 1080 (never up).
    public static func outputSize(width: Int, height: Int, quality: ShrinkQuality) -> (width: Int, height: Int) {
        guard quality == .hd1080, width > 0, height > 0 else { return (width, height) }
        let long = Double(max(width, height)), short = Double(min(width, height))
        let scale = min(1, 1920 / long, 1080 / short)
        return (Int((Double(width) * scale).rounded()), Int((Double(height) * scale).rounded()))
    }

    /// The video bit rate expected after the export, growing a little slower than the picture size and frame rate.
    public static func targetVideoBitsPerSecond(width: Int, height: Int, frameRate: Double, quality: ShrinkQuality) -> Double {
        let size = outputSize(width: width, height: height, quality: quality)
        let pixels = Double(max(1, size.width * size.height))
        let fps = min(120, max(15, frameRate > 0 ? frameRate : 30))
        return referenceBitsPerSecond * pow(pixels / referencePixels, 0.75) * (fps / 30).squareRoot()
    }

    /// The size the file is expected to have after shrinking: duration × target bit rate, plus audio and a little
    /// for the container. Never more than `bytes`, the size it has now.
    public static func estimatedBytes(info: VideoInfo, bytes: Int64, quality: ShrinkQuality) -> Int64 {
        var bitsPerSecond = targetVideoBitsPerSecond(width: info.width, height: info.height, frameRate: info.frameRate,
                                                     quality: quality)
        // A video already below the target keeps (about) its own rate.
        if info.videoBitsPerSecond > 0 { bitsPerSecond = min(bitsPerSecond, info.videoBitsPerSecond) }
        if info.hasAudio { bitsPerSecond += audioBitsPerSecond }
        let estimate = Int64((bitsPerSecond * max(0, info.duration) / 8 * 1.01).rounded())
        return min(bytes, max(0, estimate))
    }
}

/// Why a video is not offered for shrinking.
public enum ShrinkSkip: Sendable, Equatable {
    case notVideo
    case symbolicLink
    case tooSmall
    case cloudOnly
    case insideLibrary
    case protected(String)
    case missing
    case unreadable
    case noVideoTrack
    case alreadyCompact
    case openElsewhere

    public var message: String {
        switch self {
        case .notVideo: return String(localized: "Only MOV, MP4 and M4V videos can be shrunk.")
        case .symbolicLink: return String(localized: "This is a link to a video, not the video itself.")
        case .tooSmall: return String(localized: "Too small to be worth shrinking.")
        case .cloudOnly: return String(localized: "Kept only in the cloud, so it takes no space on this Mac.")
        case .insideLibrary: return String(localized: "Inside a Photos, iMovie, Final Cut or TV library, which only its app may change.")
        case .protected(let reason): return reason
        case .missing: return String(localized: "This item no longer exists.")
        case .unreadable: return String(localized: "This video could not be read.")
        case .noVideoTrack: return String(localized: "This file has no video track.")
        case .alreadyCompact: return String(localized: "Already compact")
        case .openElsewhere: return String(localized: "Open in another app. Quit it and try again.")
        }
    }
}

/// A video looked at for shrinking: what it is, its size, and why it is skipped, if it is.
public struct ShrinkCandidate: Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    public let name: String
    /// Space the file takes on disk now.
    public let bytes: Int64
    public let info: VideoInfo?
    /// Set when the file is never offered, whatever the quality.
    public let skip: ShrinkSkip?
    /// The share of its size shrinking must save; below that the original is kept.
    public let minimumSaving: Double

    public init(path: String, bytes: Int64, info: VideoInfo?, skip: ShrinkSkip?, minimumSaving: Double = 0.1) {
        self.path = path
        name = (path as NSString).lastPathComponent
        self.bytes = bytes
        self.info = info
        self.skip = skip
        self.minimumSaving = minimumSaving
    }

    public func estimatedBytes(_ quality: ShrinkQuality) -> Int64 {
        guard let info else { return bytes }
        return ShrinkEstimate.estimatedBytes(info: info, bytes: bytes, quality: quality)
    }

    public func estimatedSaving(_ quality: ShrinkQuality) -> Int64 { max(0, bytes - estimatedBytes(quality)) }

    /// Why this video is skipped at `quality`: its own skip, or "Already compact" when HEVC is not expected to
    /// save enough (an HEVC video near the target rate, or any video whose estimate is too close to its size).
    public func skip(for quality: ShrinkQuality) -> ShrinkSkip? {
        if let skip { return skip }
        guard let info else { return .unreadable }
        if info.isHEVC && info.videoBitsPerSecond > 0 {
            let target = ShrinkEstimate.targetVideoBitsPerSecond(width: info.width, height: info.height,
                                                                 frameRate: info.frameRate, quality: quality)
            let scaled = ShrinkEstimate.outputSize(width: info.width, height: info.height, quality: quality)
            if info.videoBitsPerSecond <= target * 1.3 && scaled.width == info.width { return .alreadyCompact }
        }
        if Double(estimatedBytes(quality)) > Double(bytes) * (1 - minimumSaving) { return .alreadyCompact }
        return nil
    }
}

/// What happened to one video.
public struct ShrinkResult: Sendable, Equatable, Identifiable {
    public enum Outcome: Sendable, Equatable {
        /// Re-encoded; the original is in the Trash and the smaller file has its name.
        case shrunk
        /// The new file would not have been smaller by enough, so it was removed and the original kept.
        case alreadyCompact
        case skipped(ShrinkSkip)
        case cancelled
        case failed(String)
    }

    public var id: String { path }
    public let path: String
    public let originalBytes: Int64
    /// The new file's size; 0 unless shrunk.
    public let newBytes: Int64
    /// Where the original went in the Trash.
    public let trashedTo: String?
    public let outcome: Outcome

    public init(path: String, originalBytes: Int64, newBytes: Int64 = 0, trashedTo: String? = nil, outcome: Outcome) {
        self.path = path
        self.originalBytes = originalBytes
        self.newBytes = newBytes
        self.trashedTo = trashedTo
        self.outcome = outcome
    }

    public var succeeded: Bool { outcome == .shrunk }
    public var savedBytes: Int64 { succeeded ? max(0, originalBytes - newBytes) : 0 }

    /// A sentence for a video that was not shrunk; nil when it was.
    public var message: String? {
        switch outcome {
        case .shrunk: return nil
        case .alreadyCompact: return String(localized: "Already compact")
        case .skipped(let skip): return skip.message
        case .cancelled: return String(localized: "Cancelled. The original was not changed.")
        case .failed(let message): return message
        }
    }
}

/// Re-encodes a video into `destination`. The real one uses AVFoundation; tests swap in others.
public protocol VideoEncoding: Sendable {
    /// Writes the re-encoded video to `destination`, which does not exist yet, reporting progress from 0 to 1.
    /// Throws `CancellationError` when the task is cancelled.
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws
}

/// Re-encodes videos in HEVC next to themselves, checks the result, and only then swaps it in for the original,
/// which goes to the Trash. Any failure before the swap leaves the original untouched; a failure during the swap puts
/// the original back. Nothing is ever deleted permanently except the temporary file of a failed attempt.
public struct ShrinkVideosService: Sendable {
    public let policy: SafetyPolicy
    public let trasher: Trasher
    public let history: CleanupHistory?
    /// Videos smaller than this are not offered.
    public var minimumBytes: Int64
    /// The new file must be at least this much smaller than the original, or the original is kept.
    public var minimumSaving: Double
    /// How far the new file's length may differ from the original's, in seconds.
    public var durationTolerance: Double = 0.5
    public var encoder: VideoEncoding
    /// True when another app has the file open. The default asks `lsof`.
    public var isOpenElsewhere: @Sendable (String) -> Bool
    /// Reads a video's tracks. Tests may replace it.
    public var inspect: @Sendable (String) async -> VideoInfo?
    /// Renames the checked new file into the original's place. Tests make it fail.
    var rename: @Sendable (String, String) throws -> Void = { try FileManager.default.moveItem(atPath: $0, toPath: $1) }
    /// Copies dates, tags and permissions from the original to the new file. Tests make it fail.
    var copyAttributes: @Sendable (String, String) throws -> Void = { try ShrinkVideosService.copyAttributes(from: $0, to: $1) }

    public static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    public init(policy: SafetyPolicy = SafetyPolicy(), trasher: Trasher = SystemTrasher(),
                history: CleanupHistory? = .standard, minimumBytes: Int64 = 50_000_000, minimumSaving: Double = 0.1,
                encoder: VideoEncoding? = nil, isOpenElsewhere: (@Sendable (String) -> Bool)? = nil,
                inspect: (@Sendable (String) async -> VideoInfo?)? = nil) {
        self.policy = policy
        self.trasher = trasher
        self.history = history
        self.minimumBytes = minimumBytes
        self.minimumSaving = minimumSaving
        #if canImport(AVFoundation)
        self.encoder = encoder ?? AVFoundationVideoEncoder()
        self.inspect = inspect ?? { await VideoInspector.info(path: $0) }
        #else
        self.encoder = encoder ?? UnavailableEncoder()
        self.inspect = inspect ?? { _ in nil }
        #endif
        self.isOpenElsewhere = isOpenElsewhere ?? { ShrinkVideosService.isOpenInOtherProcess($0) }
    }

    // MARK: Picking

    /// The cheap checks that need no video decoding: kind, size, links, cloud, libraries and the safety rules.
    /// Returns the size on disk with the reason the file is skipped, if it is.
    public func precheck(path rawPath: String) -> (bytes: Int64, skip: ShrinkSkip?) {
        let path = DiskScanner.standardize(rawPath)
        guard Self.videoExtensions.contains((path as NSString).pathExtension.lowercased()) else { return (0, .notVideo) }
        guard let entry = DirectoryReader.entry(atPath: path) else { return (0, .missing) }
        if entry.kind == .symlink { return (0, .symbolicLink) }
        guard entry.kind == .file else { return (0, .notVideo) }
        let bytes = entry.allocated
        if CloudPlaceholder.isDataless(flags: entry.fileFlags, allocated: entry.allocated, length: entry.length,
                                       isDirectory: false, inCloudFolder: CloudPlaceholder.isInCloudFolder(path)) {
            return (bytes, .cloudOnly)
        }
        if BigVideoFinder.isInsideLibraryBundle(path) || SafetyPolicy.isInsideRenamedPhotosLibrary(path) {
            return (bytes, .insideLibrary)
        }
        if case .blocked(let reason) = policy.verdict(for: path) { return (bytes, .protected(reason)) }
        if bytes < minimumBytes { return (bytes, .tooSmall) }
        return (bytes, nil)
    }

    /// Looks at one video: the cheap checks, then its tracks.
    public func candidate(path rawPath: String) async -> ShrinkCandidate {
        let path = DiskScanner.standardize(rawPath)
        let (bytes, skip) = precheck(path: path)
        if let skip { return ShrinkCandidate(path: path, bytes: bytes, info: nil, skip: skip, minimumSaving: minimumSaving) }
        guard let info = await inspect(path) else {
            return ShrinkCandidate(path: path, bytes: bytes, info: nil, skip: .unreadable, minimumSaving: minimumSaving)
        }
        let noVideo: ShrinkSkip? = info.width > 0 && info.height > 0 ? nil : .noVideoTrack
        return ShrinkCandidate(path: path, bytes: bytes, info: info, skip: noVideo, minimumSaving: minimumSaving)
    }

    // MARK: Shrinking

    /// The hidden file the new video is written to, next to the original: `.Name.shrinking-1a2b3c4d.mov`.
    public static func temporaryPath(for path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let tag = UUID().uuidString.prefix(8).lowercased()
        return DiskScanner.join(folder, ".\(base).shrinking-\(tag).\(ext)")
    }

    /// Re-encodes one video and, when the result is checked and smaller, swaps it in and moves the original to the
    /// Trash. Successful shrinks are recorded in the Space Freed history. Cancelling stops the encode and removes the
    /// temporary file; once the swap has begun it finishes (or is undone) first.
    public func shrink(path rawPath: String, quality: ShrinkQuality,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> ShrinkResult {
        let result = await shrinkWithoutRecording(path: rawPath, quality: quality, progress: progress)
        if result.succeeded, let destination = result.trashedTo {
            let record = CleanupResult(path: result.path, bytes: result.savedBytes, trashedTo: destination, error: nil)
            try? history?.append(CleanupReport(date: Date(), results: [record], tool: .shrinkVideos))
        }
        return result
    }

    func shrinkWithoutRecording(path rawPath: String, quality: ShrinkQuality,
                                progress: @escaping @Sendable (Double) -> Void) async -> ShrinkResult {
        let path = DiskScanner.standardize(rawPath)
        let fm = FileManager.default
        let (bytes, skip) = precheck(path: path)
        func result(_ outcome: ShrinkResult.Outcome) -> ShrinkResult {
            ShrinkResult(path: path, originalBytes: bytes, outcome: outcome)
        }
        if let skip { return result(.skipped(skip)) }
        if Task.isCancelled { return result(.cancelled) }
        if isOpenElsewhere(path) { return result(.skipped(.openElsewhere)) }
        guard let before = DirectoryReader.entry(atPath: path) else { return result(.skipped(.missing)) }
        guard let original = await inspect(path) else { return result(.skipped(.unreadable)) }
        guard original.width > 0, original.height > 0 else { return result(.skipped(.noVideoTrack)) }
        let candidate = ShrinkCandidate(path: path, bytes: bytes, info: original, skip: nil, minimumSaving: minimumSaving)
        if case .alreadyCompact? = candidate.skip(for: quality) { return result(.alreadyCompact) }

        let folder = (path as NSString).deletingLastPathComponent
        let needed = max(candidate.estimatedBytes(quality) * 3 / 2, 10_000_000)
        if let available = CompressionService.availableBytes(at: folder), available < needed {
            return result(.failed(String(format: String(localized: "There is not enough free space to make the smaller copy. It can need up to %@."), ByteFormat.string(needed))))
        }

        var temp = Self.temporaryPath(for: path)
        // Never write over (or later remove) anything that is already there.
        while DirectoryReader.entry(atPath: temp) != nil { temp = Self.temporaryPath(for: path) }
        func discardTemp() { if temp != path { try? fm.removeItem(atPath: temp) } }

        // 1. Encode next to the original.
        do {
            try Task.checkCancellation()
            try await encoder.encode(source: path, destination: temp, quality: quality, progress: progress)
            try Task.checkCancellation()
        } catch {
            discardTemp()
            if error is CancellationError || Task.isCancelled { return result(.cancelled) }
            return result(.failed(String(format: String(localized: "The video could not be re-encoded: %@ The original was not changed."), error.localizedDescription)))
        }

        // 2. Check the new file: a real, non-empty video of the same length.
        let unchanged = String(localized: "The new file did not pass its check, so it was removed. The original was not changed.")
        guard let made = DirectoryReader.entry(atPath: temp), made.kind == .file, made.length > 0 else {
            discardTemp()
            return result(.failed(unchanged))
        }
        guard let encoded = await inspect(temp), encoded.width > 0, encoded.height > 0,
              abs(encoded.duration - original.duration) <= durationTolerance else {
            discardTemp()
            return result(.failed(unchanged))
        }
        if Task.isCancelled {
            discardTemp()
            return result(.cancelled)
        }
        let newBytes = made.allocated
        if Double(newBytes) > Double(bytes) * (1 - minimumSaving) {
            discardTemp()
            return result(.alreadyCompact)
        }

        // 3. The original must be the file that was encoded.
        guard let now = DirectoryReader.entry(atPath: path), now.kind == .file, now.inode == before.inode,
              now.length == before.length, now.modified == before.modified else {
            discardTemp()
            return result(.failed(String(localized: "The video changed while it was being shrunk, so the new file was removed. The original was not changed.")))
        }

        // 4. Carry over dates, tags and permissions.
        do {
            try copyAttributes(path, temp)
        } catch {
            discardTemp()
            return result(.failed(String(format: String(localized: "The dates and tags could not be copied: %@ The original was not changed."), error.localizedDescription)))
        }
        if Task.isCancelled {
            discardTemp()
            return result(.cancelled)
        }

        // 5. Swap: the original to the Trash, then the new file into its place. Not cancelled from here on.
        let trashed: String?
        do {
            trashed = try trasher.moveToTrash(path: path)
        } catch {
            discardTemp()
            return result(.failed(String(format: String(localized: "The original could not be moved to the Trash: %@ It was not changed."), error.localizedDescription)))
        }
        do {
            try rename(temp, path)
        } catch {
            let renameError = error.localizedDescription
            // Put the original back where it was.
            if let trashed, (try? fm.moveItem(atPath: trashed, toPath: path)) != nil {
                discardTemp()
                return result(.failed(String(format: String(localized: "The new file could not take the original's name: %@ The original was put back."), renameError)))
            }
            // The original stays in the Trash and the new file is kept, so neither copy is lost.
            return ShrinkResult(path: path, originalBytes: bytes, trashedTo: trashed, outcome: .failed(String(format: String(localized: "The new file could not take the original's name: %@ The original is in the Trash and the new file was kept as “%@”."), renameError, (temp as NSString).lastPathComponent)))
        }
        return ShrinkResult(path: path, originalBytes: bytes, newBytes: newBytes, trashedTo: trashed, outcome: .shrunk)
    }

    // MARK: Helpers

    /// Copies the creation and modification dates, the POSIX permissions and the Finder tags.
    public static func copyAttributes(from source: String, to destination: String) throws {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: source)
        var copied: [FileAttributeKey: Any] = [:]
        for key in [FileAttributeKey.creationDate, .modificationDate, .posixPermissions] {
            if let value = attributes[key] { copied[key] = value }
        }
        try fm.setAttributes(copied, ofItemAtPath: destination)
        #if os(macOS)
        let tags = try URL(fileURLWithPath: source).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
        if !tags.isEmpty {
            try (URL(fileURLWithPath: destination) as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
        }
        #endif
    }

    /// True when `lsof` lists another process with the file open. Gives up (false) after a few seconds.
    public static func isOpenInOtherProcess(_ path: String) -> Bool {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-t", "-w", "--", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        if done.wait(timeout: .now() + 5) == .timedOut {
            process.terminate()
            return false
        }
        let me = ProcessInfo.processInfo.processIdentifier
        let pids = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int32($0) }
        return pids.contains { $0 != me }
        #else
        return false
        #endif
    }
}

#if !canImport(AVFoundation)
struct UnavailableEncoder: VideoEncoding {
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        throw CleanupError.trashUnavailable
    }
}
#endif

#if canImport(AVFoundation)
/// Reads the tracks of a video.
public enum VideoInspector {
    public static func info(path: String) async -> VideoInfo? {
        let asset = AVURLAsset(url: FileNameBytes.fileURL(path))
        do {
            let duration = try await asset.load(.duration)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard duration.isNumeric else { return nil }
            var info = VideoInfo(duration: duration.seconds, width: 0, height: 0, codec: "", videoBitsPerSecond: 0,
                                 frameRate: 0, hasAudio: !audioTracks.isEmpty)
            if let track = videoTracks.first {
                let (size, transform, rate, fps, formats) = try await track.load(
                    .naturalSize, .preferredTransform, .estimatedDataRate, .nominalFrameRate, .formatDescriptions)
                let shown = size.applying(transform)
                info.width = Int(abs(shown.width).rounded())
                info.height = Int(abs(shown.height).rounded())
                info.videoBitsPerSecond = Double(rate)
                info.frameRate = Double(fps)
                if let format = formats.first {
                    info.codec = fourCC(CMFormatDescriptionGetMediaSubType(format))
                }
            }
            return info
        } catch {
            return nil
        }
    }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

/// Re-encodes with `AVAssetExportSession` and an HEVC preset, keeping the original's container.
public struct AVFoundationVideoEncoder: VideoEncoding {
    public init() {}

    public enum EncodeError: Error, LocalizedError {
        case presetUnavailable
        case containerUnsupported
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .presetUnavailable: return String(localized: "This Mac cannot encode this video in HEVC.")
            case .containerUnsupported: return String(localized: "This video's file type cannot hold HEVC.")
            case .failed(let reason): return reason
            }
        }
    }

    static func fileType(for path: String) -> AVFileType {
        switch (path as NSString).pathExtension.lowercased() {
        case "mp4": return .mp4
        case "m4v": return .m4v
        default: return .mov
        }
    }

    public func encode(source: String, destination: String, quality: ShrinkQuality,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: FileNameBytes.fileURL(source))
        guard let session = AVAssetExportSession(asset: asset, presetName: quality.presetName) else {
            throw EncodeError.presetUnavailable
        }
        let type = Self.fileType(for: destination)
        guard session.supportedFileTypes.contains(type) else { throw EncodeError.containerUnsupported }
        session.outputURL = FileNameBytes.fileURL(destination)
        session.outputFileType = type
        session.shouldOptimizeForNetworkUse = false
        let box = ExportBox(session)

        await withTaskCancellationHandler {
            let watcher = Task {
                while !Task.isCancelled {
                    progress(Double(box.session.progress))
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            defer { watcher.cancel() }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                box.session.exportAsynchronously { continuation.resume() }
            }
        } onCancel: {
            box.session.cancelExport()
        }
        try Task.checkCancellation()
        switch session.status {
        case .completed:
            progress(1)
        case .cancelled:
            throw CancellationError()
        default:
            throw EncodeError.failed(session.error?.localizedDescription ?? String(localized: "Unknown error"))
        }
    }
}

private final class ExportBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
}
#endif
