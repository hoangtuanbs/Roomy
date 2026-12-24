import CoreMedia
import Darwin
import Foundation
import XCTest
@testable import RoomyCore

/// Copies the source as the "encoded" file, so the result is never smaller.
private struct CopyEncoder: VideoEncoding {
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.copyItem(atPath: source, toPath: destination)
        progress(1)
    }
}

/// Writes a fresh sample movie of `seconds` and size, whatever the source is.
private struct SampleEncoder: VideoEncoding {
    let seconds: Double
    var width = 160
    var height = 120
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try await SampleMovie.write(to: destination, seconds: seconds, width: width, height: height)
    }
}

/// Really encodes, then pads the file with a QuickTime `free` atom as big as the source, so the valid HEVC result is
/// not smaller.
private struct PaddedEncoder: VideoEncoding {
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try await AVFoundationVideoEncoder().encode(source: source, destination: destination, quality: quality,
                                                    progress: progress)
        let size = UInt32((try FileManager.default.attributesOfItem(atPath: source)[.size] as? NSNumber)?.intValue ?? 0)
        var atom = Data()
        withUnsafeBytes(of: size.bigEndian) { atom.append(contentsOf: $0) }
        atom.append(contentsOf: Array("free".utf8))
        atom.append(Data(repeating: 0, count: Int(size) - 8))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: destination))
        try handle.seekToEnd()
        try handle.write(contentsOf: atom)
        try handle.close()
    }
}

private struct FailingEncoder: VideoEncoding {
    struct Boom: Error, LocalizedError { var errorDescription: String? { "Boom." } }
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try Data(repeating: 1, count: 1_000).write(to: URL(fileURLWithPath: destination))
        throw Boom()
    }
}

/// "Encodes" to a file that is not a video at all.
private struct GarbageEncoder: VideoEncoding {
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try Data(repeating: 7, count: 2_000).write(to: URL(fileURLWithPath: destination))
    }
}

/// Writes part of a file, says it started, then waits until the task is cancelled.
private struct BlockingEncoder: VideoEncoding {
    let started: @Sendable () -> Void
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try Data(repeating: 2, count: 4_000).write(to: URL(fileURLWithPath: destination))
        progress(0.3)
        started()
        try await Task.sleep(for: .seconds(60))
    }
}

private struct RefusingTrasher: Trasher {
    func moveToTrash(path: String) throws -> String? { throw CleanupError.trashUnavailable }
}

/// Moves to a folder but, like the real Trash sometimes, does not say where.
private struct SilentTrasher: Trasher {
    let folder: String
    func moveToTrash(path: String) throws -> String? {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: path, toPath: folder + "/" + UUID().uuidString)
        return nil
    }
}

/// Counts calls and fails from the `failFrom`th on (1-based).
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

