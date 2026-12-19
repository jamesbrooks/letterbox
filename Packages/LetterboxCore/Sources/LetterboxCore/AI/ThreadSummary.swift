#if os(macOS)
import Foundation

/// A thread's TL;DR: where it stands, what's agreed, what's asked of the reader.
public struct ThreadSummary: Codable, Equatable, Sendable {
    public var stands: String
    public var agreed: String
    public var asked: String

    public init(stands: String, agreed: String = "", asked: String = "") {
        self.stands = stands
        self.agreed = agreed
        self.asked = asked
    }

    /// At most three lines, the empty ones left out.
    public var lines: [String] {
        var lines = [stands.trimmed]
        if !agreed.trimmed.isEmpty { lines.append("Agreed: " + agreed.trimmed) }
        if !asked.trimmed.isEmpty { lines.append("Asked of you: " + asked.trimmed) }
        return lines.filter { !$0.isEmpty }
    }
}

/// Which threads get a summary, and the text Claude reads.
public enum ThreadSummaries {
    public static let task = "thread-summary"
    /// One message this long or longer is worth summarising on its own.
    public static let longMessage = 6_000
    /// Roughly how much mail text goes to Claude, newest kept.
    public static let inputLimit = 30_000

    /// Non-draft messages of the thread, oldest first.
    public static func messages(_ thread: [CachedMessage]) -> [CachedMessage] {
        thread.filter { !$0.has("DRAFT") }.sorted { $0.date == $1.date ? $0.messageID < $1.messageID : $0.date < $1.date }
    }

    /// Enough messages to need one; a single long message is checked once its text is known.
    public static func wantsByCount(_ thread: [CachedMessage], minimum: Int) -> Bool {
        messages(thread).count >= minimum
    }

    public static func key(_ thread: [CachedMessage]) -> String? {
        guard let newest = messages(thread).last else { return nil }
        return "\(newest.accountID)/\(newest.threadID)/\(newest.messageID)"
    }

    /// The message's own words: the plain part, else the HTML up to its quoted history, without quotes and signature.
    public static func ownText(html: String?, text: String?) -> String {
        let plain: String
        if let text, !text.trimmed.isEmpty {
            plain = text
        } else if let html {
            plain = CodeDetector.text(html: cutQuotedHTML(html), text: nil)
        } else {
            plain = ""
        }
        return stripQuotes(plain)
    }

