import Foundation
import GRDB

public enum MailAction: Sendable, Equatable {
    case archive, delete, markRead, markUnread, flag, unflag
    case move(to: String, from: String?)
    /// Moves one message of a conversation to Bin, leaving the rest.
    case deleteMessage(String)

    public var name: String {
        switch self {
        case .archive: "Archive"
        case .delete, .deleteMessage: "Delete"
        case .markRead: "Mark as Read"
        case .markUnread: "Mark as Unread"
        case .flag: "Flag"
        case .unflag: "Unflag"
        case .move: "Move"
        }
    }

    /// Whether the action can take a conversation out of the current list.
    public var removesFromList: Bool {
        switch self {
        case .archive, .delete, .move, .deleteMessage: true
        default: false
        }
    }
}

/// A conversation an action applies to; `messages` stands in for threads the cache doesn't hold (label views).
public struct ActionTarget: Sendable, Equatable {
    public var accountID: String
    public var threadID: String
    public var newestMessageID: String
    public var messages: [CachedMessage]

    public init(accountID: String, threadID: String, newestMessageID: String, messages: [CachedMessage] = []) {
        self.accountID = accountID
        self.threadID = threadID
        self.newestMessageID = newestMessageID
        self.messages = messages
    }

    public init(_ conversation: Conversation, messages: [CachedMessage] = []) {
        self.init(accountID: conversation.accountID, threadID: conversation.threadID, newestMessageID: conversation.message.messageID, messages: messages)
    }
}

public struct MessageChange: Codable, Sendable, Equatable, Hashable {
    public var messageID: String
    public var added: [String]
    public var removed: [String]

    var inverted: MessageChange { MessageChange(messageID: messageID, added: removed, removed: added) }

    public func applied(to labels: [String]) -> [String] {
        labels.filter { !removed.contains($0) } + added.filter { !labels.contains($0) }
    }
}

/// One queued Gmail call plus the exact label changes it made to the cache.
public struct PendingAction: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "pendingAction"

    enum Operation: String, Codable, Sendable {
        case threadModify, messageModify, trash, untrash, trashMessages, untrashMessages
    }

    public internal(set) var id: Int64?
    public var accountID: String
    var operation: Operation
    var threadIDs: [String]
    var messageIDs: [String]
    var addLabels: [String]
    var removeLabels: [String]
    public var changes: [MessageChange]
    public var name: String
    var attempts = 0
    var notBefore = Date.distantPast
    /// When Gmail accepted it; kept until an unread count fetched after this includes it.
    var sentAt: Date?

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    /// The actions that put things back the way they were.
    func inverses() -> [PendingAction] {
        let changes = changes.map(\.inverted)
        var base = self
        base.id = nil
        base.attempts = 0
        base.notBefore = .distantPast
        base.sentAt = nil
        base.changes = changes
        switch operation {
        case .trash:
            base.operation = .untrash
            base.addLabels = messageIDs.isEmpty ? [] : ["INBOX"]
            base.removeLabels = []
            return [base]
        case .untrash:
            base.operation = .trash
            base.addLabels = []
            return [base]
        case .trashMessages:
            base.operation = .untrashMessages
            return [base]
        case .untrashMessages:
            base.operation = .trashMessages
            return [base]
        case .threadModify, .messageModify:
            let groups = Dictionary(grouping: changes) { [$0.added, $0.removed] }
            return groups.keys.sorted { "\($0)" < "\($1)" }.map { key in
                var action = base
                action.operation = .messageModify
                action.addLabels = key[0]
                action.removeLabels = key[1]
                action.messageIDs = groups[key]!.map(\.messageID)
                action.changes = groups[key]!
                return action
            }
        }
    }

    /// Builds the action for one account's targets, given each thread's current messages.
    static func make(_ action: MailAction, accountID: String, threads: [(target: ActionTarget, messages: [CachedMessage])]) -> PendingAction? {
        var operation = Operation.messageModify
        var add: [String] = []
        var remove: [String] = []
        var messageIDs: [String] = []
        var changes: [MessageChange] = []
        func change(_ message: CachedMessage, adding: [String] = [], removing: [String] = []) {
            let added = adding.filter { !message.has($0) }
            let removed = removing.filter { message.has($0) && !adding.contains($0) }
            if !added.isEmpty || !removed.isEmpty {
                changes.append(MessageChange(messageID: message.messageID, added: added, removed: removed))
            }
        }
        for (target, messages) in threads {
            let newest = messages.first { $0.messageID == target.newestMessageID } ?? messages.last
            switch action {
            case .archive:
                operation = .threadModify
                remove = ["INBOX"]
                messages.forEach { change($0, removing: remove) }
            case .delete:
                operation = .trash
                messageIDs += messages.filter { $0.has("INBOX") }.map(\.messageID)
                messages.forEach { change($0, adding: ["TRASH"]) }
            case .deleteMessage(let id):
                operation = .trashMessages
                guard let message = messages.first(where: { $0.messageID == id }) else { continue }
                messageIDs.append(id)
                if message.has("INBOX") { add = ["INBOX"] }
                change(message, adding: ["TRASH"])
            case .move(let to, let from):
                operation = .threadModify
                add = [to]
                remove = from.map { [$0] } ?? []
                messages.forEach { change($0, adding: add, removing: remove) }
            case .markRead:
                remove = ["UNREAD"]
                messages.forEach { change($0, removing: remove) }
            case .unflag:
                remove = ["STARRED"]
                messages.forEach { change($0, removing: remove) }
            case .markUnread:
                add = ["UNREAD"]
                if let newest { change(newest, adding: add) }
            case .flag:
                add = ["STARRED"]
                if let newest { change(newest, adding: add) }
            }
        }
        guard !changes.isEmpty else { return nil }
        if operation == .messageModify { messageIDs = changes.map(\.messageID) }
        if operation == .trashMessages {
            messageIDs = changes.map(\.messageID)
            // The inverse restores Inbox in case Gmail took it away; nothing is added when trashing.
            return PendingAction(accountID: accountID, operation: operation, threadIDs: threads.map(\.target.threadID), messageIDs: messageIDs, addLabels: add, removeLabels: [], changes: changes, name: action.name)
        }
        let threadIDs = threads.map(\.target.threadID)
        return PendingAction(accountID: accountID, operation: operation, threadIDs: threadIDs, messageIDs: messageIDs, addLabels: add, removeLabels: remove, changes: changes, name: action.name)
    }
}

