import Foundation

/// Runs a command-line tool directly (no shell) with a time limit.
public enum Command {
    public struct Output: Sendable {
        public let status: Int32
        public let stdout: Data
        public init(status: Int32, stdout: Data) {
            self.status = status
            self.stdout = stdout
        }
        public var text: String { String(decoding: stdout, as: UTF8.self) }
    }

    /// What the tool printed and its exit status, or nil when it could not start or took longer than `timeout`
    /// seconds, in which case it is stopped. `environment` is merged onto the app's own environment (its values win).
    public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                           environment: [String: String]? = nil) -> Output? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let timedOut = Flag()
        let stop = DispatchWorkItem {
            if process.isRunning {
                timedOut.set()
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stop.cancel()
        guard !timedOut.isSet, process.terminationReason == .exit else { return nil }
        return Output(status: process.terminationStatus, stdout: data)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }
}
