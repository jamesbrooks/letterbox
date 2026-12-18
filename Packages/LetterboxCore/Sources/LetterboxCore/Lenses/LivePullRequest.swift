import Foundation

/// A pull request as Bitbucket or GitHub last reported it, kept in `lensItem.live`.
public struct LivePullRequest: Codable, Sendable, Hashable {
    public struct Reviewer: Codable, Sendable, Hashable {
        public enum Verdict: String, Codable, Sendable {
            case none, approved, changesRequested
        }

        public var name: String
        public var verdict: Verdict
        /// Asked to review, rather than someone who only joined in.
        public var requested: Bool
        public var isMe: Bool

        public init(name: String, verdict: Verdict, requested: Bool, isMe: Bool) {
            self.name = name
            self.verdict = verdict
            self.requested = requested
            self.isMe = isMe
        }

        /// "MT" for Mia Torres, "SA" for sam-avery.
        public var initials: String {
            let words = name.split(whereSeparator: { " -_.".contains($0) }).filter { $0.first?.isLetter == true }
            let letters = words.count > 1 ? [words[0], words[words.count - 1]].compactMap(\.first) : Array(name.filter(\.isLetter).prefix(2))
            return String(letters).uppercased()
        }
    }

    public enum Build: String, Codable, Sendable {
        case passed, failed, running

        /// Any failure fails the lot; else anything still going makes it running.
        static func combine(_ builds: [Build]) -> Build? {
            if builds.isEmpty { return nil }
            if builds.contains(.failed) { return .failed }
            return builds.contains(.running) ? .running : .passed
        }
    }

    public enum Mergeable: String, Codable, Sendable {
        case clean, conflict, behind, blocked
    }

    public var state: LensState
    public var isDraft = false
    public var author: String
    public var authorIsMe: Bool
    public var source: String
    public var destination: String
    public var reviewers: [Reviewer]
    public var build: Build?
    public var mergeable: Mergeable?
    /// Who merged or declined it.
    public var closedBy: String?
    public var fetched: Date

    public init(state: LensState, isDraft: Bool = false, author: String, authorIsMe: Bool, source: String, destination: String, reviewers: [Reviewer], build: Build? = nil, mergeable: Mergeable? = nil, closedBy: String? = nil, fetched: Date) {
        self.state = state
        self.isDraft = isDraft
        self.author = author
        self.authorIsMe = authorIsMe
        self.source = source
        self.destination = destination
        self.reviewers = reviewers
        self.build = build
        self.mergeable = mergeable
        self.closedBy = closedBy
        self.fetched = fetched
    }

    public var approvals: Int { reviewers.filter { $0.verdict == .approved }.count }

    /// The open-item group from live state, or nil when it doesn't show you as author or reviewer.
    func group() -> DayGroup? {
        if authorIsMe {
            return reviewers.contains { !$0.isMe && $0.verdict == .changesRequested } ? .needsYou : .waitingOnOthers
        }
        guard let me = reviewers.first(where: \.isMe) else { return nil }
        return me.requested && me.verdict == .none ? .needsYou : .waitingOnOthers
    }

    /// "2 approved · Build failed · Conflicts", or empty.
    public var summary: String {
        var parts: [String] = []
        if approvals > 0 { parts.append("\(approvals) approved") }
        if reviewers.contains(where: { $0.verdict == .changesRequested }) { parts.append("Changes requested") }
        switch build {
        case .failed: parts.append("Build failed")
        case .running: parts.append("Building")
        default: break
        }
        if state == .open, mergeable == .conflict { parts.append("Conflicts") }
        return parts.joined(separator: " · ")
    }
}

/// Where live state couldn't be had, said once in the card.
public enum LiveStateError: Error, Equatable, Sendable {
    /// Missing or rejected access; the message is for the card.
    case unavailable(String)
    case failed(String)
}

/// The service and pull request a lens key names.
public struct LiveTarget: Sendable, Hashable {
    public var key: String
    public var provider: LensProvider
    public var repo: String
    public var number: Int

    public init?(key: String) {
        guard let colon = key.firstIndex(of: ":"), let hash = key.lastIndex(of: "#"), colon < hash,
              let provider = LensProvider(rawValue: String(key[..<colon])), provider != .jira, let number = Int(key[key.index(after: hash)...]) else { return nil }
        let repo = String(key[key.index(after: colon)..<hash])
        guard repo.split(separator: "/").count == 2, repo.allSatisfy({ $0.isLetter || $0.isNumber || "-_./".contains($0) }) else { return nil }
        self.key = key
        self.provider = provider
        self.repo = repo
        self.number = number
    }
}
