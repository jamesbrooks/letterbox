import Foundation

/// A search as typed, parsed into what the local index can answer; Gmail always gets `raw` unchanged.
public struct SearchQuery: Equatable, Sendable {
    public enum Field: String, Sendable {
        case any, subject, sender, recipients
    }

    public struct Term: Equatable, Sendable {
        public var field: Field
        public var tokens: [String]
        public var prefix: Bool
        public var negated = false
        /// Joined to the next term with OR instead of AND.
        public var orWithNext = false
    }

    public var raw: String
    public var terms: [Term] = []
    public var requiredLabels: [String] = []
    public var excludedLabels: [String] = []
    /// Label names from `label:` or `in:<label>`, matched against each account's labels.
    public var labelNames: [String] = []
    public var hasAttachment = false
    public var before: Date?
    public var after: Date?
    /// Bin and Spam are searched only when the query asks for them, as in Gmail.
    public var includesBinAndSpam = false
    /// False when the query uses an operator the cache can't answer, so only Gmail's hits count.
    public var isLocallySupported = true

    static let gmailOperators: Set<String> = [
        "from", "to", "cc", "bcc", "subject", "label", "is", "in", "has", "filename", "larger", "smaller", "size",
        "before", "after", "older", "newer", "older_than", "newer_than", "category", "list", "deliveredto", "rfc822msgid",
    ]

    public init(_ raw: String, now: Date = .now, calendar: Calendar = .current) {
        self.raw = raw
        for word in Self.lex(raw) { apply(word, now: now, calendar: calendar) }
        if terms.allSatisfy(\.negated) && !terms.isEmpty { isLocallySupported = false }
    }

    /// Nothing to search for: an empty or blank field.
    public var isEmpty: Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Words to highlight in result rows.
    public var highlightTerms: [String] {
        Array(Set(terms.filter { !$0.negated }.flatMap(\.tokens))).sorted { $0.count > $1.count }
    }

    /// The FTS5 MATCH expression for the text terms, or nil when the query has none.
    public var ftsMatch: String? {
        let positive = terms.filter { !$0.negated && !$0.tokens.isEmpty }
        guard !positive.isEmpty else { return nil }
        var groups: [[Term]] = []
        var joinNext = false
        for term in positive {
            if joinNext, !groups.isEmpty { groups[groups.count - 1].append(term) } else { groups.append([term]) }
            joinNext = term.orWithNext
        }
        var expression = groups.map { group in
            group.count == 1 ? Self.fts(group[0]) : "(" + group.map(Self.fts).joined(separator: " OR ") + ")"
        }.joined(separator: " AND ")
        for term in terms where term.negated && !term.tokens.isEmpty {
            expression += " NOT " + Self.fts(term)
        }
        return expression
    }

    static func fts(_ term: Term) -> String {
        let phrase = "\"" + term.tokens.joined(separator: " ") + "\"" + (term.prefix ? " *" : "")
        return term.field == .any ? phrase : "\(term.field.rawValue) : \(phrase)"
    }

    /// Splits text the way SQLite's unicode61 tokenizer does: runs of letters and digits, lowercased.
    public static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    // MARK: Parsing

    struct Word: Equatable {
        var text: String
        var quoted: Bool
        var negated: Bool
        var key: String?
    }

