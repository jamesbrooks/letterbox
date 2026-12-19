import Foundation

/// A kind of notification mail a folder can say it holds; the config's `lens` value.
public enum LensKind: String, CaseIterable, Codable, Sendable {
    case pullRequests = "pull-requests"
    case builds
    case tasks
    case orders

    var lens: any Lens {
        switch self {
        case .pullRequests: PullRequestLens()
        case .builds: BuildLens()
        case .tasks: TaskLens()
        case .orders: OrderLens()
        }
    }

    /// The states `auto_archive` may name, by their config spelling.
    public var autoArchiveStates: [String: LensState] {
        switch self {
        case .pullRequests: ["merged": .merged, "declined": .declined, "closed": .declined, "passing": .passing]
        case .builds: ["passing": .passing]
        case .tasks: ["done": .done]
        case .orders: ["delivered": .delivered, "cancelled": .cancelled, "canceled": .cancelled]
        }
    }

    /// The items a folder with this lens lists; build mail sits with pull requests.
    public var shows: Set<LensKind> {
        switch self {
        case .pullRequests: [.pullRequests, .builds]
        case .builds: [.builds]
        case .tasks: [.tasks]
        case .orders: [.orders]
        }
    }
}

/// How a lens folder lists its items: grouped by who they wait on, or by their latest update; the config's `order` value.
public enum LensOrder: String, CaseIterable, Sendable {
    case state, recent
}

/// Where an item stands, folded from its events (and in L3 from live state).
public enum LensState: String, Codable, Sendable, CaseIterable {
    case open, merged, declined, failing, passing, done
    case ordered, shipped, outForDelivery, delivered, cancelled

    public var isDone: Bool { [.merged, .declined, .done, .delivered, .cancelled].contains(self) }
}

/// What the service behind an item is.
public enum LensProvider: String, Codable, Sendable {
    case bitbucket, github, jira, asana, shop

    public var name: String {
        switch self {
        case .bitbucket: "Bitbucket"
        case .github: "GitHub"
        case .jira: "Jira"
        case .asana: "Asana"
        case .shop: "Shop"
        }
    }
}

/// One email read as something that happened to an item; parsed once when the message is cached.
public struct LensEvent: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case opened, reviewRequested, commented, approved, unapproved, changesRequested, updated, merged, declined, reopened, other
        case buildFailed, buildPassed, buildStopped
        case created, statusChanged, assigned, mentioned, resolved
        case shared, digest
        case ordered, shipped, outForDelivery, delivered, cancelled, refunded
    }

    public var lens: LensKind
    public var kind: Kind
    public var provider: LensProvider
    /// The repo, for Jira the site's host, for Asana `app.asana.com`.
    public var repo: String
    public var number: Int
    public var title: String
    /// The email says it's about you: you wrote the pull request, or the issue was assigned to you.
    public var mine = false
    public var branch: String?
    public var commit: String?
    public var workflow: String?
    /// The Jira issue key, such as `ABC-12`.
    public var issue: String?
    public var fromStatus: String?
    public var toStatus: String?
    public var assignee: String?
    /// For an order: merchant, number, items, arrival and links.
    public var order: OrderInfo?
    /// For an Asana task: id, project, due date and link.
    public var task: TaskInfo?

    public init(lens: LensKind = .pullRequests, kind: Kind, provider: LensProvider, repo: String, number: Int, title: String, mine: Bool = false,
                branch: String? = nil, commit: String? = nil, workflow: String? = nil, issue: String? = nil, fromStatus: String? = nil, toStatus: String? = nil, assignee: String? = nil, order: OrderInfo? = nil, task: TaskInfo? = nil) {
        self.lens = lens
        self.kind = kind
        self.provider = provider
        self.repo = repo
        self.number = number
        self.title = title
        self.mine = mine
        self.branch = branch
        self.commit = commit
        self.workflow = workflow
        self.issue = issue
        self.fromStatus = fromStatus
        self.toStatus = toStatus
        self.assignee = assignee
        self.order = order
        self.task = task
    }

    /// The item's stable key, such as `bitbucket:team/repo#482`.
    public var key: String { lens.lens.key(for: self) }
}

/// A lens reads cached mail into items: an event per message, a key per item, and the item's state from its events.
public protocol Lens: Sendable {
    var kind: LensKind { get }
    /// Subject, snippet and sender only; no body and no network.
    func event(subject: String, snippet: String, fromAddress: String) -> LensEvent?
    /// The sender's display name too, for lenses that show it.
    func event(subject: String, snippet: String, fromAddress: String, fromName: String) -> LensEvent?
    func key(for event: LensEvent) -> String
    /// Events oldest first.
    func fold(_ events: [LensEvent]) -> LensFold
}

extension Lens {
    public func event(subject: String, snippet: String, fromAddress: String, fromName: String) -> LensEvent? {
        event(subject: subject, snippet: snippet, fromAddress: fromAddress)
    }
}

public struct LensFold: Sendable, Equatable {
    public var state: LensState
    public var title: String
}

public enum Lenses {
    /// The event a message carries for any lens, or nil; sent mail and drafts carry none.
    public static func event(for message: CachedMessage) -> LensEvent? {
        event(subject: message.subject, snippet: message.snippet, fromAddress: message.fromAddress, fromName: message.fromName, labelIDs: message.labelIDs)
    }

    static func event(subject: String, snippet: String, fromAddress: String, fromName: String = "", labelIDs: [String]) -> LensEvent? {
        guard !labelIDs.contains("SENT"), !labelIDs.contains("DRAFT") else { return nil }
        for kind in LensKind.allCases {
            if let event = kind.lens.event(subject: subject, snippet: snippet, fromAddress: fromAddress, fromName: fromName) { return event }
        }
        return nil
    }

    public static func fold(_ events: [LensEvent]) -> LensFold? {
        guard let first = events.first else { return nil }
        return first.lens.lens.fold(events)
    }
}
