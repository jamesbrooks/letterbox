import Foundation
import GRDB

public struct ThreadRef: Hashable, Sendable {
    public var accountID: String
    public var threadID: String

    public init(accountID: String, threadID: String) {
        self.accountID = accountID
        self.threadID = threadID
    }

    public var id: String { "\(accountID)/\(threadID)" }
}

extension MailCache {
    /// Replaces the M2 header index with one row per message covering headers, recipients and the cached body, kept in step by triggers.
    static func createSearchIndex(_ db: Database) throws {
        for suffix in ["ai", "ad", "au"] { try db.execute(sql: "DROP TRIGGER IF EXISTS __message_fts_\(suffix)") }
        try db.execute(sql: "DROP TABLE IF EXISTS message_fts")
        try db.alter(table: "message") { t in t.add(column: "hasAttachment", .boolean).notNull().defaults(to: false) }
        try db.alter(table: "body") { t in t.add(column: "plainText", .text) }
        try db.alter(table: "thread") { t in t.add(column: "openedAt", .datetime) }
        try db.execute(sql: """
            CREATE VIRTUAL TABLE message_search USING fts5(
                subject, sender, recipients, snippet, body,
                content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2'
            )
            """)
        let reindexForBody = { (row: String) in
            """
            DELETE FROM message_search WHERE rowid = (SELECT rowid FROM message WHERE accountID = \(row).accountID AND messageID = \(row).messageID);
            \(indexSQL(from: "message m WHERE m.accountID = \(row).accountID AND m.messageID = \(row).messageID", row: "m"));
            """
        }
        try db.execute(sql: """
            CREATE TRIGGER message_search_ai AFTER INSERT ON message BEGIN
                DELETE FROM message_search WHERE rowid = new.rowid;
                \(indexSQL(from: nil, row: "new"));
            END;
            CREATE TRIGGER message_search_ad AFTER DELETE ON message BEGIN
                DELETE FROM message_search WHERE rowid = old.rowid;
                DELETE FROM body WHERE accountID = old.accountID AND messageID = old.messageID;
            END;
            CREATE TRIGGER message_search_au AFTER UPDATE ON message
            WHEN old.subject IS NOT new.subject OR old.snippet IS NOT new.snippet OR old.fromName IS NOT new.fromName
                OR old.fromAddress IS NOT new.fromAddress OR old."to" IS NOT new."to" OR old.cc IS NOT new.cc BEGIN
                DELETE FROM message_search WHERE rowid = old.rowid;
                \(indexSQL(from: nil, row: "new"));
            END;
            CREATE TRIGGER body_search_ai AFTER INSERT ON body BEGIN
                \(reindexForBody("new"))
            END;
            CREATE TRIGGER body_search_au AFTER UPDATE OF plainText ON body WHEN old.plainText IS NOT new.plainText BEGIN
                \(reindexForBody("new"))
            END;
            CREATE TRIGGER body_search_ad AFTER DELETE ON body BEGIN
                \(reindexForBody("old"))
            END;
            """)
        try db.execute(sql: indexSQL(from: "message m", row: "m"))
    }

    private static func indexSQL(from source: String?, row r: String) -> String {
        let recipients = { (column: String) in
            "(SELECT group_concat(coalesce(json_extract(value, '$.name'), '') || ' ' || coalesce(json_extract(value, '$.address'), ''), ' ') FROM json_each(\(r).\"\(column)\"))"
        }
        let select = """
            SELECT \(r).rowid, \(r).subject, \(r).fromName || ' ' || \(r).fromAddress,
                coalesce(\(recipients("to")), '') || ' ' || coalesce(\(recipients("cc")), ''), \(r).snippet,
                (SELECT plainText FROM body WHERE body.accountID = \(r).accountID AND body.messageID = \(r).messageID)
            """
        return "INSERT INTO message_search(rowid, subject, sender, recipients, snippet, body) \(select)" + (source.map { " FROM \($0)" } ?? "")
    }

