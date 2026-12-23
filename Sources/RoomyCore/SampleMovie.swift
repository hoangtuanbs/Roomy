import Foundation
#if canImport(AVFoundation)
import AVFoundation
import CoreVideo

/// Writes a small H.264 movie whose frames all show the same fixed grainy picture, every frame a key frame. H.264 then
/// stores the whole picture again in each frame, while HEVC stores it once, so a re-encode shrinks it a lot (a solid
/// colour would be too small to begin with). The unit tests and the app's flow test make their own fixture videos with
/// it; the app never uses it otherwise.
public enum SampleMovie {
    public enum WriteError: Error { case cannotWrite(String) }

    public static func write(to path: String, seconds: Double = 2, width: Int = 320, height: Int = 240,
                             framesPerSecond: Int32 = 30) async throws {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        let type: AVFileType = (path as NSString).pathExtension.lowercased() == "mp4" ? .mp4 : .mov
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoMaxKeyFrameIntervalKey: 1,
                AVVideoAllowFrameReorderingKey: false,
                // Plain High profile, like a camera (asking for the best quality makes it High 4:4:4, which is skipped).
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw WriteError.cannotWrite("cannot add the video input") }
        writer.add(input)
        guard writer.startWriting() else { throw WriteError.cannotWrite(writer.error?.localizedDescription ?? "?") }
        writer.startSession(atSourceTime: .zero)

        let frames = max(1, Int((seconds * Double(framesPerSecond)).rounded()))
        let picture = grain(width: width, height: height)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            guard let pool = adaptor.pixelBufferPool else { throw WriteError.cannotWrite("no pixel buffer pool") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw WriteError.cannotWrite("no pixel buffer") }
            fill(buffer, with: picture, width: width, height: height)
            let time = CMTime(value: CMTimeValue(frame), timescale: framesPerSecond)
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw WriteError.cannotWrite(writer.error?.localizedDescription ?? "append failed")
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: framesPerSecond))
        let box = WriterBox(writer)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            box.writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw WriteError.cannotWrite(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
    }

    /// A grainy orange picture, BGRA, the same on every run.
    private static func grain(width: Int, height: Int) -> [UInt8] {
        var seed: UInt32 = 0x2545_F491
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            seed ^= seed << 13
            seed ^= seed >> 17
            seed ^= seed << 5
            let noise = UInt8(truncatingIfNeeded: seed) & 0x7F
            pixels[i * 4] = 20 &+ noise / 2         // blue
            pixels[i * 4 + 1] = 90 &+ noise         // green
            pixels[i * 4 + 2] = 120 &+ noise        // red
        }
        return pixels
    }

    private static func fill(_ buffer: CVPixelBuffer, with picture: [UInt8], width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let rows = min(height, CVPixelBufferGetHeight(buffer))
        let columns = min(width, CVPixelBufferGetWidth(buffer))
        picture.withUnsafeBytes { source in
            for y in 0..<rows {
                base.advanced(by: y * rowBytes).copyMemory(from: source.baseAddress!.advanced(by: y * width * 4),
                                                           byteCount: columns * 4)
            }
        }
    }
}

private final class WriterBox: @unchecked Sendable {
    let writer: AVAssetWriter
    init(_ writer: AVAssetWriter) { self.writer = writer }
}
#endif
