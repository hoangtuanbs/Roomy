import Foundation

/// How often the background check runs. The launch agent wakes once a day; a weekly check skips the wake-ups that
/// come less than a week after the last check.
public enum BackgroundCheckFrequency: String, CaseIterable, Sendable, Identifiable {
    case daily, weekly

    public var id: String { rawValue }
}

/// When a background check should run.
public enum BackgroundCheckPolicy {
    /// The interval the launch agent wakes at.
    public static let wakeInterval: TimeInterval = 24 * 60 * 60
    /// The time between two weekly checks.
    public static let weeklyInterval: TimeInterval = 7 * 24 * 60 * 60
    /// The longest a background check may take before it gives up.
    public static let timeLimit: TimeInterval = 10 * 60

    /// Whether a check should run now. A daily check runs every time the agent wakes. A weekly check is skipped
    /// while the last check is less than a week old. A last check in the future (the clock went back) does not
    /// hold it back.
    public static func isDue(_ frequency: BackgroundCheckFrequency, lastCheck: Date?, now: Date) -> Bool {
        switch frequency {
        case .daily:
            return true
        case .weekly:
            guard let lastCheck else { return true }
            let elapsed = now.timeIntervalSince(lastCheck)
            return elapsed < 0 || elapsed >= weeklyInterval
        }
    }
}
