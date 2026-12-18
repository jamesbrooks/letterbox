import Foundation

/// Jira Cloud notification mail, one item per issue and site; email state only.
public struct JiraLens: Lens {
    public var kind: LensKind { .jira }

    public init() {}

    public func event(subject: String, snippet: String, fromAddress: String) -> LensEvent? {
        let sender = fromAddress.lowercased()
        guard sender.hasPrefix("jira@"), let at = sender.firstIndex(of: "@") else { return nil }
        let site = String(sender[sender.index(after: at)...])
        guard site.hasSuffix(".atlassian.net") else { return nil }
        return parse(subject: subject, snippet: snippet, site: site)
    }

    public func key(for event: LensEvent) -> String {
        "jira:\(event.repo.lowercased())/\(event.issue ?? "")"
    }

    public func fold(_ events: [LensEvent]) -> LensFold {
        var state = LensState.open
        for event in events {
            switch event.kind {
            case .resolved: state = .done
            case .reopened: state = .open
            default: if let status = event.toStatus { state = Self.isDone(status) ? .done : .open }
            }
        }
        return LensFold(state: state, title: events.last { !$0.title.isEmpty }?.title ?? "")
    }

    // MARK: Statuses

    static let doneStatuses: Set<String> = ["done", "closed", "resolved", "won't do", "wont do", "won't fix", "cancelled", "canceled", "released", "complete", "completed", "rejected", "declined", "duplicate", "deployed"]
    static let knownStatuses: Set<String> = doneStatuses.union([
        "backlog", "to do", "todo", "open", "new", "triage", "selected for development", "in progress", "in development", "in review", "code review", "review",
        "peer review", "in qa", "qa", "testing", "in testing", "ready for qa", "ready for review", "ready for testing", "ready for release", "ready to deploy",
        "ready for deployment", "ready", "blocked", "on hold", "reopened", "uat", "in uat", "staging", "on staging", "waiting", "waiting for customer", "finalize", "approved",
    ])

    public static func isDone(_ status: String) -> Bool {
        doneStatuses.contains(status.lowercased())
    }

