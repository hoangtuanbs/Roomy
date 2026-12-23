import Foundation
#if canImport(Darwin)
import Darwin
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
    public var videoTrackCount: Int
    public var audioTrackCount: Int
    /// Text, subtitle, closed caption, timecode, chapter, metadata and any other tracks.
    public var otherTrackCount: Int
    /// The lengths of the first video and audio tracks, in seconds; 0 when there is none.
    public var videoTrackDuration: Double
    public var audioTrackDuration: Double
    /// HDR (PQ or HLG), wide colour (BT.2020), more than 8 bits per component, or Dolby Vision.
    public var isHDR: Bool
    /// Spatial video: MV-HEVC with a view for each eye.
    public var isSpatial: Bool
    public var hasAlpha: Bool

    public init(duration: Double, width: Int, height: Int, codec: String, videoBitsPerSecond: Double,
                frameRate: Double, hasAudio: Bool, videoTrackCount: Int? = nil, audioTrackCount: Int? = nil,
                otherTrackCount: Int = 0, videoTrackDuration: Double? = nil, audioTrackDuration: Double? = nil,
                isHDR: Bool = false, isSpatial: Bool = false, hasAlpha: Bool = false) {
        self.duration = duration
        self.width = width
        self.height = height
        self.codec = codec
        self.videoBitsPerSecond = videoBitsPerSecond
        self.frameRate = frameRate
        self.hasAudio = hasAudio
        self.videoTrackCount = videoTrackCount ?? (width > 0 && height > 0 ? 1 : 0)
        self.audioTrackCount = audioTrackCount ?? (hasAudio ? 1 : 0)
        self.otherTrackCount = otherTrackCount
        self.videoTrackDuration = videoTrackDuration ?? (self.videoTrackCount > 0 ? duration : 0)
        self.audioTrackDuration = audioTrackDuration ?? (hasAudio ? duration : 0)
        self.isHDR = isHDR
        self.isSpatial = isSpatial
        self.hasAlpha = hasAlpha
    }

    public var isHEVC: Bool { ["hvc1", "hev1", "dvh1", "dvhe"].contains(codec) }

    /// Codecs made for editing (ProRes and ProRes RAW, DNxHD/HR, Cineform, lossless and uncompressed formats): they are
    /// large on purpose, and re-encoding them would throw away what they are kept for.
    public static let editingCodecs: Set<String> = [
        "apcn", "apch", "apcs", "apco", "ap4h", "ap4x", "aprn", "aprh",
        "AVdn", "AVdh", "AVd1", "CFHD", "png", "rle", "raw", "2vuy", "yuv2", "v210", "v410", "r210", "b64a", "b48r",
        "r408", "v408", "ai5p", "ai5q", "ai12", "jpeg", "mjp2", "SVQ3",
    ]

    public var isEditingFormat: Bool { hasAlpha || Self.editingCodecs.contains(codec) }

    /// Why this video cannot be re-encoded faithfully, read from its tracks; nil when it can.
    public var skip: ShrinkSkip? {
        guard videoTrackCount > 0, width > 0, height > 0 else { return .noVideoTrack }
        if isSpatial { return .spatial }
        if isHDR { return .hdr }
        if isEditingFormat { return .editingFormat }
        if videoTrackCount > 1 || audioTrackCount > 1 || otherTrackCount > 0 { return .extraTracks }
        return nil
    }
}

/// Guesses of what HEVC needs, used to pick videos and show what shrinking may save before anything is encoded.
public enum ShrinkEstimate {
    /// The video bit rate HEVC is expected to need for a 1080p, 30 fps picture at the export's high quality.
    static let referenceBitsPerSecond: Double = 5_000_000
    static let referencePixels: Double = 1920 * 1080
    static let audioBitsPerSecond: Double = 160_000

    /// The picture size the export makes, as shown: unchanged, or scaled down so the long side fits 1920 and the
    /// short side 1080 (never up), whichever way the video is turned.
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
    case syncedFolder
    case insideLibrary
    case protected(String)
    case hardLinked
    case clone
    case missing
    case unreadable
    case noVideoTrack
    case extraTracks
    case hdr
    case spatial
    case editingFormat
    case alreadyCompact
    case openElsewhere

