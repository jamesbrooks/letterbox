import Foundation

/// One line of a folded thread: a message, or a circle standing for several.
public enum ThreadItem: Sendable, Equatable, Identifiable {
    case message(CachedMessage)
    case fold(id: String, count: Int)

    public var id: String {
        switch self {
        case .message(let message): message.messageID
        case .fold(let id, _): "fold-\(id)"
        }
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

    /// Messages open when a thread is selected: those unread then, else the one it opens at.
    public static func expanded(_ messages: [CachedMessage], unread: Set<String>, target: String?) -> Set<String> {
        var result = unread.intersection(messages.map(\.messageID))
        if result.isEmpty || messages.contains(where: { $0.messageID == target && $0.has("DRAFT") }), let target { result.insert(target) }
        return result
    }

    /// Each run of closed messages keeps its first and last in view; three or more between them fold.
    public static func folded(_ ids: [String], expanded: Set<String>) -> Set<String> {
        var result = Set<String>()
        for run in ids.split(whereSeparator: expanded.contains) where run.count >= 5 {
            result.formUnion(run.dropFirst().dropLast())
        }
        return result
    }

    public static func items(_ messages: [CachedMessage], folded: Set<String>) -> [ThreadItem] {
        var items: [ThreadItem] = []
        for message in messages {
            if !folded.contains(message.messageID) {
                items.append(.message(message))
            } else if case .fold(let id, let count) = items.last {
                items[items.count - 1] = .fold(id: id, count: count + 1)
            } else {
                items.append(.fold(id: message.messageID, count: 1))
            }
        }
        return items
    }

    /// Cards that hold a web view: those on screen plus one either side, or the target while none has reported yet.
    public static func live(ids: [String], visible: Set<String>, target: String?) -> Set<String> {
        var result = Set<String>()
        for (index, id) in ids.enumerated() where visible.contains(id) {
            result.insert(id)
            if index > 0 { result.insert(ids[index - 1]) }
            if index + 1 < ids.count { result.insert(ids[index + 1]) }
        }
        if result.isEmpty, let target, ids.contains(target) { result.insert(target) }
        return result
    }
}
