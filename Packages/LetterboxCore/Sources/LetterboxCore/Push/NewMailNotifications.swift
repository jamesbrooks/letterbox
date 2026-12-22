import Foundation

/// One alert to post: a single message, or a summary when a burst arrives.
public struct MailNotification: Equatable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String
    public var body: String
    public var accountID: String?
    public var threadID: String?
    /// What the notification's Copy action copies.
    public var signIn: SignIn?

    /// The list row a click on this notification selects, if it's about one conversation.
    public var conversationID: String? {
        guard let accountID, let threadID else { return nil }
        return "\(accountID)/\(threadID)"
    }
}

/// Picks which newly arrived messages deserve an alert and shapes the alerts.
public enum NewMailNotifications {
    public static let burstLimit = 5

    /// Messages still unread in Inbox, not in Bin or Spam, and not written by James.
    public static func select(_ messages: [CachedMessage], myAddresses: Set<String>) -> [CachedMessage] {
        let mine = Set(myAddresses.map { $0.lowercased() })
        return messages
            .filter { $0.has("INBOX") && $0.isUnread && !$0.has("SENT") && !$0.has("DRAFT") && !$0.has("TRASH") && !$0.has("SPAM") }
            .filter { !mine.contains($0.fromAddress.lowercased()) }
            .sorted { $0.date > $1.date }
    }

    public static func plan(_ messages: [CachedMessage], accountNames: [String: String] = [:]) -> [MailNotification] {
        guard !messages.isEmpty else { return [] }
        if messages.count > burstLimit {
            let coded = messages.filter { $0.signIn != nil }
            if !coded.isEmpty {
                // Codes keep their own alert, so their Copy action survives a burst.
                return coded.map(single) + plan(messages.filter { $0.signIn == nil }, accountNames: accountNames)
            }
            var senders: [String] = []
            for message in messages where !senders.contains(sender(message)) { senders.append(sender(message)) }
            let shown = senders.prefix(3).joined(separator: ", ")
            let rest = senders.count - min(senders.count, 3)
            let accounts = Set(messages.map(\.accountID))
            return [MailNotification(
                id: "summary/\(messages[0].id)",
                title: "\(messages.count) new messages",
                subtitle: accounts.count == 1 ? accountNames[messages[0].accountID] ?? "" : "",
                body: rest > 0 ? "From \(shown) and \(rest) more" : "From \(shown)",
                accountID: nil,
                threadID: nil
            )]
        }
        return messages.map(single)
    }

    static func single(_ message: CachedMessage) -> MailNotification {
        MailNotification(
            id: message.id,
            title: sender(message),
            subtitle: message.subject.isEmpty ? "(No Subject)" : message.subject,
            body: body(message),
            accountID: message.accountID,
            threadID: message.threadID,
            signIn: message.signIn
        )
    }

    /// The snippet, led by the code when the snippet doesn't already show it.
    static func body(_ message: CachedMessage) -> String {
        guard let code = message.code else { return message.snippet }
        let shown = CodeDetector.display(code)
        if message.snippet.contains(shown) || message.snippet.contains(code) { return message.snippet }
        return message.snippet.isEmpty ? "Code \(shown)" : "Code \(shown)\n\(message.snippet)"
    }

    static func sender(_ message: CachedMessage) -> String {
        message.fromName.isEmpty ? (message.fromAddress.isEmpty ? "Unknown sender" : message.fromAddress) : message.fromName
    }
}