    public var message: String {
        switch self {
        case .notVideo: return String(localized: "Only MOV, MP4 and M4V videos can be shrunk.")
        case .symbolicLink: return String(localized: "This is a link to a video, not the video itself.")
        case .tooSmall: return String(localized: "Too small to be worth shrinking.")
        case .cloudOnly: return String(localized: "Kept only in the cloud, so it takes no space on this Mac.")
        case .syncedFolder: return String(localized: "In a cloud drive that syncs it, so it is left as it is.")
        case .insideLibrary: return String(localized: "Inside a Photos, iMovie, Final Cut or TV library, which only its app may change.")
        case .protected(let reason): return reason
        case .hardLinked: return String(localized: "Another name points at the same file, so shrinking it would free nothing.")
        case .clone: return String(localized: "Shares its space with a copy of it (an APFS clone), so shrinking it would free little.")
        case .missing: return String(localized: "This item no longer exists.")
        case .unreadable: return String(localized: "This video could not be read.")
        case .noVideoTrack: return String(localized: "This file has no video track.")
        case .extraTracks: return String(localized: "Has subtitles, chapters, timecode or extra tracks that re-encoding could lose.")
        case .hdr: return String(localized: "HDR, 10-bit or Dolby Vision video, which re-encoding could flatten.")
        case .spatial: return String(localized: "Spatial video, which re-encoding would turn flat.")
        case .editingFormat: return String(localized: "Editing format, kept as is.")
        case .alreadyCompact: return String(localized: "Already compact")
        case .openElsewhere: return String(localized: "May be open in another app. Quit it and try again.")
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

    /// Why this video is skipped at `quality`: its own skip, its tracks, or "Already compact" when HEVC is not
    /// expected to save enough. A video that is already HEVC is only shrunk when its bit rate is at least twice the
    /// target (or, scaled to 1080p, when it is bigger than that).
    public func skip(for quality: ShrinkQuality) -> ShrinkSkip? {
        if let skip { return skip }
        guard let info else { return .unreadable }
        if let skip = info.skip { return skip }
        if info.isHEVC {
            let scaled = ShrinkEstimate.outputSize(width: info.width, height: info.height, quality: quality)
            let target = ShrinkEstimate.targetVideoBitsPerSecond(width: info.width, height: info.height,
                                                                 frameRate: info.frameRate, quality: quality)
            if scaled.width == info.width && info.videoBitsPerSecond < target * 2 { return .alreadyCompact }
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
    /// Where the original went in the Trash, when macOS said.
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
    /// What emptying the Trash frees.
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

/// Re-encodes videos in HEVC and swaps the checked result in for the original, which goes to the Trash.
///
/// The new file is written in a private folder on the original's volume (macOS's item replacement folder), checked,
/// given the original's metadata, then exchanged with the original in one atomic step (`renamex_np` with
/// `RENAME_SWAP`), so a file always sits at the video's path. The original, now in the private folder, is moved next
/// to the video as "Name (original).mov" and from there to the Trash, so Put Back brings it back beside the video. If
/// either step fails, the two are swapped back. A journal notes each step, so files left by a crash are cleaned up at
/// the next launch (see `ShrinkJournal`). Nothing is deleted for good except new files that were not kept.
public struct ShrinkVideosService: Sendable {
    public let policy: SafetyPolicy
    public let trasher: Trasher
    public let history: CleanupHistory?
    public let journal: ShrinkJournal?
    /// Videos smaller than this are not offered.
    public var minimumBytes: Int64
    /// The new file must be at least this much smaller than the original, or the original is kept.
    public var minimumSaving: Double
    /// How far the new file's lengths (the whole and each track) may differ from the original's, in seconds.
    public var durationTolerance: Double = 0.5
    /// How far the new picture size may be from the expected one, in pixels.
    public var sizeTolerance: Int = 4
    public var encoder: VideoEncoding
    /// True when another app may have the file open. The default asks `lsof`.
    public var isOpenElsewhere: @Sendable (String) -> Bool
    /// Reads a video's tracks. Tests may replace it.
    public var inspect: @Sendable (String) async -> VideoInfo?
    /// The private folder on the volume of the given path where the new file is written.
    var temporaryFolder: @Sendable (String) throws -> String = { try ShrinkVideosService.itemReplacementFolder(for: $0) }
    /// Exchanges two files atomically. Tests make it fail.
    var swap: @Sendable (String, String) throws -> Void = { try ShrinkVideosService.swapFiles($0, $1) }
    /// Renames a file on the same volume. Tests make it fail.
    var moveAside: @Sendable (String, String) throws -> Void = { try ShrinkVideosService.renameFile($0, $1) }
    /// Copies metadata, dates and permissions from the original to the new file. Tests make it fail.
    var copyAttributes: @Sendable (String, String) throws -> Void = { try ShrinkVideosService.copyMetadata(from: $0, to: $1) }
    /// Called right before the swap; tests change the original here.
    var beforeSwap: @Sendable (String) -> Void = { _ in }

    public static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    /// The name of the folder each attempt makes inside the item replacement folder.
    public static let temporaryPrefix = "RoomyShrink-"

    public init(policy: SafetyPolicy = SafetyPolicy(), trasher: Trasher = SystemTrasher(),
                history: CleanupHistory? = .standard, journal: ShrinkJournal? = .standard,
                minimumBytes: Int64 = 50_000_000, minimumSaving: Double = 0.1,
                encoder: VideoEncoding? = nil, isOpenElsewhere: (@Sendable (String) -> Bool)? = nil,
                inspect: (@Sendable (String) async -> VideoInfo?)? = nil) {
        self.policy = policy
        self.trasher = trasher
        self.history = history
        self.journal = journal
        self.minimumBytes = minimumBytes
        self.minimumSaving = minimumSaving
        #if canImport(AVFoundation)
        self.encoder = encoder ?? AVFoundationVideoEncoder()
        self.inspect = inspect ?? { await VideoInspector.info(path: $0) }
        #else
        self.encoder = encoder ?? UnavailableEncoder()
        self.inspect = inspect ?? { _ in nil }
        #endif
        self.isOpenElsewhere = isOpenElsewhere ?? { OpenFileCheck.mayBeOpenElsewhere($0) }
    }

    // MARK: Picking

    /// The cheap checks that need no video decoding: kind, size, links, clones, cloud, libraries and the safety rules.
    /// Returns the size on disk with the reason the file is skipped, if it is.
    public func precheck(path rawPath: String) -> (bytes: Int64, skip: ShrinkSkip?) {
        let path = DiskScanner.standardize(rawPath)
        guard Self.videoExtensions.contains((path as NSString).pathExtension.lowercased()) else { return (0, .notVideo) }
        guard let entry = DirectoryReader.entry(atPath: path) else { return (0, .missing) }
        if entry.kind == .symlink { return (0, .symbolicLink) }
        guard entry.kind == .file else { return (0, .notVideo) }
        let bytes = entry.allocated
        let inCloud = CloudPlaceholder.isInCloudFolder(path)
        if CloudPlaceholder.isDataless(flags: entry.fileFlags, allocated: entry.allocated, length: entry.length,
                                       isDirectory: false, inCloudFolder: inCloud) {
            return (bytes, .cloudOnly)
        }
        if inCloud { return (bytes, .syncedFolder) }
        if BigVideoFinder.isInsideLibraryBundle(path) || SafetyPolicy.isInsideRenamedPhotosLibrary(path) {
            return (bytes, .insideLibrary)
        }
        if case .blocked(let reason) = policy.verdict(for: path) { return (bytes, .protected(reason)) }
        if entry.linkCount > 1 { return (bytes, .hardLinked) }
        if bytes < minimumBytes { return (bytes, .tooSmall) }
        if DirectoryReader.cloneAttributes(atPath: path, allocated: bytes) != nil { return (bytes, .clone) }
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
        return ShrinkCandidate(path: path, bytes: bytes, info: info, skip: info.skip, minimumSaving: minimumSaving)
    }

    // MARK: Checking

    /// Why the encoded video does not match the original, or nil when it does: the same tracks of each kind, the
    /// same length overall and per track, the picture turned the same way with the expected size, and HEVC.
    public static func verificationProblem(original: VideoInfo, encoded: VideoInfo, quality: ShrinkQuality,
                                           durationTolerance: Double = 0.5, sizeTolerance: Int = 4) -> String? {
        if encoded.videoTrackCount != original.videoTrackCount { return "video tracks \(encoded.videoTrackCount) ≠ \(original.videoTrackCount)" }
        if encoded.audioTrackCount != original.audioTrackCount { return "audio tracks \(encoded.audioTrackCount) ≠ \(original.audioTrackCount)" }
        if encoded.otherTrackCount != original.otherTrackCount { return "other tracks \(encoded.otherTrackCount) ≠ \(original.otherTrackCount)" }
        if encoded.hasAudio != original.hasAudio { return "audio \(encoded.hasAudio) ≠ \(original.hasAudio)" }
        if abs(encoded.duration - original.duration) > durationTolerance { return "duration \(encoded.duration) ≠ \(original.duration)" }
        if abs(encoded.videoTrackDuration - original.videoTrackDuration) > durationTolerance {
            return "video track duration \(encoded.videoTrackDuration) ≠ \(original.videoTrackDuration)"
        }
        if original.hasAudio && abs(encoded.audioTrackDuration - original.audioTrackDuration) > durationTolerance {
            return "audio track duration \(encoded.audioTrackDuration) ≠ \(original.audioTrackDuration)"
        }
        guard encoded.width > 0, encoded.height > 0, original.width > 0, original.height > 0 else { return "no picture" }
        if (encoded.width > encoded.height) != (original.width > original.height) { return "orientation changed" }
        let aspect = Double(original.width) / Double(original.height)
        let newAspect = Double(encoded.width) / Double(encoded.height)
        if abs(newAspect - aspect) / aspect > 0.01 { return "aspect \(newAspect) ≠ \(aspect)" }
        let expected = ShrinkEstimate.outputSize(width: original.width, height: original.height, quality: quality)
        if abs(encoded.width - expected.width) > sizeTolerance || abs(encoded.height - expected.height) > sizeTolerance {
            return "size \(encoded.width)×\(encoded.height) ≠ \(expected.width)×\(expected.height)"
        }
        if !encoded.isHEVC { return "codec \(encoded.codec)" }
        return nil
    }

    // MARK: Shrinking

    /// Re-encodes one video and, when the result is checked and smaller, swaps it in and moves the original to the
    /// Trash. Successful shrinks are recorded in the Space Freed history. Cancelling stops the encode and removes the
    /// new file; once the swap has begun it finishes (or is undone) first.
    public func shrink(path rawPath: String, quality: ShrinkQuality,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> ShrinkResult {
        let result = await shrinkWithoutRecording(path: rawPath, quality: quality, progress: progress)
        if result.succeeded {
            let record = CleanupResult(path: result.path, bytes: result.savedBytes, trashedTo: result.trashedTo, error: nil)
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
        guard let identity = FileIdentity(path: path) else { return result(.skipped(.missing)) }
        guard let original = await inspect(path) else { return result(.skipped(.unreadable)) }
        let candidate = ShrinkCandidate(path: path, bytes: bytes, info: original, skip: nil, minimumSaving: minimumSaving)
        if let skip = candidate.skip(for: quality) {
            return skip == .alreadyCompact ? result(.alreadyCompact) : result(.skipped(skip))
        }

        let folder = (path as NSString).deletingLastPathComponent
        if let available = CompressionService.availableBytes(at: folder), available < bytes {
            return result(.failed(String(format: String(localized: "There is not enough free space to make the smaller copy. It can need up to %@."), ByteFormat.string(bytes))))
        }

        // A private folder on the same volume, noted in the journal before anything is written to it.
        let workFolder: String
        do {
            workFolder = DiskScanner.join(try temporaryFolder(path), Self.temporaryPrefix + UUID().uuidString)
        } catch {
            return result(.failed(String(format: String(localized: "There is no place on this disk for the smaller copy: %@ The original was not changed."), error.localizedDescription)))
        }
        let entryID = UUID().uuidString
        var entry = ShrinkJournal.Entry(pid: ProcessInfo.processInfo.processIdentifier, folder: workFolder, original: path,
                                        phase: .encoding)
        journal?.write(entry, id: entryID)
        let encoded = DiskScanner.join(workFolder, "encoded." + (path as NSString).pathExtension)
        /// Removes the private folder and what is in it (only ever the new file at this point) and the journal entry.
        func cleanUp() {
            try? fm.removeItem(atPath: workFolder)
            let parent = (workFolder as NSString).deletingLastPathComponent
            if (try? fm.contentsOfDirectory(atPath: parent))?.isEmpty == true { try? fm.removeItem(atPath: parent) }
            journal?.remove(id: entryID)
        }
        func fail(_ outcome: ShrinkResult.Outcome) -> ShrinkResult {
            cleanUp()
            return result(outcome)
        }
        do {
            try fm.createDirectory(atPath: workFolder, withIntermediateDirectories: true)
        } catch {
            return fail(.failed(String(format: String(localized: "There is no place on this disk for the smaller copy: %@ The original was not changed."), error.localizedDescription)))
        }

        // 1. Encode.
        do {
            try Task.checkCancellation()
            try await encoder.encode(source: path, destination: encoded, quality: quality, progress: progress)
            try Task.checkCancellation()
        } catch {
            if error is CancellationError || Task.isCancelled { return fail(.cancelled) }
            return fail(.failed(String(format: String(localized: "The video could not be re-encoded: %@ The original was not changed."), error.localizedDescription)))
        }

        // 2. Check the new file against the original.
        let rejected = String(localized: "The new file did not pass its check, so it was removed. The original was not changed.")
        guard let made = DirectoryReader.entry(atPath: encoded), made.kind == .file, made.length > 0,
              let info = await inspect(encoded),
              Self.verificationProblem(original: original, encoded: info, quality: quality,
                                       durationTolerance: durationTolerance, sizeTolerance: sizeTolerance) == nil
        else { return fail(.failed(rejected)) }
        if Task.isCancelled { return fail(.cancelled) }
        let newBytes = made.allocated
        if Double(newBytes) > Double(bytes) * (1 - minimumSaving) { return fail(.alreadyCompact) }

        // 3. Metadata, dates, then permissions.
        let changed = String(localized: "The video changed while it was being shrunk, so the new file was removed. The original was not changed.")
        guard FileIdentity(path: path) == identity else { return fail(.failed(changed)) }
        do {
            try copyAttributes(path, encoded)
        } catch {
            return fail(.failed(String(format: String(localized: "The dates and tags could not be copied: %@ The original was not changed."), error.localizedDescription)))
        }
        if Task.isCancelled { return fail(.cancelled) }

        // 4. Swap atomically. Not cancelled from here on.
        beforeSwap(path)
        guard FileIdentity(path: path) == identity else { return fail(.failed(changed)) }
        do {
            try swap(encoded, path)
        } catch {
            return fail(.failed(String(format: String(localized: "The new file could not take the original's place: %@ The original was not changed."), error.localizedDescription)))
        }
        // The original is now at `encoded`, in the private folder.
        entry.phase = .swapped
        journal?.write(entry, id: entryID)

        /// Puts the original back at `path` from `from`, removing the new file. True when it worked.
        func swapBack(from: String) -> Bool {
            guard (try? swap(from, path)) != nil else { return false }
            // `from` now holds the new file, which is not kept.
            try? fm.removeItem(atPath: from)
            return true
        }

        // 5. The original next to the video under a visible name, then to the Trash.
        let aside = Self.asidePath(for: path)
        do {
            try moveAside(encoded, aside)
        } catch {
            let reason = error.localizedDescription
            if swapBack(from: encoded) {
                return fail(.failed(String(format: String(localized: "The original could not be moved to the Trash: %@ It was put back."), reason)))
            }
            // Keep the private folder and the journal entry: the original is still there, and the next launch moves
            // it to the Trash.
            return ShrinkResult(path: path, originalBytes: bytes, outcome: .failed(String(format: String(localized: "The original could not be moved to the Trash: %@ It is kept at “%@” and goes to the Trash the next time RoomyDisk opens."), reason, encoded)))
        }
        entry.phase = .keptAside
        entry.keptAside = aside
        journal?.write(entry, id: entryID)

        let trashed: String?
        do {
            trashed = try trasher.moveToTrash(path: aside)
        } catch {
            let reason = error.localizedDescription
            if swapBack(from: aside) {
                return fail(.failed(String(format: String(localized: "The original could not be moved to the Trash: %@ It was put back."), reason)))
            }
            // Both stay visible: the new file at the path and the original beside it.
            cleanUp()
            return ShrinkResult(path: path, originalBytes: bytes, outcome: .failed(String(format: String(localized: "The original could not be moved to the Trash: %@ It is kept beside the new file as “%@”."), reason, (aside as NSString).lastPathComponent)))
        }
        cleanUp()
        return ShrinkResult(path: path, originalBytes: bytes, newBytes: newBytes, trashedTo: trashed, outcome: .shrunk)
    }

    // MARK: Helpers

    /// A free name next to the video for the original on its way to the Trash: "Name (original).mov",
    /// "Name (original 2).mov", …
    public static func asidePath(for path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let word = String(localized: "original")
        var candidate = DiskScanner.join(folder, "\(base) (\(word)).\(ext)")
        var n = 2
        while DirectoryReader.entry(atPath: candidate) != nil {
            candidate = DiskScanner.join(folder, "\(base) (\(word) \(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    /// macOS's private folder for replacing a file on the volume of `path` (`.itemReplacementDirectory`).
    public static func itemReplacementFolder(for path: String) throws -> String {
        let url = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                              appropriateFor: FileNameBytes.fileURL(path), create: true)
        return FileNameBytes.path(of: url)
    }

    /// Exchanges two files on the same volume in one step, so neither path is ever empty.
    public static func swapFiles(_ a: String, _ b: String) throws {
        #if canImport(Darwin)
        let status = FileNameBytes.withPath(a) { ca in FileNameBytes.withPath(b) { cb in renamex_np(ca, cb, UInt32(RENAME_SWAP)) } }
        if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        #else
        throw CleanupError.trashUnavailable
        #endif
    }

    /// Renames a file without ever replacing one that is already there.
    public static func renameFile(_ from: String, _ to: String) throws {
        #if canImport(Darwin)
        let status = FileNameBytes.withPath(from) { cf in FileNameBytes.withPath(to) { ct in renamex_np(cf, ct, UInt32(RENAME_EXCL)) } }
        if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        #else
        try FileManager.default.moveItem(atPath: from, toPath: to)
        #endif
    }

    /// Copies extended attributes (Finder tags among them), the access control list and mode (`COPYFILE_METADATA`), then the creation and
    /// modification dates, and the permissions last.
    public static func copyMetadata(from source: String, to destination: String) throws {
        #if canImport(Darwin)
        let status = FileNameBytes.withPath(source) { cs in
            FileNameBytes.withPath(destination) { cd in copyfile(cs, cd, nil, copyfile_flags_t(COPYFILE_METADATA)) }
        }
        if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        #endif
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: source)
        var dates: [FileAttributeKey: Any] = [:]
        for key in [FileAttributeKey.creationDate, .modificationDate] {
            if let value = attributes[key] { dates[key] = value }
        }
        try fm.setAttributes(dates, ofItemAtPath: destination)
        if let mode = attributes[.posixPermissions] {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: destination)
        }
    }
}

/// What identifies a file's contents without reading them: device, inode, size, and the modification and status
/// change times to the nanosecond. Any write, rename over it or attribute change shows.
struct FileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modified: timespec
    let changed: timespec

    init?(path: String) {
        var st = stat()
        guard FileNameBytes.withPath(path, { lstat($0, &st) }) == 0 else { return nil }
        device = UInt64(truncatingIfNeeded: st.st_dev)
        inode = UInt64(truncatingIfNeeded: st.st_ino)
        size = Int64(st.st_size)
        modified = st.st_mtimespec
        changed = st.st_ctimespec
    }

    static func == (a: FileIdentity, b: FileIdentity) -> Bool {
        a.device == b.device && a.inode == b.inode && a.size == b.size
            && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
            && a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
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