    /// Indexes bodies stored before the search index existed, a batch at a time; returns how many it did.
    public func indexBodiesWithoutText(batch: Int = 50) throws -> Int {
        let pending = try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT rowid, html, text FROM body WHERE plainText IS NULL LIMIT ?", arguments: [batch])
        }
        guard !pending.isEmpty else { return 0 }
        let texts = pending.map { row in (row["rowid"] as Int64, SearchText.plain(html: row["html"], text: row["text"])) }
        try writer.write { db in
            for (rowid, text) in texts {
                try db.execute(sql: "UPDATE body SET plainText = ? WHERE rowid = ?", arguments: [text, rowid])
            }
        }
        return pending.count
    }

    /// Cached conversations matching the query, newest first: the best `limit` by relevance and recency,
    /// plus `including` threads (Gmail's hits that are cached), minus `excluding` conversation ids.
    public func search(_ query: SearchQuery, scope: MailboxSelection?, accountIDs: [String], including: [ThreadRef] = [], excluding: Set<String> = [], limit: Int = 300, now: Date = .now) throws -> [Conversation] {
        try writer.read { db in
            try Self.search(db, query: query, scope: scope, accountIDs: accountIDs, including: including, excluding: excluding, limit: limit, now: now)
        }
    }

    private struct Hit {
        var thread: ThreadRef
        var score: Double
        var latest: Date
        var matched: Set<String>
    }

    private static func search(_ db: Database, query: SearchQuery, scope: MailboxSelection?, accountIDs: [String], including: [ThreadRef], excluding: Set<String>, limit: Int, now: Date) throws -> [Conversation] {
        let scopeAccounts: [String] = switch scope {
        case .account(let id, _), .label(let id, _): accountIDs.filter { $0 == id }
        default: accountIDs
        }
        var ranked: [Hit] = []
        let includesHidden = query.includesBinAndSpam || scope.map(Self.scopeLabel).map { $0 == "TRASH" || $0 == "SPAM" } == true
        if query.isLocallySupported, !scopeAccounts.isEmpty,
           let filter = try Self.filter(db, query: query, scope: scope, accountIDs: scopeAccounts, includesHidden: includesHidden) {
            var prefix = ""
            var source = "message m"
            var score = "0.0"
            var arguments = StatementArguments()
            if let match = query.ftsMatch {
                arguments += [match]
                prefix = "WITH s AS MATERIALIZED (SELECT rowid, bm25(message_search, 8.0, 4.0, 2.0, 1.0, 1.0) AS score FROM message_search WHERE message_search MATCH ?) "
                source = "message m JOIN s ON s.rowid = m.rowid"
                score = "s.score"
            }
            arguments += [now]
            arguments += filter.arguments
            var where_ = filter.sql
            if !excluding.isEmpty {
                where_ += " AND (m.accountID || '/' || m.threadID) NOT IN (\(databaseQuestionMarks(count: excluding.count)))"
                arguments += StatementArguments(Array(excluding))
            }
            // Relevance fades with age: a month-old hit counts half as much as today's.
            let sql = prefix + """
                SELECT m.accountID, m.threadID, MAX(m.date) AS latest, group_concat(m.messageID, char(31)) AS matched,
                    MIN(\(score) / (1 + MAX(julianday(?) - julianday(m.date), 0) / 30.0)) AS rank
                FROM \(source) WHERE \(where_)
                GROUP BY m.accountID, m.threadID ORDER BY rank, latest DESC LIMIT ?
                """
            arguments += [limit]
            ranked = try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
                Hit(thread: ThreadRef(accountID: row["accountID"], threadID: row["threadID"]), score: row["rank"], latest: row["latest"],
                    matched: Set((row["matched"] as String).split(separator: "\u{1F}").map(String.init)))
            }
        }
        let present = Set(ranked.map(\.thread))
        for thread in including where !present.contains(thread) && !excluding.contains(thread.id) && scopeAccounts.contains(thread.accountID) {
            ranked.append(Hit(thread: thread, score: 0, latest: .distantPast, matched: []))
        }
        guard !ranked.isEmpty else { return [] }

        var byThread: [ThreadRef: [CachedMessage]] = [:]
        for (accountID, entries) in Dictionary(grouping: ranked, by: \.thread.accountID) {
            for chunk in stride(from: 0, to: entries.count, by: 500).map({ Array(entries[$0 ..< min($0 + 500, entries.count)]) }) {
                let messages = try CachedMessage
                    .filter(Column("accountID") == accountID && chunk.map(\.thread.threadID).contains(Column("threadID")))
                    .fetchAll(db)
                for message in messages { byThread[ThreadRef(accountID: accountID, threadID: message.threadID), default: []].append(message) }
            }
        }
        return ranked
            .compactMap { hit in byThread[hit.thread].flatMap { conversation(hit.thread, $0, matched: hit.matched, includesHidden: includesHidden) } }
            .sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }

    /// One result row: the newest matching message stands for the thread, as Mail lists the message that matched.
    static func conversation(_ thread: ThreadRef, _ messages: [CachedMessage], matched: Set<String>, includesHidden: Bool) -> Conversation? {
        let visible = includesHidden ? messages : messages.filter { !$0.has("TRASH") && !$0.has("SPAM") }
        let candidates = visible.filter { matched.contains($0.messageID) }
        guard let shown = (candidates.isEmpty ? visible : candidates).max(by: { $0.date == $1.date ? $0.messageID < $1.messageID : $0.date < $1.date }) else { return nil }
        let counted = visible.filter { !$0.has("DRAFT") }
        let sender: String
        let listsRecipients = shown.has("SENT") && !shown.has("INBOX")
        if listsRecipients {
            let names = shown.to.map { $0.name.map(Conversation.shortName) ?? $0.address }
            sender = names.isEmpty ? "No Recipients" : "To: " + names.joined(separator: ", ")
        } else {
            sender = shown.fromName.isEmpty ? (shown.fromAddress.isEmpty ? "Unknown Sender" : shown.fromAddress) : shown.fromName
        }
        return Conversation(
            accountID: thread.accountID,
            threadID: thread.threadID,
            message: shown,
            count: max(counted.count, 1),
            isUnread: visible.contains { $0.isUnread },
            isFlagged: visible.contains { $0.has("STARRED") },
            sender: sender,
            person: listsRecipients ? shown.to.first ?? .init(name: nil, address: "") : .init(name: shown.fromName, address: shown.fromAddress),
            firstUnreadMessageID: counted.filter(\.isUnread).min { $0.date < $1.date }?.messageID
        )
    }

    static func scopeLabel(_ scope: MailboxSelection) -> String {
        switch scope {
        case .unified(let mailbox), .account(_, let mailbox): mailbox.labelID
        case .label(_, let label): label.id
        case .folder(_, let labels): labels.first?.label.id ?? "INBOX"
        }
    }

    /// The WHERE clause for everything but the text; nil when the query can't match anything here.
    private static func filter(_ db: Database, query: SearchQuery, scope: MailboxSelection?, accountIDs: [String], includesHidden: Bool) throws -> (sql: String, arguments: StatementArguments)? {
        var clauses = ["m.accountID IN (\(databaseQuestionMarks(count: accountIDs.count)))"]
        var arguments = StatementArguments(accountIDs)
        func has(_ label: String) -> String {
            arguments += ["%\"\(label)\"%"]
            return "m.labelIDs LIKE ?"
        }
        var required = query.requiredLabels
        if let scope { required.append(scopeLabel(scope)) }
        for label in required { clauses.append(has(label)) }
        for label in query.excludedLabels { clauses.append("NOT " + has(label)) }
        if !includesHidden {
            clauses.append("NOT " + has("TRASH"))
            clauses.append("NOT " + has("SPAM"))
        }
        if query.hasAttachment { clauses.append("m.hasAttachment") }
        if let before = query.before {
            clauses.append("m.date < ?")
            arguments += [before]
        }
        if let after = query.after {
            clauses.append("m.date >= ?")
            arguments += [after]
        }
        if !query.labelNames.isEmpty {
            let labels = try Row.fetchAll(db, sql: "SELECT accountID, labelID, name FROM label WHERE accountID IN (\(databaseQuestionMarks(count: accountIDs.count)))", arguments: StatementArguments(accountIDs))
            for name in query.labelNames {
                let wanted = SearchQuery.labelKey(name)
                let matches = labels.filter { SearchQuery.labelKey($0["name"]) == wanted || ($0["labelID"] as String).lowercased() == wanted }
                guard !matches.isEmpty else { return nil }
                var options: [String] = []
                for row in matches {
                    options.append("(m.accountID = ? AND m.labelIDs LIKE ?)")
                    arguments += [row["accountID"] as String, "%\"\(row["labelID"] as String)\"%"]
                }
                clauses.append("(" + options.joined(separator: " OR ") + ")")
            }
        }
        return (clauses.joined(separator: " AND "), arguments)
    }
}
