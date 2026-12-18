import Foundation
import GRDB

extension MailCache {
    /// Adds invites to messages, reads cached shop mail into order items, and drops cached bodies of invite mail so they're fetched with their calendar part.
    static func addOrdersAndInvites(_ db: Database) throws {
        try db.alter(table: "message") { t in
            t.add(column: "invite", .jsonText)
        }
        let encoder = JSONEncoder()
        var keys = Set<String>()
        let rows = try Row.fetchAll(db, sql: "SELECT rowid, accountID, messageID, date, subject, snippet, fromAddress, fromName, labelIDs FROM message WHERE lensKey IS NULL")
        for row in rows {
            let labels = (try? JSONDecoder().decode([String].self, from: Data((row["labelIDs"] as String? ?? "[]").utf8))) ?? []
            guard var event = Lenses.event(subject: row["subject"], snippet: row["snippet"], fromAddress: row["fromAddress"], fromName: row["fromName"], labelIDs: labels) else { continue }
            if event.lens == .orders, let body = try Row.fetchOne(db, sql: "SELECT html, text FROM body WHERE accountID = ? AND messageID = ?", arguments: [row["accountID"] as String, row["messageID"] as String]) {
                let reading = OrderReader.read(html: body["html"], text: body["text"], date: row["date"])
                event = OrderReader.enrich(event, with: reading, fromAddress: row["fromAddress"], fromName: row["fromName"]) ?? event
            }
            let key = event.lens == .orders && event.order?.number == nil ? try adoptedOrderKey(db, event: event) ?? event.key : event.key
            let json = String(decoding: try encoder.encode(event), as: UTF8.self)
            try db.execute(sql: "UPDATE message SET lensKey = ?, lensEvent = ? WHERE rowid = ?", arguments: [key, json, row["rowid"] as Int64])
            keys.insert(key)
        }
        try refreshLensItems(db, keys: keys)
        try db.execute(sql: "UPDATE lensItem SET autoArchived = state WHERE lens = ? AND state IN (?, ?) AND autoArchived IS NULL",
                       arguments: [LensKind.orders.rawValue, LensState.delivered.rawValue, LensState.cancelled.rawValue])
        let invites = try Row.fetchAll(db, sql: "SELECT accountID, messageID, subject FROM message")
        for row in invites where Invites.isLikely(subject: row["subject"]) {
            try db.execute(sql: "DELETE FROM body WHERE accountID = ? AND messageID = ?", arguments: [row["accountID"] as String, row["messageID"] as String])
        }
    }

    /// The key of a numbered order from the same shop that already holds mail about this item, so item-keyed mail joins it.
    static func adoptedOrderKey(_ db: Database, event: LensEvent) throws -> String? {
        guard let order = event.order, order.number == nil, let item = order.items.first else { return nil }
        let wanted = OrderLens.normalized(item)
        guard !wanted.isEmpty else { return nil }
        let rows = try Row.fetchAll(db, sql: "SELECT lensKey, lensEvent FROM message WHERE lensKey LIKE ? AND lensKey NOT LIKE ? ORDER BY date DESC",
                                    arguments: ["order:\(order.domain)/%", "%/~%"])
        for row in rows {
            guard let json = row["lensEvent"] as String?, let other = try? JSONDecoder().decode(LensEvent.self, from: Data(json.utf8)) else { continue }
            if other.order?.items.contains(where: { OrderLens.normalized($0) == wanted }) == true { return row["lensKey"] }
        }
        return nil
    }

    /// Every cached message that carries an invite, for clash warnings.
    public func invites() throws -> [CachedMessage] {
        try writer.read { db in try CachedMessage.filter(Column("invite") != nil).fetchAll(db) }
    }
}

/// Mail worth fetching the body of for its calendar part.
public enum Invites {
    public static func isLikely(subject: String) -> Bool {
        subject.range(of: #"^(invitation|updated invitation|invitation from|new event|canceled event|cancelled event|event canceled|event cancelled|updated event|accepted|declined|tentatively accepted)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
