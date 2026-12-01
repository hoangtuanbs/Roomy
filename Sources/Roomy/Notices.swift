import UserNotifications

/// Puts a RoomyDisk notification in the Notification Center. The flow test records the identifier instead, so it
/// never reaches the real center.
@MainActor
enum Notices {
    /// The identifiers of the notices the flow test recorded, oldest first.
    static var recorded: [String] = []

    /// Adds the notice with this identifier, replacing one with the same identifier. Throws when the center refuses.
    static func add(identifier: String, content: UNNotificationContent) async throws {
        guard !AppEnvironment.isFlowTest else {
            recorded.append(identifier)
            return
        }
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
}
