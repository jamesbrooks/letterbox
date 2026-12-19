#if os(macOS)
import Foundation
import Observation

/// What Claude needs to know to turn plain words into a search: the date, the accounts and their labels and folders.
public struct SearchAskContext: Equatable, Sendable {
    public struct Account: Equatable, Sendable {
        public var id: String
        public var name: String
        public var labels: [String]

        public init(id: String, name: String, labels: [String]) {
            self.id = id
            self.name = name
            self.labels = labels
        }
    }

    public struct Folder: Equatable, Sendable {
        public var name: String
        public var labels: [String]

        public init(name: String, labels: [String]) {
            self.name = name
            self.labels = labels
        }
    }

    public var today: Date
    public var accounts: [Account]
    public var folders: [Folder]

    public init(today: Date, accounts: [Account], folders: [Folder]) {
        self.today = today
        self.accounts = accounts
        self.folders = folders
    }

    /// Each configured account's user labels as `label:` takes them, and the sidebar folders.
    public init(config: AppConfig, accounts: [AccountState], today: Date) {
        self.today = today
        self.accounts = config.accounts.map { account in
            let labels = accounts.first { $0.id == account.id }?.labels.filter { $0.type == "user" }.map(\.name) ?? []
            return Account(id: account.id, name: account.name, labels: labels.sorted())
        }
        folders = config.sidebar.folders.map { folder in
            Folder(name: folder.name, labels: folder.labels.map { "\($0.accountID):\($0.name)" })
        }
    }
}

extension MailStore {
    public func searchAskContext(today: Date = .now) -> SearchAskContext {
        SearchAskContext(config: config, accounts: accounts, today: today)
    }
}

/// Plain words to one search query.
public enum SearchAsk {
    public static let task = "search-ask"

    /// Relative dates change daily, so the day is part of the key.
    public static func key(words: String, today: Date, calendar: Calendar = .current) -> String {
        "\(day(today, calendar: calendar))|\(normalised(words))"
    }

    static func normalised(_ words: String) -> String {
        words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func day(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func prompt(words: String, context: SearchAskContext, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEEE"
        let weekday = formatter.string(from: context.today)
        var lines = ["Today is \(weekday) \(day(context.today, calendar: calendar))."]
        lines.append("")
        lines.append("Accounts:")
        for account in context.accounts {
            let labels = account.labels.map { "label:\(SearchQuery.labelKey($0))" }
            lines.append("- \(account.name) (\(account.id)): " + (labels.isEmpty ? "no labels" : labels.joined(separator: ", ")))
        }
        if !context.folders.isEmpty {
            lines.append("")
            lines.append("Folders in the sidebar (each is one or more labels, written account:label):")
            for folder in context.folders {
                lines.append("- \(folder.name): " + folder.labels.joined(separator: ", "))
            }
        }
        lines.append("")
        lines.append("Search for: \(normalised(words))")
        return lines.joined(separator: "\n")
    }

    public static let schema = #"{"type":"object","properties":{"query":{"type":"string","description":"One Gmail search query using only the allowed operators"}},"required":["query"],"additionalProperties":false}"#

    public static let system = """
    You turn a mail app user's plain-words request into one Gmail search query. Reply only through the JSON schema.
    Use only these operators: from: to: cc: subject: label: in:inbox in:sent in:drafts in:starred in:trash in:spam in:anywhere is:unread is:read is:starred is:important has:attachment before:YYYY/MM/DD after:YYYY/MM/DD older_than:Nd newer_than:Nd (units d, m, y), OR between terms, - before a term to exclude it, and "double quotes" for exact phrases.
    Never use parentheses or braces. Bare words match anywhere in a message.
    Labels: use only labels listed in the prompt, written exactly as listed (label:name, spaces and slashes as dashes). A folder means its labels; join several with OR.
    Dates: work out absolute dates from today. "in October" means after the 1st and before the 1st of the next month, in the most recent October that has started. after: is inclusive, before: is exclusive.
    People: use from: or to: with the name or address words the user gave; don't invent addresses.
    Keep it short: only what the request asks for, no extra filters. If the words already look like a search query, return them unchanged.
    """
}

/// Asks Claude, or the cache, for the query.
public struct SearchAsker: Sendable {
    let runner: ClaudeRunner
    let calendar: Calendar

    public init(runner: ClaudeRunner, calendar: Calendar = .current) {
        self.runner = runner
        self.calendar = calendar
    }

    struct Answer: Decodable {
        var query: String
    }

    public func query(for words: String, context: SearchAskContext) async throws -> String {
        let key = SearchAsk.key(words: words, today: context.today, calendar: calendar)
        let prompt = SearchAsk.prompt(words: words, context: context, calendar: calendar)
        let data = try await runner.cached(task: SearchAsk.task, key: key, prompt: { prompt }, schema: SearchAsk.schema, system: SearchAsk.system)
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw AIError.badOutput("query") }
        let query = answer.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw AIError.badOutput("empty query") }
        return query
    }
}

/// The search field's ask: working, failed, or asked (the words and the query that replaced them).
@MainActor
@Observable
public final class SearchAskStore {
    public struct Asked: Equatable, Sendable {
        public var words: String
        public var query: String
    }

    public private(set) var isWorking = false
    public private(set) var error: AIError?
    public private(set) var asked: Asked?
    @ObservationIgnored private let asker: SearchAsker?
    @ObservationIgnored private let context: @MainActor () -> SearchAskContext
    @ObservationIgnored private let getText: @MainActor () -> String
    @ObservationIgnored private let setText: @MainActor (String) -> Void
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    public init(asker: SearchAsker?, context: @escaping @MainActor () -> SearchAskContext, text get: @escaping @MainActor () -> String, setText set: @escaping @MainActor (String) -> Void) {
        self.asker = asker
        self.context = context
        getText = get
        setText = set
    }

    public var isAvailable: Bool { asker != nil }

    /// Sends what's typed to Claude; the answer replaces it unless it was edited meanwhile.
    public func ask() {
        let words = getText().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let asker, !words.isEmpty, !isWorking else { return }
        error = nil
        isWorking = true
        let context = context()
        let typed = getText()
        task = Task { [weak self] in
            let result: Result<String, AIError>
            do {
                result = .success(try await asker.query(for: words, context: context))
            } catch let error as AIError {
                result = .failure(error)
            } catch {
                result = .failure(.failed(error.localizedDescription))
            }
            guard let self else { return }
            self.isWorking = false
            guard self.getText() == typed else { return }
            switch result {
            case .success(let query):
                self.asked = Asked(words: words, query: query)
                self.setText(query)
            case .failure(let error):
                self.error = error
            }
        }
    }

    /// Puts the asked words back in the field.
    public func restore() {
        guard let asked else { return }
        self.asked = nil
        setText(asked.words)
    }

    /// ⌘Z restores only while the field still holds the generated query.
    public var canUndo: Bool { asked.map { $0.query == getText() } ?? false }

    /// The field changed: a cleared field drops the chip, any edit drops a stale error.
    public func textChanged(_ text: String) {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { asked = nil }
        if !isWorking { error = nil }
    }
}
#endif
