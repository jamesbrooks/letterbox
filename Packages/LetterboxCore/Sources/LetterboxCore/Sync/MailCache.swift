import Foundation
import GRDB

public struct CachedMessage: Codable, Sendable, Equatable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "message"

    public var accountID: String
    public var messageID: String
    public var threadID: String
    public var labelIDs: [String]
    public var date: Date
    public var from: EmailAddress?
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var subject: String
    public var snippet: String
    public var fromName: String
    public var fromAddress: String
    public var rfcMessageID: String?
    /// The message is `multipart/mixed`, which is how Gmail's metadata shows real attachments.
    public var hasAttachment = false
    public var listUnsubscribe: String?
    public var listUnsubscribePost: String?
    public var listID: String?
    /// A one-time code found in the subject, snippet or body, without spaces.
    public var code: String?
    /// The one sign-in link found in the body.
    public var signInLink: String?
    /// The lens item this message is about, such as `bitbucket:team/repo#482`.
    public var lensKey: String?
    public var lensEvent: LensEvent?
    /// The calendar invite in the body, once the body has been fetched.
    public var invite: Invite?

    public var id: String { "\(accountID)/\(messageID)" }
    /// Mail with a code or sign-in link, which nothing should archive automatically.
    public var hasCode: Bool { code != nil || signInLink != nil }
    public var unsubscribe: ListUnsubscribe? { ListUnsubscribe(header: listUnsubscribe, post: listUnsubscribePost) }
    /// The list this message belongs to for unsubscribing: its `List-Id`, else its sender.
    public var listKey: String { ListUnsubscribe.key(listID: listID, fromAddress: fromAddress) }
    public var isUnread: Bool { labelIDs.contains("UNREAD") }
    public func has(_ label: String) -> Bool { labelIDs.contains(label) }

    public init(accountID: String, message: GmailMessage) {
        let headers = message.payload
        let from = EmailAddress.parseList(headers?.header("From")).first
        self.accountID = accountID
        messageID = message.id
        threadID = message.threadId
        labelIDs = message.labelIds ?? []
        date = message.date
        self.from = from
        to = EmailAddress.parseList(headers?.header("To"))
        cc = EmailAddress.parseList(headers?.header("Cc"))
        subject = headers?.header("Subject") ?? ""
        snippet = Self.unescape(message.snippet ?? "")
        fromName = from?.displayName ?? ""
        fromAddress = from?.address ?? ""
        rfcMessageID = headers?.header("Message-ID")
        let type = headers?.mimeType ?? headers?.header("Content-Type") ?? ""
        hasAttachment = type.lowercased().hasPrefix("multipart/mixed")
        listUnsubscribe = headers?.header("List-Unsubscribe")
        listUnsubscribePost = headers?.header("List-Unsubscribe-Post")
        listID = headers?.header("List-Id")
        if !labelIDs.contains("SENT") && !labelIDs.contains("DRAFT") {
            code = CodeDetector.code(in: subject) ?? CodeDetector.code(in: snippet)
        }
        lensEvent = Lenses.event(for: self)
        lensKey = lensEvent?.key
    }

    /// Decoded by hand, since the whole cache is re-read on every change and Codable decoding is slow.
    public init(row: Row) throws {
        accountID = row["accountID"]
        messageID = row["messageID"]
        threadID = row["threadID"]
        labelIDs = try Self.json(row["labelIDs"]) ?? []
        date = row["date"]
        from = try Self.json(row["from"])
        to = try Self.json(row["to"]) ?? []
        cc = try Self.json(row["cc"]) ?? []
        subject = row["subject"]
        snippet = row["snippet"]
        fromName = row["fromName"]
        fromAddress = row["fromAddress"]
        rfcMessageID = row["rfcMessageID"]
        hasAttachment = row["hasAttachment"] ?? false
        listUnsubscribe = row["listUnsubscribe"]
        listUnsubscribePost = row["listUnsubscribePost"]
        listID = row["listID"]
        code = row["code"]
        signInLink = row["signInLink"]
        lensKey = row["lensKey"]
        lensEvent = lensKey == nil ? nil : try Self.json(row["lensEvent"])
        invite = try Self.json(row["invite"])
    }

    /// Reads JSON columns with dates as GRDB writes them (milliseconds since 1970) or as the lens migrations did (seconds since 2001).
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(Double.self)
            return value > 1e11 ? Date(timeIntervalSince1970: value / 1000) : Date(timeIntervalSinceReferenceDate: value)
        }
        return decoder
    }()

    private static func json<T: Decodable>(_ text: String?) throws -> T? {
        guard let text else { return nil }
        return try decoder.decode(T.self, from: Data(text.utf8))
    }

    static func unescape(_ snippet: String) -> String {
        guard snippet.contains("&") else { return snippet }
        return snippet
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

public struct CachedBody: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "body"

    public var accountID: String
    public var messageID: String
    public var html: String?
    public var text: String?
    public var attachments: [AttachmentInfo]
    public var inlineImages: [String: String]
    public var size: Int
    public var lastAccess: Date
    /// Body text for the search index; HTML stripped.
    public var plainText: String?

    public init(accountID: String, messageID: String, html: String?, text: String?, attachments: [AttachmentInfo], inlineImages: [String: String], lastAccess: Date) {
        self.accountID = accountID
        self.messageID = messageID
        self.html = html
        self.text = text
        self.attachments = attachments
        self.inlineImages = inlineImages
        size = (html?.utf8.count ?? 0) + (text?.utf8.count ?? 0) + inlineImages.values.reduce(0) { $0 + $1.utf8.count }
        self.lastAccess = lastAccess
        plainText = SearchText.plain(html: html, text: text)
    }
}