    /// Splits "Selected for Development In Progress" into its old and new status.
    static func splitStatus(_ text: String) -> (from: String?, to: String)? {
        let words = text.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return nil }
        guard words.count > 1 else { return (nil, words[0]) }
        var best = (score: -1, at: words.count / 2)
        for at in 1..<words.count {
            let from = words[..<at].joined(separator: " ").lowercased()
            let to = words[at...].joined(separator: " ").lowercased()
            let score = (knownStatuses.contains(from) ? 1 : 0) + (knownStatuses.contains(to) ? 2 : 0)
            if score > best.score && score > 0 { best = (score, at) }
        }
        return (words[..<best.at].joined(separator: " "), words[best.at...].joined(separator: " "))
    }

    /// The new assignee from "Old Person New Person": names are taken as two words when the count doesn't say.
    static func newAssignee(_ text: String) -> String? {
        var words = text.split(separator: " ").map(String.init)
        if words.first?.lowercased() == "unassigned" { words.removeFirst(); return words.isEmpty ? "Unassigned" : words.joined(separator: " ") }
        if words.last?.lowercased() == "unassigned" { return "Unassigned" }
        switch words.count {
        case 0: return nil
        case 1, 2: return words.joined(separator: " ")
        case let count where count.isMultiple(of: 2): return words[(count / 2)...].joined(separator: " ")
        default: return words.suffix(2).joined(separator: " ")
        }
    }

    // MARK: Parsing

    nonisolated(unsafe) private static let issueSubject = /^(?:(?:re|fwd?):\s*)*\[JIRA\] \(([A-Z][A-Z0-9_]*-\d+)\) (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let mentionSubject = /^(?:(?:re|fwd?):\s*)*\[JIRA\] (.+?) mentioned you on ([A-Z][A-Z0-9_]*-\d+)$/.ignoresCase()
    nonisolated(unsafe) private static let otherSubject = /^(?:(?:re|fwd?):\s*)*\[JIRA\] .*?\b([A-Z][A-Z0-9_]*-\d+)\b.*$/
    private static let endings = [" View work item", " Tip:", " Using an AI", " Reply "] + [
        "Status", "Assignee", "Resolution", "Reporter", "Priority", "Story Points", "Sprint", "Labels", "Description", "Summary", "Components", "Attachment",
        "Parent", "Fix versions", "Due date", "Start date", "Rank", "Team", "Work type", "Issue Type", "Flagged", "Original estimate", "Time tracking",
    ].map { " \($0) : " }

    private func parse(subject: String, snippet: String, site: String) -> LensEvent? {
        var issue: String
        var title = ""
        var mentioned = false
        if let match = subject.wholeMatch(of: Self.issueSubject) {
            issue = String(match.1)
            title = String(match.2)
        } else if let match = subject.wholeMatch(of: Self.mentionSubject) {
            issue = String(match.2)
            mentioned = true
            title = Self.title(in: snippet, issue: issue, actor: String(match.1))
        } else if let match = subject.wholeMatch(of: Self.otherSubject) {
            issue = String(match.1)
        } else {
            return nil
        }
        issue = issue.uppercased()
        guard let number = issue.split(separator: "-").last.flatMap({ Int($0) }) else { return nil }
        let head = (snippet.range(of: "/ \(issue)", options: .caseInsensitive).map { String(snippet[..<$0.lowerBound]) } ?? snippet).lowercased()

        var event = LensEvent(lens: .jira, kind: .other, provider: .jira, repo: site, number: number, title: title, issue: issue)
        let status = Self.field("Status", in: snippet)
        let assignee = Self.field("Assignee", in: snippet)
        if let assignee, assignee.complete { event.assignee = Self.newAssignee(assignee.text) }
        if mentioned || head.contains("mentioned you") {
            event.kind = .mentioned
        } else if let status, status.complete, let split = Self.splitStatus(status.text) {
            event.kind = .statusChanged
            event.fromStatus = split.from
            event.toStatus = split.to
        } else if Self.field("Resolution", in: snippet) != nil {
            let wasDone = status.map { partial in Self.doneStatuses.contains { partial.text.lowercased().hasPrefix($0) } } ?? false
            event.kind = wasDone ? .reopened : .resolved
        } else if assignee != nil {
            event.kind = .assigned
        } else if head.contains("assigned") && head.contains("to you") {
            event.kind = .assigned
            event.mine = true
        } else if head.contains(" created") {
            event.kind = .created
        } else if head.contains("made an update") || head.contains(" updates") {
            event.kind = .updated
        } else if head.contains("comment") {
            event.kind = .commented
        }
        return event
    }

    /// A field's changed value and whether the snippet holds all of it.
    static func field(_ name: String, in snippet: String) -> (text: String, complete: Bool)? {
        guard let start = snippet.range(of: " \(name) : ") ?? (snippet.hasPrefix("\(name) : ") ? snippet.range(of: "\(name) : ") : nil) else { return nil }
        let rest = snippet[start.upperBound...]
        var end: String.Index?
        for ending in endings {
            if let found = rest.range(of: ending), end.map({ found.lowerBound < $0 }) ?? true { end = found.lowerBound }
        }
        let text = String(rest[..<(end ?? rest.endIndex)]).trimmingCharacters(in: .whitespaces)
        return (text, end != nil)
    }

    /// The title after "Project / KEY-1" and before the actor's name, for subjects that don't carry it.
    static func title(in snippet: String, issue: String, actor: String) -> String {
        guard let key = snippet.range(of: "/ \(issue) ", options: .caseInsensitive) else { return "" }
        let rest = snippet[key.upperBound...]
        guard let name = rest.range(of: " \(actor) ") else { return "" }
        return String(rest[..<name.lowerBound])
    }
}
