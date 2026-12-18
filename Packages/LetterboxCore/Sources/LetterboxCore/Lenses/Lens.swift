import Foundation

/// A kind of notification mail a folder can say it holds; the config's `lens` value.
public enum LensKind: String, CaseIterable, Codable, Sendable {
    case pullRequests = "pull-requests"

    var lens: any Lens {
        switch self {
        case .pullRequests: PullRequestLens()
        }
    }

    /// The states `auto_archive` may name, by their config spelling.
    public var autoArchiveStates: [String: LensState] {
        switch self {
        case .pullRequests: ["merged": .merged, "declined": .declined, "closed": .declined]
        }
    }
}

/// Where an item stands, folded from its events (and in L3 from live state).
public enum LensState: String, Codable, Sendable, CaseIterable {
    case open, merged, declined

    public var isDone: Bool { self != .open }
}

/// What the service behind an item is.
public enum LensProvider: String, Codable, Sendable {
    case bitbucket, github

    public var name: String {
        switch self {
        case .bitbucket: "Bitbucket"
        case .github: "GitHub"
        }
    }
}

/// One email read as something that happened to an item; parsed once when the message is cached.
public struct LensEvent: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case opened, reviewRequested, commented, approved, unapproved, changesRequested, updated, merged, declined, reopened, other
    }

    public var lens: LensKind
    public var kind: Kind
    public var provider: LensProvider
    public var repo: String
    public var number: Int
    public var title: String
    /// The email says it went to you because you wrote the item.
    public var mine = false

    public init(lens: LensKind = .pullRequests, kind: Kind, provider: LensProvider, repo: String, number: Int, title: String, mine: Bool = false) {
        self.lens = lens
        self.kind = kind
        self.provider = provider
        self.repo = repo
        self.number = number
        self.title = title
        self.mine = mine
    }

    /// The item's stable key, such as `bitbucket:team/repo#482`.
    public var key: String { lens.lens.key(for: self) }
}

/// A lens reads cached mail into items: an event per message, a key per item, and the item's state from its events.
public protocol Lens: Sendable {
    var kind: LensKind { get }
    /// Subject, snippet and sender only; no body and no network.
    func event(subject: String, snippet: String, fromAddress: String) -> LensEvent?
    func key(for event: LensEvent) -> String
    /// Events oldest first.
    func fold(_ events: [LensEvent]) -> LensFold
}

public struct LensFold: Sendable, Equatable {
    public var state: LensState
    public var title: String
}

public enum Lenses {
    /// The event a message carries for any lens, or nil; sent mail and drafts carry none.
    public static func event(for message: CachedMessage) -> LensEvent? {
        event(subject: message.subject, snippet: message.snippet, fromAddress: message.fromAddress, labelIDs: message.labelIDs)
    }

    static func event(subject: String, snippet: String, fromAddress: String, labelIDs: [String]) -> LensEvent? {
        guard !labelIDs.contains("SENT"), !labelIDs.contains("DRAFT") else { return nil }
        for kind in LensKind.allCases {
            if let event = kind.lens.event(subject: subject, snippet: snippet, fromAddress: fromAddress) { return event }
        }
        return nil
    }

    public static func fold(_ events: [LensEvent]) -> LensFold? {
        guard let first = events.first else { return nil }
        return first.lens.lens.fold(events)
    }
}