    static func cutQuotedHTML(_ html: String) -> String {
        let markers = [#"<div[^>]*class="[^"]*gmail_quote"#, #"<blockquote"#, #"<div[^>]*id="divRplyFwdMsg""#, #"<div[^>]*id="appendonsend""#, #"<div[^>]*class="[^"]*yahoo_quoted"#]
        var end = html.endIndex
        for marker in markers {
            if let range = html.range(of: marker, options: [.regularExpression, .caseInsensitive]), range.lowerBound < end { end = range.lowerBound }
        }
        return String(html[..<end])
    }

    /// Drops `>` lines, everything from a reply header or signature on, and collapses blank runs.
    public static func stripQuotes(_ text: String) -> String {
        var kept: [String] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmed
            if trimmed.hasPrefix(">") { index += 1; continue }
            if line == "-- " || trimmed == "--" || trimmed.range(of: #"^sent from my (iphone|ipad|android|mobile)"#, options: [.regularExpression, .caseInsensitive]) != nil { break }
            if trimmed.range(of: #"^-+ ?original message ?-+$"#, options: [.regularExpression, .caseInsensitive]) != nil { break }
            if trimmed.range(of: #"^_{10,}$"#, options: .regularExpression) != nil { break }
            if isReplyHeader(lines, at: index) { break }
            kept.append(line.trimmingCharacters(in: .whitespaces))
            index += 1
        }
        var result: [String] = []
        for line in kept where !(line.isEmpty && (result.last?.isEmpty ?? true)) { result.append(line) }
        return result.joined(separator: "\n").trimmed
    }

    /// "On Tue, 3 Dec 2026 at 10:00, Sam <sam@example.com> wrote:", possibly wrapped over two lines, or Outlook's "From: … Sent: …".
    static func isReplyHeader(_ lines: [String], at index: Int) -> Bool {
        let line = lines[index].trimmed
        if line.range(of: #"^on .{4,200} wrote:$"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        if line.range(of: #"^on .{4,200}"#, options: [.regularExpression, .caseInsensitive]) != nil, index + 1 < lines.count,
           lines[index + 1].trimmed.range(of: #"wrote:$"#, options: [.regularExpression, .caseInsensitive]) != nil, line.count + lines[index + 1].count < 240 { return true }
        if line.range(of: #"^\*?from:\*? "#, options: [.regularExpression, .caseInsensitive]) != nil {
            let next = lines[(index + 1) ..< min(index + 4, lines.count)].map(\.trimmed)
            return next.contains { $0.range(of: #"^\*?(sent|date):\*? "#, options: [.regularExpression, .caseInsensitive]) != nil }
        }
        return false
    }

    /// Each message as a header and its words, oldest first, keeping the newest messages that fit `limit`.
    public static func input(_ entries: [(message: CachedMessage, text: String)], limit: Int = inputLimit) -> (text: String, omitted: Int) {
        var blocks: [String] = []
        var used = 0
        for entry in entries.reversed() {
            let sender = entry.message.fromName.isEmpty ? entry.message.fromAddress : "\(entry.message.fromName) <\(entry.message.fromAddress)>"
            var body = entry.text.isEmpty ? "(no text)" : entry.text
            let header = "From: \(sender)\nDate: \(entry.message.date.formatted(.iso8601))\n\n"
            let room = limit - used - header.count
            if room <= 200, !blocks.isEmpty { break }
            if body.count > room { body = String(body.prefix(max(room, 200))) + " […]" }
            blocks.append(header + body)
            used += header.count + body.count
        }
        let omitted = entries.count - blocks.count
        return (blocks.reversed().joined(separator: "\n\n---\n\n"), omitted)
    }

    public static func prompt(subject: String, input: (text: String, omitted: Int), reader: [String]) -> String {
        var prompt = "The reader is \(reader.isEmpty ? "the account owner" : reader.joined(separator: ", ")).\n"
        prompt += "Subject: \(subject)\n"
        if input.omitted > 0 { prompt += "(\(input.omitted) older messages left out.)\n" }
        return prompt + "\n" + input.text
    }

    public static let schema = #"{"type":"object","properties":{"stands":{"type":"string","description":"Where the thread stands now, one short sentence"},"agreed":{"type":"string","description":"What has been agreed or decided, one short sentence, or empty"},"asked":{"type":"string","description":"What is asked of the reader, one short sentence, or empty"}},"required":["stands","agreed","asked"],"additionalProperties":false}"#

    public static let system = """
    You summarise an email thread for its reader in a mail app. Reply only through the JSON schema.
    stands: where things stand now, one short sentence (at most 20 words).
    agreed: what has been agreed or decided, one short sentence, or an empty string if nothing.
    asked: what the reader is being asked to do or answer, one short sentence, or an empty string if nothing is asked of them. The reader is named in the prompt; requests to other people don't count.
    Plain words, no greetings, no markdown, no names of the reader. Write in the thread's language.
    """
}

/// Builds a thread's summary: reads the bodies it needs, then asks Claude or the cache.
public struct ThreadSummarizer: Sendable {
    let runner: ClaudeRunner
    let text: @Sendable (CachedMessage) async throws -> String

    public init(runner: ClaudeRunner, text: @escaping @Sendable (CachedMessage) async throws -> String) {
        self.runner = runner
        self.text = text
    }

    public init(runner: ClaudeRunner, loader: BodyLoader) {
        self.init(runner: runner) { message in
            let body = try await loader.content(of: message)
            return ThreadSummaries.ownText(html: body.html, text: body.text)
        }
    }

    public enum Outcome: Equatable, Sendable {
        case notNeeded
        case summary(ThreadSummary)
    }

    /// The stored summary for the thread, if any, without reading bodies or asking.
    public func stored(_ thread: [CachedMessage]) async -> ThreadSummary? {
        guard let key = ThreadSummaries.key(thread), let data = try? await runner.storedAnswer(task: ThreadSummaries.task, key: key) else { return nil }
        return try? JSONDecoder().decode(ThreadSummary.self, from: data)
    }

    /// Whether the thread can have a summary: enough messages, or one that's long once read.
    public func isEligible(_ thread: [CachedMessage], minimum: Int) async -> Bool {
        let messages = ThreadSummaries.messages(thread)
        if messages.count >= minimum { return true }
        guard messages.count == 1, let only = messages.first else { return false }
        return ((try? await text(only)) ?? "").count >= ThreadSummaries.longMessage
    }

    public func summarise(_ thread: [CachedMessage], minimum: Int, reader: [String]) async throws -> Outcome {
        let messages = ThreadSummaries.messages(thread)
        guard let key = ThreadSummaries.key(thread), let newest = messages.last else { return .notNeeded }
        if let stored = await stored(thread) { return .summary(stored) }
        guard await isEligible(thread, minimum: minimum) else { return .notNeeded }
        let texts = try await texts(messages)
        let input = ThreadSummaries.input(texts)
        let prompt = ThreadSummaries.prompt(subject: newest.subject, input: input, reader: reader)
        let data = try await runner.cached(task: ThreadSummaries.task, key: key, prompt: { prompt }, schema: ThreadSummaries.schema, system: ThreadSummaries.system)
        guard let summary = try? JSONDecoder().decode(ThreadSummary.self, from: data), !summary.stands.trimmed.isEmpty else { throw AIError.badOutput("summary") }
        return .summary(summary)
    }

    /// Bodies newest first, six at a time, until there's about enough text.
    func texts(_ messages: [CachedMessage]) async throws -> [(message: CachedMessage, text: String)] {
        var found: [String: String] = [:]
        var total = 0
        var remaining = Array(messages.reversed())
        while !remaining.isEmpty, total < ThreadSummaries.inputLimit {
            let batch = Array(remaining.prefix(6))
            remaining.removeFirst(batch.count)
            try await withThrowingTaskGroup(of: (String, String).self) { group in
                for message in batch {
                    group.addTask { (message.messageID, try await text(message)) }
                }
                for try await (id, text) in group {
                    found[id] = text
                    total += text.count + 80
                }
            }
        }
        return messages.compactMap { message in found[message.messageID].map { (message, $0) } }
    }
}

extension String {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
#endif
