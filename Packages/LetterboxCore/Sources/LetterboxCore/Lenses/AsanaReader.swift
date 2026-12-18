import Foundation

/// What an Asana email's body says about its task.
public struct AsanaReading: Sendable, Equatable {
    public var id: String?
    public var title: String?
    public var url: String?
    public var due: String?
    /// The body says the task has no due date.
    public var noDue = false
    public var assignee: String?
    /// Completed or reopened, from the body's opening line.
    public var kind: LensEvent.Kind?
}

/// Reads Asana bodies: the `Task: <name>: <link>` line of the plain part, else the HTML's JSON-LD `task_ids` or a task link.
public enum AsanaReader {
    nonisolated(unsafe) private static let taskLine = /(?m)^Task: (.*): (https:\/\/app\.asana\.com\/\S+)$/
    nonisolated(unsafe) private static let taskID = /app\.asana\.com\/(?:\d+\/\d+\/(?:project\/\d+\/)?task\/(\d+)|0\/\d+\/(\d+))/
    nonisolated(unsafe) private static let jsonID = /"task_ids":\s*\[\s*"?(\d+)/

    public static func read(html: String?, text: String?) -> AsanaReading {
        var reading = AsanaReading()
        if let text, let match = text.firstMatch(of: taskLine) {
            let title = AsanaLens.trimCut(String(match.1))
            reading.title = title.isEmpty ? nil : title
            reading.url = String(match.2)
            reading.id = id(in: String(match.2))
        }
        let html = html?.replacingOccurrences(of: "\\u002F", with: "/")
        if reading.id == nil, let html, let match = html.firstMatch(of: jsonID) { reading.id = String(match.1) }
        if reading.id == nil { reading.id = (text.flatMap(id(in:)) ?? html.flatMap(id(in:))) }
        if reading.url == nil, let id = reading.id { reading.url = "https://app.asana.com/0/0/\(id)" }
        let plain = html.map(plainText) ?? text.map(collapsed) ?? ""
        if plain.contains("No due date") { reading.noDue = true }
        if let match = plain.firstMatch(of: /Due date:? ((?:[A-Z][a-z]{2,8} \d{1,2}(?:, \d{4})?)|Today|Tomorrow|Yesterday)/) { reading.due = String(match.1); reading.noDue = false }
        if let match = plain.firstMatch(of: /Assigned to (.{2,60}?) (?:Due date|No due date|Project|Collaborators)/) { reading.assignee = String(match.1) }
        let opening = text.flatMap { $0.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("Avatar of") } }.map(String.init) ?? String(plain.prefix(200))
        if let kind = AsanaLens.kind(head: opening.lowercased()), kind == .resolved || kind == .reopened { reading.kind = kind }
        return reading
    }

    static func id(in text: String) -> String? {
        guard let match = text.firstMatch(of: taskID) else { return nil }
        return (match.1 ?? match.2).map(String.init)
    }

    /// The HTML's text without tags, styles or scripts; a plain scan, since this runs on every Asana body.
    static func plainText(_ html: String) -> String {
        var out = [UInt8]()
        out.reserveCapacity(html.utf8.count / 4)
        let bytes = Array(html.utf8)
        var index = 0
        var skipUntil: [UInt8]?
        while index < bytes.count {
            if let end = skipUntil {
                if bytes[index] == UInt8(ascii: "<"), bytes[index...].starts(with: end) { skipUntil = nil } else { index += 1; continue }
            }
            if bytes[index] == UInt8(ascii: "<") {
                let name = bytes[(index + 1)...].prefix(7).map { $0 | 0x20 }
                if name.starts(with: Array("style".utf8)) { skipUntil = Array("</style".utf8) } else if name.starts(with: Array("script".utf8)) { skipUntil = Array("</script".utf8) }
                while index < bytes.count, bytes[index] != UInt8(ascii: ">") { index += 1 }
                out.append(UInt8(ascii: " "))
            } else {
                out.append(bytes[index])
            }
            index += 1
        }
        let text = String(decoding: out, as: UTF8.self)
        return collapsed(text.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&#x27;", with: "'").replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&"))
    }

    static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The event with what the body said; nil when the mail isn't about one Asana task.
    public static func enrich(_ event: LensEvent?, with reading: AsanaReading) -> LensEvent? {
        guard var event, event.provider == .asana, event.kind != .digest else { return nil }
        var task = event.task ?? TaskInfo()
        task.fromBody = true
        if let id = reading.id {
            task.id = id
            task.url = reading.url ?? task.url
        }
        if let title = reading.title { event.title = title }
        if let due = reading.due { task.due = due } else if reading.noDue { task.due = nil }
        if let assignee = reading.assignee { event.assignee = assignee }
        if let kind = reading.kind { event.kind = kind }
        event.task = task
        return event
    }
}
