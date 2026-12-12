import Foundation

/// Asks Git whether it tracks files inside a folder, so committed folders are never taken for build output.
enum GitTracking {
    private final class DataBox: @unchecked Sendable { var data = Data() }

    enum Answer: Equatable {
        /// The folder is in no Git repository, or Git tracks nothing inside it.
        case untracked
        /// Git tracks at least one file inside it.
        case tracked
        /// The folder is in a repository but Git could not be asked (not installed, or it failed).
        case unknown
    }

    /// The answer for `folder`. Git is only run when a `.git` is found in the folder or above it (up to `home`), and
    /// only a Git that is really installed is run, never the stub that asks to install the developer tools.
    static func tracksFiles(inside folder: String, home: String, git: String? = installedGit,
                            timeout: TimeInterval = 20) -> Answer {
        guard repositoryRoot(of: folder, home: home) != nil else { return .untracked }
        guard let git else { return .unknown }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["-C", folder, "ls-files", "-z", "--", "."]
        let out = Pipe()
        process.standardOutput = out
        // Not read: a pipe nobody reads would stop Git once its warnings fill it.
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return .unknown }
        // Read on another thread, so a Git that never ends is stopped after `timeout` instead of blocking the run.
        let box = DataBox()
        let reader = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            box.data = out.fileHandleForReading.readDataToEndOfFile()
            reader.signal()
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            // A child of Git may keep the pipe open: closing our end frees the reader.
            try? out.fileHandleForReading.close()
            _ = reader.wait(timeout: .now() + 2)
            return .unknown
        }
        // Git ended, but something may still hold its output open: without all of it, there is no answer.
        guard reader.wait(timeout: .now() + 5) == .success else {
            try? out.fileHandleForReading.close()
            return .unknown
        }
        guard process.terminationStatus == 0 else { return .unknown }
        return box.data.isEmpty ? .untracked : .tracked
    }

    /// The nearest folder at or above `folder` (not above `home`) that has a `.git` folder or file.
    static func repositoryRoot(of folder: String, home: String) -> String? {
        let home = DiskScanner.standardize(home).lowercased()
        var current = DiskScanner.standardize(folder)
        while current != "/" && !current.isEmpty {
            if DirectoryReader.entry(atPath: current + "/.git") != nil { return current }
            if current.lowercased() == home { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return nil
    }

    /// A Git that runs without prompting: Homebrew's, or Apple's when the developer tools are installed.
    static let installedGit: String? = {
        let fm = FileManager.default
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where fm.isExecutableFile(atPath: path) {
            return path
        }
        #if os(macOS)
        // /usr/bin/git is a stub that offers to install the tools when they are missing.
        if fm.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/git")
            || fm.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/git") {
            return "/usr/bin/git"
        }
        return nil
        #else
        return fm.isExecutableFile(atPath: "/usr/bin/git") ? "/usr/bin/git" : nil
        #endif
    }()
}
