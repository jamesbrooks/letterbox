import Foundation
import GRDB

/// Who "you" are in lens mail: the display names of the config's identities, since both services put the actor's name in From.
public struct LensIdentity: Sendable, Equatable {
    public var names: Set<String>

    public init(names: [String]) {
        self.names = Set(names.map { $0.lowercased() }.filter { !$0.isEmpty })
    }

    public init(config: AppConfig) {
        self.init(names: config.accounts.flatMap { $0.identities.map(\.name) })
    }

    public func isMe(_ name: String) -> Bool {
        names.contains(name.lowercased())
    }
}

/// An item's state kept in the cache, so the list never folds or parses on a read; live state from the services belongs here too.
public struct LensItemRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "lensItem"
    public var key: String
    public var lens: LensKind
    public var state: LensState
    public var title: String
    public var updated: Date
    /// The state auto-archive last acted on, so it acts once per state.
    public var autoArchived: LensState?
    /// What Bitbucket or GitHub last said.
    public var live: LivePullRequest?

    /// Live state that was fetched after the newest email; older live state gives way to the emails.
    public var currentLive: LivePullRequest? {
        live.flatMap { $0.fetched >= updated ? $0 : nil }
    }

    public var effectiveState: LensState { currentLive?.state ?? state }
}

/// One thing a lens folder shows as a row: a pull request across all its emails and threads.
public struct LensItem: Sendable, Hashable, Identifiable {
    public struct Entry: Sendable, Hashable {
        public var date: Date
        public var kind: LensEvent.Kind
        public var actor: String
        public var isMe: Bool
        public var accountID: String
        public var messageID: String
        public var isUnread: Bool

        /// "Mia Torres approved", or "You approved".
        public var line: String {
            let who = isMe ? "You" : (actor.isEmpty ? "Someone" : actor)
            return "\(who) \(Self.verb(kind))"
        }

        static func verb(_ kind: LensEvent.Kind) -> String {
            switch kind {
            case .opened: "opened it"
            case .reviewRequested: "asked for your review"
            case .commented: "commented"
            case .approved: "approved"
            case .unapproved: "withdrew approval"
            case .changesRequested: "requested changes"
            case .updated: "pushed changes"
            case .merged: "merged it"
            case .declined: "closed it"
            case .reopened: "reopened it"
            case .other: "updated it"
            }
        }
    }

    public struct Thread: Sendable, Hashable {
        public var accountID: String
        public var threadID: String
        public var newestMessageID: String
    }

    public enum Role: Sendable, Hashable {
        case author, reviewer, watching
    }

    public var key: String
    public var lens: LensKind
    public var provider: LensProvider
    public var repo: String
    public var number: Int
    public var title: String
    public var state: LensState
    public var role: Role
    /// Events oldest first.
    public var events: [Entry]
    public var threads: [Thread]
    public var group: DayGroup
    /// The last live state, shown in the card even while a newer email waits for a refresh.
    public var live: LivePullRequest?

    public var id: String { key }
    public var emailCount: Int { events.count }
    public var isUnread: Bool { events.contains(where: \.isUnread) }
    public var latest: Entry { events[events.count - 1] }
    public var date: Date { latest.date }

    public var stateTitle: String {
        switch state {
        case .open: "Open"
        case .merged: "Merged"
        case .declined: provider == .github ? "Closed" : "Declined"
        }
    }

    /// `repo · 3 emails`
    public var detailLine: String {
        let base = "\(repo) · \(emailCount) \(emailCount == 1 ? "email" : "emails")"
        guard let summary = live?.summary, !summary.isEmpty else { return base }
        return base + " · " + summary
    }

    /// The item with a newer stored record applied, so an open card follows live refreshes.
    public func with(_ record: LensItemRecord?, now: Date = .now) -> LensItem {
        guard let record, record.key == key else { return self }
        var item = self
        item.state = record.effectiveState
        item.live = record.live
        item.group = Self.group(state: item.state, role: role, entries: events, live: record.currentLive, now: now)
        return item
    }

