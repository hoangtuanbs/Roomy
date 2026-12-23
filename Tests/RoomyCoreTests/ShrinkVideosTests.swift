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

/// Shrink Videos: picking videos, a real HEVC encode, the checks, the atomic swap, the journal, and that the original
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
            service.temporaryFolder = { _ in root + "/NSIRD_RoomyTest_1" }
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

    func testRealEncodeSwapsAndKeepsNameMetadataAndPermissions() async throws {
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
        XCTAssertEqual(info { $0.videoTrackCount = 0; $0.width = 0 }.skip, .noVideoTrack)
        let candidate = ShrinkCandidate(path: "/x/a.mov", bytes: 500_000_000, info: info { $0.codec = "apch" }, skip: nil)
        XCTAssertEqual(candidate.skip(for: .hd1080), .editingFormat)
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
        XCTAssertEqual(journal.entries().map(\.entry.phase), [.encoding], "the journal notes the work")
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

    // MARK: Each step of the swap failing

    func testCopyAttributesFailureKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.copyAttributes = { _, _ in throw CocoaError(.fileWriteUnknown) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        assertUntouched(path, originalData)
    }

    func testChangeRightBeforeTheSwapKeepsOriginal() async throws {
        let path = try await movie()
        var shrinker = service()
        // Only the status change time moves: the same bytes and modification date, a new permission.
        shrinker.beforeSwap = { path in _ = chmod(path, 0o600) }
        let originalData = contents(path)
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("changed"), message)
        assertUntouched(path, originalData)
    }

    func testSwapFailureKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.swap = { _, _ in throw POSIXError(.ENOTSUP) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        assertUntouched(path, originalData)
    }

    func testMoveAsideFailureSwapsBack() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.moveAside = { _, _ in throw POSIXError(.EACCES) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("put back"), message)
        assertUntouched(path, originalData)
    }

    func testTrashFailureSwapsBack() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(trasher: RefusingTrasher()).shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("put back"), message)
        assertUntouched(path, originalData)
    }

    func testTrashAndSwapBackFailingKeepsBothVisible() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service(trasher: RefusingTrasher())
        let calls = Counter()
        shrinker.swap = { a, b in
            if calls.next() > 1 { throw POSIXError(.EIO) }
            try ShrinkVideosService.swapFiles(a, b)
        }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("clip (original).mov"), message)
        XCTAssertEqual(folderItems(path), ["clip (original).mov", "clip.mov"])
        XCTAssertEqual(contents(home + "/Movies/clip (original).mov"), originalData)
        let infoAtPath = await VideoInspector.info(path: path)
        XCTAssertEqual(infoAtPath?.isHEVC, true, "the new file is at the path")
        XCTAssertTrue(journal.entries().isEmpty)
    }

    func testMoveAsideAndSwapBackFailingLeavesTheOriginalForTheSweep() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        let calls = Counter()
        shrinker.swap = { a, b in
            if calls.next() > 1 { throw POSIXError(.EIO) }
            try ShrinkVideosService.swapFiles(a, b)
        }
        shrinker.moveAside = { _, _ in throw POSIXError(.EACCES) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        let entries = journal.entries()
        XCTAssertEqual(entries.map(\.entry.phase), [.swapped])
        // The next launch: the process that wrote the entry is gone, so the original goes to the Trash by its name.
        let bin = TestTrasher(folder: trash)
        let report = journal.sweep(trasher: bin, isRunning: { _ in false })
        XCTAssertEqual(report.trashed.count, 1)
        XCTAssertEqual(bin.moved.map { ($0 as NSString).lastPathComponent }, ["clip.mov"])
        let inTrash = try XCTUnwrap(trashed().first)
        XCTAssertEqual(contents(trash + "/" + inTrash), originalData)
        XCTAssertTrue(journal.entries().isEmpty)
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: temporaryItems)) ?? [], [])
    }

    // MARK: The launch sweep

    func testSweepRemovesUnfinishedFilesAndSparesRunningWork() throws {
        let replacement = temporaryItems + "/NSIRD_RoomyTest_9"
        func folder(_ name: String, file: String) throws -> String {
            let path = replacement + "/" + name
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            fm.createFile(atPath: path + "/" + file, contents: Data("x".utf8))
            return path
        }
        let unfinished = try folder("RoomyShrink-A", file: "encoded.mov")
        let running = try folder("RoomyShrink-B", file: "encoded.mov")
        let notOurs = try folder("OtherApp-C", file: "encoded.mov")
        let someoneElse = try folder("OtherApp-D", file: "data.bin")
        journal.write(.init(pid: 111, folder: unfinished, original: home + "/a.mov", phase: .encoding), id: "1")
        journal.write(.init(pid: 222, folder: running, original: home + "/b.mov", phase: .encoding), id: "2")

        let bin = TestTrasher(folder: trash)
        let report = journal.sweep(trasher: bin, isRunning: { $0 == 222 })

        XCTAssertFalse(fm.fileExists(atPath: unfinished))
        XCTAssertTrue(report.removed.contains(unfinished))
        XCTAssertTrue(fm.fileExists(atPath: running + "/encoded.mov"), "work of a running process is left alone")
        XCTAssertEqual(journal.entries().map(\.id), ["2"])
        XCTAssertEqual(bin.moved, [])
        // An entry naming a folder that is not a RoomyShrink- folder is dropped without touching it.
        journal.write(.init(pid: 111, folder: notOurs, original: home + "/c.mov", phase: .encoding), id: "3")
        journal.sweep(trasher: bin, isRunning: { $0 == 222 })
        XCTAssertTrue(fm.fileExists(atPath: notOurs + "/encoded.mov"))
        XCTAssertEqual(journal.entries().map(\.id), ["2"])
        XCTAssertTrue(fm.fileExists(atPath: someoneElse + "/data.bin"))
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
