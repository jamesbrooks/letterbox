import Foundation

/// Short, readable text for search results, cut around the words that matched.
enum MatchSnippet {
    static let length = 200

    /// Drops the invisible characters newsletters pad previews with, keeping the joiners inside words and emoji.
    static func clean(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var kept = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            if scalar.properties.isDefaultIgnorableCodePoint {
                guard let previous = kept.last, !isBlank(previous) else { continue }
                switch scalar {
                case "\u{FE0F}": break
                case "\u{200C}", "\u{200D}":
                    guard index + 1 < scalars.count, !isBlank(scalars[index + 1]) else { continue }
                default: continue
                }
            }
            kept.append(scalar)
        }
        return String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isBlank(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || (scalar.properties.isDefaultIgnorableCodePoint && scalar != "\u{FE0F}")
    }

    /// Whether the row already shows a match, or the query has no words to look for in the body.
    static func isVisible(_ query: SearchQuery, in message: CachedMessage) -> Bool {
        let terms = bodyTerms(query)
        let shown = [message.subject, message.from?.formatted ?? "", message.snippet]
        return terms.isEmpty || terms.contains { term in shown.contains { firstMatch(term, in: $0) != nil } }
    }

    /// Text around the first match of the longest term found, or nil when none is.
    static func around(_ query: SearchQuery, in text: String) -> String? {
        let text = clean(text)
        for term in bodyTerms(query) {
            guard let match = firstMatch(term, in: text) else { continue }
            let lead = text.index(match, offsetBy: -length / 3, limitedBy: text.startIndex) ?? text.startIndex
            var start = lead
            if start > text.startIndex, let space = text[start ..< match].firstIndex(of: " ") { start = text.index(after: space) }
            let end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
            return (start > text.startIndex ? "…" : "") + text[start ..< end] + (end < text.endIndex ? "…" : "")
        }
        return nil
    }

    private static func bodyTerms(_ query: SearchQuery) -> [[String]] {
        query.terms.filter { !$0.negated && $0.field == .any && !$0.tokens.isEmpty }.map(\.tokens)
            .sorted { $0.joined().count > $1.joined().count }
    }

    private static func firstMatch(_ term: [String], in text: String) -> String.Index? {
        let starts = SearchHighlight.ranges(of: [term[0]], in: text).map(\.lowerBound)
        guard term.count > 1 else { return starts.first }
        return starts.first { start in
            let following = SearchQuery.tokens(String(text[start...].prefix(length)))
            return following.count >= term.count && following.starts(with: term.dropLast()) && following[term.count - 1].hasPrefix(term[term.count - 1])
        }
    }
}