    public var url: URL? {
        switch provider {
        case .bitbucket: URL(string: "https://bitbucket.org/\(repo)/pull-requests/\(number)")
        case .github: URL(string: "https://github.com/\(repo)/pull/\(number)")
        }
    }

    /// Items from messages that carry lens events; `records` supply the stored state where the cache has the item.
    public static func build(from messages: [CachedMessage], records: [String: LensItemRecord] = [:], me: LensIdentity, now: Date = .now) -> [LensItem] {
        let byKey = Dictionary(grouping: messages.filter { $0.lensKey != nil }, by: { $0.lensKey! })
        return byKey.compactMap { key, messages in item(key: key, messages: messages, record: records[key], me: me, now: now) }
            .sorted { $0.date == $1.date ? $0.key < $1.key : $0.date > $1.date }
    }

    static func item(key: String, messages: [CachedMessage], record: LensItemRecord?, me: LensIdentity, now: Date) -> LensItem? {
        let sorted = messages.sorted { $0.date == $1.date ? $0.messageID < $1.messageID : $0.date < $1.date }
        let events = sorted.compactMap(\.lensEvent)
        guard let last = events.last, let fold = Lenses.fold(events) else { return nil }
        let entries = sorted.map { message in
            Entry(date: message.date, kind: message.lensEvent?.kind ?? .other, actor: message.fromName, isMe: me.isMe(message.fromName), accountID: message.accountID, messageID: message.messageID, isUnread: message.isUnread)
        }
        var threads: [Thread] = []
        for message in sorted.reversed() where !threads.contains(where: { $0.accountID == message.accountID && $0.threadID == message.threadID }) {
            threads.append(Thread(accountID: message.accountID, threadID: message.threadID, newestMessageID: message.messageID))
        }
        let state = record?.effectiveState ?? fold.state
        let role = role(events: events, entries: entries)
        return LensItem(
            key: key, lens: last.lens, provider: last.provider, repo: last.repo, number: last.number,
            title: fold.title, state: state, role: role, events: entries, threads: threads,
            group: group(state: state, role: role, entries: entries, live: record?.currentLive, now: now), live: record?.live
        )
    }

    static func role(events: [LensEvent], entries: [Entry]) -> Role {
        if events.contains(where: \.mine) { return .author }
        if zip(events, entries).contains(where: { ($0.kind == .opened || $0.kind == .updated) && $1.isMe }) { return .author }
        if entries.contains(where: { $0.kind == .reviewRequested }) { return .reviewer }
        if entries.contains(where: { $0.isMe && [.approved, .changesRequested, .commented].contains($0.kind) }) { return .reviewer }
        // A change request on a PR you weren't asked to review is most likely on yours.
        if entries.contains(where: { $0.kind == .changesRequested && !$0.isMe }) { return .author }
        return .watching
    }

    static func group(state: LensState, role: Role, entries: [Entry], live: LivePullRequest? = nil, now: Date) -> DayGroup {
        if state.isDone {
            let last = entries.last?.date ?? .distantPast
            return now.timeIntervalSince(last) <= 7 * 86400 ? .doneThisWeek : .doneEarlier
        }
        if let group = live?.group() { return group }
        switch role {
        case .reviewer:
            let asked = entries.last { $0.kind == .reviewRequested }?.date
            let answered = entries.last { $0.isMe && ($0.kind == .approved || $0.kind == .changesRequested) }?.date
            if let asked, answered.map({ $0 < asked }) ?? true { return .needsYou }
        case .author:
            let verdict = entries.last { !$0.isMe && ($0.kind == .approved || $0.kind == .changesRequested) }
            let pushed = entries.last { $0.isMe && $0.kind == .updated }?.date
            if let verdict, verdict.kind == .changesRequested, pushed.map({ $0 < verdict.date }) ?? true { return .needsYou }
        case .watching:
            break
        }
        return .waitingOnOthers
    }
}
