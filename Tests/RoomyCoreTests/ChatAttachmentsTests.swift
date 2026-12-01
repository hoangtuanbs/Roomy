import SQLite3
import XCTest
@testable import RoomyCore

/// Builds a fake home folder with Messages, WhatsApp and Telegram storage, and checks what ChatAttachmentsFinder
/// reports. Files are written at real sizes so their on-disk size is what the finder measures.
final class ChatAttachmentsTests: XCTestCase {
    private let fm = FileManager.default
    private var base = ""
    private var home = ""

    /// Comfortably above the 1 MB default threshold, even after rounding to disk blocks.
    private let big = 1_200_000
    private let small = 100

    override func setUpWithError() throws {
        base = DiskScanner.standardize(fm.temporaryDirectory.appendingPathComponent("RoomyChat-\(UUID().uuidString)").path)
        home = base + "/home"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Restore any folder a test locked, so the temporary folder can be removed.
        for folder in [home + "/Library/Messages", home + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media"] {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        }
        try? fm.removeItem(atPath: base)
    }

    // MARK: Helpers

    @discardableResult
    private func file(_ relative: String, bytes: Int) throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func finder(perConversationLimit: Int = 500) -> ChatAttachmentsFinder {
        ChatAttachmentsFinder(homePath: home, perConversationLimit: perConversationLimit)
    }

    private func conversations(_ app: ChatApp, _ finder: ChatAttachmentsFinder? = nil) -> [ChatConversation]? {
        guard case .found(let list) = (finder ?? self.finder()).find(app) else { return nil }
        return list
    }

    /// Runs SQL against the database at `path`, creating it if needed.
    private func sql(_ statements: [String], at path: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            throw NSError(domain: "Test", code: 1)
        }
        defer { sqlite3_close(db) }
        for statement in statements {
            guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: statement])
            }
        }
    }

    /// The chat.db the query reads, with two chats: a named family chat and a chat known by its phone number.
    /// Attachments: two big ones in the family chat, one big one in the other, a small one, and one whose file is gone.
    private func makeMessagesDatabase() throws -> (bigger: String, family: String, other: String) {
        let bigger = try file("Library/Messages/Attachments/0a/11/IMG_1.heic", bytes: big * 3)
        let family = try file("Library/Messages/Attachments/0b/22/clip.mov", bytes: big)
        let other = try file("Library/Messages/Attachments/0c/33/photo.jpg", bytes: big * 2)
        try file("Library/Messages/Attachments/0d/44/tiny.png", bytes: small)
        let db = home + "/Library/Messages/chat.db"
        try sql([
            "CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, display_name TEXT, chat_identifier TEXT)",
            "CREATE TABLE message (ROWID INTEGER PRIMARY KEY, date INTEGER)",
            "CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename TEXT, total_bytes INTEGER)",
            "CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER)",
            "CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER)",
            "INSERT INTO chat VALUES (1, 'Family', 'chat100000001')",
            "INSERT INTO chat VALUES (2, '', '+15550100')",
            // Nanoseconds since 2001, as newer macOS stores them.
            "INSERT INTO message VALUES (10, 700000000000000000)",
            "INSERT INTO message VALUES (11, 710000000000000000)",
            "INSERT INTO message VALUES (12, 720000000000000000)",
            "INSERT INTO message VALUES (13, 730000000000000000)",
            "INSERT INTO chat_message_join VALUES (1, 10)",
            "INSERT INTO chat_message_join VALUES (1, 11)",
            "INSERT INTO chat_message_join VALUES (2, 12)",
            "INSERT INTO chat_message_join VALUES (2, 13)",
            "INSERT INTO attachment VALUES (1, '~/Library/Messages/Attachments/0a/11/IMG_1.heic', \(big * 3))",
            "INSERT INTO attachment VALUES (2, '~/Library/Messages/Attachments/0b/22/clip.mov', \(big))",
            "INSERT INTO attachment VALUES (3, '~/Library/Messages/Attachments/0c/33/photo.jpg', \(big * 2))",
            "INSERT INTO attachment VALUES (4, '~/Library/Messages/Attachments/0d/44/tiny.png', \(small))",
            "INSERT INTO attachment VALUES (5, '~/Library/Messages/Attachments/0e/55/gone.jpg', 500000000)",
            "INSERT INTO message_attachment_join VALUES (10, 2)",
            "INSERT INTO message_attachment_join VALUES (11, 1)",
            "INSERT INTO message_attachment_join VALUES (12, 3)",
            "INSERT INTO message_attachment_join VALUES (13, 4)",
            "INSERT INTO message_attachment_join VALUES (13, 5)",
        ], at: db)
        return (bigger, family, other)
    }

    // MARK: Messages: grouping by conversation

    func testMessagesAttachmentsAreGroupedByChatAndSortedBiggestFirst() throws {
        let files = try makeMessagesDatabase()
        guard let groups = conversations(.messages) else { return XCTFail("Messages should be found") }

        XCTAssertEqual(groups.map(\.name), ["Family", "+15550100"], "Biggest conversation first")
        XCTAssertEqual(groups.map(\.app), [.messages, .messages])

        let family = groups[0]
        XCTAssertEqual(family.attachments.map(\.path), [files.bigger, files.family], "Biggest attachment first")
        XCTAssertEqual(family.totalBytes, family.attachments.reduce(0) { $0 + $1.bytes })
        XCTAssertGreaterThan(family.attachments[0].bytes, family.attachments[1].bytes)

        XCTAssertEqual(groups[1].attachments.map(\.path), [files.other])
    }

    func testAttachmentsSmallerThanTheThresholdAndMissingFilesAreLeftOut() throws {
        _ = try makeMessagesDatabase()
        let names = conversations(.messages)?.flatMap(\.attachments).map(\.name) ?? []
        XCTAssertFalse(names.contains("tiny.png"), "Small attachments are skipped")
        XCTAssertFalse(names.contains("gone.jpg"), "An attachment whose file is missing is skipped")
    }

    func testTheThresholdCanBeChanged() throws {
        _ = try makeMessagesDatabase()
        let everything = ChatAttachmentsFinder(homePath: home, minimumBytes: 1)
        let names = conversations(.messages, everything)?.flatMap(\.attachments).map(\.name) ?? []
        XCTAssertTrue(names.contains("tiny.png"))
    }

    func testMessageDatesReadNanosecondsAndSeconds() {
        XCTAssertEqual(ChatAttachmentsFinder.messageDate(1_000_000_000_000_000_000),
                       Date(timeIntervalSinceReferenceDate: 1_000_000_000))
        XCTAssertEqual(ChatAttachmentsFinder.messageDate(12_345), Date(timeIntervalSinceReferenceDate: 12_345))
    }

    func testPerConversationLimitKeepsTheBiggest() throws {
        _ = try makeMessagesDatabase()
        let groups = conversations(.messages, finder(perConversationLimit: 1))
        XCTAssertEqual(groups?.first?.attachments.map(\.name), ["IMG_1.heic"])
    }

    /// The Messages tables the finder reads, empty.
    private static let messagesSchema = [
        "CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, display_name TEXT, chat_identifier TEXT)",
        "CREATE TABLE message (ROWID INTEGER PRIMARY KEY, date INTEGER)",
        "CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename TEXT, total_bytes INTEGER)",
        "CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER)",
        "CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER)",
    ]

    /// Only attachments that are plain files inside this home folder's Messages attachments are listed. Paths that
    /// point elsewhere, climb out with `..`, or have no file name are left out, even when the file exists.
    func testPathsOutsideThisHomeFolderAreIgnored() throws {
        let outside = base + "/elsewhere/big.jpg"
        try fm.createDirectory(atPath: (outside as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 7, count: big).write(to: URL(fileURLWithPath: outside))
        let inside = try file("Library/Messages/Attachments/ab/12/ok.mov", bytes: big)
        try sql(Self.messagesSchema + [
            "INSERT INTO chat VALUES (1, 'Family', 'chat1')",
            "INSERT INTO message VALUES (10, 700000000000000000)",
            "INSERT INTO chat_message_join VALUES (1, 10)",
            "INSERT INTO attachment VALUES (1, '\(outside)', \(big))",
            "INSERT INTO attachment VALUES (2, '/Users/someone-else/Library/Messages/Attachments/x.jpg', \(big))",
            "INSERT INTO attachment VALUES (3, '~/Library/Messages/Attachments/../../elsewhere/big.jpg', \(big))",
            "INSERT INTO attachment VALUES (4, '~/Library/Messages/Attachments/ab/12/ok.mov', \(big))",
            "INSERT INTO attachment VALUES (5, NULL, \(big))",
            "INSERT INTO message_attachment_join VALUES (10, 1)",
            "INSERT INTO message_attachment_join VALUES (10, 2)",
            "INSERT INTO message_attachment_join VALUES (10, 3)",
            "INSERT INTO message_attachment_join VALUES (10, 4)",
            "INSERT INTO message_attachment_join VALUES (10, 5)",
        ], at: home + "/Library/Messages/chat.db")
        let paths = conversations(.messages)?.flatMap(\.attachments).map(\.path)
        XCTAssertEqual(paths, [inside])
    }

    /// An attachment in two chats is counted once, in the real chat with the lowest ID, whatever order the rows come in.
    func testAnAttachmentInTwoChatsIsCountedOnceInTheFirstChat() throws {
        let shared = try file("Library/Messages/Attachments/ab/12/shared.mov", bytes: big)
        try sql(Self.messagesSchema + [
            "INSERT INTO chat VALUES (1, 'First', 'chat-a')",
            "INSERT INTO chat VALUES (2, 'Second', 'chat-b')",
            "INSERT INTO message VALUES (10, 700000000000000000)",
            "INSERT INTO message VALUES (11, 700000000000000000)",
            "INSERT INTO chat_message_join VALUES (2, 10)",
            "INSERT INTO chat_message_join VALUES (1, 11)",
            "INSERT INTO attachment VALUES (1, '~/Library/Messages/Attachments/ab/12/shared.mov', \(big))",
            "INSERT INTO message_attachment_join VALUES (10, 1)",
            "INSERT INTO message_attachment_join VALUES (11, 1)",
        ], at: home + "/Library/Messages/chat.db")
        let groups = conversations(.messages) ?? []
        XCTAssertEqual(groups.map(\.name), ["First"])
        XCTAssertEqual(groups.first?.attachments.map(\.path), [shared])
    }

    /// Messages keeps its newest rows in the write-ahead log until it checkpoints. Those rows must still be found while
    /// Messages has the database open, which a read that ignores the log would miss.
    func testRowsStillInTheWriteAheadLogAreFound() throws {
        let path = home + "/Library/Messages/chat.db"
        let first = try file("Library/Messages/Attachments/ab/12/first.mov", bytes: big)
        var writer: OpaquePointer?
        guard sqlite3_open_v2(path, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db = writer else {
            return XCTFail("The writer should open")
        }
        defer { sqlite3_close(db) }
        try exec(db, ["PRAGMA journal_mode=WAL", "PRAGMA wal_autocheckpoint=0"] + Self.messagesSchema + [
            "INSERT INTO chat VALUES (1, 'Family', 'chat1')",
            "INSERT INTO message VALUES (10, 700000000000000000)",
            "INSERT INTO chat_message_join VALUES (1, 10)",
            "INSERT INTO attachment VALUES (1, '~/Library/Messages/Attachments/ab/12/first.mov', \(big))",
            "INSERT INTO message_attachment_join VALUES (10, 1)",
        ])
        let second = try file("Library/Messages/Attachments/cd/34/second.mov", bytes: big)
        try exec(db, [
            "INSERT INTO message VALUES (11, 710000000000000000)",
            "INSERT INTO chat_message_join VALUES (1, 11)",
            "INSERT INTO attachment VALUES (2, '~/Library/Messages/Attachments/cd/34/second.mov', \(big))",
            "INSERT INTO message_attachment_join VALUES (11, 2)",
        ])
        XCTAssertTrue(fm.fileExists(atPath: path + "-wal"), "The rows should still be in the log")
        let paths = Set(conversations(.messages)?.flatMap(\.attachments).map(\.path) ?? [])
        XCTAssertEqual(paths, [first, second])
    }

    /// Runs SQL on an open connection.
    private func exec(_ db: OpaquePointer, _ statements: [String]) throws {
        for statement in statements {
            guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: statement])
            }
        }
    }

    // MARK: Messages: fallbacks

    func testWithoutADatabaseTheFolderIsListedAsOneGroup() throws {
        try file("Library/Messages/Attachments/0a/11/IMG_1.heic", bytes: big)
        try file("Library/Messages/Attachments/0b/22/tiny.png", bytes: small)
        let groups = conversations(.messages)
        XCTAssertEqual(groups?.count, 1)
        XCTAssertEqual(groups?.first?.name, "Messages")
        XCTAssertEqual(groups?.first?.attachments.map(\.name), ["IMG_1.heic"])
    }

    func testADatabaseWithAnotherLayoutFallsBackToTheFolder() throws {
        try file("Library/Messages/Attachments/0a/11/IMG_1.heic", bytes: big)
        try sql(["CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename TEXT)"],
                at: home + "/Library/Messages/chat.db")
        let groups = conversations(.messages)
        XCTAssertEqual(groups?.map(\.name), ["Messages"], "A schema this does not read falls back to the folder")
        XCTAssertEqual(groups?.first?.attachments.count, 1)
    }

    func testAnUnreadableDatabaseFallsBackToTheFolder() throws {
        try file("Library/Messages/Attachments/0a/11/IMG_1.heic", bytes: big)
        try Data(String(repeating: "not a database ", count: 300).utf8)
            .write(to: URL(fileURLWithPath: home + "/Library/Messages/chat.db"))
        let groups = conversations(.messages)
        XCTAssertEqual(groups?.map(\.name), ["Messages"], "Garbage in chat.db is not a database and is not used")
    }

    // MARK: WhatsApp

    func testWhatsAppChatsAreNamedFromTheirIDs() throws {
        let relative = "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media"
        try file(relative + "/15550100@s.whatsapp.net/Image/a.jpg", bytes: big * 2)
        try file(relative + "/15550100@s.whatsapp.net/Video/tiny.mp4", bytes: small)
        try file(relative + "/120363000000@g.us/Video/b.mp4", bytes: big)
        let groups = conversations(.whatsApp)
        XCTAssertEqual(groups?.map(\.name), ["Chat 15550100", "Group 120363000000"], "Biggest first")
        XCTAssertEqual(groups?.map(\.attachments.count), [1, 1], "Small files are skipped")
        XCTAssertEqual(groups?.map(\.app), [.whatsApp, .whatsApp])
    }

    func testWhatsAppNamesStripTheirSuffixes() {
        XCTAssertEqual(ChatAttachmentsFinder.whatsAppName(folder: "15550100@s.whatsapp.net"), "Chat 15550100")
        XCTAssertEqual(ChatAttachmentsFinder.whatsAppName(folder: "1-2@g.us"), "Group 1-2")
        XCTAssertEqual(ChatAttachmentsFinder.whatsAppName(folder: "plain"), "Chat plain")
    }

    // MARK: Telegram

    func testTelegramMediaIsOneCacheGroup() throws {
        let stable = "Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable"
        try file(stable + "/account-1234567/postbox/media/abcdef", bytes: big)
        try file(stable + "/account-1234567/postbox/media/fedcba", bytes: small)
        let groups = conversations(.telegram)
        XCTAssertEqual(groups?.map(\.name), ["Telegram media cache"])
        XCTAssertEqual(groups?.first?.attachments.map(\.name), ["abcdef"])
        XCTAssertEqual(groups?.first?.app, .telegram)
    }

    // MARK: States

    func testAppsWithoutStorageAreNotInstalled() {
        for app in ChatApp.allCases {
            XCTAssertEqual(finder().find(app), .notInstalled, app.name)
        }
    }

    func testAnInstalledAppWithNothingBigIsFoundAndEmpty() throws {
        try file("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable/account-1/postbox/media/x", bytes: small)
        XCTAssertEqual(finder().find(.telegram), .found([]))
    }

    func testAFolderThatCannotBeReadIsNoAccess() throws {
        try file("Library/Messages/Attachments/0a/11/IMG_1.heic", bytes: big)
        let messages = home + "/Library/Messages"
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: messages)
        XCTAssertEqual(finder().find(.messages), .noAccess)
    }

    func testWhatsAppMediaThatCannotBeReadIsNoAccess() throws {
        let media = home + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media"
        try fm.createDirectory(atPath: media, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: media)
        XCTAssertEqual(finder().find(.whatsApp), .noAccess)
    }

    func testFindAllKeepsTheAppOrder() throws {
        try file("Library/Messages/Attachments/0a/11/IMG_1.heic", bytes: big)
        let results = finder().findAll()
        XCTAssertEqual(results.map(\.app), ChatApp.allCases)
        XCTAssertEqual(results.first?.state.conversationCount, 1)
    }

    func testNothingIsPreselected() {
        XCTAssertFalse(ChatAttachmentsFinder.isPreselected)
    }
}

private extension ChatAppState {
    var conversationCount: Int? {
        if case .found(let list) = self { return list.count }
        return nil
    }
}
