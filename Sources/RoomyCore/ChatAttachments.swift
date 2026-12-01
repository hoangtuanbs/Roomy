import Foundation
import SQLite3

/// A chat app whose big attachments RoomyDisk can list: the photos, videos and files people sent or received.
public enum ChatApp: String, CaseIterable, Identifiable, Sendable {
    case messages
    case whatsApp
    case telegram

    public var id: String { rawValue }

    /// The app's name. Brand names are not translated.
    public var name: String {
        switch self {
        case .messages: return "Messages"
        case .whatsApp: return "WhatsApp"
        case .telegram: return "Telegram"
        }
    }

    /// What removing an attachment does, shown beside the list.
    public var safetyNote: String {
        switch self {
        case .messages:
            return String(localized: "Removing an attachment here leaves the message but shows the file as missing. To remove whole conversations, use Messages.")
        case .whatsApp:
            return String(localized: "WhatsApp keeps these files so chats can show their photos and videos. Removing one here leaves its message without the file. To remove whole chats, use WhatsApp.")
        case .telegram:
            return String(localized: "Telegram downloads media again when you open it.")
        }
    }
}

/// One file in a chat app's storage.
public struct ChatAttachment: Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    /// The file's own name.
    public let name: String
    /// Space the file takes on disk.
    public let bytes: Int64
    /// When the message arrived, or when the file was last changed where the app does not say.
    public let date: Date

    public init(path: String, name: String, bytes: Int64, date: Date) {
        self.path = path
        self.name = name
        self.bytes = bytes
        self.date = date
    }
}

/// The attachments of one chat, or of everything an app keeps when it does not say which chat a file belongs to.
public struct ChatConversation: Sendable, Identifiable, Equatable {
    public let id: String
    /// The chat's name, such as a contact or group name. For WhatsApp, a short "Chat" or "Group" with its number.
    public let name: String
    public let app: ChatApp
    /// Biggest first.
    public let attachments: [ChatAttachment]

    public init(id: String, name: String, app: ChatApp, attachments: [ChatAttachment]) {
        self.id = id
        self.name = name
        self.app = app
        self.attachments = attachments
    }

    public var totalBytes: Int64 { attachments.reduce(0) { $0 + $1.bytes } }
}

/// What one app's storage looked like when it was read.
public enum ChatAppState: Sendable, Equatable {
    /// Conversations with at least one attachment, biggest first.
    case found([ChatConversation])
    /// The app's storage is there, but RoomyDisk may not read it (no Full Disk Access).
    case noAccess
    /// The app keeps no storage here.
    case notInstalled
}

/// The result for one chat app.
public struct ChatAppResult: Sendable, Identifiable, Equatable {
    public var id: String { app.rawValue }
    public let app: ChatApp
    public let state: ChatAppState

    public init(app: ChatApp, state: ChatAppState) {
        self.app = app
        self.state = state
    }
}

/// Finds big attachments in Messages, WhatsApp and Telegram, grouped by conversation where the app says which
/// conversation a file belongs to.
///
/// Messages keeps its attachments in ~/Library/Messages/Attachments and says which chat each one belongs to in its
/// database, `chat.db`. The database is opened read-only and never written, so Messages is not disturbed. WhatsApp
/// and Telegram keep media in folders; WhatsApp's folders are named after the chat, Telegram's are one cache.
/// Everything here needs Full Disk Access, and a folder that cannot be read is reported as `.noAccess`.
public struct ChatAttachmentsFinder: Sendable {
    /// Attachments smaller than this are left out, to keep the lists short.
    public static let defaultMinimumBytes: Int64 = 1_000_000
    /// The biggest attachments kept per conversation.
    public static let defaultPerConversationLimit = 500
    /// Nothing is preselected: the person chooses what to remove.
    public static let isPreselected = false

    public let homePath: String
    public let minimumBytes: Int64
    public let perConversationLimit: Int

    public init(homePath: String = NSHomeDirectory(),
                minimumBytes: Int64 = ChatAttachmentsFinder.defaultMinimumBytes,
                perConversationLimit: Int = ChatAttachmentsFinder.defaultPerConversationLimit) {
        self.homePath = DiskScanner.standardize(homePath)
        self.minimumBytes = minimumBytes
        self.perConversationLimit = max(1, perConversationLimit)
    }

    /// The state of every chat app, in `ChatApp.allCases` order.
    public func findAll() -> [ChatAppResult] {
        ChatApp.allCases.map { ChatAppResult(app: $0, state: find($0)) }
    }

    /// The state of one chat app.
    public func find(_ app: ChatApp) -> ChatAppState {
        switch app {
        case .messages: return messagesState()
        case .whatsApp: return whatsAppState()
        case .telegram: return telegramState()
        }
    }

    // MARK: Messages

    private var messagesFolder: String { homePath + "/Library/Messages" }
    private var messagesAttachments: String { messagesFolder + "/Attachments" }