    static func lex(_ raw: String) -> [Word] {
        var words: [Word] = []
        var current = ""
        var inQuotes = false
        var quoted = false
        func flush() {
            defer { current = ""; quoted = false }
            guard !current.isEmpty else { return }
            var text = current
            var negated = false
            if text.hasPrefix("-"), text.count > 1 {
                negated = true
                text.removeFirst()
            }
            var key: String?
            if let colon = text.firstIndex(of: ":"), colon != text.startIndex {
                let name = text[..<colon].lowercased()
                if gmailOperators.contains(name) {
                    key = name
                    text = String(text[text.index(after: colon)...])
                }
            }
            let isQuoted = text.hasPrefix("\"")
            words.append(Word(text: text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")), quoted: isQuoted || quoted, negated: negated, key: key))
        }
        for character in raw {
            if character == "\"" {
                inQuotes.toggle()
                if !inQuotes { quoted = true }
                current.append(character)
            } else if character.isWhitespace && !inQuotes {
                flush()
            } else {
                current.append(character)
            }
        }
        flush()
        return words
    }

    private mutating func apply(_ word: Word, now: Date, calendar: Calendar) {
        guard let key = word.key else {
            if word.text == "OR", !word.quoted {
                if let last = terms.indices.last(where: { !terms[$0].negated }) { terms[last].orWithNext = true }
                return
            }
            if word.text == "AND", !word.quoted { return }
            addTerm(.any, word)
            return
        }
        let value = word.text.lowercased()
        switch key {
        case "from": addTerm(.sender, word)
        case "to", "cc": addTerm(.recipients, word)
        case "subject": addTerm(.subject, word)
        case "is":
            switch value {
            case "unread": label("UNREAD", negated: word.negated)
            case "read": label("UNREAD", negated: !word.negated)
            case "starred", "flagged": label("STARRED", negated: word.negated)
            case "important": label("IMPORTANT", negated: word.negated)
            default: isLocallySupported = false
            }
        case "in":
            switch value {
            case "inbox": label("INBOX", negated: word.negated)
            case "sent": label("SENT", negated: word.negated)
            case "draft", "drafts": label("DRAFT", negated: word.negated)
            case "starred": label("STARRED", negated: word.negated)
            case "trash", "bin":
                includesBinAndSpam = true
                label("TRASH", negated: word.negated)
            case "spam":
                includesBinAndSpam = true
                label("SPAM", negated: word.negated)
            case "anywhere", "all": includesBinAndSpam = true
            default: labelName(value, negated: word.negated)
            }
        case "label": labelName(value, negated: word.negated)
        case "has":
            if value == "attachment", !word.negated { hasAttachment = true } else { isLocallySupported = false }
        case "before", "older":
            guard let date = Self.date(value, calendar: calendar), !word.negated else { return unsupported() }
            before = min(before ?? date, date)
        case "after", "newer":
            guard let date = Self.date(value, calendar: calendar), !word.negated else { return unsupported() }
            after = max(after ?? date, date)
        case "older_than", "newer_than":
            guard let date = Self.relative(value, now: now, calendar: calendar), !word.negated else { return unsupported() }
            if key == "older_than" { before = min(before ?? date, date) } else { after = max(after ?? date, date) }
        default:
            unsupported()
        }
    }

    private mutating func unsupported() {
        isLocallySupported = false
    }

    private mutating func addTerm(_ field: Field, _ word: Word) {
        let tokens = Self.tokens(word.text)
        guard !tokens.isEmpty else { return }
        terms.append(Term(field: field, tokens: tokens, prefix: !word.quoted, negated: word.negated))
    }

    private mutating func label(_ id: String, negated: Bool) {
        if negated { excludedLabels.append(id) } else { requiredLabels.append(id) }
    }

    private mutating func labelName(_ name: String, negated: Bool) {
        guard !negated, !name.isEmpty else { return unsupported() }
        labelNames.append(name)
    }

    /// Gmail's date forms: 2026/12/01, 2026-12-01, 12/01/2026, or seconds since 1970.
    static func date(_ text: String, calendar: Calendar) -> Date? {
        if text.count >= 9, text.allSatisfy(\.isNumber), let seconds = TimeInterval(text) { return Date(timeIntervalSince1970: seconds) }
        let parts = text.split { $0 == "/" || $0 == "-" }.compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let (year, month, day) = parts[0] > 31 ? (parts[0], parts[1], parts[2]) : (parts[2], parts[0], parts[1])
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
    }

    /// `older_than`/`newer_than` values: 3d, 2m, 1y.
    static func relative(_ text: String, now: Date, calendar: Calendar) -> Date? {
        guard let unit = text.last, let amount = Int(text.dropLast()) else { return nil }
        switch unit {
        case "d": return calendar.date(byAdding: .day, value: -amount, to: now)
        case "m": return calendar.date(byAdding: .month, value: -amount, to: now)
        case "y": return calendar.date(byAdding: .year, value: -amount, to: now)
        default: return nil
        }
    }

    /// Gmail matches label names case-insensitively, with spaces written as dashes.
    static func labelKey(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "/", with: "-")
    }
}
