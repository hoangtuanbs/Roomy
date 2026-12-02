import Foundation

public struct CompressionResult: Sendable, Equatable {
    public let sourcePath: String
    public let archivePath: String?
    public let originalBytes: Int64
    public let archiveBytes: Int64
    public let trashedTo: String?
    public let error: String?

    public var succeeded: Bool { error == nil }
    public var savedBytes: Int64 { succeeded ? max(0, originalBytes - archiveBytes) : 0 }
}

/// Zips an item next to itself, checks the archive reads back, then moves the original to the Trash.
/// The original is only touched after the archive has been verified and saves enough space.
public struct CompressionService: Sendable {
    public let policy: SafetyPolicy
    public let trasher: Trasher
    public let history: CleanupHistory?
    /// The archive must be at least this much smaller than the original, or the original is kept.
    public let minimumSaving: Double
    /// The tools that make and check the archive; tests swap them to make a step fail.
    var zipTool = "/usr/bin/ditto"
    var checkTool = "/usr/bin/unzip"

    public init(
        policy: SafetyPolicy = SafetyPolicy(),
        trasher: Trasher = SystemTrasher(),
        history: CleanupHistory? = .standard,
        minimumSaving: Double = 0.1
    ) {
        self.policy = policy
        self.trasher = trasher
        self.history = history
        self.minimumSaving = minimumSaving
    }

    /// A path next to the original that does not exist yet: `Name.zip`, `Name 2.zip`, …
    public static func archivePath(for rawPath: String) -> String {
        let path = DiskScanner.standardize(rawPath)
        // Checked without following links: a dangling link named like the archive must not be written through.
        func taken(_ candidate: String) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: candidate)) != nil
        }
        var candidate = path + ".zip"
        var n = 2
        while taken(candidate) {
            candidate = path + " \(n).zip"
            n += 1
        }
        return candidate
    }

    /// What happens to the original once its archive has been checked.
    public enum OriginalRemoval: Sendable, Equatable {
        /// Moved to the Trash, so Put Back restores it.
        case trash
        /// Deleted at once, so the space is really freed.
        case delete
    }

    /// Zips and checks the item, then moves the original to the Trash. The run is recorded in the history as a compress.
    public func compressAndTrash(path rawPath: String, originalBytes: Int64) async -> CompressionResult {
        let result = await compress(path: rawPath, originalBytes: originalBytes, removing: .trash)
        if result.succeeded, let destination = result.trashedTo {
            let record = CleanupResult(path: result.sourcePath, bytes: result.savedBytes, trashedTo: destination, error: nil)
            try? history?.append(CleanupReport(date: Date(), results: [record], tool: .compress))
        }
        return result
    }

    /// Zips the item next to itself, checks the archive, then removes the original as `removal` says. The original is
    /// only touched after the archive has been verified and saves enough space. Nothing is written to the history.
    /// `unchanged`, when given, is asked once the archive is checked: false means the item changed while it was being
    /// zipped (the archive may miss what was added), so the archive is removed and the original kept.
    public func compress(path rawPath: String, originalBytes: Int64, removing removal: OriginalRemoval,
                         unchanged: (@Sendable () -> Bool)? = nil) async -> CompressionResult {
        let path = DiskScanner.standardize(rawPath)
        func failure(_ message: String, archive: String? = nil, archiveBytes: Int64 = 0) -> CompressionResult {
            CompressionResult(sourcePath: path, archivePath: archive, originalBytes: originalBytes,
                              archiveBytes: archiveBytes, trashedTo: nil, error: message)
        }

        if case .blocked(let reason) = policy.verdict(for: path) { return failure(reason) }
        guard let entry = DirectoryReader.entry(atPath: path) else { return failure(String(localized: "This item no longer exists.")) }
        guard entry.kind == .file || entry.kind == .directory else {
            return failure(String(localized: "Only files and folders can be compressed."))
        }
        guard originalBytes > 0 else { return failure(String(localized: "This item is empty.")) }

        let parent = (path as NSString).deletingLastPathComponent
        if let available = Self.availableBytes(at: parent), available < originalBytes {
            return failure(String(format: String(localized: "There is not enough free space to make the archive. It can need up to %@."), ByteFormat.string(originalBytes)))
        }

        #if os(macOS)
        let archive = Self.archivePath(for: path)
        func discardArchive() { try? FileManager.default.removeItem(atPath: archive) }

        do {
            let zipped = try await Self.run(zipTool, ["-c", "-k", "--sequesterRsrc", "--keepParent", path, archive])
            guard zipped == 0 else {
                discardArchive()
                return failure(String(format: String(localized: "The archive could not be created (ditto exit code %lld). The original was not changed."), Int64(zipped)))
            }
            let tested = try await Self.run(checkTool, ["-tqq", archive])
            guard tested == 0 else {
                discardArchive()
                return failure(String(localized: "The archive did not pass its check, so it was removed. The original was not changed."))
            }
        } catch {
            discardArchive()
            if error is CancellationError { return failure(String(localized: "Cancelled. The original was not changed.")) }
            return failure(String(format: String(localized: "%@ The original was not changed."), error.localizedDescription))
        }

        // The archive must be a real, non-empty file before the original is touched; a missing one must never read as
        // "0 bytes, a big saving".
        guard let archiveEntry = DirectoryReader.entry(atPath: archive), archiveEntry.kind == .file,
              archiveEntry.length > 0 else {
            discardArchive()
            return failure(String(localized: "The archive did not pass its check, so it was removed. The original was not changed."))
        }
        let archiveBytes = archiveEntry.allocated
        if Double(archiveBytes) > Double(originalBytes) * (1 - minimumSaving) {
            discardArchive()
            let percent = Int((minimumSaving * 100).rounded())
            return failure(String(format: String(localized: "Compressing would save less than %lld%%, so RoomyDisk kept the original and removed the archive."), percent))
        }
        if let unchanged, !unchanged() {
            discardArchive()
            return failure(String(localized: "The item changed while it was being compressed, so the archive was removed. The original was not changed."))
        }

        do {
            let destination: String?
            switch removal {
            case .trash:
                destination = try trasher.moveToTrash(path: path)
            case .delete:
                // removeItem deletes a symbolic link itself; the original here is never a link (see the checks above).
                try FileManager.default.removeItem(atPath: path)
                destination = nil
            }
            return CompressionResult(sourcePath: path, archivePath: archive, originalBytes: originalBytes,
                                     archiveBytes: archiveBytes, trashedTo: destination, error: nil)
        } catch {
            let message: String
            switch removal {
            case .trash:
                message = String(format: String(localized: "The archive was created, but the original could not be moved to the Trash: %@"), error.localizedDescription)
            case .delete:
                message = String(format: String(localized: "The archive was created, but the original could not be deleted: %@"), error.localizedDescription)
            }
            return failure(message, archive: archive, archiveBytes: archiveBytes)
        }
        #else
        return failure(String(localized: "Compression is only available on macOS."))
        #endif
    }

    static func availableBytes(at path: String) -> Int64? {
        #if os(macOS)
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
        #else
        return nil
        #endif
    }

    #if os(macOS)
    /// Runs a tool and waits for it; cancelling the task terminates the tool.
    static func run(_ tool: String, _ arguments: [String]) async throws -> Int32 {
        let box = ProcessBox()
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(tool: tool, arguments: arguments, continuation: continuation)
            }
        } onCancel: {
            box.cancel()
        }
        try Task.checkCancellation()
        return status
    }
    #endif
}

