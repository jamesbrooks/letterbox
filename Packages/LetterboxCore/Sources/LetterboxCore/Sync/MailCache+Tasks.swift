import Foundation
import GRDB

extension MailCache {
    /// Renames stored `jira` lens values to `tasks`, reads cached Asana mail (with its cached bodies) into items, and marks done tasks handled.
    static func addTasks(_ db: Database) throws {
        try db.execute(sql: #"UPDATE message SET lensEvent = replace(lensEvent, '"lens":"jira"', '"lens":"tasks"') WHERE lensKey LIKE 'jira:%'"#)
        try db.execute(sql: "UPDATE lensItem SET lens = ? WHERE lens = 'jira'", arguments: [LensKind.tasks.rawValue])
        let encoder = JSONEncoder()
        var keys = Set<String>()
        let rows = try Row.fetchAll(db, sql: "SELECT rowid, accountID, messageID, subject, snippet, fromAddress, fromName, labelIDs FROM message WHERE (lensKey IS NULL OR lensKey LIKE 'asana:%') AND fromAddress LIKE '%asana.com' ORDER BY date")
        for row in rows {
            let labels = (try? JSONDecoder().decode([String].self, from: Data((row["labelIDs"] as String? ?? "[]").utf8))) ?? []
            guard var event = Lenses.event(subject: row["subject"], snippet: row["snippet"], fromAddress: row["fromAddress"], fromName: row["fromName"], labelIDs: labels) else { continue }
            if event.provider == .asana, event.kind != .digest,
               let body = try Row.fetchOne(db, sql: "SELECT html, text FROM body WHERE accountID = ? AND messageID = ?", arguments: [row["accountID"] as String, row["messageID"] as String]) {
                event = AsanaReader.enrich(event, with: AsanaReader.read(html: body["html"], text: body["text"])) ?? event
            }
            let key = try adoptedTaskKey(db, event: event) ?? event.key
            let json = String(decoding: try encoder.encode(event), as: UTF8.self)
            try db.execute(sql: "UPDATE message SET lensKey = ?, lensEvent = ? WHERE rowid = ?", arguments: [key, json, row["rowid"] as Int64])
            keys.insert(key)
            if event.task?.id != nil { keys.formUnion(try moveProvisionalTasks(db, to: key, event: event)) }
        }
        try refreshLensItems(db, keys: keys)
        try db.execute(sql: "UPDATE lensItem SET autoArchived = state WHERE lens = ? AND state = ? AND autoArchived IS NULL",
                       arguments: [LensKind.tasks.rawValue, LensState.done.rawValue])
    }

    /// The task a cut subject title belongs to: the one known task whose full title starts with it.
    static func adoptedTaskKey(_ db: Database, event: LensEvent) throws -> String? {
        guard event.provider == .asana, event.kind != .digest, event.task?.id == nil else { return nil }
        let wanted = AsanaLens.normalized(event.title)
        guard wanted.count >= 8 else { return nil }
        var found = Set<String>()
        for (key, title) in try knownTaskTitles(db) where title.hasPrefix(wanted) {
            found.insert(key)
            if found.count > 1 { return nil }
        }
        return found.first
    }

    /// Moves mail keyed by a provisional title that the task's full title starts with; returns the keys it emptied.
    static func moveProvisionalTasks(_ db: Database, to key: String, event: LensEvent) throws -> Set<String> {
        guard event.task?.id != nil else { return [] }
        let full = AsanaLens.normalized(event.title)
        var moved = Set<String>()
        for old in try String.fetchAll(db, sql: "SELECT DISTINCT lensKey FROM message WHERE lensKey LIKE 'asana:~%'") {
            let title = String(old.dropFirst("asana:~".count))
            guard title.count >= 8, full.hasPrefix(title) else { continue }
            try db.execute(sql: "UPDATE message SET lensKey = ? WHERE lensKey = ?", arguments: [key, old])
            moved.insert(old)
        }
        return moved
    }

    /// Each body-read task's key and normalized full title.
    private static func knownTaskTitles(_ db: Database) throws -> [(String, String)] {
        let rows = try Row.fetchAll(db, sql: #"SELECT lensKey, lensEvent FROM message WHERE lensKey GLOB 'asana:[0-9]*' AND lensEvent LIKE '%"fromBody":true%' GROUP BY lensKey"#)
        let decoder = JSONDecoder()
        return rows.compactMap { row in
            guard let key = row["lensKey"] as String?, let json = row["lensEvent"] as String?, let event = try? decoder.decode(LensEvent.self, from: Data(json.utf8)) else { return nil }
            return (key, AsanaLens.normalized(event.title))
        }
    }
}
