#if canImport(AVFoundation)
import AVFoundation
import Foundation

/// Reads the tracks of a video.
public enum VideoInspector {
    public static func info(path: String) async -> VideoInfo? {
        let asset = AVURLAsset(url: FileNameBytes.fileURL(path))
        do {
            let duration = try await asset.load(.duration)
            guard duration.isNumeric else { return nil }
            let tracks = try await asset.load(.tracks)
            let videoTracks = tracks.filter { $0.mediaType == .video }
            let audioTracks = tracks.filter { $0.mediaType == .audio }
            var info = VideoInfo(duration: duration.seconds, width: 0, height: 0, codec: "", videoBitsPerSecond: 0,
                                 frameRate: 0, hasAudio: !audioTracks.isEmpty, videoTrackCount: videoTracks.count,
                                 audioTrackCount: audioTracks.count,
                                 otherTrackCount: tracks.count - videoTracks.count - audioTracks.count,
                                 videoTrackDuration: 0, audioTrackDuration: 0)
            if let audio = audioTracks.first {
                let (range, formats) = try await audio.load(.timeRange, .formatDescriptions)
                info.audioTrackDuration = range.duration.seconds
                if let format = formats.first,
                   let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
                    info.audioChannels = Int(description.pointee.mChannelsPerFrame)
                }
            }
            if let track = videoTracks.first {
                let (size, transform, rate, fps, formats, range) = try await track.load(
                    .naturalSize, .preferredTransform, .estimatedDataRate, .nominalFrameRate, .formatDescriptions, .timeRange)
                let characteristics = try await track.load(.mediaCharacteristics)
                let shown = size.applying(transform)
                info.width = Int(abs(shown.width).rounded())
                info.height = Int(abs(shown.height).rounded())
                info.videoBitsPerSecond = Double(rate)
                info.frameRate = Double(fps)
                info.videoTrackDuration = range.duration.seconds
                info.rotation = rotation(of: transform)
                info.isSpatial = characteristics.contains(.containsStereoMultiviewVideo)
                info.isHDR = characteristics.contains(.containsHDRVideo)
                if let format = formats.first {
                    info.codec = fourCC(CMFormatDescriptionGetMediaSubType(format))
                    info.isHDR = info.isHDR || isHighDynamicRange(format, codec: info.codec)
                    info.hasAlpha = hasAlphaChannel(format)
                    info.isHighFidelity = isHighFidelity(format, codec: info.codec)
                    if extensionBool(format, "HasLeftStereoEyeView") || extensionBool(format, "HasRightStereoEyeView") {
                        info.isSpatial = true
                    }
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

    private static func extensionValue(_ format: CMFormatDescription, _ key: String) -> Any? {
        CMFormatDescriptionGetExtension(format, extensionKey: key as CFString)
    }

    private static func extensionBool(_ format: CMFormatDescription, _ key: String) -> Bool {
        (extensionValue(format, key) as? NSNumber)?.boolValue ?? false
    }

    /// PQ or HLG, BT.2020 colours, more than 8 bits per component, or Dolby Vision.
    static func isHighDynamicRange(_ format: CMFormatDescription, codec: String) -> Bool {
        if ["dvh1", "dvhe", "dva1", "dvav"].contains(codec) { return true }
        let transfer = extensionValue(format, kCMFormatDescriptionExtension_TransferFunction as String) as? String
        if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { return true }
        let primaries = extensionValue(format, kCMFormatDescriptionExtension_ColorPrimaries as String) as? String
        if primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String) { return true }
        if let bits = extensionValue(format, kCMFormatDescriptionExtension_BitsPerComponent as String) as? NSNumber,
           bits.intValue > 8 { return true }
        return false
    }

    /// The turn a track's transform applies, in whole quarter turns: 0, 90, 180 or 270.
    public static func rotation(of transform: CGAffineTransform) -> Int {
        let degrees = atan2(Double(transform.b), Double(transform.a)) * 180 / .pi
        let quarter = Int((degrees / 90).rounded())
        return ((quarter % 4) + 4) % 4 * 90
    }

    /// H.264 High 10, High 4:2:2 or High 4:4:4 (profile_idc 110, 122, 244), or HEVC other than Main and Main Still
    /// Picture (general_profile_idc 1 and 3).
    static func isHighFidelity(_ format: CMFormatDescription, codec: String) -> Bool {
        guard let atoms = extensionValue(format, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String) as? [String: Any]
        else { return false }
        if ["avc1", "avc3"].contains(codec), let avcC = atoms["avcC"] as? Data, avcC.count > 1 {
            return [110, 122, 244].contains(Int(avcC[avcC.startIndex + 1]))
        }
        if ["hvc1", "hev1"].contains(codec), let hvcC = atoms["hvcC"] as? Data, hvcC.count > 1 {
            return ![1, 3].contains(Int(hvcC[hvcC.startIndex + 1] & 0x1F))
        }
        return false
    }

    static func hasAlphaChannel(_ format: CMFormatDescription) -> Bool {
        if extensionBool(format, "ContainsAlphaChannel") { return true }
        if let depth = extensionValue(format, kCMFormatDescriptionExtension_Depth as String) as? NSNumber,
           depth.intValue == 32 { return true }
        return false
    }

    /// Spotlight's codec names for a file, read without opening it, such as ["H.264", "AAC"]. Empty when Spotlight
    /// has none. Used where waiting for AVFoundation is not possible, such as a context menu.
    public static func spotlightCodecs(path: String) -> [String] {
        guard let item = MDItemCreate(nil, path as CFString),
              let codecs = MDItemCopyAttribute(item, kMDItemCodecs) as? [String] else { return [] }
        return codecs
    }

    /// True when Spotlight names an editing codec (ProRes, DNxHD/HR, Animation, PNG, uncompressed, lossless).
    public static func spotlightSaysEditingFormat(path: String) -> Bool {
        let words = ["prores", "dnx", "cineform", "animation", "png", "uncompressed", "lossless", "4:4:4:4"]
        return spotlightCodecs(path: path).contains { codec in
            let lower = codec.lowercased()
            return words.contains { lower.contains($0) }
        }
    }
}

/// Re-encodes with `AVAssetExportSession` and an HEVC preset, keeping the original's container and metadata.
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
        // The title, location, creation date and other metadata of the original.
        session.metadata = (try? await asset.load(.metadata)) ?? []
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