    private func messagesState() -> ChatAppState {
        guard DirectoryReader.entry(atPath: messagesFolder) != nil else { return .notInstalled }
        guard DirectoryReader.list(path: messagesFolder) != nil else { return .noAccess }
        if let grouped = conversationsFromDatabase() {
            return .found(grouped)
        }
        // The database cannot be read, or its layout is not the one this reads: list the folder as one group.
        let all = conversation(id: "messages-all", name: ChatApp.messages.name, app: .messages,
                               attachments: walk(messagesAttachments))
        return .found(all.map { [$0] } ?? [])
    }

    /// The attachments grouped by chat, read from chat.db. Nil when the database cannot be read.
    private func conversationsFromDatabase() -> [ChatConversation]? {
        guard let rows = readRows(databasePath: messagesFolder + "/chat.db") else { return nil }
        var seen = Set<String>()
        var groups: [Int64: (name: String, attachments: [ChatAttachment])] = [:]
        for row in rows {
            guard let path = messagesPath(row.filename), seen.insert(path).inserted,
                  let entry = attachmentFile(path: path) else { continue }
            let key = row.chatID ?? 0
            let attachment = ChatAttachment(path: path, name: entry.name, bytes: entry.allocated,
                                            date: Self.messageDate(row.date))
            if groups[key] == nil {
                groups[key] = (Self.chatName(displayName: row.displayName, identifier: row.identifier),
                               [attachment])
            } else {
                groups[key]?.attachments.append(attachment)
            }
        }
        let conversations = groups.compactMap { key, group in
            conversation(id: "messages-\(key)", name: group.name, app: .messages, attachments: group.attachments)
        }
        return conversations.sorted(by: Self.biggestFirst)
    }

    private struct MessageRow {
        let filename: String
        let date: Int64
        let chatID: Int64?
        let displayName: String?
        let identifier: String?
    }

    /// The attachment rows with their chat, or nil when the database cannot be copied, opened or queried.
    ///
    /// Messages is writing to chat.db while this runs, and its newest rows may still be in the write-ahead log. So
    /// the database is copied with its `-wal` and `-shm` files into a new temporary folder, and the copy is read.
    /// Messages is never touched, and the copy is removed afterwards.
    private func readRows(databasePath: String) -> [MessageRow]? {
        guard let copy = copyOfDatabase(at: databasePath) else { return nil }
        defer { try? FileManager.default.removeItem(atPath: copy.folder) }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(copy.database, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, Self.attachmentQuery, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement else {
            sqlite3_finalize(statement)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [MessageRow] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { return nil }
            guard let filename = Self.text(stmt, 0) else { continue }
            let hasChat = sqlite3_column_type(stmt, 2) != SQLITE_NULL
            rows.append(MessageRow(filename: filename,
                                   date: sqlite3_column_int64(stmt, 1),
                                   chatID: hasChat ? sqlite3_column_int64(stmt, 2) : nil,
                                   displayName: Self.text(stmt, 3),
                                   identifier: Self.text(stmt, 4)))
        }
        return rows
    }

    /// Each attachment with the message it came in and the chat that message belongs to. A message in several chats
    /// gives several rows. The rows come in a fixed order, so an attachment in several chats is always counted in the
    /// first of them (a real chat before none, then the lowest chat ID); the caller keeps the first row per file.
    private static let attachmentQuery = """
        SELECT attachment.filename, message.date, chat.ROWID, chat.display_name, chat.chat_identifier
        FROM attachment
        JOIN message_attachment_join ON message_attachment_join.attachment_id = attachment.ROWID
        JOIN message ON message.ROWID = message_attachment_join.message_id
        LEFT JOIN chat_message_join ON chat_message_join.message_id = message.ROWID
        LEFT JOIN chat ON chat.ROWID = chat_message_join.chat_id
        WHERE attachment.filename IS NOT NULL
        ORDER BY attachment.ROWID, chat.ROWID IS NULL, chat.ROWID
        """

    /// Copies chat.db and its `-wal` and `-shm` files, the ones that exist, into a new temporary folder. Nil when
    /// chat.db cannot be copied.
    private func copyOfDatabase(at path: String) -> (folder: String, database: String)? {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("RoomyMessages-\(UUID().uuidString)").path
        do {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: path + suffix) {
                try fm.copyItem(atPath: path + suffix, toPath: folder + "/chat.db" + suffix)
            }
            guard fm.fileExists(atPath: folder + "/chat.db") else { throw CocoaError(.fileNoSuchFile) }
            return (folder, folder + "/chat.db")
        } catch {
            try? fm.removeItem(atPath: folder)
            return nil
        }
    }

    /// Messages stores paths as "~/Library/Messages/Attachments/…"; the tilde is this home folder. Only a path that,
    /// once standardized, lies strictly inside this home folder's Messages attachments is kept. Anything else (another
    /// home folder, a system folder, a `..` that climbs out) is not an attachment of this Mac's Messages.
    private func messagesPath(_ filename: String) -> String? {
        let expanded: String
        if filename.hasPrefix("~/") {
            expanded = homePath + String(filename.dropFirst(1))
        } else if filename.hasPrefix("/") {
            expanded = filename
        } else {
            return nil
        }
        let path = DiskScanner.standardize(expanded)
        return path.hasPrefix(messagesAttachments + "/") ? path : nil
    }