extension PendingAction {
    static var unsent: QueryInterfaceRequest<PendingAction> { PendingAction.filter(Column("sentAt") == nil) }
}

extension MailCache {
    /// Re-applies queued changes so a sync that lands before Gmail has them doesn't flip the list back.
    static func overlayPending(_ db: Database, accountID: String, messageIDs: Set<String>? = nil) throws {
        let actions = try PendingAction.unsent.filter(Column("accountID") == accountID).order(Column("id")).fetchAll(db)
        for action in actions {
            for change in action.changes where messageIDs?.contains(change.messageID) ?? true {
                try apply(change, accountID: accountID, db: db)
            }
        }
    }

    static func pendingThreadIDs(_ db: Database, accountID: String) throws -> Set<String> {
        Set(try PendingAction.unsent.filter(Column("accountID") == accountID).fetchAll(db).flatMap(\.threadIDs))
    }

    static func apply(_ change: MessageChange, accountID: String, db: Database) throws {
        guard var message = try CachedMessage.fetchOne(db, key: ["accountID": accountID, "messageID": change.messageID]) else { return }
        let labels = change.applied(to: message.labelIDs)
        guard labels != message.labelIDs else { return }
        message.labelIDs = labels
        try message.update(db)
    }

    /// What marking a label read changed in the cache, so a failure can put it back exactly.
    public struct LocalMarkRead: Sendable {
        var messageIDs: [String]
        var inboxUnread: Int?
        var labelUnread: Int?
    }

    /// Marks a label's cached messages read and zeroes its counts at once, ahead of Gmail.
    public func markReadLocally(labelID: String, accountID: String) throws -> LocalMarkRead {
        try writer.write { db in
            let messages = try CachedMessage.filter(Column("accountID") == accountID).fetchAll(db).filter { $0.isUnread && $0.has(labelID) }
            for var message in messages {
                message.labelIDs.removeAll { $0 == "UNREAD" }
                try message.update(db)
            }
            var inboxUnread: Int?
            if labelID == "INBOX", var state = try SyncStateRecord.fetchOne(db, key: accountID) {
                inboxUnread = state.inboxUnread
                state.inboxUnread = 0
                try state.save(db)
            }
            var labelUnread: Int?
            if var label = try LabelRecord.fetchOne(db, key: ["accountID": accountID, "labelID": labelID]), label.threadsUnread != nil {
                labelUnread = label.threadsUnread
                label.threadsUnread = 0
                try label.update(db)
            }
            return LocalMarkRead(messageIDs: messages.map(\.messageID), inboxUnread: inboxUnread, labelUnread: labelUnread)
        }
    }

    /// Undoes `markReadLocally` after Gmail refused the change.
    public func undoMarkRead(_ change: LocalMarkRead, labelID: String, accountID: String) throws {
        try writer.write { db in
            for id in change.messageIDs {
                guard var message = try CachedMessage.fetchOne(db, key: ["accountID": accountID, "messageID": id]), !message.isUnread else { continue }
                message.labelIDs.append("UNREAD")
                try message.update(db)
            }
            if let count = change.inboxUnread, var state = try SyncStateRecord.fetchOne(db, key: accountID) {
                state.inboxUnread = count
                try state.save(db)
            }
            if let count = change.labelUnread, var label = try LabelRecord.fetchOne(db, key: ["accountID": accountID, "labelID": labelID]) {
                label.threadsUnread = count
                try label.update(db)
            }
        }
    }

