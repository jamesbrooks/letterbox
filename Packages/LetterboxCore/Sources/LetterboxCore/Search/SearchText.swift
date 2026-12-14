import Foundation

/// Body text for the search index: plain text as is, HTML with tags, styles and scripts stripped.
enum SearchText {
    static let maxCharacters = 100_000

    static func plain(html: String?, text: String?) -> String {
        let source: String
        if let text, !text.isEmpty {
            source = text
        } else if let html {
            source = strip(html)
        } else {
            return ""
        }
        let collapsed = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(maxCharacters))
    }

    static func strip(_ html: String) -> String {
        html
            .replacingOccurrences(of: "(?is)<(style|script|head|title)\\b[^>]*>.*?</\\1\\s*>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "(?s)<!--.*?-->", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
    }
}
