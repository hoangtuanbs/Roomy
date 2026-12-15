import Foundation

/// A feature that only RoomyDisk Premium unlocks.
public enum PremiumFeature: String, CaseIterable, Sendable {
    /// Hourly disk usage readings for the last week, and the hourly ranges of Usage History.
    case hourlyUsage
}

/// What this copy of RoomyDisk may use. There is no purchase flow yet: Premium is a saved flag
/// (`premiumUnlocked` in the app's settings) that a future purchase or licence check will set, with launch options to
/// force either state for testing and screenshots (`--premium`, `--free`).
public struct Entitlements: Sendable, Equatable {
    public static let premiumKey = "premiumUnlocked"

    public var isPremium: Bool

    public init(isPremium: Bool) {
        self.isPremium = isPremium
    }

    public static let free = Entitlements(isPremium: false)
    public static let premium = Entitlements(isPremium: true)

    /// The saved state, unless the launch options force one: `--premium` or `--free` (the last one given wins).
    public static func current(defaults: UserDefaults = .standard,
                               arguments: [String] = CommandLine.arguments) -> Entitlements {
        if let forced = arguments.last(where: { $0 == "--premium" || $0 == "--free" }) {
            return Entitlements(isPremium: forced == "--premium")
        }
        return Entitlements(isPremium: defaults.bool(forKey: premiumKey))
    }

    public func allows(_ feature: PremiumFeature) -> Bool {
        switch feature {
        case .hourlyUsage: return isPremium
        }
    }
}
