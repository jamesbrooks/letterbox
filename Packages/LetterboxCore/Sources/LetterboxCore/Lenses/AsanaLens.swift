import Foundation

/// Asana notification mail, one item per task; digests share one item. Subjects and snippets only; bodies come in through `AsanaReader`.
public struct AsanaLens: Lens {
    public var kind: LensKind { .tasks }
    public static let host = "app.asana.com"
    public static let digestKey = "asana:digest"

    public init() {}

    public func event(subject: String, snippet: String, fromAddress: String) -> LensEvent? {
        guard fromAddress.lowercased().hasSuffix("@asana.com") else { return nil }
        return Self.parse(subject: subject, snippet: snippet)
    }

    /// `asana:<task id>` once a body named the task, else a provisional key from the title.
    public func key(for event: LensEvent) -> String {
        if event.kind == .digest { return Self.digestKey }
        if let id = event.task?.id { return "asana:\(id)" }
        return "asana:~" + Self.normalized(event.title)
    }

    public func fold(_ events: [LensEvent]) -> LensFold {
        TaskLens().fold(events)
    }

    /// Lower case, single spaces, without the `…` Asana puts on cut titles.
    public static func normalized(_ title: String) -> String {
        title.replacingOccurrences(of: "…", with: " ").lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: Parsing

    nonisolated(unsafe) private static let digest = /tasks due soon|unread notifications|tasks assigned:|^(?:your )?(?:daily|weekly) (?:update|summary|digest)/.ignoresCase()
    nonisolated(unsafe) private static let reminder = /^Reminder: .+? mentioned you\b.*$/.ignoresCase()
    nonisolated(unsafe) private static let commentOnYours = /^New comment added on a task assigned to you: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let comment = /^New comments?(?: added)? on: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let shared = /^New shared task from .+?: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let activity = /^New activity: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let assigned = /^.+? assigned you a task: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let mentioned = /^.+? mentioned you(?: in [^:]+)?: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let incomplete = /^.+? marked [^:]*incomplete[^:]*: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let completed = /^.+? (?:completed|marked [^:]*complete)[^:]*: (.+)$/.ignoresCase()
    nonisolated(unsafe) private static let generic = /^[^:]{1,80}: (.+)$/
    nonisolated(unsafe) private static let titleAndProject = /^(.*?)\s*\[([^\[\]]+)\]$/
    nonisolated(unsafe) private static let due = /Due date:? ((?:[A-Z][a-z]{2,8} \d{1,2}(?:, \d{4})?)|Today|Tomorrow|Yesterday|(?:Mon|Tues|Wednes|Thurs|Fri|Satur|Sun)day)/
    nonisolated(unsafe) private static let assignee = /Assigned to (.{2,60}?) (?:Due date|No due date|Project|Collaborators)/

    static func parse(subject: String, snippet: String) -> LensEvent? {
        let text = stripped(subject)
        guard !text.isEmpty else { return nil }
        var event = LensEvent(lens: .tasks, kind: .other, provider: .asana, repo: host, number: 0, title: "", task: TaskInfo())
        if text.firstMatch(of: digest) != nil {
            event.kind = .digest
            event.title = text
            return event
        }
        var title: Substring?
        if text.wholeMatch(of: reminder) != nil {
            event.kind = .mentioned
            event.title = text
        } else if let match = text.wholeMatch(of: commentOnYours) {
            event.kind = .commented
            event.mine = true
            title = match.1
        } else if let match = text.wholeMatch(of: comment) {
            event.kind = .commented
            title = match.1
        } else if let match = text.wholeMatch(of: shared) {
            event.kind = .shared
            title = match.1
        } else if let match = text.wholeMatch(of: activity) {
            title = match.1
        } else if let match = text.wholeMatch(of: assigned) {
            event.kind = .assigned
            event.mine = true
            title = match.1
        } else if let match = text.wholeMatch(of: mentioned) {
            event.kind = .mentioned
            title = match.1
        } else if let match = text.wholeMatch(of: incomplete) {
            event.kind = .reopened
            title = match.1
        } else if let match = text.wholeMatch(of: completed) {
            event.kind = .resolved
            title = match.1
        } else if let match = text.wholeMatch(of: generic) {
            title = match.1
        } else {
            event.kind = .digest
            event.title = text
            return event
        }
        if let title {
            let split = Self.split(String(title))
            event.title = split.title
            event.task?.project = split.project
        }
        if let kind = kind(head: head(of: snippet)) {
            switch (event.kind, kind) {
            case (.other, _), (_, .resolved), (_, .reopened): event.kind = kind
            default: break
            }
            if kind == .assigned, head(of: snippet).contains("to you") { event.mine = true }
        }
        if let match = snippet.firstMatch(of: due) { event.task?.due = String(match.1) }
        if let match = snippet.firstMatch(of: assignee) { event.assignee = String(match.1) }
        return event
    }

    /// The subject without its leading emoji and reply prefixes.
    static func stripped(_ subject: String) -> String {
        var text = Substring(subject)
        while true {
            text = text.drop { !($0.isLetter || $0.isNumber || $0 == "(" || $0 == "[") }
            let lower = text.lowercased()
            if lower.hasPrefix("re:") { text = text.dropFirst(3) } else if lower.hasPrefix("fwd:") { text = text.dropFirst(4) } else if lower.hasPrefix("fw:") { text = text.dropFirst(3) } else { break }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// "Rotate the keys [Ops]" into title and project, without the `…` of a cut title.
    static func split(_ text: String) -> (title: String, project: String?) {
        var title = text
        var project: String?
        if let match = text.wholeMatch(of: titleAndProject), !match.1.isEmpty {
            title = String(match.1)
            project = String(match.2).trimmingCharacters(in: .whitespaces)
        }
        return (trimCut(title), project)
    }

    static func trimCut(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("…") { text = String(text.dropLast()).trimmingCharacters(in: .whitespaces) }
        return text
    }

    /// The opening clause, which says what happened: "Mia Torres added a comment".
    static func head(of snippet: String) -> String {
        var head = Substring(snippet)
        if let logo = head.range(of: " Logo of Asana") { head = head[..<logo.lowerBound] }
        if let stop = head.range(of: ". ") { head = head[..<stop.lowerBound] }
        return String(head.prefix(160)).lowercased()
    }

    /// What the opening clause of a snippet or body says happened.
    static func kind(head: String) -> LensEvent.Kind? {
        if head.contains("marked this task incomplete") || head.contains("marked incomplete") || head.contains("marked a task incomplete") || head.contains("reopened") { return .reopened }
        if head.contains("completed this task") || head.contains("completed a task") || head.contains("completed your task") || head.contains("marked this task complete")
            || head.contains("marked this task as complete") || head.contains("marked complete") || head.contains("marked a task complete") { return .resolved }
        if head.contains("mentioned you") { return .mentioned }
        if head.contains("assigned a task to you") || head.contains("assigned you") { return .assigned }
        if head.contains("added you to a task") { return .shared }
        if head.contains("added a comment") || head.contains("replied to") || head.contains("commented") { return .commented }
        if head.contains(" assigned") { return .assigned }
        return nil
    }
}
