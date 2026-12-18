import Foundation

/// Bitbucket Pipelines and GitHub Actions results, one item per repo and branch.
public struct BuildLens: Lens {
    public var kind: LensKind { .builds }

    public init() {}

    public func event(subject: String, snippet: String, fromAddress: String) -> LensEvent? {
        let sender = fromAddress.lowercased()
        if sender.hasSuffix("@bitbucket.org") { return bitbucket(subject: subject) }
        if sender == "notifications@github.com" { return github(subject: subject) }
        return nil
    }

    public func key(for event: LensEvent) -> String {
        "build:\(event.provider.rawValue):\(event.repo.lowercased())@\(event.branch ?? "")"
    }

    /// A stopped run keeps the state before it.
    public func fold(_ events: [LensEvent]) -> LensFold {
        var state: LensState?
        for event in events {
            switch event.kind {
            case .buildFailed: state = .failing
            case .buildPassed: state = .passing
            default: break
            }
        }
        return LensFold(state: state ?? .failing, title: events.last?.branch ?? "")
    }

    nonisolated(unsafe) private static let bitbucketSubject = /^\[Bitbucket\] Pipeline for (.+) (\w+) on ([0-9a-f]{6,40}) \(([^()\s\/]+\/[^()\s]+)\)$/.ignoresCase()
    nonisolated(unsafe) private static let githubSubject = /^\[([^\]\s\/]+\/[^\]\s]+)\] (?:PR )?Run (\w+): (.+) - (\S+) \(([0-9a-f]{6,40})\)$/.ignoresCase()

    static func result(_ word: some StringProtocol) -> LensEvent.Kind? {
        switch word.lowercased() {
        case "failed", "failure", "error", "errored": .buildFailed
        case "fixed", "passed", "succeeded", "successful", "success": .buildPassed
        case "stopped", "cancelled", "canceled": .buildStopped
        default: nil
        }
    }

    private func bitbucket(subject: String) -> LensEvent? {
        guard let match = subject.wholeMatch(of: Self.bitbucketSubject), let kind = Self.result(match.2) else { return nil }
        let repo = String(match.4)
        return LensEvent(lens: .builds, kind: kind, provider: .bitbucket, repo: repo, number: 0, title: "\(repo) · \(match.1)", branch: String(match.1), commit: String(match.3))
    }

    private func github(subject: String) -> LensEvent? {
        guard let match = subject.wholeMatch(of: Self.githubSubject), let kind = Self.result(match.2) else { return nil }
        let repo = String(match.1)
        return LensEvent(lens: .builds, kind: kind, provider: .github, repo: repo, number: 0, title: "\(repo) · \(match.4)", branch: String(match.4), commit: String(match.5), workflow: String(match.3))
    }
}

/// The run of same results at the end of a build item's history.
public struct BuildStreak: Sendable, Hashable {
    public var failing: Bool
    public var count: Int
    /// When the other result was last seen, if any email shows it.
    public var lastOther: Date?

    init?(_ runs: [(kind: LensEvent.Kind, date: Date)]) {
        let results = runs.filter { $0.kind != .buildStopped }
        guard let last = results.last else { return nil }
        failing = last.kind == .buildFailed
        count = results.reversed().prefix { $0.kind == last.kind }.count
        lastOther = results.last { $0.kind != last.kind }?.date
    }

    /// "Failed ×3, last pass 2 h ago", "Passed".
    public func line(now: Date) -> String {
        var text = failing ? "Failed" : "Passed"
        if count > 1 { text += " ×\(count)" }
        if failing, let lastOther { text += ", last pass \(Self.ago(lastOther, now: now))" }
        return text
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(now.timeIntervalSince(date), 0)
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60)) min ago"
        case ..<86400: return "\(Int(seconds / 3600)) h ago"
        default: return "\(Int(seconds / 86400)) d ago"
        }
    }
}
