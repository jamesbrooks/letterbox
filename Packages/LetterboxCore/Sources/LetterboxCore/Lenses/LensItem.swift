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

/// One thing a lens folder shows as a row: a pull request, a build branch or a Jira issue across all its emails and threads.
public struct LensItem: Sendable, Hashable, Identifiable {
    public struct Entry: Sendable, Hashable {
        public var date: Date
        public var kind: LensEvent.Kind
        public var actor: String
        public var isMe: Bool
        public var accountID: String
        public var messageID: String
        public var isUnread: Bool
        public var event: LensEvent?
        /// For a task, whether the change named you as the assignee.
        public var assigneeIsMe = false

        /// "Mia Torres approved", "CI failed on 9b1e3d7", "Sam Lee moved it In Review → Done".
        public var line: String {
            let who = isMe ? "You" : (actor.isEmpty ? "Someone" : actor)
            switch event?.lens {
            case .builds?:
                let run = event?.workflow ?? "Pipeline"
                let commit = event?.commit.map { " on \($0.prefix(7))" } ?? ""
                switch kind {
                case .buildPassed: return "\(run) passed\(commit)"
                case .buildStopped: return "\(run) stopped\(commit)"
                default: return "\(run) failed\(commit)"
                }
            case .tasks?:
                if kind == .digest { return event?.title ?? "Digest" }
                return "\(who) \(taskVerb)"
            case .orders?:
                return Self.orderLine(kind)
            default:
                return "\(who) \(Self.verb(kind))"
            }
        }

        /// "In Review → Done", for a status change.
        public var statusChange: String? {
            guard kind == .statusChanged, let to = event?.toStatus else { return nil }
            return event?.fromStatus.map { "\($0) → \(to)" } ?? to
        }

        private var taskVerb: String {
            switch kind {
            case .statusChanged: return statusChange.map { "moved it \($0)" } ?? "changed the status"
            case .assigned:
                if assigneeIsMe { return "assigned it to you" }
                return event?.assignee.map { $0 == "Unassigned" ? "unassigned it" : "assigned it to \($0)" } ?? "changed the assignee"
            case .mentioned: return "mentioned you"
            case .commented: return "commented"
            case .created: return "created it"
            case .resolved: return event?.provider == .asana ? "completed it" : "resolved it"
            case .reopened: return "reopened it"
            case .shared: return "shared it with you"
            default: return "updated it"
            }
        }