    /// What binning a label changed in the cache, so a failure can put it back exactly.
    public struct LocalTrash: Sendable {
        var messageIDs: [String]
        var threadsUnread: Int?
        var threadsTotal: Int?
    }

    /// Bins a label's cached messages and zeroes its counts at once, ahead of Gmail.
    public func trashLocally(labelID: String, accountID: String) throws -> LocalTrash {
        try writer.write { db in
            let messages = try CachedMessage.filter(Column("accountID") == accountID).fetchAll(db).filter { $0.has(labelID) && !$0.has("TRASH") }
            for var message in messages {
                message.labelIDs.append("TRASH")
                try message.update(db)
            }
            var change = LocalTrash(messageIDs: messages.map(\.messageID))
            if var label = try LabelRecord.fetchOne(db, key: ["accountID": accountID, "labelID": labelID]) {
                change.threadsUnread = label.threadsUnread
                change.threadsTotal = label.threadsTotal
                if label.threadsUnread != nil { label.threadsUnread = 0 }
                if label.threadsTotal != nil { label.threadsTotal = 0 }
                try label.update(db)
            }
            return change
        }
    }

    /// Undoes `trashLocally` after Gmail refused the change.
    public func undoTrash(_ change: LocalTrash, labelID: String, accountID: String) throws {
        try writer.write { db in
            for id in change.messageIDs {
                guard var message = try CachedMessage.fetchOne(db, key: ["accountID": accountID, "messageID": id]) else { continue }
                message.labelIDs.removeAll { $0 == "TRASH" }
                try message.update(db)
            }
            if var label = try LabelRecord.fetchOne(db, key: ["accountID": accountID, "labelID": labelID]) {
                label.threadsUnread = change.threadsUnread ?? label.threadsUnread
                label.threadsTotal = change.threadsTotal ?? label.threadsTotal
                try label.update(db)
            }
        }
    }

    /// Actions Gmail hasn't accepted yet, oldest first.
    public func pendingActions() throws -> [PendingAction] {
        try writer.read { db in try PendingAction.unsent.order(Column("id")).fetchAll(db) }
    }

    // MARK: Unread count

    /// Stores Gmail's Inbox unread count and forgets sent actions it already includes.
    public func setInboxUnread(_ count: Int, for accountID: String, fetchedAfter start: Date) throws {
        try writer.write { db in
            var record = try SyncStateRecord.fetchOne(db, key: accountID) ?? SyncStateRecord(accountID: accountID)
            record.inboxUnread = count
            try record.save(db)
            try PendingAction.filter(Column("accountID") == accountID && Column("sentAt") != nil && Column("sentAt") < start).deleteAll(db)
        }
    }

    /// Unread Inbox conversations: Gmail's last count plus changes Gmail hadn't counted yet, or the cache's count before the first sync.
    public static func inboxUnread(_ db: Database, accountID: String) throws -> Int {
        let messages = { (threads: Set<String>?) in
            var request = CachedMessage.filter(Column("accountID") == accountID)
            if let threads { request = request.filter(threads.contains(Column("threadID"))) }
            return try request.fetchAll(db)
        }
        guard let server = try SyncStateRecord.fetchOne(db, key: accountID)?.inboxUnread else {
            return unreadInboxThreads(try messages(nil))
        }
        let actions = try PendingAction.filter(Column("accountID") == accountID).order(Column("id")).fetchAll(db)
        guard !actions.isEmpty else { return server }
        let local = try messages(Set(actions.flatMap(\.threadIDs)))
        var before = Dictionary(local.map { ($0.messageID, $0) }, uniquingKeysWith: { a, _ in a })
        for action in actions.reversed() {
            for change in action.changes.reversed() {
                guard var message = before[change.messageID] else { continue }
                message.labelIDs = change.inverted.applied(to: message.labelIDs)
                before[change.messageID] = message
            }
        }
        return max(server + unreadInboxThreads(local) - unreadInboxThreads(Array(before.values)), 0)
    }

    /// Gmail's rule: threads with an Inbox message and an unread message, ignoring Bin and Spam.
    static func unreadInboxThreads(_ messages: [CachedMessage]) -> Int {
        let visible = messages.filter { !$0.has("TRASH") && !$0.has("SPAM") }
        return Dictionary(grouping: visible, by: \.threadID).values.filter { thread in
            thread.contains { $0.has("INBOX") } && thread.contains(where: \.isUnread)
        }.count
    }
}