#if os(macOS)
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func start(tool: String, arguments: [String], continuation: CheckedContinuation<Int32, Error>) {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { p in continuation.resume(returning: p.terminationStatus) }
        do {
            try process.run()
            self.process = process
        } catch {
            process.terminationHandler = nil
            continuation.resume(throwing: error)
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }
}
#endif

/// What compressing is expected to save, before it is tried. Folder limits use it to pick enough items for a compress.
public enum CompressionEstimate {
    /// Files that are already compressed: archives, disk images, video, audio, pictures and PDFs. Zipping them saves
    /// next to nothing, so a compress never picks them. RoomyDisk's own archives end in .zip, so they are left alone too.
    public static let alreadyCompressedExtensions: Set<String> = [
        "zip", "gz", "tgz", "xz", "bz2", "7z", "rar", "dmg",
        "mp4", "mov", "m4v", "mkv", "mp3", "aac", "m4a",
        "jpg", "jpeg", "heic", "heif", "png", "gif", "webp", "pdf",
    ]

    /// The share of its bytes that zipping is expected to save: half, a simple guess for text-like and unknown content.
    public static let expectedSavingPercent: Int64 = 50

    /// True when the file name ends in one of `alreadyCompressedExtensions`.
    public static func isAlreadyCompressed(_ path: String) -> Bool {
        alreadyCompressedExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// The bytes compressing an item of `bytes` is expected to save.
    public static func savedBytes(bytes: Int64) -> Int64 {
        max(0, bytes * expectedSavingPercent / 100)
    }
}
