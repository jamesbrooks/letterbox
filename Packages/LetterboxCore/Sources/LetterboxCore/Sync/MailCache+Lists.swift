import Foundation
import GRDB

/// A list James unsubscribed from, kept so later mail from it can say so.
public struct UnsubscribeRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "unsubscribed"

    public enum Method: String, Codable, Sendable {
        case oneClick, mail, web
    }

    public var listKey: String
    public var date: Date
    public var method: Method

    public init(listKey: String, date: Date, method: Method) {
        self.listKey = listKey
        self.date = date
        self.method = method
    }
}

/// What a full fetch found that the list's metadata may not have: list headers on rows cached before them, and codes in the body.
public struct FullMessageFindings: Sendable, Equatable {
    public var listUnsubscribe: String?
    public var listUnsubscribePost: String?
    public var listID: String?
    public var code: String?
    public var signInLink: String?
    public var invite: Invite?
    public var order: OrderReading?
    public var task: AsanaReading?

    public init(listUnsubscribe: String? = nil, listUnsubscribePost: String? = nil, listID: String? = nil, code: String? = nil, signInLink: String? = nil, invite: Invite? = nil, order: OrderReading? = nil, task: AsanaReading? = nil) {
        self.listUnsubscribe = listUnsubscribe
        self.listUnsubscribePost = listUnsubscribePost
        self.listID = listID
        self.code = code
        self.signInLink = signInLink
        self.invite = invite
        self.order = order
        self.task = task
    }
}

extension MailCache {
    /// Writes the findings onto the row, keeping a code it already has; writes nothing when nothing would change, so list observers stay asleep.
    @discardableResult
    public func apply(_ findings: FullMessageFindings, messageID: String, accountID: String) throws -> CachedMessage? {
        try writer.write { db in
            guard var message = try CachedMessage.fetchOne(db, key: ["accountID": accountID, "messageID": messageID]) else { return nil }
            let before = message
            message.listUnsubscribe = findings.listUnsubscribe
            message.listUnsubscribePost = findings.listUnsubscribePost
            message.listID = findings.listID
            message.code = message.code ?? findings.code
            message.signInLink = message.signInLink ?? findings.signInLink
            message.invite = findings.invite ?? message.invite
            var keys = Set<String>()
            if let order = findings.order, let event = OrderReader.enrich(message.lensEvent, with: order, fromAddress: message.fromAddress, fromName: message.fromName), event.lens == .orders {
                let oldKey = message.lensKey
                message.lensEvent = event
                message.lensKey = try Self.adoptedOrderKey(db, event: event) ?? event.key
                if let oldKey, oldKey != message.lensKey {
                    keys.insert(oldKey)
                    // Mail keyed by the same item joins the order once a body names its number.
                    if oldKey.contains("/~") {
                        try db.execute(sql: "UPDATE message SET lensKey = ? WHERE lensKey = ?", arguments: [message.lensKey, oldKey])
                    }
                }
                if let key = message.lensKey { keys.insert(key) }
            }
            if let task = findings.task, let event = AsanaReader.enrich(message.lensEvent, with: task) {
                let oldKey = message.lensKey
                message.lensEvent = event
                message.lensKey = try Self.adoptedTaskKey(db, event: event) ?? event.key
                if let oldKey, oldKey != message.lensKey { keys.insert(oldKey) }
                if let key = message.lensKey {
                    keys.insert(key)
                    keys.formUnion(try Self.moveProvisionalTasks(db, to: key, event: event))
                }
            }
            if message != before { try message.update(db) }
            if !keys.isEmpty { try Self.refreshLensItems(db, keys: keys) }
            return message
        }
    }

    public func recordUnsubscribe(_ record: UnsubscribeRecord) throws {
        try writer.write { db in try record.save(db) }
    }

    public func unsubscribe(listKey: String) throws -> UnsubscribeRecord? {
        try writer.read { db in try UnsubscribeRecord.fetchOne(db, key: listKey) }
    }
}
