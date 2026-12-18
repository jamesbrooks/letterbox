import Foundation

/// Pull requests from Bitbucket and GitHub notification mail.
public struct PullRequestLens: Lens {
    public var kind: LensKind { .pullRequests }

    public init() {}

    public func event(subject: String, snippet: String, fromAddress: String) -> LensEvent? {
        let sender = fromAddress.lowercased()
        if sender.hasSuffix("@bitbucket.org") { return bitbucket(subject: subject, snippet: snippet) }
        if sender == "notifications@github.com" { return github(subject: subject, snippet: snippet) }
        return nil
    }

    public func key(for event: LensEvent) -> String {
        "\(event.provider.rawValue):\(event.repo.lowercased())#\(event.number)"
    }

    public func fold(_ events: [LensEvent]) -> LensFold {
        var state = LensState.open
        for event in events {
            switch event.kind {
            case .merged: state = .merged
            case .declined: state = .declined
            case .reopened: state = .open
            default: break
            }
        }
        return LensFold(state: state, title: events.last?.title ?? "")
    }

    nonisolated(unsafe) private static let bitbucketSubject = /^(?:(?:re|fwd?):\s*)*\[Bitbucket\] Pull request #(\d+): (.+) \(([^()\s\/]+\/[^()\s]+)\)$/.ignoresCase()
    nonisolated(unsafe) private static let githubSubject = /^((?:(?:re|fwd?):\s*)*)\[([^\]\s\/]+\/[^\]\s]+)\] (.+) \(PR #(\d+)\)$/.ignoresCase()

    private static let bitbucketVerbs: [(String, LensEvent.Kind)] = [
        ("added you as a reviewer on", .reviewRequested),
        ("requested changes on", .changesRequested),
        ("commented on", .commented),
        ("unapproved", .unapproved),
        ("approved", .approved),
        ("updated", .updated),
        ("merged", .merged),
        ("declined", .declined),
        ("reopened", .reopened),
        ("created", .opened),
        ("opened", .opened),
    ]

    private func bitbucket(subject: String, snippet: String) -> LensEvent? {
        guard let match = subject.wholeMatch(of: Self.bitbucketSubject), let number = Int(match.1) else { return nil }
        let marker = " pull request #\(number)"
        var kind = LensEvent.Kind.other
        if let range = snippet.range(of: marker) {
            let before = snippet[..<range.lowerBound]
            kind = Self.bitbucketVerbs.first { before.hasSuffix(" " + $0.0) }?.1 ?? .other
        }
        return LensEvent(kind: kind, provider: .bitbucket, repo: String(match.3), number: number, title: String(match.2))
    }

    private func github(subject: String, snippet: String) -> LensEvent? {
        guard let match = subject.wholeMatch(of: Self.githubSubject), let number = Int(match.4) else { return nil }
        let isReply = !match.1.isEmpty
        let text = snippet.lowercased()
        let kind: LensEvent.Kind
        if text.hasPrefix("merged #\(number)") {
            kind = .merged
        } else if text.hasPrefix("closed #\(number)") {
            kind = .declined
        } else if text.hasPrefix("reopened #\(number)") {
            kind = .reopened
        } else if text.contains("requested your review on") {
            kind = .reviewRequested
        } else if text.contains("requested changes on this pull request") {
            kind = .changesRequested
        } else if text.contains("approved this pull request") {
            kind = .approved
        } else if text.contains("left a comment") || text.contains("commented on this pull request") {
            kind = .commented
        } else if text.contains(" pushed ") && text.contains(" commit") {
            kind = .updated
        } else {
            kind = isReply ? .commented : .opened
        }
        return LensEvent(kind: kind, provider: .github, repo: String(match.2), number: number, title: String(match.3), mine: text.contains("because you authored the thread"))
    }
}
