import Foundation

/// What a background check does about one folder limit rule.
public enum FolderLimitAlertAction: Equatable, Sendable {
    /// Nothing to do: the rule is off, or its folder is within the limit.
    case none
    /// Over the limit, and the user was already told while it stayed over. Stays quiet until it is back under.
    case quiet
    /// Over the limit: tell the user once.
    case notify
    /// Over the limit with "clean automatically" on: move the planned items to the Trash, then say what moved.
    case clean
}

/// The rules for the background check of folder limits. Plain functions, so the checks can be tested.
public enum FolderLimitAlerts {
    /// The action for one rule. `overBy` is how far its folder is over the limit (0 when within it), and `wasNotified`
    /// is whether the user was already told about it since it last went under.
    public static func action(enabled: Bool, overBy: Int64, autoClean: Bool, wasNotified: Bool) -> FolderLimitAlertAction {
        guard enabled, overBy > 0 else { return .none }
        if autoClean { return .clean }
        return wasNotified ? .quiet : .notify
    }

    /// What an automatic clean counts as once it ran. When nothing moved (every item changed or failed to move), the
    /// folder is still over, so it is told about once like a rule without auto clean, rather than after every check.
    public static func afterClean(moved: Int, wasNotified: Bool) -> FolderLimitAlertAction {
        if moved > 0 { return .clean }
        return wasNotified ? .quiet : .notify
    }

    /// The rule ids that were over their limit and told about it, after a check. A rule that is not over any more
    /// is dropped, so it can be told again when it goes over later.
    public static func notifiedAfter(_ previous: Set<UUID>, id: UUID, action: FolderLimitAlertAction) -> Set<UUID> {
        var next = previous
        switch action {
        case .none, .clean: next.remove(id)
        case .quiet, .notify: next.insert(id)
        }
        return next
    }
}