/// Shrink Videos: picking videos, a real HEVC encode, the checks, the renames, the journal and its sweep, and that the original
/// survives every failure.
final class ShrinkVideosTests: XCTestCase {
    private var home = ""
    private var trash = ""
    private let fm = FileManager.default
    private var historyURL: URL { URL(fileURLWithPath: home + "/state/history.jsonl") }
    private var journal: ShrinkJournal { ShrinkJournal(directory: home + "/state/journal") }
    /// Stands in for macOS's `TemporaryItems`, which apps may not list (so it has another name here).
    private var temporaryItems: String { home + "/ReplacementItems" }

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyShrink-test-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.resolvingSymlinksInPath().path)
        trash = home + "/FakeTrash"
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    /// A service writing into a test folder that stands in for macOS's item replacement folder.
    private func service(encoder: VideoEncoding? = nil, trasher: Trasher? = nil, minimumBytes: Int64 = 0,
                         open: Bool = false, realTemporaryFolder: Bool = false) -> ShrinkVideosService {
        var service = ShrinkVideosService(policy: SafetyPolicy(homePath: home), trasher: trasher ?? TestTrasher(folder: trash),
                                          history: CleanupHistory(fileURL: historyURL), journal: journal,
                                          minimumBytes: minimumBytes, encoder: encoder, isOpenElsewhere: { _ in open })
        if !realTemporaryFolder {
            let root = temporaryItems
            service.temporaryFolder = { _ in
                let folder = root + "/NSIRD_RoomyTest_1"
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                return folder
            }
        }
        return service
    }

    private func movie(_ relative: String = "Movies/clip.mov", seconds: Double = 2) async throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try await SampleMovie.write(to: path, seconds: seconds)
        return path
    }

    private func contents(_ path: String) -> Data? { fm.contents(atPath: path) }
    private func trashed() -> [String] { (try? fm.contentsOfDirectory(atPath: trash)) ?? [] }
    private func folderItems(_ path: String) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent)) ?? []).sorted()
    }

    /// Nothing is left: no private folder, no journal entry, nothing beside the video.
    private func assertClean(_ path: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: temporaryItems)) ?? [], [], "temporary items", file: file, line: line)
        XCTAssertTrue(journal.entries().isEmpty, "journal entries left", file: file, line: line)
        XCTAssertEqual(folderItems(path), [(path as NSString).lastPathComponent], file: file, line: line)
    }

    /// The original is untouched and nothing is left.
    private func assertUntouched(_ path: String, _ data: Data?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(contents(path), data, "the original changed", file: file, line: line)
        assertClean(path, file: file, line: line)
        XCTAssertEqual(trashed(), [], file: file, line: line)
        XCTAssertTrue(CleanupHistory(fileURL: historyURL).load().isEmpty, file: file, line: line)
    }

    // MARK: A real encode

    func testRealEncodeReplacesAndKeepsNameMetadataAndPermissions() async throws {
        let path = try await movie()
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let modified = Date(timeIntervalSince1970: 1_650_000_000)
        try (URL(fileURLWithPath: path) as NSURL).setResourceValue(["Holiday"], forKey: .tagNamesKey)
        XCTAssertEqual(setxattr(path, "io.github.roomy.test", "kept", 4, 0, 0), 0)
        try fm.setAttributes([.creationDate: created, .modificationDate: modified, .posixPermissions: 0o640],
                             ofItemAtPath: path)
        let originalData = try XCTUnwrap(contents(path))
        let beforeInfo = await VideoInspector.info(path: path)
        let before = try XCTUnwrap(beforeInfo)
        XCTAssertEqual(before.codec, "avc1")

        let box = ProgressBox()
        let result = await service(realTemporaryFolder: true).shrink(path: path, quality: .sameSize) { box.add($0) }

        XCTAssertEqual(result.outcome, .shrunk, result.message ?? "")
        XCTAssertGreaterThan(result.savedBytes, 0)
        let afterInfo = await VideoInspector.info(path: path)
        let after = try XCTUnwrap(afterInfo)
        XCTAssertTrue(after.isHEVC, "codec is \(after.codec)")
        XCTAssertEqual(after.duration, before.duration, accuracy: 0.5)
        XCTAssertEqual(after.width, 320)
        XCTAssertEqual(after.height, 240)
        let attributes = try fm.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, modified)
        XCTAssertEqual(attributes[.creationDate] as? Date, created)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual(try URL(fileURLWithPath: path).resourceValues(forKeys: [.tagNamesKey]).tagNames, ["Holiday"])
        var value = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(getxattr(path, "io.github.roomy.test", &value, 8, 0, 0), 4)
        // The original went to the Trash from beside the video, byte for byte.
        let trashedTo = try XCTUnwrap(result.trashedTo)
        XCTAssertTrue(trashedTo.hasSuffix("clip (original).mov"), trashedTo)
        XCTAssertEqual(contents(trashedTo), originalData)
        XCTAssertEqual(folderItems(path), ["clip.mov"])
        XCTAssertTrue(journal.entries().isEmpty)
        XCTAssertFalse(box.values.isEmpty)
        let reports = CleanupHistory(fileURL: historyURL).load()
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?.tool, .shrinkVideos)
        XCTAssertEqual(reports.first?.results.first?.path, path)
        XCTAssertEqual(reports.first?.results.first?.bytes, result.savedBytes)
        XCTAssertEqual(reports.first?.results.first?.trashedTo, trashedTo)
    }

    func testPortraitVideoAt1080pKeepsItsShape() async throws {
        let path = home + "/Movies/tall.mov"
        try fm.createDirectory(atPath: home + "/Movies", withIntermediateDirectories: true)
        try await SampleMovie.write(to: path, seconds: 0.4, width: 1200, height: 2400)
        let result = await service().shrink(path: path, quality: .hd1080)
        XCTAssertEqual(result.outcome, .shrunk, result.message ?? "")
        let info = await VideoInspector.info(path: path)
        XCTAssertEqual(info?.width, 960)
        XCTAssertEqual(info?.height, 1920)
        assertClean(path)
    }

    func testHistoryIsRecordedWhenTheTrashDoesNotSayWhere() async throws {
        let path = try await movie()
        let result = await service(trasher: SilentTrasher(folder: trash)).shrink(path: path, quality: .sameSize)
        XCTAssertEqual(result.outcome, .shrunk, result.message ?? "")
        XCTAssertNil(result.trashedTo)
        let reports = CleanupHistory(fileURL: historyURL).load()
        XCTAssertEqual(reports.first?.results.first?.bytes, result.savedBytes)
        XCTAssertEqual(reports.first?.tool, .shrinkVideos)
        assertClean(path)
    }

    func testCandidateReadsTheVideo() async throws {
        let path = try await movie()
        let candidate = await service().candidate(path: path)
        XCTAssertNil(candidate.skip)
        let info = try XCTUnwrap(candidate.info)
        XCTAssertEqual(info.width, 320)
        XCTAssertEqual(info.height, 240)
        XCTAssertEqual(info.videoTrackCount, 1)
        XCTAssertEqual(info.audioTrackCount, 0)
        XCTAssertEqual(info.otherTrackCount, 0)
        XCTAssertFalse(info.isHDR)
        XCTAssertEqual(info.duration, 2, accuracy: 0.1)
        XCTAssertEqual(info.videoTrackDuration, 2, accuracy: 0.1)
        XCTAssertNil(candidate.skip(for: .sameSize))
        XCTAssertLessThan(candidate.estimatedBytes(.sameSize), candidate.bytes)
    }

    // MARK: Already compact and skipped kinds

    func testNotSmallerAfterEncodingKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(encoder: PaddedEncoder()).shrink(path: path, quality: .sameSize)
        XCTAssertEqual(result.outcome, .alreadyCompact, result.message ?? "")
        XCTAssertEqual(result.message, "Already compact")
        assertUntouched(path, originalData)
    }

    func testCopyOfTheOriginalFailsTheCheck() async throws {
        let path = try await movie()
        let originalData = contents(path)
        // An H.264 "result" is not what was asked for.
        let result = await service(encoder: CopyEncoder()).shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        assertUntouched(path, originalData)
    }

    func testHEVCIsOnlyShrunkAtTwiceTheTarget() {
        func candidate(bitRate: Double) -> ShrinkCandidate {
            let info = VideoInfo(duration: 60, width: 1920, height: 1080, codec: "hvc1", videoBitsPerSecond: bitRate,
                                 frameRate: 30, hasAudio: true)
            return ShrinkCandidate(path: "/x/clip.mov", bytes: Int64(bitRate * 60 / 8) + 2_000_000, info: info, skip: nil)
        }
        XCTAssertEqual(candidate(bitRate: 4_000_000).skip(for: .sameSize), .alreadyCompact)
        XCTAssertEqual(candidate(bitRate: 9_000_000).skip(for: .sameSize), .alreadyCompact)
        XCTAssertNil(candidate(bitRate: 10_500_000).skip(for: .sameSize))
        // A big H.264 screen recording is worth shrinking.
        let big = VideoInfo(duration: 600, width: 2880, height: 1800, codec: "avc1", videoBitsPerSecond: 40_000_000,
                            frameRate: 60, hasAudio: false)
        let recording = ShrinkCandidate(path: "/x/rec.mov", bytes: 3_000_000_000, info: big, skip: nil)
        XCTAssertNil(recording.skip(for: .sameSize))
        XCTAssertLessThan(recording.estimatedBytes(.hd1080), recording.estimatedBytes(.sameSize))
    }

    func testTracksAndFormatsThatAreSkipped() {
        func info(_ change: (inout VideoInfo) -> Void) -> VideoInfo {
            var info = VideoInfo(duration: 60, width: 1920, height: 1080, codec: "avc1", videoBitsPerSecond: 30_000_000,
                                 frameRate: 30, hasAudio: true)
            change(&info)
            return info
        }
        XCTAssertNil(info { _ in }.skip)
        XCTAssertEqual(info { $0.otherTrackCount = 1 }.skip, .extraTracks)
        XCTAssertEqual(info { $0.audioTrackCount = 2 }.skip, .extraTracks)
        XCTAssertEqual(info { $0.videoTrackCount = 2 }.skip, .extraTracks)
        XCTAssertEqual(info { $0.isHDR = true }.skip, .hdr)
        XCTAssertEqual(info { $0.isSpatial = true }.skip, .spatial)
        XCTAssertEqual(info { $0.codec = "apcn" }.skip, .editingFormat)
        XCTAssertEqual(info { $0.codec = "aprh" }.skip, .editingFormat)
        XCTAssertEqual(info { $0.hasAlpha = true }.skip, .editingFormat)
        XCTAssertEqual(info { $0.isHighFidelity = true }.skip, .highFidelity)
        XCTAssertEqual(info { $0.videoTrackCount = 0; $0.width = 0 }.skip, .noVideoTrack)
        let candidate = ShrinkCandidate(path: "/x/a.mov", bytes: 500_000_000, info: info { $0.codec = "apch" }, skip: nil)
        XCTAssertEqual(candidate.skip(for: .hd1080), .editingFormat)
    }

    func testRotationFromTheTrackTransform() {
        XCTAssertEqual(VideoInspector.rotation(of: .identity), 0)
        XCTAssertEqual(VideoInspector.rotation(of: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)), 90)
        XCTAssertEqual(VideoInspector.rotation(of: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 1920, ty: 1080)), 180)
        XCTAssertEqual(VideoInspector.rotation(of: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1920)), 270)
        XCTAssertEqual(VideoInspector.rotation(of: CGAffineTransform(rotationAngle: -.pi / 2)), 270)
        XCTAssertEqual(VideoInspector.rotation(of: CGAffineTransform(translationX: 5, y: 9)), 0)
    }

    func testHighFidelityProfilesAreFound() throws {
        func format(_ codec: String, atom: String, _ bytes: [UInt8]) throws -> CMFormatDescription {
            var description: CMFormatDescription?
            let extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atom: Data(bytes)]] as CFDictionary
            let type = codec.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: type, width: 1920, height: 1080,
                                                        extensions: extensions, formatDescriptionOut: &description)
            XCTAssertEqual(status, 0)
            return try XCTUnwrap(description)
        }
        for (profile, high) in [(66, false), (77, false), (100, false), (110, true), (122, true), (244, true)] {
            let f = try format("avc1", atom: "avcC", [1, UInt8(profile), 0, 40])
            XCTAssertEqual(VideoInspector.isHighFidelity(f, codec: "avc1"), high, "H.264 profile \(profile)")
        }
        for (profile, high) in [(1, false), (3, false), (2, true), (4, true)] {
            // The profile space and tier sit in the top three bits; only the low five are the profile.
            let f = try format("hvc1", atom: "hvcC", [1, UInt8(0x20 | profile), 0, 0])
            XCTAssertEqual(VideoInspector.isHighFidelity(f, codec: "hvc1"), high, "HEVC profile \(profile)")
        }
    }

    func testEstimates() {
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 3840, height: 2160, quality: .hd1080) == (1920, 1080))
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 1080, height: 1920, quality: .hd1080) == (1080, 1920))
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 2160, height: 3840, quality: .hd1080) == (1080, 1920))
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 1280, height: 720, quality: .hd1080) == (1280, 720))
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 3840, height: 2160, quality: .sameSize) == (3840, 2160))
        let info = VideoInfo(duration: 100, width: 1920, height: 1080, codec: "avc1", videoBitsPerSecond: 20_000_000,
                             frameRate: 30, hasAudio: false)
        // 5 Mbit/s for 100 s is 62.5 MB, plus 1% for the container.
        XCTAssertEqual(ShrinkEstimate.estimatedBytes(info: info, bytes: 250_000_000, quality: .sameSize), 63_125_000)
        XCTAssertEqual(ShrinkEstimate.estimatedBytes(info: info, bytes: 1_000, quality: .sameSize), 1_000)
    }

    // MARK: Verification

    func testVerificationComparesTracksLengthsAndPicture() {
        let original = VideoInfo(duration: 10, width: 1920, height: 1080, codec: "avc1", videoBitsPerSecond: 20_000_000,
                                 frameRate: 30, hasAudio: true)
        func problem(_ quality: ShrinkQuality = .sameSize, _ change: (inout VideoInfo) -> Void) -> String? {
            var encoded = original
            encoded.codec = "hvc1"
            change(&encoded)
            return ShrinkVideosService.verificationProblem(original: original, encoded: encoded, quality: quality)
        }
        XCTAssertNil(problem { _ in })
        XCTAssertNil(problem { $0.duration = 10.4 })
        XCTAssertNotNil(problem { $0.codec = "avc1" })
        XCTAssertNotNil(problem { $0.audioTrackCount = 0; $0.hasAudio = false })
        XCTAssertNotNil(problem { $0.hasAudio = false })
        XCTAssertNotNil(problem { $0.otherTrackCount = 1 })
        XCTAssertNotNil(problem { $0.videoTrackCount = 2 })
        XCTAssertNotNil(problem { $0.duration = 9 })
        XCTAssertNotNil(problem { $0.audioTrackDuration = 8 })
        XCTAssertNotNil(problem { $0.videoTrackDuration = 9.2 })
        XCTAssertNotNil(problem { $0.width = 1080; $0.height = 1920 }, "turned")
        XCTAssertNotNil(problem { $0.width = 1440 }, "stretched")
        XCTAssertNotNil(problem { $0.width = 960; $0.height = 540 }, "smaller than asked")
        XCTAssertNil(problem { $0.width = 1922; $0.height = 1081 }, "a few pixels off")
        XCTAssertNotNil(problem { $0.audioChannels = 1 }, "stereo became mono")
        XCTAssertNotNil(problem { $0.audioChannels = 6 })
        XCTAssertNotNil(problem { $0.rotation = 180 }, "upside down, same shape")
        XCTAssertNotNil(problem { $0.rotation = 90 })
        // A square video turned a quarter keeps its shape, so only the rotation shows it.
        let square = VideoInfo(duration: 10, width: 1080, height: 1080, codec: "avc1", videoBitsPerSecond: 20_000_000,
                               frameRate: 30, hasAudio: false, rotation: 90)
        var turned = square
        turned.codec = "hvc1"
        XCTAssertNil(ShrinkVideosService.verificationProblem(original: square, encoded: turned, quality: .sameSize))
        turned.rotation = 0
        XCTAssertNotNil(ShrinkVideosService.verificationProblem(original: square, encoded: turned, quality: .sameSize))
        // 1080p of a portrait 4K video is 1080 × 1920, not something squeezed into 1920 × 1080.
        let portrait = VideoInfo(duration: 10, width: 2160, height: 3840, codec: "avc1", videoBitsPerSecond: 50_000_000,
                                 frameRate: 30, hasAudio: false)
        var good = portrait
        good.codec = "hvc1"; good.width = 1080; good.height = 1920
        XCTAssertNil(ShrinkVideosService.verificationProblem(original: portrait, encoded: good, quality: .hd1080))
        var squeezed = good
        squeezed.width = 608; squeezed.height = 1080
        XCTAssertNotNil(ShrinkVideosService.verificationProblem(original: portrait, encoded: squeezed, quality: .hd1080))
    }

    func testWrongDurationFailsTheCheck() async throws {
        let path = try await movie(seconds: 3)
        let originalData = contents(path)
        let result = await service(encoder: SampleEncoder(seconds: 1, width: 320, height: 240)).shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("did not pass its check"), message)
        assertUntouched(path, originalData)
    }

    func testWrongSizeFailsTheCheck() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(encoder: SampleEncoder(seconds: 2)).shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        assertUntouched(path, originalData)
    }

    func testNotAVideoFailsTheCheck() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(encoder: GarbageEncoder()).shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        assertUntouched(path, originalData)
    }

    func testEncoderErrorKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(encoder: FailingEncoder()).shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("Boom."), message)
        assertUntouched(path, originalData)
    }

    // MARK: Cancelling

    func testCancellingStopsAndKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let started = AsyncStream<Void>.makeStream()
        let shrinker = service(encoder: BlockingEncoder(started: { started.continuation.yield() }))
        let task = Task { await shrinker.shrink(path: path, quality: .sameSize) }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        XCTAssertEqual(journal.entries().map(\.entry.aside), [nil], "the journal notes the work")
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result.outcome, .cancelled)
        assertUntouched(path, originalData)
    }

    func testCancelledBeforeStartingTouchesNothing() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let shrinker = service()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await shrinker.shrink(path: path, quality: .sameSize)
        }
        let result = await task.value
        XCTAssertEqual(result.outcome, .cancelled)
        assertUntouched(path, originalData)
    }

    // MARK: Each step failing

    func testCopyAttributesFailureKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.copyAttributes = { _, _ in throw CocoaError(.fileWriteUnknown) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        assertUntouched(path, originalData)
    }

    func testChangeRightBeforeTheRenameKeepsOriginal() async throws {
        let path = try await movie()
        var shrinker = service()
        // Only the status change time moves: the same bytes and modification date, a new permission.
        shrinker.beforeRename = { path in _ = chmod(path, 0o600) }
        let originalData = contents(path)
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("changed"), message)
        assertUntouched(path, originalData)
    }

    func testJournalThatCannotBeWrittenStopsBeforeEncoding() async throws {
        let path = try await movie()
        let originalData = contents(path)
        try fm.createDirectory(atPath: home + "/state", withIntermediateDirectories: true)
        fm.createFile(atPath: journal.directory, contents: Data("in the way".utf8))
        let result = await service().shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("not changed"), message)
        try fm.removeItem(atPath: journal.directory)
        assertUntouched(path, originalData)
    }

    func testJournalFailingBeforeTheRenameStopsCleanly() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        let directory = journal.directory
        shrinker.beforeRename = { _ in _ = chmod(directory, 0o500) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        _ = chmod(directory, 0o700)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("could not note"), message)
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(folderItems(path), ["clip.mov"])
        // The entry it could not remove names only the work folder, which is gone; the sweep drops it.
        journal.sweep(trasher: TestTrasher(folder: trash), includingOwn: true)
        assertUntouched(path, originalData)
    }

    func testRenamingTheOriginalFailingKeepsIt() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.rename = { _, _ in throw POSIXError(.EACCES) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("could not be renamed"), message)
        assertUntouched(path, originalData)
    }

    func testNewFileNotTakingThePlaceRenamesTheOriginalBack() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        let calls = Counter()
        shrinker.rename = { a, b in
            if calls.next() == 2 { throw POSIXError(.EIO) }
            try ShrinkVideosService.renameFile(a, b)
        }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("not changed"), message)
        assertUntouched(path, originalData)
    }

    func testRenamingBackFailingKeepsTheOriginalVisibleForTheSweep() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        let calls = Counter()
        shrinker.rename = { a, b in
            if calls.next() >= 2 { throw POSIXError(.EIO) }
            try ShrinkVideosService.renameFile(a, b)
        }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("clip (original).mov"), message)
        XCTAssertEqual(folderItems(path), ["clip (original).mov"])
        XCTAssertEqual(contents(home + "/Movies/clip (original).mov"), originalData)
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: temporaryItems)) ?? [], [], "the encoded file is removed")
        XCTAssertEqual(journal.entries().count, 1, "kept so the sweep can rename it back")
        let report = journal.sweep(trasher: TestTrasher(folder: trash), includingOwn: true)
        XCTAssertEqual(report.restored, [path])
        assertUntouched(path, originalData)
    }

    func testTrashFailureKeepsTheOriginalBesideTheVideo() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(trasher: RefusingTrasher()).shrink(path: path, quality: .sameSize)
        guard case .shrunkOriginalKept(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("clip (original).mov"), message)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.savedBytes, 0)
        XCTAssertGreaterThan(result.newBytes, 0)
        XCTAssertEqual(folderItems(path), ["clip (original).mov", "clip.mov"])
        XCTAssertEqual(contents(home + "/Movies/clip (original).mov"), originalData)
        let infoAtPath = await VideoInspector.info(path: path)
        XCTAssertEqual(infoAtPath?.isHEVC, true, "the new file is at the path")
        XCTAssertTrue(journal.entries().isEmpty)
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: temporaryItems)) ?? [], [])
        XCTAssertTrue(CleanupHistory(fileURL: historyURL).load().isEmpty)
    }

    func testDiskThatCannotHoldTheWorkFolderFailsBeforeEncoding() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let encodes = Counter()
        struct CountingEncoder: VideoEncoding {
            let counter: Counter
            func encode(source: String, destination: String, quality: ShrinkQuality,
                        progress: @escaping @Sendable (Double) -> Void) async throws { _ = counter.next() }
        }
        var shrinker = service(encoder: CountingEncoder(counter: encodes))
        // A folder on another mounted volume (another UUID); a volume without a UUID cannot be told apart at all.
        let mine = try XCTUnwrap(ShrinkVolume.info(ofFolder: home)).uuid
        let other = try XCTUnwrap((fm.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [])
            .map(\.path).first { ShrinkVolume.info(ofFolder: $0).map { $0.uuid != mine } ?? false })
        shrinker.temporaryFolder = { _ in other }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("private folder"), message)
        XCTAssertEqual(encodes.next(), 1, "nothing was encoded")
        assertUntouched(path, originalData)
    }

    func testReadOnlyFolderFailsBeforeEncoding() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let folder = (path as NSString).deletingLastPathComponent
        _ = chmod(folder, 0o500)
        let result = await service().shrink(path: path, quality: .sameSize)
        _ = chmod(folder, 0o700)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("cannot be changed"), message)
        assertUntouched(path, originalData)
    }

    // MARK: Stopping after each step, as a crash would, then the sweep

    private func crash(after step: ShrinkVideosService.Step) async throws -> (path: String, data: Data?) {
        let path = try await movie()
        let data = contents(path)
        var shrinker = service()
        shrinker.crashAfter = step
        _ = await shrinker.shrink(path: path, quality: .sameSize)
        XCTAssertEqual(journal.entries().count, 1, "the journal remembers \(step)")
        return (path, data)
    }

    private func sweepAfterCrash() -> ShrinkJournal.SweepReport {
        let report = journal.sweep(trasher: TestTrasher(folder: trash), includingOwn: true)
        XCTAssertEqual(report.kept, [])
        return report
    }

    func testCrashAfterTheJournalIsWritten() async throws {
        let (path, data) = try await crash(after: .journalWritten)
        let report = sweepAfterCrash()
        XCTAssertEqual(report.deleted, [])
        assertUntouched(path, data)
    }

    func testCrashDuringEncodingDeletesTheHalfWrittenFile() async throws {
        let (path, data) = try await crash(after: .journalWritten)
        // A half-written file whose inode was never noted: deleted, not left in the Trash.
        let work = try XCTUnwrap(journal.entries().first?.entry.workFolder)
        fm.createFile(atPath: work + "/encoded.mov", contents: Data(repeating: 3, count: 100))
        let report = sweepAfterCrash()
        XCTAssertEqual(report.deleted.map { ($0 as NSString).lastPathComponent }, ["encoded.mov"])
        XCTAssertEqual(report.trashed, [])
        XCTAssertEqual(trashed(), [])
        XCTAssertEqual(contents(path), data)
        assertClean(path)
    }

    func testCrashDuringEncodingTrashesWhatItCannotIdentify() async throws {
        let (path, data) = try await crash(after: .journalWritten)
        let work = try XCTUnwrap(journal.entries().first?.entry.workFolder)
        // Another name, another extension, and an encoded.mov with a second link elsewhere: all trashed.
        fm.createFile(atPath: work + "/other.mov", contents: Data(repeating: 1, count: 100))
        fm.createFile(atPath: work + "/encoded.mp4", contents: Data(repeating: 2, count: 100))
        let linked = home + "/linked.mov"
        fm.createFile(atPath: linked, contents: Data(repeating: 3, count: 100))
        try fm.linkItem(atPath: linked, toPath: work + "/encoded.mov")
        let report = sweepAfterCrash()
        XCTAssertEqual(report.deleted, [])
        XCTAssertEqual(Set(report.trashed.map { ($0 as NSString).lastPathComponent }),
                       ["other.mov", "encoded.mp4", "encoded.mov"])
        XCTAssertEqual(contents(linked), Data(repeating: 3, count: 100))
        XCTAssertEqual(contents(path), data)
        assertClean(path)
    }

    func testCrashAfterEncoding() async throws {
        let (path, data) = try await crash(after: .encoded)
        let report = sweepAfterCrash()
        XCTAssertEqual(report.deleted.map { ($0 as NSString).lastPathComponent }, ["encoded.mov"])
        assertUntouched(path, data)
    }

    func testCrashAfterTheCheck() async throws {
        let (path, data) = try await crash(after: .verified)
        let report = sweepAfterCrash()
        XCTAssertEqual(report.deleted.count, 1)
        assertUntouched(path, data)
    }

    func testCrashAfterTheOriginalIsRenamed() async throws {
        let (path, data) = try await crash(after: .originalAside)
        XCTAssertEqual(folderItems(path), ["clip (original).mov"], "the original is visible")
        XCTAssertEqual(contents(home + "/Movies/clip (original).mov"), data)
        let report = sweepAfterCrash()
        XCTAssertEqual(report.restored, [path])
        XCTAssertEqual(report.deleted.count, 1)
        assertUntouched(path, data)
    }

    func testCrashAfterTheNewFileIsInPlace() async throws {
        let (path, data) = try await crash(after: .newInPlace)
        XCTAssertEqual(folderItems(path), ["clip (original).mov", "clip.mov"])
        let report = sweepAfterCrash()
        XCTAssertEqual(report.deleted, [], "the encoded file is the video now")
        XCTAssertEqual(report.trashed, [home + "/Movies/clip (original).mov"])
        let inTrash = try XCTUnwrap(trashed().first)
        XCTAssertEqual(contents(trash + "/" + inTrash), data)
        let info = await VideoInspector.info(path: path)
        XCTAssertEqual(info?.isHEVC, true)
        assertClean(path)
    }

    func testCrashAfterTheOriginalIsTrashed() async throws {
        let (path, data) = try await crash(after: .originalTrashed)
        let report = sweepAfterCrash()
        XCTAssertEqual(report.trashed, [])
        XCTAssertEqual(report.deleted, [])
        XCTAssertEqual(trashed().count, 1)
        XCTAssertEqual(contents(trash + "/" + trashed()[0]), data)
        assertClean(path)
    }

    func testSweepNeverTrashesAnOriginalWhoseNewFileIsNotInPlace() async throws {
        let (path, data) = try await crash(after: .newInPlace)
        // Someone put another file at the video's path: the "(original)" stays where it is.
        try fm.removeItem(atPath: path)
        fm.createFile(atPath: path, contents: Data("someone else's".utf8))
        let report = journal.sweep(trasher: TestTrasher(folder: trash), includingOwn: true)
        XCTAssertEqual(report.trashed, [])
        XCTAssertEqual(report.restored, [])
        XCTAssertEqual(contents(home + "/Movies/clip (original).mov"), data)
        XCTAssertEqual(trashed(), [])
    }

    // MARK: The sweep

    func testSweepSparesRunningWorkAndWaitsForAnUnmountedDisk() async throws {
        let (path, data) = try await crash(after: .encoded)
        var entry = try XCTUnwrap(journal.entries().first)
        let encoded = try XCTUnwrap(fm.contentsOfDirectory(atPath: entry.entry.workFolder).first)
        // Another process that is still running.
        entry.entry.process = ProcessIdentity(pid: 4242, started: 1)
        try journal.write(entry.entry, id: entry.id)
        var report = journal.sweep(trasher: TestTrasher(folder: trash), isRunning: { $0.pid == 4242 })
        XCTAssertEqual(report, .init())
        XCTAssertEqual(journal.entries().count, 1)
        // The process is gone but no mounted volume has the noted UUID: wait, touching nothing.
        report = journal.sweep(trasher: TestTrasher(folder: trash), isRunning: { _ in false }, mountPoint: { _ in nil })
        XCTAssertEqual(report.kept, [entry.id])
        XCTAssertEqual(report.deleted, [])
        XCTAssertTrue(fm.fileExists(atPath: entry.entry.workFolder + "/" + encoded))
        XCTAssertEqual(journal.entries().count, 1, "kept until the disk is back")
        // Back.
        report = journal.sweep(trasher: TestTrasher(folder: trash), isRunning: { _ in false })
        XCTAssertEqual(report.deleted.count, 1)
        assertUntouched(path, data)
    }

    func testSweepFindsADiskMountedSomewhereElse() async throws {
        let (path, data) = try await crash(after: .newInPlace)
        var entry = try XCTUnwrap(journal.entries().first)
        // Noted while the disk was mounted at /OldMount; it is now mounted at "/" (same UUID).
        func moved(_ p: String) -> String { "/OldMount" + p }
        entry.entry.video = moved(entry.entry.video)
        entry.entry.aside = entry.entry.aside.map(moved)
        entry.entry.workFolder = moved(entry.entry.workFolder)
        entry.entry.volumeRoot = "/OldMount"
        entry.entry.workVolumeRoot = "/OldMount"
        try journal.write(entry.entry, id: entry.id)
        let uuid = entry.entry.volume
        let report = journal.sweep(trasher: TestTrasher(folder: trash), includingOwn: true,
                                   mountPoint: { $0 == uuid ? "/" : nil })
        XCTAssertEqual(report.kept, [])
        XCTAssertEqual(report.trashed, [home + "/Movies/clip (original).mov"])
        XCTAssertEqual(contents(trash + "/" + trashed()[0]), data)
        assertClean(path)
    }

    func testWorkFolderIsNotConfirmedGoneOnAMissingVolume() async throws {
        _ = try await crash(after: .encoded)
        let entry = try XCTUnwrap(journal.entries().first).entry
        var report = ShrinkJournal.SweepReport()
        XCTAssertFalse(ShrinkJournal.cleanWorkFolder(of: entry, trasher: TestTrasher(folder: trash), report: &report,
                                                     mountPoint: { _ in nil }))
        // A mount point with something else under it (here /dev): the folder is "missing" there, but not confirmed.
        XCTAssertFalse(ShrinkJournal.cleanWorkFolder(of: entry, trasher: TestTrasher(folder: trash), report: &report,
                                                     mountPoint: { _ in "/dev" }))
        XCTAssertEqual(report.deleted, [])
        XCTAssertTrue(fm.fileExists(atPath: entry.workFolder))
        XCTAssertTrue(ShrinkJournal.cleanWorkFolder(of: entry, trasher: TestTrasher(folder: trash), report: &report))
        XCTAssertEqual(report.deleted.count, 1)
    }

    func testSweepFollowsALinkedVideoFolder() async throws {
        let (path, data) = try await crash(after: .newInPlace)
        // The video's folder is now a link to where it really is.
        try fm.moveItem(atPath: home + "/Movies", toPath: home + "/MoviesReal")
        try fm.createSymbolicLink(atPath: home + "/Movies", withDestinationPath: home + "/MoviesReal")
        let report = sweepAfterCrash()
        XCTAssertEqual(report.trashed, [home + "/Movies/clip (original).mov"])
        XCTAssertEqual(contents(trash + "/" + trashed()[0]), data)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home + "/MoviesReal"), ["clip.mov"])
        XCTAssertTrue(journal.entries().isEmpty)
        _ = path
    }

    func testWorkFolderIsCleanedEvenWhenTheVideoFolderMoved() async throws {
        let (_, data) = try await crash(after: .encoded)
        let work = try XCTUnwrap(journal.entries().first?.entry.workFolder)
        try fm.moveItem(atPath: home + "/Movies", toPath: home + "/Elsewhere")
        let report = sweepAfterCrash()
        XCTAssertEqual(report.deleted.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: work))
        XCTAssertTrue(journal.entries().isEmpty)
        XCTAssertEqual(contents(home + "/Elsewhere/clip.mov"), data)
        XCTAssertEqual(trashed(), [])
    }

    func testMovedFolderAfterTheNewFileIsInPlaceLeavesTheOriginalVisible() async throws {
        let (_, data) = try await crash(after: .newInPlace)
        try fm.moveItem(atPath: home + "/Movies", toPath: home + "/Elsewhere")
        let report = sweepAfterCrash()
        XCTAssertEqual(report.trashed, [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home + "/Elsewhere").sorted(), ["clip (original).mov", "clip.mov"])
        XCTAssertEqual(contents(home + "/Elsewhere/clip (original).mov"), data)
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: temporaryItems)) ?? [], [])
    }

    func testSweepStopsBetweenEntriesWhenQuitting() async throws {
        let (_, _) = try await crash(after: .encoded)
        let id = try XCTUnwrap(journal.entries().first?.id)
        let report = journal.sweep(trasher: TestTrasher(folder: trash), includingOwn: true, shouldStop: { true })
        XCTAssertEqual(report.kept, [id])
        XCTAssertEqual(report.deleted, [])
        XCTAssertEqual(journal.entries().count, 1)
    }

    func testSweepIgnoresFoldersThatAreNotItsOwn() throws {
        let other = temporaryItems + "/NSIRD_RoomyTest_9/OtherApp-C"
        try fm.createDirectory(atPath: other, withIntermediateDirectories: true)
        fm.createFile(atPath: other + "/encoded.mov", contents: Data("x".utf8))
        let volume = try XCTUnwrap(ShrinkVolume.info(ofFolder: home))
        try journal.write(.init(process: ProcessIdentity(pid: 1, started: 1), video: home + "/a.mov", volume: volume,
                                originalInode: 1, workFolder: other, workVolume: volume), id: "3")
        let report = journal.sweep(trasher: TestTrasher(folder: trash), isRunning: { _ in false })
        XCTAssertEqual(report.deleted, [])
        XCTAssertEqual(report.trashed, [])
        XCTAssertTrue(fm.fileExists(atPath: other + "/encoded.mov"))
        XCTAssertTrue(journal.entries().isEmpty)
    }

    func testVolumeIsToldByUUIDAndFollowsLinks() throws {
        try fm.createDirectory(atPath: home + "/Real", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: home + "/Link", withDestinationPath: home + "/Real")
        let real = try XCTUnwrap(ShrinkVolume.info(ofFolder: home + "/Real"))
        XCTAssertEqual(ShrinkVolume.info(ofFolder: home + "/Link"), real)
        XCTAssertFalse(real.uuid.isEmpty)
        XCTAssertEqual(ShrinkVolume.mountPoint(uuid: real.uuid), real.root)
        XCTAssertNil(ShrinkVolume.mountPoint(uuid: "00000000-0000-0000-0000-000000000000"))
        XCTAssertNil(ShrinkVolume.info(ofFolder: home + "/Missing"))
        let moved = ShrinkVolume.current("/Old/a/b.mov", on: .init(uuid: "U", root: "/Old"), mountPoint: { _ in "/Volumes/New" })
        XCTAssertEqual(moved, "/Volumes/New/a/b.mov")
        XCTAssertNil(ShrinkVolume.current("/Old/a.mov", on: .init(uuid: "U", root: "/Old"), mountPoint: { _ in nil }))
    }

    // MARK: Quitting

    func testQuitIsAskedOnceAndRepliedOnce() {
        let gate = ShrinkQuitGate()
        XCTAssertFalse(gate.isQuitting)
        XCTAssertTrue(gate.begin())
        XCTAssertTrue(gate.isQuitting)
        XCTAssertFalse(gate.begin(), "a second request while one is pending does not ask again")
        var replies = 0
        gate.reply { replies += 1 }
        gate.reply { replies += 1 }
        XCTAssertEqual(replies, 1)
        gate.cancel()
        XCTAssertFalse(gate.isQuitting)
        XCTAssertTrue(gate.begin(), "after Keep Shrinking, a later quit asks again")
    }

    func testQuitWaitsForTheSweepAtMostTheLimit() async {
        let slow = Task<Int, Never> { try? await Task.sleep(for: .seconds(30)); return 1 }
        let start = Date()
        let finished = await ShrinkQuitGate.wait(for: slow, atMost: 0.2)
        XCTAssertFalse(finished)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        slow.cancel()
        let quick = Task<Int, Never> { 2 }
        let done = await ShrinkQuitGate.wait(for: quick, atMost: 5)
        XCTAssertTrue(done)
    }

    // MARK: Saying where the original is

    func testRenameBackThatMovedSomewhereElseSaysSo() async throws {
        let path = try await movie()
        var shrinker = service()
        let calls = Counter()
        let elsewhere = home + "/moved-away.mov"
        shrinker.rename = { a, b in
            switch calls.next() {
            case 2: throw POSIXError(.EIO)
            case 3:
                try FileManager.default.moveItem(atPath: a, toPath: elsewhere)
                throw POSIXError(.EIO)
            default: try ShrinkVideosService.renameFile(a, b)
            }
        }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertFalse(message.contains("kept beside"), message)
        XCTAssertTrue(message.contains("no longer at"), message)
        XCTAssertTrue(journal.entries().isEmpty)
    }

    func testRenameBackThatWorkedButThrewSaysNothingChanged() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        let calls = Counter()
        shrinker.rename = { a, b in
            let n = calls.next()
            if n == 2 { throw POSIXError(.EIO) }
            try ShrinkVideosService.renameFile(a, b)
            if n == 3 { throw POSIXError(.EIO) }
        }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("not changed"), message)
        assertUntouched(path, originalData)
    }

    func testTrashThatMovedTheOriginalButFailedSaysToLookInTheTrash() async throws {
        struct MovesThenFails: Trasher {
            let folder: String
            func moveToTrash(path: String) throws -> String? {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try FileManager.default.moveItem(atPath: path, toPath: folder + "/" + (path as NSString).lastPathComponent)
                throw CleanupError.trashUnavailable
            }
        }
        let path = try await movie()
        let result = await service(trasher: MovesThenFails(folder: trash)).shrink(path: path, quality: .sameSize)
        guard case .shrunkOriginalKept(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertFalse(message.contains("kept beside"), message)
        XCTAssertTrue(message.contains("look for"), message)
        XCTAssertEqual(folderItems(path), ["clip.mov"])
    }

    func testFlushFailureKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.flushToDisk = { _ in throw POSIXError(.EIO) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("saved to the disk"), message)
        assertUntouched(path, originalData)
    }

    func testProcessIdentityTellsARestartedProcessApart() {
        let me = ProcessIdentity.current
        XCTAssertGreaterThan(me.started, 0)
        XCTAssertTrue(me.isRunning)
        XCTAssertFalse(ProcessIdentity(pid: me.pid, started: me.started + 1).isRunning, "same id, another start")
        XCTAssertFalse(ProcessIdentity(pid: 99_999_999, started: 1).isRunning)
    }

    func testJournalWritesAreFlushedAndReplaceTheOldEntry() throws {
        let volume = ShrinkVolume.Info(uuid: "U", root: "/")
        let entry = ShrinkJournal.Entry(process: .current, video: "/a.mov", volume: volume, originalInode: 2,
                                        workFolder: "/w", workVolume: volume)
        try journal.write(entry, id: "x")
        var later = entry
        later.aside = "/a (original).mov"
        try journal.write(later, id: "x")
        XCTAssertEqual(journal.entries().map(\.entry), [later])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: journal.directory), ["x.json"])
    }

    // MARK: Picking

    func testSkipsSmallProtectedCloudLibraryLinkedAndOtherFiles() async throws {
        let shrinker = service(minimumBytes: 100_000_000)
        let small = try await movie("Movies/small.mov")
        XCTAssertEqual(shrinker.precheck(path: small).skip, .tooSmall)

        // A cloud-only file: a length but no blocks, in a cloud drive.
        let cloud = home + "/Library/CloudStorage/Dropbox/big.mov"
        try fm.createDirectory(atPath: (cloud as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: cloud, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: cloud))
        try handle.truncate(atOffset: 200_000_000)
        try handle.close()
        XCTAssertEqual(shrinker.precheck(path: cloud).skip, .cloudOnly)
        // A downloaded file in a synced folder is left alone too.
        let synced = try await movie("Library/Mobile Documents/com~apple~CloudDocs/clip.mov")
        XCTAssertEqual(service().precheck(path: synced).skip, .syncedFolder)
        let dropbox = try await movie("Library/CloudStorage/Dropbox/clip.mov")
        XCTAssertEqual(service().precheck(path: dropbox).skip, .syncedFolder)

        let library = try await movie("Pictures/Photos Library.photoslibrary/originals/A/clip.mov")
        XCTAssertEqual(service().precheck(path: library).skip, .insideLibrary)

        let confined = ShrinkVideosService(policy: SafetyPolicy(homePath: home, confinedTo: home + "/Movies"),
                                           trasher: TestTrasher(folder: trash), history: nil, journal: nil, minimumBytes: 0)
        let outside = try await movie("Desktop/outside.mov")
        XCTAssertEqual(confined.precheck(path: outside).skip, .protected(SafetyPolicy.outsideConfinement))
        let inside = try await movie("Movies/inside.mov")
        XCTAssertNil(confined.precheck(path: inside).skip)

        let text = home + "/Movies/notes.txt"
        fm.createFile(atPath: text, contents: Data(count: 10))
        XCTAssertEqual(service().precheck(path: text).skip, .notVideo)

        let link = home + "/Movies/link.mov"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: small)
        XCTAssertEqual(service().precheck(path: link).skip, .symbolicLink)

        let hard = home + "/Movies/hard.mov"
        try fm.linkItem(atPath: inside, toPath: hard)
        XCTAssertEqual(service().precheck(path: hard).skip, .hardLinked)

        // Finder's Duplicate makes an APFS clone, which shares its blocks.
        let original = try await movie("Movies/cloned.mov")
        let clone = home + "/Movies/clone.mov"
        try fm.copyItem(atPath: original, toPath: clone)
        XCTAssertEqual(service().precheck(path: clone).skip, .clone)

        XCTAssertEqual(service().precheck(path: home + "/Movies/gone.mov").skip, .missing)
    }

    func testFileOpenElsewhereIsSkipped() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(open: true).shrink(path: path, quality: .sameSize)
        XCTAssertEqual(result.outcome, .skipped(.openElsewhere))
        XCTAssertEqual(contents(path), originalData)
    }

    func testFileOpenedDuringTheEncodeIsSkippedBeforeTheSwap() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let checks = Counter()
        var shrinker = service()
        // Free before the encode, open by the time the new file is ready.
        shrinker.isOpenElsewhere = { _ in checks.next() > 1 }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        XCTAssertEqual(result.outcome, .skipped(.openElsewhere))
        XCTAssertEqual(checks.next(), 3, "checked before the encode and again before the swap")
        assertUntouched(path, originalData)
    }

    func testLsofOutputIgnoresThisAppFinderQuickLookAndSpotlight() {
        let output = "p10\ncFinder\nf12\np11\ncQuickLookUIService\np12\ncmdworker_shared\np13\ncmds\np99\ncRoomyDisk\np14\ncffmpeg\n"
        XCTAssertEqual(OpenFileCheck.others(inOutput: output, me: 99), ["ffmpeg"])
        XCTAssertEqual(OpenFileCheck.others(inOutput: "p10\ncFinder\n", me: 99), [])
        XCTAssertEqual(OpenFileCheck.others(inOutput: "", me: 99), [])
    }

    func testLsofSeesAnotherProcessButNotThisOne() throws {
        let path = home + "/open.mov"
        fm.createFile(atPath: path, contents: Data(count: 100))
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        XCTAssertFalse(OpenFileCheck.mayBeOpenElsewhere(path))
        let tail = Process()
        tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        tail.arguments = ["-f", path]
        tail.standardOutput = FileHandle.nullDevice
        try tail.run()
        defer { tail.terminate() }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(OpenFileCheck.mayBeOpenElsewhere(path))
    }

    func testAsidePathIsVisibleAndFree() throws {
        let folder = home + "/Movies"
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        XCTAssertEqual(ShrinkVideosService.asidePath(for: folder + "/a.mov"), folder + "/a (original).mov")
        fm.createFile(atPath: folder + "/a (original).mov", contents: Data())
        XCTAssertEqual(ShrinkVideosService.asidePath(for: folder + "/a.mov"), folder + "/a (original 2).mov")
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ value: Double) { lock.withLock { stored.append(value) } }
    var values: [Double] { lock.withLock { stored } }
}
