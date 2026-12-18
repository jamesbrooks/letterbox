import Foundation
import GRDB

extension MailCache {
    static func createLenses(_ db: Database) throws {
        try db.alter(table: "message") { t in
            t.add(column: "lensKey", .text)
            t.add(column: "lensEvent", .jsonText)
        }
        try db.create(index: "message_lens", on: "message", columns: ["lensKey"])
        try db.create(table: "lensItem") { t in
            t.primaryKey("key", .text)
            t.column("lens", .text).notNull()
            t.column("state", .text).notNull()
            t.column("title", .text).notNull()
            t.column("updated", .datetime).notNull()
            t.column("autoArchived", .text)
        }
        let encoder = JSONEncoder()
        var keys = Set<String>()
        let rows = try Row.fetchAll(db, sql: "SELECT rowid, subject, snippet, fromAddress, labelIDs FROM message WHERE fromAddress LIKE '%bitbucket.org' OR fromAddress LIKE '%github.com'")
        for row in rows {
            let labels = (try? JSONDecoder().decode([String].self, from: Data((row["labelIDs"] as String? ?? "[]").utf8))) ?? []
            guard let event = Lenses.event(subject: row["subject"], snippet: row["snippet"], fromAddress: row["fromAddress"], labelIDs: labels) else { continue }
            let json = String(decoding: try encoder.encode(event), as: UTF8.self)
            try db.execute(sql: "UPDATE message SET lensKey = ?, lensEvent = ? WHERE rowid = ?", arguments: [event.key, json, row["rowid"] as Int64])
            keys.insert(event.key)
        }
        try refreshLensItems(db, keys: keys)
        // Items already done before lenses existed are never swept up by auto-archive.
        try db.execute(sql: "UPDATE lensItem SET autoArchived = state WHERE state IN (?, ?)", arguments: [LensState.merged.rawValue, LensState.declined.rawValue])
    }

    /// Refolds the items' stored state from their cached events, keeping what auto-archive has done.
    static func refreshLensItems(_ db: Database, keys: Set<String>) throws {
        for key in keys {
            let messages = try CachedMessage.filter(Column("lensKey") == key).order(Column("date")).fetchAll(db)
            let events = messages.compactMap(\.lensEvent)
            if messages.isEmpty { try db.execute(sql: "DELETE FROM lensItem WHERE key = ?", arguments: [key]) }
            guard let fold = Lenses.fold(events), let newest = messages.last, let lens = events.last?.lens else { continue }
            try db.execute(sql: """
                INSERT INTO lensItem(key, lens, state, title, updated) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET state = excluded.state, title = excluded.title, updated = excluded.updated,
                    autoArchived = CASE WHEN excluded.state = 'failing' THEN NULL ELSE lensItem.autoArchived END
                """, arguments: [key, lens.rawValue, fold.state.rawValue, fold.title, newest.date])
        }
    }

    static func lensRecords(_ db: Database) throws -> [String: LensItemRecord] {
        Dictionary(try LensItemRecord.fetchAll(db).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    public func lensRecords() throws -> [String: LensItemRecord] {
        try writer.read { db in try Self.lensRecords(db) }
    }

    /// Every cached message of one lens item, across threads and accounts.
    public func messages(lensKey: String) throws -> [CachedMessage] {
        try writer.read { db in try CachedMessage.filter(Column("lensKey") == lensKey).order(Column("date")).fetchAll(db) }
    }

    public func markAutoArchived(_ key: String, state: LensState) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE lensItem SET autoArchived = ? WHERE key = ?", arguments: [state.rawValue, key])
        }
    }
}

extension MailCache {
    /// Reads cached build and Jira mail that came in before their lenses, marking passing builds and done issues handled.
    static func addBuildsAndJira(_ db: Database) throws {
        let encoder = JSONEncoder()
        var keys = Set<String>()
        let rows = try Row.fetchAll(db, sql: "SELECT rowid, subject, snippet, fromAddress, labelIDs FROM message WHERE lensKey IS NULL AND (fromAddress LIKE '%bitbucket.org' OR fromAddress LIKE '%github.com' OR fromAddress LIKE '%atlassian.net')")
        for row in rows {
            let labels = (try? JSONDecoder().decode([String].self, from: Data((row["labelIDs"] as String? ?? "[]").utf8))) ?? []
            guard let event = Lenses.event(subject: row["subject"], snippet: row["snippet"], fromAddress: row["fromAddress"], labelIDs: labels) else { continue }
            let json = String(decoding: try encoder.encode(event), as: UTF8.self)
            try db.execute(sql: "UPDATE message SET lensKey = ?, lensEvent = ? WHERE rowid = ?", arguments: [event.key, json, row["rowid"] as Int64])
            keys.insert(event.key)
        }
        try refreshLensItems(db, keys: keys)
        try db.execute(sql: "UPDATE lensItem SET autoArchived = state WHERE lens IN (?, ?) AND state IN (?, ?) AND autoArchived IS NULL",
                       arguments: [LensKind.builds.rawValue, LensKind.tasks.rawValue, LensState.passing.rawValue, LensState.done.rawValue])
    }

    static func addLensLive(_ db: Database) throws {
        try db.alter(table: "lensItem") { t in
            t.add(column: "live", .jsonText)
        }
    }

    /// Stores what Bitbucket or GitHub said about an item the cache knows.
    public func setLive(_ live: LivePullRequest, for key: String) throws {
        try writer.write { db in
            guard var record = try LensItemRecord.fetchOne(db, key: key) else { return }
            record.live = live
            try record.update(db)
        }
    }
}
