import Foundation

public enum Mailbox: String, CaseIterable, Hashable, Sendable {
    case inbox, sent, drafts, flagged

    public var labelID: String {
        switch self {
        case .inbox: "INBOX"
        case .sent: "SENT"
        case .drafts: "DRAFT"
        case .flagged: "STARRED"
        }
    }

    public var title: String {
        switch self {
        case .inbox: "Inbox"
        case .sent: "Sent"
        case .drafts: "Drafts"
        case .flagged: "Flagged"
        }
    }
}

public struct Conversation: Identifiable, Hashable, Sendable {
    public var accountID: String
    public var threadID: String
    public var message: CachedMessage
    public var count: Int
    public var isUnread: Bool
    public var isFlagged = false
    public var sender: String
    /// The oldest unread message, captured before opening marks the thread read.
    public var firstUnreadMessageID: String?
    /// The newest code in the thread, for the list's Copy chip.
    public var code: String?
    /// The newest sign-in link in the thread when there's no code.
    public var signInLink: String?
    /// The lens item this row stands for, across all its threads; the row then shows the newest of its emails.
    public var lens: LensItem?
    /// Outside lens folders, the item of an inline lens this thread's mail belongs to; the row stays a thread.
    public var inlineLens: LensItem?

    public var id: String { lens.map { "lens/\($0.key)" } ?? "\(accountID)/\(threadID)" }
    public var date: Date { message.date }
    public var subject: String { message.subject.isEmpty ? "(No Subject)" : message.subject }
    public var snippet: String { message.snippet }

    /// One row per thread that has `labelID`, showing its newest message with that label.
    public static func build(from messages: [CachedMessage], labelID: String, accountIDs: Set<String>? = nil) -> [Conversation] {
        let hidden = ["TRASH", "SPAM"].filter { $0 != labelID }
        let scoped = (accountIDs.map { ids in messages.filter { ids.contains($0.accountID) } } ?? messages)
            .filter { message in !hidden.contains(where: message.labelIDs.contains) }
        let threads = Dictionary(grouping: scoped) { ThreadKey(accountID: $0.accountID, threadID: $0.threadID) }
        let showRecipients = labelID == "SENT" || labelID == "DRAFT"
        return threads.compactMap { key, messages -> Conversation? in
            guard let newest = messages.filter({ $0.has(labelID) }).max(by: { $0.date < $1.date }) else { return nil }
            let counted = labelID == "DRAFT" ? messages : messages.filter { !$0.has("DRAFT") }
            let sender: String
            if showRecipients {
                let names = newest.to.map { $0.name.map(Self.shortName) ?? $0.address }
                sender = names.isEmpty ? "No Recipients" : "To: " + names.joined(separator: ", ")
            } else {
                sender = newest.fromName.isEmpty ? "Unknown Sender" : newest.fromName
            }
            let coded = messages.filter(\.hasCode).max { $0.date < $1.date }
            return Conversation(
                accountID: key.accountID,
                threadID: key.threadID,
                message: newest,
                count: max(counted.count, 1),
                isUnread: messages.contains { $0.isUnread },
                isFlagged: messages.contains { $0.has("STARRED") },
                sender: sender,
                firstUnreadMessageID: counted.filter(\.isUnread).min { $0.date < $1.date }?.messageID,
                code: coded?.code,
                signInLink: coded?.code == nil ? coded?.signInLink : nil
            )
        }
        .sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }

    /// One row for a lens item: its newest email, every email counted.
    public static func lensRow(_ item: LensItem, messages: [CachedMessage]) -> Conversation {
        let newest = messages.max { $0.date == $1.date ? $0.messageID < $1.messageID : $0.date < $1.date }!
        return Conversation(
            accountID: newest.accountID,
            threadID: newest.threadID,
            message: newest,
            count: item.emailCount,
            isUnread: item.isUnread,
            isFlagged: messages.contains { $0.has("STARRED") },
            sender: item.heading,
            firstUnreadMessageID: messages.filter(\.isUnread).min { $0.date < $1.date }?.messageID,
            lens: item
        )
    }

    /// A lens folder's rows: an item per lens key, then the rest as ordinary threads.
    /// `labels` are each account's label ids in the folder; mail of lenses the folder's `lens` doesn't show lists as threads.
    public static func buildLens(from messages: [CachedMessage], labels: [String: Set<String>], records: [String: LensItemRecord], me: LensIdentity, lens: LensKind? = nil, now: Date = .now) -> (items: [Conversation], others: [Conversation]) {
        let inFolder = messages.filter { message in
            guard let ids = labels[message.accountID], !message.has("TRASH"), !message.has("SPAM") else { return false }
            return message.labelIDs.contains(where: ids.contains)
        }
        let shown = lens?.shows
        let isItem = { (message: CachedMessage) in message.lensKey != nil && (shown.map { kinds in message.lensEvent.map { kinds.contains($0.lens) } ?? false } ?? true) }
        let lensMessages = inFolder.filter(isItem)
        let byKey = Dictionary(grouping: lensMessages, by: { $0.lensKey! })
        let items = LensItem.build(from: lensMessages, records: records, me: me, now: now).compactMap { item in
            byKey[item.key].map { lensRow(item, messages: $0) }
        }
        let rest = inFolder.filter { !isItem($0) }
        let others = labels.sorted { $0.key < $1.key }.flatMap { accountID, ids in ids.sorted().flatMap { build(from: rest, labelID: $0, accountIDs: [accountID]) } }
        var seen = Set<String>()
        return (items, others.filter { seen.insert($0.id).inserted }.sorted { $0.date > $1.date })
    }

    static func shortName(_ name: String) -> String {
        name.split(separator: " ").first.map(String.init) ?? name
    }

    private struct ThreadKey: Hashable {
        var accountID: String
        var threadID: String
    }
}

/// Conversations for every unified mailbox, built off the main actor whenever the cache changes.
public struct MailSnapshot: Sendable {
    public static let empty = MailSnapshot(messages: [])

    public let messageCount: Int
    /// Every cached message, for labels kept in the cache.
    public let messages: [CachedMessage]
    /// Lens items' stored state, by key.
    public let lensRecords: [String: LensItemRecord]
    /// Lens mail by item and by thread, for inline lenses.
    public let lensIndex: LensIndex
    private let mailboxes: [Mailbox: [Conversation]]

    public init(messages: [CachedMessage], lensRecords: [String: LensItemRecord] = [:]) {
        messageCount = messages.count
        self.messages = messages
        self.lensRecords = lensRecords
        lensIndex = LensIndex(messages: messages)
        var mailboxes: [Mailbox: [Conversation]] = [:]
        for mailbox in Mailbox.allCases {
            mailboxes[mailbox] = Conversation.build(from: messages, labelID: mailbox.labelID)
        }
        self.mailboxes = mailboxes
    }

    public func conversations(_ mailbox: Mailbox, accountID: String?) -> [Conversation] {
        let all = mailboxes[mailbox] ?? []
        guard let accountID else { return all }
        return all.filter { $0.accountID == accountID }
    }

    public func unreadCount(_ mailbox: Mailbox, accountID: String?) -> Int {
        conversations(mailbox, accountID: accountID).reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
    }
}
