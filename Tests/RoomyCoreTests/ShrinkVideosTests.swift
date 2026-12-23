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

/// Writes a fresh sample movie of `seconds`, whatever the source is.
private struct SampleEncoder: VideoEncoding {
    let seconds: Double
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try await SampleMovie.write(to: destination, seconds: seconds, width: 160, height: 120)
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

/// Shrink Videos: picking videos, a real HEVC encode, the checks, and that the original survives every failure.
final class ShrinkVideosTests: XCTestCase {
    private var home = ""
    private var trash = ""
    private let fm = FileManager.default
    private var historyURL: URL { URL(fileURLWithPath: home + "/state/history.jsonl") }

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyShrink-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.resolvingSymlinksInPath().path)
        trash = home + "/FakeTrash"
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    private func service(encoder: VideoEncoding? = nil, trasher: Trasher? = nil, minimumBytes: Int64 = 0,
                         open: Bool = false) -> ShrinkVideosService {
        ShrinkVideosService(policy: SafetyPolicy(homePath: home), trasher: trasher ?? TestTrasher(folder: trash),
                            history: CleanupHistory(fileURL: historyURL), minimumBytes: minimumBytes,
                            encoder: encoder, isOpenElsewhere: { _ in open })
    }

    private func movie(_ relative: String = "Movies/clip.mov", seconds: Double = 2) async throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try await SampleMovie.write(to: path, seconds: seconds)
        return path
    }

    private func contents(_ path: String) -> Data? { fm.contents(atPath: path) }

    private func leftovers(near path: String) -> [String] {
        let folder = (path as NSString).deletingLastPathComponent
        return ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.contains(".shrinking-") }
    }

    private func trashed() -> [String] { (try? fm.contentsOfDirectory(atPath: trash)) ?? [] }

    // MARK: A real encode

    func testRealEncodeShrinksKeepsNameDatesAndTags() async throws {
        let path = try await movie()
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let modified = Date(timeIntervalSince1970: 1_650_000_000)
        try fm.setAttributes([.creationDate: created, .modificationDate: modified], ofItemAtPath: path)
        try (URL(fileURLWithPath: path) as NSURL).setResourceValue(["Holiday"], forKey: .tagNamesKey)
        let originalData = try XCTUnwrap(contents(path))
        let beforeInfo = await VideoInspector.info(path: path)
        let before = try XCTUnwrap(beforeInfo)
        XCTAssertEqual(before.codec, "avc1")

        let box = ProgressBox()
        let result = await service().shrink(path: path, quality: .sameSize) { box.add($0) }

        XCTAssertEqual(result.outcome, .shrunk, result.message ?? "")
        XCTAssertGreaterThan(result.savedBytes, 0)
        XCTAssertLessThan(result.newBytes, result.originalBytes)
        let afterInfo = await VideoInspector.info(path: path)
        let after = try XCTUnwrap(afterInfo)
        XCTAssertTrue(after.isHEVC, "codec is \(after.codec)")
        XCTAssertEqual(after.duration, before.duration, accuracy: 0.5)
        let attributes = try fm.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, modified)
        XCTAssertEqual(attributes[.creationDate] as? Date, created)
        let tags = try URL(fileURLWithPath: path).resourceValues(forKeys: [.tagNamesKey]).tagNames
        XCTAssertEqual(tags, ["Holiday"])
        // The original is in the Trash, byte for byte.
        let trashedTo = try XCTUnwrap(result.trashedTo)
        XCTAssertEqual(contents(trashedTo), originalData)
        XCTAssertEqual(leftovers(near: path), [])
        XCTAssertFalse(box.values.isEmpty)
        // Recorded in the Space Freed history.
        let reports = CleanupHistory(fileURL: historyURL).load()
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?.tool, .shrinkVideos)
        XCTAssertEqual(reports.first?.results.first?.path, path)
        XCTAssertEqual(reports.first?.results.first?.bytes, result.savedBytes)
        XCTAssertEqual(reports.first?.results.first?.trashedTo, trashedTo)
    }

    func testCandidateReadsTheVideo() async throws {
        let path = try await movie()
        let candidate = await service().candidate(path: path)
        XCTAssertNil(candidate.skip)
        XCTAssertEqual(candidate.info?.width, 320)
        XCTAssertEqual(candidate.info?.height, 240)
        XCTAssertEqual(candidate.info?.duration ?? 0, 2, accuracy: 0.1)
        XCTAssertNil(candidate.skip(for: .sameSize))
        XCTAssertLessThan(candidate.estimatedBytes(.sameSize), candidate.bytes)
    }

    // MARK: Already compact

    func testNotSmallerAfterEncodingKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(encoder: CopyEncoder()).shrink(path: path, quality: .sameSize)
        XCTAssertEqual(result.outcome, .alreadyCompact)
        XCTAssertEqual(result.message, "Already compact")
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
        XCTAssertEqual(trashed(), [])
        XCTAssertTrue(CleanupHistory(fileURL: historyURL).load().isEmpty)
    }

    func testLowBitrateHEVCIsAlreadyCompact() {
        let info = VideoInfo(duration: 60, width: 1920, height: 1080, codec: "hvc1", videoBitsPerSecond: 4_000_000,
                             frameRate: 30, hasAudio: true)
        let candidate = ShrinkCandidate(path: "/x/clip.mov", bytes: 32_000_000, info: info, skip: nil)
        XCTAssertEqual(candidate.skip(for: .sameSize), .alreadyCompact)
        // A big H.264 screen recording is worth shrinking.
        let big = VideoInfo(duration: 600, width: 2880, height: 1800, codec: "avc1", videoBitsPerSecond: 40_000_000,
                            frameRate: 60, hasAudio: false)
        let recording = ShrinkCandidate(path: "/x/rec.mov", bytes: 3_000_000_000, info: big, skip: nil)
        XCTAssertNil(recording.skip(for: .sameSize))
        XCTAssertLessThan(recording.estimatedBytes(.hd1080), recording.estimatedBytes(.sameSize))
    }

    func testEstimates() {
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 3840, height: 2160, quality: .hd1080) == (1920, 1080))
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 1080, height: 1920, quality: .hd1080) == (1080, 1920))
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 1280, height: 720, quality: .hd1080) == (1280, 720))
        XCTAssertTrue(ShrinkEstimate.outputSize(width: 3840, height: 2160, quality: .sameSize) == (3840, 2160))
        let info = VideoInfo(duration: 100, width: 1920, height: 1080, codec: "avc1", videoBitsPerSecond: 20_000_000,
                             frameRate: 30, hasAudio: false)
        // 5 Mbit/s for 100 s is 62.5 MB, plus 1% for the container.
        XCTAssertEqual(ShrinkEstimate.estimatedBytes(info: info, bytes: 250_000_000, quality: .sameSize), 63_125_000)
        // Never more than the file is now.
        XCTAssertEqual(ShrinkEstimate.estimatedBytes(info: info, bytes: 1_000, quality: .sameSize), 1_000)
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
        XCTAssertEqual(leftovers(near: path).count, 1, "the encoder should be writing its file")
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
        XCTAssertEqual(trashed(), [])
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
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
    }

    // MARK: Failures keep the original

    func testRenameFailureRestoresOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.rename = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("put back"), message)
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
        XCTAssertEqual(trashed(), [])
        XCTAssertTrue(CleanupHistory(fileURL: historyURL).load().isEmpty)
    }

    func testRenameAndRestoreFailingKeepsBothCopies() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        // Something takes the original's name after it went to the Trash, so neither the new file nor the original
        // can be moved there.
        shrinker.rename = { _, destination in
            try Data("someone else".utf8).write(to: URL(fileURLWithPath: destination))
            throw CocoaError(.fileWriteFileExists)
        }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        let trashedTo = try XCTUnwrap(result.trashedTo)
        XCTAssertEqual(contents(trashedTo), originalData)
        XCTAssertEqual(leftovers(near: path).count, 1, "the new file is kept")
        XCTAssertEqual(contents(path), Data("someone else".utf8))
    }

    func testTrashFailureKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(trasher: RefusingTrasher()).shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
    }

    func testCopyAttributesFailureKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        var shrinker = service()
        shrinker.copyAttributes = { _, _ in throw CocoaError(.fileWriteUnknown) }
        let result = await shrinker.shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
        XCTAssertEqual(trashed(), [])
    }

    func testEncoderErrorKeepsOriginal() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(encoder: FailingEncoder()).shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("Boom."), message)
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
    }

    func testWrongDurationFailsTheCheck() async throws {
        let path = try await movie(seconds: 3)
        let originalData = contents(path)
        let result = await service(encoder: SampleEncoder(seconds: 1)).shrink(path: path, quality: .sameSize)
        guard case .failed(let message) = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertTrue(message.contains("did not pass its check"), message)
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
        XCTAssertEqual(trashed(), [])
    }

    func testNotAVideoFailsTheCheck() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(encoder: FailingEncoderWithoutError()).shrink(path: path, quality: .sameSize)
        guard case .failed = result.outcome else { return XCTFail("outcome \(result.outcome)") }
        XCTAssertEqual(contents(path), originalData)
        XCTAssertEqual(leftovers(near: path), [])
    }

    // MARK: Picking

    func testSkipsSmallProtectedCloudLibraryAndOtherFiles() async throws {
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

        let library = try await movie("Pictures/Photos Library.photoslibrary/originals/A/clip.mov")
        XCTAssertEqual(service().precheck(path: library).skip, .insideLibrary)

        let confined = ShrinkVideosService(policy: SafetyPolicy(homePath: home, confinedTo: home + "/Movies"),
                                           trasher: TestTrasher(folder: trash), history: nil, minimumBytes: 0)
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

        XCTAssertEqual(service().precheck(path: home + "/Movies/gone.mov").skip, .missing)
    }

    func testFileOpenElsewhereIsSkipped() async throws {
        let path = try await movie()
        let originalData = contents(path)
        let result = await service(open: true).shrink(path: path, quality: .sameSize)
        XCTAssertEqual(result.outcome, .skipped(.openElsewhere))
        XCTAssertEqual(contents(path), originalData)
    }

    func testLsofSeesAnOpenFile() throws {
        let path = home + "/open.mov"
        fm.createFile(atPath: path, contents: Data(count: 100))
        // This process holding it open does not count; only other apps do.
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        XCTAssertFalse(ShrinkVideosService.isOpenInOtherProcess(path))
    }

    func testTemporaryPathIsHiddenAndNextToOriginal() {
        let temp = ShrinkVideosService.temporaryPath(for: "/a/b/Screen Recording.mov")
        XCTAssertTrue(temp.hasPrefix("/a/b/.Screen Recording.shrinking-"), temp)
        XCTAssertTrue(temp.hasSuffix(".mov"))
        XCTAssertNotEqual(temp, ShrinkVideosService.temporaryPath(for: "/a/b/Screen Recording.mov"))
    }
}

/// "Encodes" to a file that is not a video at all.
private struct FailingEncoderWithoutError: VideoEncoding {
    func encode(source: String, destination: String, quality: ShrinkQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try Data(repeating: 7, count: 2_000).write(to: URL(fileURLWithPath: destination))
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ value: Double) { lock.withLock { stored.append(value) } }
    var values: [Double] { lock.withLock { stored } }
}
