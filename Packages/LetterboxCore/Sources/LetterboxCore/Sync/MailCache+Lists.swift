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

    public init(listUnsubscribe: String? = nil, listUnsubscribePost: String? = nil, listID: String? = nil, code: String? = nil, signInLink: String? = nil) {
        self.listUnsubscribe = listUnsubscribe
        self.listUnsubscribePost = listUnsubscribePost
        self.listID = listID
        self.code = code
        self.signInLink = signInLink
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
            if message != before { try message.update(db) }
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
