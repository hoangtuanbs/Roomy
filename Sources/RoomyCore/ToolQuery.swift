import Foundation

/// The answer from a space helper that talks to an installed tool.
public enum ToolQuery<Value: Sendable>: Sendable {
    /// The tool is not installed here. Nothing was run.
    case notInstalled
    /// The tool is installed but its command failed, timed out, or printed something unreadable.
    case failed
    /// The tool answered.
    case ready(Value)
}

extension ToolQuery: Equatable where Value: Equatable {}

/// The result of a change made through a tool, such as deleting a simulator runtime.
public enum ToolActionOutcome: Sendable, Equatable {
    /// The tool is not installed here. Nothing was run.
    case notInstalled
    /// The command failed or timed out.
    case failed
    /// The command finished successfully.
    case succeeded
}