        static func orderLine(_ kind: LensEvent.Kind) -> String {
            switch kind {
            case .ordered: "Order confirmed"
            case .shipped: "Shipped"
            case .outForDelivery: "Out for delivery"
            case .delivered: "Delivered"
            case .cancelled: "Cancelled"
            case .refunded: "Refunded"
            default: "Order update"
            }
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
            default: "updated it"
            }
        }
    }

    /// A line of the card's timeline; runs of task comments share one.
    public struct TimelineLine: Sendable, Hashable, Identifiable {
        public var id: String
        public var text: String
        public var date: Date
        public var isUnread: Bool
    }

    public struct Thread: Sendable, Hashable {
        public var accountID: String
        public var threadID: String
        public var newestMessageID: String
    }

    public enum Role: Sendable, Hashable {
        case author, reviewer, watching, assignee, mentioned
    }

    public var key: String
    public var lens: LensKind
    public var provider: LensProvider
    /// The repo, for Jira the site's host, for Asana `app.asana.com`.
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
    public var branch: String?
    /// The Jira key, such as `ABC-12`.
    public var issue: String?
    /// The Jira status the emails last showed.
    public var status: String?
    public var assignee: String?
    public var streak: BuildStreak?
    /// An order's merchant, number, items, arrival and links across its emails.
    public var order: OrderInfo?
    /// When an order's delivered email came.
    public var deliveredOn: Date?
    /// An Asana task's project, id, due date and link across its emails.
    public var task: TaskInfo?

    public var isDigest: Bool { key == AsanaLens.digestKey }

    public var id: String { key }
    public var emailCount: Int { events.count }
    public var isUnread: Bool { events.contains(where: \.isUnread) }
    public var latest: Entry { events[events.count - 1] }
    public var date: Date { latest.date }
    /// The item waits on you; the group says so in state order, a marker on the row in recent order.
    public var needsYou: Bool { [.needsYou, .assignedToYou, .mentioned].contains(group) }

    /// The row's bold line.
    public var heading: String {
        switch lens {
        case .pullRequests: title
        case .builds: "\(repo) · \(branch ?? title)"
        case .tasks:
            if isDigest { "Asana digests" } else if provider == .asana { title.isEmpty ? "Untitled task" : title } else { [issue, title.isEmpty ? nil : title].compactMap { $0 }.joined(separator: " ") }
        case .orders: order?.merchant ?? repo
        }
    }

    public var stateTitle: String {
        switch state {
        case .open: isDigest ? "Digest" : lens == .tasks ? jiraStatus ?? "Open" : "Open"
        case .merged: "Merged"
        case .declined: provider == .github ? "Closed" : "Declined"
        case .failing: "Failed"
        case .passing: "Passed"
        case .done: provider == .asana ? "Completed" : jiraStatus ?? "Done"
        case .ordered: "Ordered"
        case .shipped: "Shipped"
        case .outForDelivery: "Out for delivery"
        case .delivered: "Delivered"
        case .cancelled: events.last { OrderLens.state(for: $0.kind) != nil }?.kind == .refunded ? "Refunded" : "Cancelled"
        }
    }

    /// The emailed status when it agrees with the folded state.
    private var jiraStatus: String? {
        guard let status, JiraLens.isDone(status) == (state == .done) else { return nil }
        return status
    }

    /// `repo · 3 emails`, the build streak, or a task's source, project, due date and assignee.
    public var detailLine: String { detail(now: .now) }

    public func detail(now: Date) -> String {
        let emails = "\(emailCount) \(emailCount == 1 ? "email" : "emails")"
        switch lens {
        case .builds:
            return streak?.line(now: now) ?? emails
        case .tasks:
            if isDigest { return emails }
            return [provider.name, task?.project, dueLine, assigneeLine, emails].compactMap { $0 }.joined(separator: " · ")
        case .orders:
            return order?.summary ?? emails
        case .pullRequests:
            let base = "\(repo) · \(emails)"
            guard let summary = live?.summary, !summary.isEmpty else { return base }
            return base + " · " + summary
        }
    }

    /// "Assigned to you", "Assigned to Mia Torres", "Unassigned".
    public var assigneeLine: String? {
        role == .assignee ? "Assigned to you" : assignee.map { $0 == "Unassigned" ? $0 : "Assigned to \($0)" }
    }

    /// "Due Dec 17", when an Asana email gave the date.
    public var dueLine: String? {
        task?.due.map { "Due \($0)" }
    }

    /// The row's snippet: the latest event, or for Jira the latest status change.
    public var snippetLine: String { snippet(now: .now) }

    /// For an order, when it arrives or arrived, then the latest email.
    public func snippet(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if lens == .orders {
            return [arrivalLine(now: now, calendar: calendar, locale: locale), latest.line].compactMap { $0 }.joined(separator: " · ")
        }
        if lens == .tasks, let change = events.last(where: { $0.statusChange != nil }) {
            return change.statusChange! + (change.messageID == latest.messageID ? "" : " · " + latest.line)
        }
        return latest.line
    }

    /// "Arrives Thursday" while on its way, "Delivered 18 Dec" once delivered.
    public func arrivalLine(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        guard lens == .orders else { return nil }
        if state == .delivered { return deliveredOn.map { "Delivered \(OrderDates.dayMonth($0, calendar: calendar, locale: locale))" } }
        guard !state.isDone, let arrives = order?.arrives else { return nil }
        return OrderDates.arrivalLine(arrives, now: now, calendar: calendar, locale: locale)
    }

    /// The pill's short detail outside lens folders: "Arrives Thu" for an order on its way, "Due Dec 17" for a task.
    public func inlineDetail(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        switch lens {
        case .orders:
            guard !state.isDone, let arrives = order?.arrives else { return nil }
            return OrderDates.arrivalLine(arrives, now: now, short: true, calendar: calendar, locale: locale)
        case .tasks: return state.isDone ? nil : dueLine
        case .pullRequests, .builds: return nil
        }
    }

    /// The inline pill: the state, then its short detail.
    public func inlinePill(now: Date = .now) -> String {
        [stateTitle, inlineDetail(now: now)].compactMap { $0 }.joined(separator: " · ")
    }

    /// The card's timeline, newest first; consecutive task comments fold into one line.
    public var timeline: [TimelineLine] {
        var lines: [TimelineLine] = []
        var run: [Entry] = []
        func flush() {
            guard let last = run.last else { return }
            if run.count == 1 {
                lines.append(TimelineLine(id: last.messageID, text: last.line, date: last.date, isUnread: last.isUnread))
            } else {
                var names: [String] = []
                for entry in run.reversed() where !names.contains(entry.isMe ? "You" : entry.actor) { names.append(entry.isMe ? "You" : entry.actor) }
                let who = names.count == 1 ? names[0] : names.count == 2 ? "\(names[0]) and \(names[1])" : "\(names[0]) and \(names.count - 1) others"
                lines.append(TimelineLine(id: last.messageID, text: "\(who) commented (\(run.count))", date: last.date, isUnread: run.contains(where: \.isUnread)))
            }
            run = []
        }
        for entry in events {
            if lens == .tasks, entry.kind == .commented {
                run.append(entry)
            } else {
                flush()
                lines.append(TimelineLine(id: entry.messageID, text: entry.line, date: entry.date, isUnread: entry.isUnread))
            }
        }
        flush()
        return lines.reversed()
    }

    /// The item with a newer stored record applied, so an open card follows live refreshes.
    public func with(_ record: LensItemRecord?, now: Date = .now) -> LensItem {
        guard let record, record.key == key else { return self }
        var item = self
        item.state = record.effectiveState
        item.live = record.live
        item.group = Self.group(lens: lens, state: item.state, role: role, entries: events, live: record.currentLive, now: now)
        return item
    }

    public var url: URL? {
        switch (lens, provider) {
        case (.orders, _): (order?.orderURL ?? order?.trackingURL).flatMap(URL.init(string:))
        case (.tasks, .asana): task?.url.flatMap(URL.init(string:))
        case (.tasks, _): issue.flatMap { URL(string: "https://\(repo)/browse/\($0)") }
        case (.builds, .bitbucket): URL(string: "https://bitbucket.org/\(repo)/pipelines")
        case (.builds, _):
            URL(string: "https://github.com/\(repo)/actions?query=" + ("branch:" + (branch ?? "")).addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)
        case (_, .bitbucket): URL(string: "https://bitbucket.org/\(repo)/pull-requests/\(number)")
        case (_, _): URL(string: "https://github.com/\(repo)/pull/\(number)")
        }
    }

    /// What the card's Open button and help text call the item.
    public var noun: String {
        switch lens {
        case .pullRequests: "pull request"
        case .builds: "branch's builds"
        case .tasks: provider == .asana ? "task" : "issue"
        case .orders: "order"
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
            let actor = last.lens == .tasks ? taskActor(message.fromName) : message.fromName
            let event = message.lensEvent
            return Entry(date: message.date, kind: event?.kind ?? .other, actor: actor, isMe: me.isMe(actor), accountID: message.accountID, messageID: message.messageID,
                         isUnread: message.isUnread, event: event, assigneeIsMe: event.map { $0.lens == .tasks && ($0.mine || $0.assignee.map(me.isMe) == true) } ?? false)
        }
        var threads: [Thread] = []
        for message in sorted.reversed() where !threads.contains(where: { $0.accountID == message.accountID && $0.threadID == message.threadID }) {
            threads.append(Thread(accountID: message.accountID, threadID: message.threadID, newestMessageID: message.messageID))
        }
        let state = record?.effectiveState ?? fold.state
        let role = role(lens: last.lens, events: events, entries: entries)
        let assigned = entries.last { $0.kind == .assigned || $0.event?.assignee != nil }
        return LensItem(
            key: key, lens: last.lens, provider: last.provider, repo: last.repo, number: last.number,
            title: fold.title, state: state, role: role, events: entries, threads: threads,
            group: group(lens: last.lens, state: state, role: role, entries: entries, live: record?.currentLive, now: now), live: record?.live,
            branch: last.branch, issue: last.issue, status: events.last { $0.toStatus != nil }?.toStatus,
            assignee: assigned.flatMap { $0.assigneeIsMe ? "You" : $0.event?.assignee },
            streak: last.lens == .builds ? BuildStreak(entries.map { ($0.kind, $0.date) }) : nil,
            order: last.lens == .orders ? OrderInfo.merged(events.compactMap(\.order)) : nil,
            deliveredOn: last.lens == .orders ? entries.last { $0.kind == .delivered }?.date : nil,
            task: last.provider == .asana ? TaskInfo.merged(events.compactMap(\.task)) : nil
        )
    }

    /// "Mia Torres (Jira)" and "Mia Torres via Asana" are Mia Torres.
    static func taskActor(_ name: String) -> String {
        if name.hasSuffix(" (Jira)") { return String(name.dropLast(7)) }
        if name.hasSuffix(" via Asana") { return String(name.dropLast(10)) }
        return name
    }

    static func role(lens: LensKind, events: [LensEvent], entries: [Entry]) -> Role {
        switch lens {
        case .builds, .orders: return .watching
        case .tasks:
            let assigned = entries.last { $0.kind == .assigned || $0.event?.assignee != nil || $0.assigneeIsMe }
            if assigned?.assigneeIsMe == true { return .assignee }
            return entries.contains { $0.kind == .mentioned } ? .mentioned : .watching
        case .pullRequests: break
        }
        if events.contains(where: \.mine) { return .author }
        if zip(events, entries).contains(where: { ($0.kind == .opened || $0.kind == .updated) && $1.isMe }) { return .author }
        if entries.contains(where: { $0.kind == .reviewRequested }) { return .reviewer }
        if entries.contains(where: { $0.isMe && [.approved, .changesRequested, .commented].contains($0.kind) }) { return .reviewer }
        // A change request on a PR you weren't asked to review is most likely on yours.
        if entries.contains(where: { $0.kind == .changesRequested && !$0.isMe }) { return .author }
        return .watching
    }

    static func group(lens: LensKind = .pullRequests, state: LensState, role: Role, entries: [Entry], live: LivePullRequest? = nil, now: Date) -> DayGroup {
        if state.isDone {
            let last = entries.last?.date ?? .distantPast
            return now.timeIntervalSince(last) <= 7 * 86400 ? .doneThisWeek : .doneEarlier
        }
        switch lens {
        case .builds: return state == .passing ? .passing : .failing
        case .tasks:
            if entries.last?.event?.kind == .digest { return .digests }
            return role == .assignee ? .assignedToYou : role == .mentioned ? .mentioned : .otherOpen
        case .orders: return state == .ordered ? .orderPlaced : .onTheWay
        case .pullRequests: break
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
        case .watching, .assignee, .mentioned:
            break
        }
        return .waitingOnOthers
    }
}
