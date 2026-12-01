import Foundation

/// Runs a command-line tool for one of the space helpers (Docker, Xcode simulators, Homebrew). The app uses
/// `SystemToolRunner`; tests and the flow test use `FakeToolRunner`, so no real tool is run there.
///
/// Callers must locate the executable first (see `ToolLocator`) and must not call `run` for a tool that is not
/// installed.
public protocol ToolRunning: Sendable {
    /// The tool's output and exit status, or nil when it could not start or took longer than `timeout` seconds.
    /// `environment` is merged onto the app's own environment when given.
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
             environment: [String: String]?) -> Command.Output?
}

public extension ToolRunning {
    /// Runs with the app's own environment.
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> Command.Output? {
        run(executable, arguments, timeout: timeout, environment: nil)
    }
}

/// Runs the real tool through `Command.run`: no shell, no PATH lookup.
public struct SystemToolRunner: ToolRunning {
    public init() {}

    public func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                    environment: [String: String]?) -> Command.Output? {
        Command.run(executable, arguments, timeout: timeout, environment: environment)
    }
}

/// A stand-in for real tools. Each reply is keyed by the executable's file name and its arguments joined by
/// single spaces, such as `docker system df --format {{json .}}`. A command with no reply behaves like a tool
/// that could not start (nil). Every call is recorded, so tests can check what would have run.
public final class FakeToolRunner: ToolRunning, @unchecked Sendable {
    public struct Call: Sendable, Equatable {
        /// The full executable path that was asked for.
        public let executable: String
        public let arguments: [String]
        public let environment: [String: String]?

        /// The key used to look up a canned reply: the file name, then the arguments.
        public var key: String { FakeToolRunner.key(executable, arguments) }
    }

    private let lock = NSLock()
    private var replies: [String: Command.Output]
    private var recorded: [Call] = []

    public init(replies: [String: Command.Output] = [:]) {
        self.replies = replies
    }

    /// Every call made so far, in order.
    public var calls: [Call] { lock.lock(); defer { lock.unlock() }; return recorded }

    /// Sets or replaces the reply for one command.
    public func setReply(_ output: Command.Output?, executable: String, _ arguments: [String]) {
        lock.lock()
        defer { lock.unlock() }
        replies[Self.key(executable, arguments)] = output
    }

    public func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                    environment: [String: String]?) -> Command.Output? {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(Call(executable: executable, arguments: arguments, environment: environment))
        return replies[Self.key(executable, arguments)]
    }

    /// The lookup key for a command: the executable's file name and its arguments.
    public static func key(_ executable: String, _ arguments: [String]) -> String {
        ([(executable as NSString).lastPathComponent] + arguments).joined(separator: " ")
    }

    /// A successful reply with the given text on standard output.
    public static func reply(_ text: String, status: Int32 = 0) -> Command.Output {
        Command.Output(status: status, stdout: Data(text.utf8))
    }
}

/// Finds an installed tool at known paths. Only paths that exist are returned, so nothing is run for a tool that
/// is not installed.
public enum ToolLocator {
    /// The first candidate that `exists` accepts, or nil when the tool is not installed.
    public static func firstInstalled(_ candidates: [String],
                                      exists: @Sendable (String) -> Bool = ToolLocator.defaultExists) -> String? {
        candidates.first(where: exists)
    }

    /// Whether a file exists and can be run.
    public static let defaultExists: @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
}

/// Reads the human-readable sizes that tools print, such as "2.3GB", "34.5 MB", "0B" or "1.2GB (45%)".
public enum ToolSize {
    /// The size in bytes, or nil when the text has no readable number and unit. Any " (...)" suffix is ignored.
    /// `base` is the factor between units: 1000 for Docker (kB, MB, GB), 1024 for Homebrew (KB, MB, GB).
    public static func bytes(_ text: String, base: Double) -> Int64? {
        var body = text.trimmingCharacters(in: .whitespaces)
        if let paren = body.firstIndex(of: "(") {
            body = String(body[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        let numberPart = body.prefix { $0.isNumber || $0 == "." }
        guard !numberPart.isEmpty, let number = Double(numberPart) else { return nil }
        let unit = body.dropFirst(numberPart.count).trimmingCharacters(in: .whitespaces).lowercased()
        let power: Int
        switch unit {
        case "", "b": power = 0
        case "k", "kb", "kib": power = 1
        case "m", "mb", "mib": power = 2
        case "g", "gb", "gib": power = 3
        case "t", "tb", "tib": power = 4
        default: return nil
        }
        return Int64((number * pow(base, Double(power))).rounded())
    }
}