struct LabelRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "label"
    var accountID: String
    var labelID: String
    var name: String
    var type: String?
    var visibility: String?
    var threadsUnread: Int?
    var threadsTotal: Int?
}

/// Gmail's conversation counts for one label.
public struct LabelCount: Equatable, Sendable {
    public var unread: Int
    public var total: Int
}

struct ThreadRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "thread"
    var accountID: String
    var threadID: String
    var historyID: String?
}

struct SyncStateRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "syncState"
    var accountID: String
    var historyID: String?
    var lastSync: Date?
    var windowComplete = false
    var inboxUnread: Int?
    var watchTopic: String?
    var watchExpiration: Date?
    var watchRenewedAt: Date?
}

/// When an account's Gmail watch was last renewed, for which topic, and when it lapses.
public struct WatchState: Equatable, Sendable {
    public var topic: String
    public var renewedAt: Date
    public var expiration: Date

    public init(topic: String, renewedAt: Date, expiration: Date) {
        self.topic = topic
        self.renewedAt = renewedAt
        self.expiration = expiration
    }
}

public final class MailCache: Sendable {
    public let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    public static func inMemory() throws -> MailCache {
        try MailCache(writer: DatabaseQueue())
    }

    public static func onDisk(at url: URL) throws -> MailCache {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        return try MailCache(writer: DatabasePool(path: url.path, configuration: configuration))
    }

