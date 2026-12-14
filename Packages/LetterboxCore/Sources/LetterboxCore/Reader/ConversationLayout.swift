import Foundation

/// How a thread is shown in the reader; chosen per thread so digest modes can be added later.
public enum ConversationPresentation: Sendable, Equatable {
    /// Mail.app's stack: every message as a full card.
    case mailStack

    public static func choose(for conversation: Conversation, messages: [CachedMessage]) -> ConversationPresentation {
        .mailStack
    }
}

/// Card order and the card a thread opens at, as Mail does.
public enum ConversationLayout {
    /// The thread's messages for the reader: drafts only when the opened row is that draft.
    public static func visible(_ thread: [CachedMessage], opened: CachedMessage) -> [CachedMessage] {
        let chronological = thread.sorted { $0.date == $1.date ? $0.messageID < $1.messageID : $0.date < $1.date }
        let visible = chronological.filter { !$0.has("DRAFT") || $0.messageID == opened.messageID }
        return visible.isEmpty ? [opened] : visible
    }

    public static func ordered(_ messages: [CachedMessage], newestFirst: Bool) -> [CachedMessage] {
        let chronological = messages.sorted { $0.date == $1.date ? $0.messageID < $1.messageID : $0.date < $1.date }
        return newestFirst ? chronological.reversed() : chronological
    }

    /// A draft opened from Drafts, else the oldest unread message when the row was opened, else the newest.
    public static func initialTarget(_ messages: [CachedMessage], opened: CachedMessage, firstUnreadID: String?) -> CachedMessage? {
        let chronological = ordered(messages, newestFirst: false)
        if opened.has("DRAFT"), let draft = chronological.first(where: { $0.messageID == opened.messageID }) { return draft }
        if let firstUnreadID, let unread = chronological.first(where: { $0.messageID == firstUnreadID }) { return unread }
        return chronological.last
    }
}