    // MARK: WhatsApp

    private func whatsAppState() -> ChatAppState {
        let container = homePath + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared"
        guard DirectoryReader.entry(atPath: container) != nil else { return .notInstalled }
        let media = container + "/Message/Media"
        guard DirectoryReader.entry(atPath: media) != nil else { return .found([]) }
        guard let chats = DirectoryReader.list(path: media) else { return .noAccess }
        let conversations = chats.filter { $0.kind == .directory && !$0.name.hasPrefix(".") }.compactMap { chat in
            conversation(id: "whatsapp-\(chat.name)", name: Self.whatsAppName(folder: chat.name), app: .whatsApp,
                         attachments: walk(DiskScanner.join(media, chat.name)))
        }
        return .found(conversations.sorted(by: Self.biggestFirst))
    }

    /// WhatsApp names each chat folder after its ID: "<number>@s.whatsapp.net" for a person, "<number>@g.us" for a group.
    static func whatsAppName(folder: String) -> String {
        let number = stripIdentifierSuffix(folder)
        if folder.hasSuffix("@g.us") {
            return String(localized: "Group \(number)")
        }
        return String(localized: "Chat \(number)")
    }

    private static func stripIdentifierSuffix(_ folder: String) -> String {
        for suffix in ["@s.whatsapp.net", "@g.us"] where folder.hasSuffix(suffix) {
            return String(folder.dropLast(suffix.count))
        }
        return folder
    }

    // MARK: Telegram

    private func telegramState() -> ChatAppState {
        let container = homePath + "/Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram"
        guard DirectoryReader.entry(atPath: container) != nil else { return .notInstalled }
        let stable = container + "/stable"
        guard DirectoryReader.entry(atPath: stable) != nil else { return .found([]) }
        guard let accounts = DirectoryReader.list(path: stable) else { return .noAccess }
        var attachments: [ChatAttachment] = []
        for account in accounts where account.kind == .directory && account.name.hasPrefix("account-") {
            attachments += walk(stable + "/" + account.name + "/postbox/media")
        }
        // Telegram keeps one cache for all chats, so it is listed as one group.
        let cache = conversation(id: "telegram-media", name: String(localized: "Telegram media cache"),
                                 app: .telegram, attachments: attachments)
        return .found(cache.map { [$0] } ?? [])
    }

    // MARK: Shared helpers

    /// The file's entry when it exists, is a plain file, and is at least `minimumBytes` on disk.
    /// Links are never followed.
    private func attachmentFile(path: String) -> RawEntry? {
        guard let entry = DirectoryReader.entry(atPath: path), entry.kind == .file,
              entry.allocated > 0, entry.allocated >= minimumBytes else { return nil }
        return entry
    }

    /// Every file under `root` that passes the size threshold, found without the database.
    private func walk(_ root: String) -> [ChatAttachment] {
        var result: [ChatAttachment] = []
        var stack = [root]
        while let dir = stack.popLast() {
            if Task.isCancelled { break }
            guard let entries = DirectoryReader.list(path: dir) else { continue }
            for entry in entries where !entry.name.hasPrefix(".") {
                let path = DiskScanner.join(dir, entry.name)
                switch entry.kind {
                case .directory:
                    stack.append(path)
                case .file where entry.allocated > 0 && entry.allocated >= minimumBytes:
                    result.append(ChatAttachment(path: path, name: entry.name, bytes: entry.allocated,
                                                 date: Date(timeIntervalSince1970: TimeInterval(entry.modified))))
                default:
                    break
                }
            }
        }
        return result
    }

    /// A conversation with its biggest attachments, or nil when none are left.
    private func conversation(id: String, name: String, app: ChatApp, attachments: [ChatAttachment]) -> ChatConversation? {
        guard !attachments.isEmpty else { return nil }
        let biggest = attachments.sorted(by: Self.biggestAttachmentFirst).prefix(perConversationLimit)
        return ChatConversation(id: id, name: name, app: app, attachments: Array(biggest))
    }

    private static func biggestFirst(_ a: ChatConversation, _ b: ChatConversation) -> Bool {
        a.totalBytes != b.totalBytes ? a.totalBytes > b.totalBytes : a.name < b.name
    }

    private static func biggestAttachmentFirst(_ a: ChatAttachment, _ b: ChatAttachment) -> Bool {
        a.bytes != b.bytes ? a.bytes > b.bytes : a.path < b.path
    }

    /// Messages stores dates as seconds since 2001 on older macOS, and as nanoseconds on newer.
    static func messageDate(_ raw: Int64) -> Date {
        let seconds = raw > 1_000_000_000_000 ? Double(raw) / 1_000_000_000 : Double(raw)
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    /// A chat's name: its display name, else its identifier (a phone number, email or chat ID), else the app's name.
    static func chatName(displayName: String?, identifier: String?) -> String {
        for candidate in [displayName, identifier] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return ChatApp.messages.name
    }

    private static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL, let bytes = sqlite3_column_text(stmt, column) else {
            return nil
        }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, column))),
                      as: UTF8.self)
    }
}
