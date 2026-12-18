import Foundation

/// Lens mail by item key and by thread, built once from rows already read so list rows can find their item without parsing.
public struct LensIndex: Sendable {
    public static let empty = LensIndex(messages: [])

    /// Every message of each item.
    let byKey: [String: [CachedMessage]]
    /// Each thread's item keys and kinds, newest message first.
    let byThread: [String: [(key: String, lens: LensKind)]]

    public init(messages: [CachedMessage]) {
        let lensMail = messages.filter { $0.lensKey != nil && $0.lensEvent != nil }
        byKey = Dictionary(grouping: lensMail, by: { $0.lensKey! })
        var byThread: [String: [(key: String, lens: LensKind)]] = [:]
        for message in lensMail.sorted(by: { $0.date > $1.date }) {
            let thread = "\(message.accountID)/\(message.threadID)"
            if byThread[thread]?.contains(where: { $0.key == message.lensKey! }) == true { continue }
            byThread[thread, default: []].append((message.lensKey!, message.lensEvent!.lens))
        }
        self.byThread = byThread
    }

    var isEmpty: Bool { byKey.isEmpty }
}

extension Conversation {
    /// The rows with `inlineLens` set where a thread's mail belongs to an item of one of `kinds`; `extra` adds fetched label pages the cache doesn't hold.
    public static func withInlineLenses(_ conversations: [Conversation], kinds: Set<LensKind>, index: LensIndex, extra: LensIndex = .empty,
                                        records: [String: LensItemRecord], me: LensIdentity, now: Date = .now) -> [Conversation] {
        guard !kinds.isEmpty, !index.isEmpty || !extra.isEmpty else { return conversations }
        var built: [String: LensItem?] = [:]
        func item(_ key: String) -> LensItem? {
            if let found = built[key] { return found }
            var messages = index.byKey[key] ?? []
            if let more = extra.byKey[key] {
                let known = Set(messages.map(\.id))
                messages += more.filter { !known.contains($0.id) }
            }
            let item = LensItem.item(key: key, messages: messages, record: records[key], me: me, now: now)
            built[key] = item
            return item
        }
        return conversations.map { conversation in
            guard conversation.lens == nil else { return conversation }
            let thread = "\(conversation.accountID)/\(conversation.threadID)"
            let keys = (index.byThread[thread] ?? []) + (extra.byThread[thread] ?? [])
            guard let key = keys.first(where: { kinds.contains($0.lens) })?.key else {
                if conversation.inlineLens == nil { return conversation }
                var bare = conversation
                bare.inlineLens = nil
                return bare
            }
            var decorated = conversation
            decorated.inlineLens = item(key)
            return decorated
        }
    }
}