    public static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "Letterbox/cache.sqlite")
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "syncState") { t in
                t.primaryKey("accountID", .text)
                t.column("historyID", .text)
                t.column("lastSync", .datetime)
            }
            try db.create(table: "label") { t in
                t.column("accountID", .text).notNull()
                t.column("labelID", .text).notNull()
                t.column("name", .text).notNull()
                t.column("type", .text)
                t.column("visibility", .text)
                t.primaryKey(["accountID", "labelID"])
            }
            try db.create(table: "thread") { t in
                t.column("accountID", .text).notNull()
                t.column("threadID", .text).notNull()
                t.column("historyID", .text)
                t.primaryKey(["accountID", "threadID"])
            }
            try db.create(table: "message") { t in
                t.column("accountID", .text).notNull()
                t.column("messageID", .text).notNull()
                t.column("threadID", .text).notNull()
                t.column("labelIDs", .jsonText).notNull()
                t.column("date", .datetime).notNull()
                t.column("from", .jsonText)
                t.column("to", .jsonText).notNull()
                t.column("cc", .jsonText).notNull()
                t.column("subject", .text).notNull()
                t.column("snippet", .text).notNull()
                t.column("fromName", .text).notNull()
                t.column("fromAddress", .text).notNull()
                t.column("rfcMessageID", .text)
                t.primaryKey(["accountID", "messageID"])
            }
            try db.create(index: "message_thread", on: "message", columns: ["accountID", "threadID"])
            try db.create(virtualTable: "message_fts", using: FTS5()) { t in
                t.synchronize(withTable: "message")
                t.tokenizer = .unicode61()
                t.column("subject")
                t.column("fromName")
                t.column("fromAddress")
                t.column("snippet")
            }
            try db.create(table: "body") { t in
                t.column("accountID", .text).notNull()
                t.column("messageID", .text).notNull()
                t.column("html", .text)
                t.column("text", .text)
                t.column("attachments", .jsonText).notNull()
                t.column("inlineImages", .jsonText).notNull()
                t.column("size", .integer).notNull()
                t.column("lastAccess", .datetime).notNull().indexed()
                t.primaryKey(["accountID", "messageID"])
            }
            try db.create(table: "imageAllowance") { t in
                t.primaryKey("key", .text)
            }
        }
        migrator.registerMigration("v2-sync-progress") { db in
            try db.alter(table: "syncState") { t in t.add(column: "windowComplete", .boolean).notNull().defaults(to: false) }
        }
        migrator.registerMigration("v3-actions") { db in
            try db.create(table: "pendingAction") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("accountID", .text).notNull()
                t.column("operation", .text).notNull()
                t.column("threadIDs", .jsonText).notNull()
                t.column("messageIDs", .jsonText).notNull()
                t.column("addLabels", .jsonText).notNull()
                t.column("removeLabels", .jsonText).notNull()
                t.column("changes", .jsonText).notNull()
                t.column("name", .text).notNull()
                t.column("attempts", .integer).notNull()
                t.column("notBefore", .datetime).notNull()
                t.column("sentAt", .datetime)
            }
            try db.alter(table: "syncState") { t in t.add(column: "inboxUnread", .integer) }
        }
        migrator.registerMigration("v4-watch") { db in
            try db.alter(table: "syncState") { t in
                t.add(column: "watchTopic", .text)
                t.add(column: "watchExpiration", .datetime)
                t.add(column: "watchRenewedAt", .datetime)
            }
        }
        migrator.registerMigration("v5-outbox") { db in
            try createOutbox(db)
        }
        migrator.registerMigration("v6-contacts") { db in
            try createContacts(db)
        }
        migrator.registerMigration("v7-search") { db in
            try createSearchIndex(db)
        }
        migrator.registerMigration("v8-label-unread") { db in
            try db.alter(table: "label") { t in t.add(column: "threadsUnread", .integer) }
        }
        migrator.registerMigration("v9-label-total") { db in
            try db.alter(table: "label") { t in t.add(column: "threadsTotal", .integer) }
        }
        migrator.registerMigration("v10-lists-and-codes") { db in
            try db.alter(table: "message") { t in
                t.add(column: "listUnsubscribe", .text)
                t.add(column: "listUnsubscribePost", .text)
                t.add(column: "listID", .text)
                t.add(column: "code", .text)
                t.add(column: "signInLink", .text)
            }
            try db.create(table: "unsubscribed") { t in
                t.primaryKey("listKey", .text)
                t.column("date", .datetime).notNull()
                t.column("method", .text).notNull()
            }
            let rows = try Row.fetchAll(db, sql: "SELECT rowid, subject, snippet FROM message WHERE labelIDs NOT LIKE '%\"SENT\"%' AND labelIDs NOT LIKE '%\"DRAFT\"%'")
            for row in rows {
                guard let code = CodeDetector.code(in: row["subject"]) ?? CodeDetector.code(in: row["snippet"]) else { continue }
                try db.execute(sql: "UPDATE message SET code = ? WHERE rowid = ?", arguments: [code, row["rowid"] as Int64])
            }
        }
        migrator.registerMigration("v11-recheck-codes") { db in
            let rows = try Row.fetchAll(db, sql: "SELECT rowid, subject, snippet FROM message WHERE code IS NOT NULL")
            for row in rows {
                let code = CodeDetector.code(in: row["subject"]) ?? CodeDetector.code(in: row["snippet"])
                try db.execute(sql: "UPDATE message SET code = ? WHERE rowid = ?", arguments: [code, row["rowid"] as Int64])
            }
        }
        migrator.registerMigration("v12-lenses") { db in
            try createLenses(db)
        }
        // One window refresh so caches with labels gone stale before the kept-thread refetch catch up.
        migrator.registerMigration("v13-refresh-stale-labels") { db in
            try db.execute(sql: "UPDATE syncState SET historyID = NULL")
        }
        migrator.registerMigration("v14-lens-live") { db in
            try addLensLive(db)
        }
        migrator.registerMigration("v15-builds-and-jira") { db in
            try addBuildsAndJira(db)
        }
        migrator.registerMigration("v16-orders-and-invites") { db in
            try addOrdersAndInvites(db)
        }
        migrator.registerMigration("v17-tasks-lens") { db in
            try addTasks(db)
        }
        migrator.registerMigration("v18-ai") { db in
            try createAI(db)
        }
        return migrator
    }

    // MARK: Sync state

    public func historyID(for accountID: String) throws -> String? {
        try writer.read { db in try SyncStateRecord.fetchOne(db, key: accountID)?.historyID }
    }

    public func setHistoryID(_ historyID: String, for accountID: String, at date: Date = .now) throws {
        try writer.write { db in
            var record = try SyncStateRecord.fetchOne(db, key: accountID) ?? SyncStateRecord(accountID: accountID)
            record.historyID = historyID
            record.lastSync = date
            try record.save(db)
        }
    }

    /// Whether the first fill of the recent window has finished; history sync can run before it does.
    public func isWindowComplete(for accountID: String) throws -> Bool {
        try writer.read { db in try SyncStateRecord.fetchOne(db, key: accountID)?.windowComplete ?? false }
    }

    public func setWindowComplete(for accountID: String) throws {
        try writer.write { db in
            var record = try SyncStateRecord.fetchOne(db, key: accountID) ?? SyncStateRecord(accountID: accountID)
            record.windowComplete = true
            try record.save(db)
        }
    }

    public func watchState(for accountID: String) throws -> WatchState? {
        try writer.read { db in
            guard let record = try SyncStateRecord.fetchOne(db, key: accountID), let topic = record.watchTopic,
                  let renewedAt = record.watchRenewedAt, let expiration = record.watchExpiration else { return nil }
            return WatchState(topic: topic, renewedAt: renewedAt, expiration: expiration)
        }
    }

    public func setWatchState(_ state: WatchState, for accountID: String) throws {
        try writer.write { db in
            var record = try SyncStateRecord.fetchOne(db, key: accountID) ?? SyncStateRecord(accountID: accountID)
            record.watchTopic = state.topic
            record.watchRenewedAt = state.renewedAt
            record.watchExpiration = state.expiration
            try record.save(db)
        }
    }

    // MARK: Labels

    /// Replaces an account's labels, keeping the unread counts of those that stay.
    public func replaceLabels(_ labels: [GmailLabel], for accountID: String) throws {
        try writer.write { db in
            let old = try LabelRecord.filter(Column("accountID") == accountID).fetchAll(db)
            let counts = Dictionary(old.map { ($0.labelID, ($0.threadsUnread, $0.threadsTotal)) }, uniquingKeysWith: { a, _ in a })
            try LabelRecord.filter(Column("accountID") == accountID).deleteAll(db)
            for label in labels {
                try LabelRecord(accountID: accountID, labelID: label.id, name: label.name, type: label.type, visibility: label.labelListVisibility, threadsUnread: counts[label.id]?.0, threadsTotal: counts[label.id]?.1).insert(db)
            }
        }
    }

    /// Stores Gmail's conversation counts for one label.
    public func setLabelCount(_ count: LabelCount, labelID: String, for accountID: String) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE label SET threadsUnread = ?, threadsTotal = ? WHERE accountID = ? AND labelID = ?", arguments: [count.unread, count.total, accountID, labelID])
        }
    }

    /// Conversation counts per user label, by account then label id.
    static func labelCounts(_ db: Database, accountIDs: [String]) throws -> [String: [String: LabelCount]] {
        var result: [String: [String: LabelCount]] = [:]
        for record in try LabelRecord.filter(accountIDs.contains(Column("accountID")) && Column("threadsUnread") != nil).fetchAll(db) {
            result[record.accountID, default: [:]][record.labelID] = LabelCount(unread: record.threadsUnread ?? 0, total: record.threadsTotal ?? 0)
        }
        return result
    }

    public func labels(for accountID: String) throws -> [GmailLabel] {
        try writer.read { db in try Self.labels(db, accountID: accountID) }
    }

    static func labels(_ db: Database, accountID: String) throws -> [GmailLabel] {
        try LabelRecord.filter(Column("accountID") == accountID).fetchAll(db).map {
            GmailLabel(id: $0.labelID, name: $0.name, type: $0.type, labelListVisibility: $0.visibility)
        }
    }

    // MARK: Threads and messages

    public func threadHistoryIDs(for accountID: String) throws -> [String: String] {
        try writer.read { db in
            let rows = try ThreadRecord.filter(Column("accountID") == accountID).fetchAll(db)
            return Dictionary(rows.compactMap { row in row.historyID.map { (row.threadID, $0) } }, uniquingKeysWith: { a, _ in a })
        }
    }

    public func threadMessageCounts(for accountID: String) throws -> [String: Int] {
        try writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT threadID, COUNT(*) AS n FROM message WHERE accountID = ? GROUP BY threadID", arguments: [accountID])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["threadID"] as String, $0["n"] as Int) })
        }
    }

    /// Cached threads `deleteThreads(notIn:)` keeps whatever the window holds: ones with queued actions or opened lately.
    public func keptThreadIDs(for accountID: String) throws -> Set<String> {
        try writer.read { db in
            let kept = try Self.pendingThreadIDs(db, accountID: accountID).union(try Self.recentlyOpenedThreadIDs(db, accountID: accountID, now: .now))
            guard !kept.isEmpty else { return [] }
            return Set(try String.fetchAll(db, CachedMessage.select(Column("threadID")).filter(Column("accountID") == accountID && kept.contains(Column("threadID")))))
        }
    }

    public func deleteThreads(notIn keep: Set<String>, for accountID: String) throws {
        try writer.write { db in
            let keep = keep.union(try Self.pendingThreadIDs(db, accountID: accountID)).union(try Self.recentlyOpenedThreadIDs(db, accountID: accountID, now: .now))
            try CachedMessage.filter(Column("accountID") == accountID && !keep.contains(Column("threadID"))).deleteAll(db)
            try ThreadRecord.filter(Column("accountID") == accountID && !keep.contains(Column("threadID"))).deleteAll(db)
        }
    }

    public func replaceThread(_ thread: GmailThread, for accountID: String) throws {
        try replaceThreads([thread], for: accountID)
    }

    public func replaceThreads(_ threads: [GmailThread], for accountID: String) throws {
        try writer.write { db in
            var keys = Set<String>()
            for thread in threads { keys.formUnion(try Self.replaceThread(thread, accountID: accountID, db: db)) }
            try Self.overlayPending(db, accountID: accountID)
            try Self.refreshLensItems(db, keys: keys)
        }
    }

    /// Several accounts' threads in one write, so a list built from them changes once.
    public func replaceThreads(byAccount: [String: [GmailThread]]) throws {
        guard byAccount.values.contains(where: { !$0.isEmpty }) else { return }
        try writer.write { db in
            var keys = Set<String>()
            for (accountID, threads) in byAccount where !threads.isEmpty {
                for thread in threads { keys.formUnion(try Self.replaceThread(thread, accountID: accountID, db: db)) }
                try Self.overlayPending(db, accountID: accountID)
            }
            try Self.refreshLensItems(db, keys: keys)
        }
    }

    public struct LabelChange: Sendable, Equatable {
        public var messageID: String
        public var adding: [String]
        public var removing: [String]

        public init(messageID: String, adding: [String] = [], removing: [String] = []) {
            self.messageID = messageID
            self.adding = adding
            self.removing = removing
        }
    }

    /// Label changes, deletes and refetched threads land in one write, so a replaced message (an updated draft) never briefly disappears.
    /// `threadHistory` moves each cached thread's history id up to the newest record that touched it, so a fetch read earlier can't overwrite these changes.
    public func applyHistory(labelChanges: [LabelChange] = [], deleting messageIDs: [String], replacing threads: [GmailThread], threadHistory: [String: String] = [:], for accountID: String) throws {
        guard !labelChanges.isEmpty || !messageIDs.isEmpty || !threads.isEmpty else { return }
        try writer.write { db in
            for change in labelChanges {
                try Self.updateLabels(db, messageID: change.messageID, accountID: accountID, adding: change.adding, removing: change.removing)
            }
            for (threadID, historyID) in threadHistory {
                guard var record = try ThreadRecord.fetchOne(db, key: ["accountID": accountID, "threadID": threadID]),
                      record.historyID != historyID, !Self.isOlder(historyID, than: record.historyID) else { continue }
                record.historyID = historyID
                try record.update(db)
            }
            guard !messageIDs.isEmpty || !threads.isEmpty else { return }
            try CachedMessage.filter(Column("accountID") == accountID && messageIDs.contains(Column("messageID"))).deleteAll(db)
            var keys = Set<String>()
            for thread in threads { keys.formUnion(try Self.replaceThread(thread, accountID: accountID, db: db)) }
            try Self.overlayPending(db, accountID: accountID)
            try Self.refreshLensItems(db, keys: keys)
        }
    }

    public func cachedMessageIDs(_ messageIDs: Set<String>, accountID: String) throws -> Set<String> {
        guard !messageIDs.isEmpty else { return [] }
        return try writer.read { db in
            Set(try String.fetchAll(db, CachedMessage.select(Column("messageID")).filter(Column("accountID") == accountID && messageIDs.contains(Column("messageID")))))
        }
    }

    /// Returns the lens items the thread's messages belong to.
    private static func replaceThread(_ thread: GmailThread, accountID: String, db: Database) throws -> Set<String> {
        if let cached = try ThreadRecord.fetchOne(db, key: ["accountID": accountID, "threadID": thread.id])?.historyID,
           isOlder(thread.historyId, than: cached) { return [] }
        let messages = thread.messages ?? []
        let ids = messages.map(\.id)
        try CachedMessage
            .filter(Column("accountID") == accountID && Column("threadID") == thread.id && !ids.contains(Column("messageID")))
            .deleteAll(db)
        if messages.isEmpty {
            try ThreadRecord.deleteOne(db, key: ["accountID": accountID, "threadID": thread.id])
            return []
        }
        let found = try CachedMessage.filter(Column("accountID") == accountID && Column("threadID") == thread.id
            && (Column("code") != nil || Column("signInLink") != nil || Column("invite") != nil || Column("lensKey").like("order:%") || Column("lensKey").like("asana:%"))).fetchAll(db)
        let earlier = Dictionary(found.map { ($0.messageID, $0) }, uniquingKeysWith: { a, _ in a })
        var keys = Set<String>()
        for message in messages {
            var cached = CachedMessage(accountID: accountID, message: message)
            if let kept = earlier[message.id] {
                cached.code = cached.code ?? kept.code
                cached.signInLink = cached.signInLink ?? kept.signInLink
                cached.invite = kept.invite
                if kept.lensEvent?.order?.fromBody == true, cached.lensEvent.map({ $0.lens == .orders }) ?? true {
                    cached.lensEvent = kept.lensEvent
                    cached.lensKey = kept.lensKey
                }
                if kept.lensEvent?.task?.fromBody == true, cached.lensEvent?.provider == .asana {
                    cached.lensEvent = kept.lensEvent
                    cached.lensKey = kept.lensKey
                }
            }
            if let event = cached.lensEvent, event.provider == .asana, let key = try adoptedTaskKey(db, event: event) {
                cached.lensKey = key
            }
            if let event = cached.lensEvent, event.lens == .orders, event.order?.number == nil, let key = try adoptedOrderKey(db, event: event) {
                cached.lensKey = key
            }
            try cached.save(db)
            if let key = cached.lensKey { keys.insert(key) }
        }
        try db.execute(sql: "INSERT INTO thread(accountID, threadID, historyID) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET historyID = excluded.historyID", arguments: [accountID, thread.id, thread.historyId])
        return keys
    }

    /// Whether Gmail history id `a` is older than `b`; a missing or non-numeric id never counts as older.
    static func isOlder(_ a: String?, than b: String?) -> Bool {
        guard let a = a.flatMap(UInt64.init), let b = b.flatMap(UInt64.init) else { return false }
        return a < b
    }

    public func deleteMessage(_ messageID: String, for accountID: String) throws {
        try writer.write { db in
            _ = try CachedMessage.deleteOne(db, key: ["accountID": accountID, "messageID": messageID])
        }
    }

    @discardableResult
    public func updateLabels(messageID: String, accountID: String, adding: [String], removing: [String]) throws -> Bool {
        try writer.write { db in try Self.updateLabels(db, messageID: messageID, accountID: accountID, adding: adding, removing: removing) }
    }

    /// Writes nothing when the labels end up as they were, so observers of `message` aren't woken.
    @discardableResult
    private static func updateLabels(_ db: Database, messageID: String, accountID: String, adding: [String], removing: [String]) throws -> Bool {
        guard var message = try CachedMessage.fetchOne(db, key: ["accountID": accountID, "messageID": messageID]) else { return false }
        var labels = message.labelIDs.filter { !removing.contains($0) }
        for label in adding where !labels.contains(label) { labels.append(label) }
        if labels != message.labelIDs {
            message.labelIDs = labels
            try message.update(db)
        }
        try overlayPending(db, accountID: accountID, messageIDs: [messageID])
        return true
    }

    public func messages(accountIDs: [String]? = nil) throws -> [CachedMessage] {
        try writer.read { db in try Self.messagesRequest(accountIDs).fetchAll(db) }
    }

    public func thread(_ threadID: String, accountID: String) throws -> [CachedMessage] {
        try writer.read { db in
            try CachedMessage.filter(Column("accountID") == accountID && Column("threadID") == threadID).order(Column("date")).fetchAll(db)
        }
    }

    public func messages(threadIDs: [String], accountID: String) throws -> [CachedMessage] {
        guard !threadIDs.isEmpty else { return [] }
        return try writer.read { db in
            try CachedMessage.filter(Column("accountID") == accountID && threadIDs.contains(Column("threadID"))).fetchAll(db)
        }
    }

    public func messages(_ messageIDs: [String], accountID: String) throws -> [CachedMessage] {
        try writer.read { db in
            try CachedMessage.filter(Column("accountID") == accountID && messageIDs.contains(Column("messageID"))).fetchAll(db)
        }
    }

    public func message(_ messageID: String, accountID: String) throws -> CachedMessage? {
        try writer.read { db in try CachedMessage.fetchOne(db, key: ["accountID": accountID, "messageID": messageID]) }
    }

    static func messagesRequest(_ accountIDs: [String]?) -> QueryInterfaceRequest<CachedMessage> {
        var request = CachedMessage.all()
        if let accountIDs { request = request.filter(accountIDs.contains(Column("accountID"))) }
        return request
    }

    public func observeMessages() -> AsyncValueObservation<[CachedMessage]> {
        ValueObservation.tracking { db in try CachedMessage.fetchAll(db) }.values(in: writer)
    }

    /// How long a thread opened in the reader stays cached after it leaves the window (archived, or an older search result).
    public static let openedThreadRetention: TimeInterval = 7 * 86400

    /// Records that the reader opened a thread, so pruning keeps it for a while even outside the window.
    public func markOpened(threadID: String, accountID: String, at date: Date = .now) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE thread SET openedAt = ? WHERE accountID = ? AND threadID = ?", arguments: [date, accountID, threadID])
        }
    }

    static func recentlyOpenedThreadIDs(_ db: Database, accountID: String, now: Date) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT threadID FROM thread WHERE accountID = ? AND openedAt > ?", arguments: [accountID, now.addingTimeInterval(-openedThreadRetention)]))
    }

    /// Keeps threads with a window label, newest first, until `limit` messages, plus threads opened in the last week; deletes the rest.
    /// Keeps the newest `limit` messages' worth of window threads, plus each pinned label's newest `perLabel` threads.
    public func prune(accountID: String, limit: Int, pinned: Set<String> = [], perLabel: Int = 50, now: Date = .now) throws {
        try writer.write { db in
            let messages = try CachedMessage.filter(Column("accountID") == accountID).fetchAll(db)
            let byThread = Dictionary(grouping: messages, by: \.threadID)
            let ranked = byThread
                .filter { _, messages in messages.contains { $0.labelIDs.contains(where: SyncEngine.windowLabels.contains) } }
                .map { (thread: $0.key, latest: $0.value.map(\.date).max()!, count: $0.value.count) }
                .sorted { $0.latest > $1.latest }
            var keep = try Self.pendingThreadIDs(db, accountID: accountID).union(try Self.recentlyOpenedThreadIDs(db, accountID: accountID, now: now))
            var total = 0
            for entry in ranked where total < limit {
                keep.insert(entry.thread)
                total += entry.count
            }
            for label in pinned {
                let newest = byThread.compactMap { thread, messages in
                    messages.contains { $0.labelIDs.contains(label) } ? (thread, messages.map(\.date).max()!) : nil
                }
                keep.formUnion(newest.sorted { $0.1 > $1.1 }.prefix(perLabel).map(\.0))
            }
            let drop = Set(byThread.keys).subtracting(keep)
            guard !drop.isEmpty else { return }
            try CachedMessage.filter(Column("accountID") == accountID && drop.contains(Column("threadID"))).deleteAll(db)
            try ThreadRecord.filter(Column("accountID") == accountID && drop.contains(Column("threadID"))).deleteAll(db)
        }
    }

    // MARK: Bodies

    public func body(messageID: String, accountID: String, touching date: Date = .now) throws -> CachedBody? {
        try writer.write { db in
            guard var body = try CachedBody.fetchOne(db, key: ["accountID": accountID, "messageID": messageID]) else { return nil }
            body.lastAccess = date
            try body.update(db)
            return body
        }
    }

    public func storeBody(_ body: CachedBody, limitBytes: Int) throws {
        try writer.write { db in
            try body.save(db)
            var total = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(size), 0) FROM body") ?? 0
            guard total > limitBytes else { return }
            let oldest = try CachedBody.order(Column("lastAccess")).fetchAll(db)
            for candidate in oldest where total > limitBytes {
                if candidate.accountID == body.accountID && candidate.messageID == body.messageID { continue }
                try candidate.delete(db)
                total -= candidate.size
            }
        }
    }

    public func bodyCacheSize() throws -> Int {
        try writer.read { db in try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(size), 0) FROM body") ?? 0 }
    }

    // MARK: Remote images

    public func isImageAllowed(_ key: String) throws -> Bool {
        try writer.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM imageAllowance WHERE key = ?", arguments: [key]) ?? false }
    }

    public func allowImages(_ key: String) throws {
        try writer.write { db in try db.execute(sql: "INSERT OR IGNORE INTO imageAllowance(key) VALUES (?)", arguments: [key]) }
    }
}
