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
    /// Who the row names: the first recipient in Sent and Drafts, otherwise the sender.
    public var person = EmailAddress(name: nil, address: "")
    /// The oldest unread message, captured before opening marks the thread read.
    public var firstUnreadMessageID: String?
    /// The thread's newest message with a code or sign-in link.
    public var signInMessage: CachedMessage?

    public var id: String { "\(accountID)/\(threadID)" }
    public var date: Date { message.date }
    public var subject: String { message.subject.isEmpty ? "(No Subject)" : message.subject }
    public var snippet: String { message.snippet }
    public var circle: SenderCircle { SenderCircle(name: person.displayName, address: person.address) }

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
            return Conversation(
                accountID: key.accountID,
                threadID: key.threadID,
                message: newest,
                count: max(counted.count, 1),
                isUnread: messages.contains { $0.isUnread },
                isFlagged: messages.contains { $0.has("STARRED") },
                sender: sender,
                person: showRecipients ? newest.to.first ?? .init(name: nil, address: "") : .init(name: newest.fromName, address: newest.fromAddress),
                firstUnreadMessageID: counted.filter(\.isUnread).min { $0.date < $1.date }?.messageID,
                signInMessage: messages.filter { $0.signIn != nil }.max { $0.date < $1.date }
            )
        }
        .sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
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
    private let mailboxes: [Mailbox: [Conversation]]

    public init(messages: [CachedMessage]) {
        messageCount = messages.count
        self.messages = messages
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
