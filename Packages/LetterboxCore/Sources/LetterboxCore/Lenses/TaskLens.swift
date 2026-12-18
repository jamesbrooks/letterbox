import Foundation

/// What an Asana email says about its task beyond the title.
public struct TaskInfo: Codable, Sendable, Hashable {
    /// Asana's numeric task id, once a body has named it.
    public var id: String?
    public var project: String?
    /// The due date as the mail writes it, such as "Dec 17".
    public var due: String?
    public var url: String?
    /// A body has been read into this event, so it isn't fetched again.
    public var fromBody = false

    public init(id: String? = nil, project: String? = nil, due: String? = nil, url: String? = nil, fromBody: Bool = false) {
        self.id = id
        self.project = project
        self.due = due
        self.url = url
        self.fromBody = fromBody
    }

    /// The newest known value of each field, from events oldest first.
    static func merged(_ infos: [TaskInfo]) -> TaskInfo? {
        guard !infos.isEmpty else { return nil }
        return TaskInfo(id: infos.last { $0.id != nil }?.id, project: infos.last { $0.project != nil }?.project, due: infos.last { $0.due != nil }?.due,
                        url: infos.last { $0.url != nil }?.url, fromBody: infos.contains(where: \.fromBody))
    }
}

/// Task notification mail: Jira issues and Asana tasks, one item per issue or task.
public struct TaskLens: Lens {
    public var kind: LensKind { .tasks }

    public init() {}

    public func event(subject: String, snippet: String, fromAddress: String) -> LensEvent? {
        JiraLens().event(subject: subject, snippet: snippet, fromAddress: fromAddress) ?? AsanaLens().event(subject: subject, snippet: snippet, fromAddress: fromAddress)
    }

    public func key(for event: LensEvent) -> String {
        event.provider == .asana ? AsanaLens().key(for: event) : JiraLens().key(for: event)
    }

    public func fold(_ events: [LensEvent]) -> LensFold {
        var state = LensState.open
        for event in events {
            switch event.kind {
            case .resolved: state = .done
            case .reopened: state = .open
            default: if let status = event.toStatus { state = JiraLens.isDone(status) ? .done : .open }
            }
        }
        let title = events.last { $0.task?.fromBody == true && !$0.title.isEmpty }?.title ?? events.last { !$0.title.isEmpty }?.title ?? ""
        return LensFold(state: state, title: title)
    }
}
