import Foundation

/// A one-time code or a lone sign-in link found in a message.
public enum SignIn: Hashable, Sendable {
    case code(String)
    case link(URL)

    public init?(code: String?, link: String?) {
        if let code {
            self = .code(code)
        } else if let link, let url = URL(string: link) {
            self = .link(url)
        } else {
            return nil
        }
    }

    /// What Copy puts on the pasteboard: the code without its space, or the link.
    public var copyText: String {
        switch self {
        case .code(let code): code
        case .link(let url): url.absoluteString
        }
    }

    /// The list chip's title.
    public var chipTitle: String {
        switch self {
        case .code(let code): "Copy \(CodeDetector.display(code))"
        case .link: "Copy Link"
        }
    }

    public var isCode: Bool {
        if case .code = self { true } else { false }
    }
}

/// Finds one-time codes and sign-in links in mail, as iOS does for SMS.
public enum CodeDetector {
    /// Subjects worth fetching the body for when the subject and snippet hold no code.
    public static func isLikely(subject: String) -> Bool {
        subject.range(of: #"\b(codes?|verif\w*|sign[- ]?in|log[- ]?in|otp|passcode|one[- ]time|confirm\w*|magic link|2fa)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The first code beside a code keyword, without spaces; hyphens stay in letter codes.
    public static func code(in text: String) -> String? {
        let keywords = keywordRanges(in: text)
        guard !keywords.isEmpty else { return nil }
        let ns = text as NSString
        for match in candidate.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let found = ns.substring(with: match.range)
            guard isCodeShaped(found), nearKeyword(match.range, keywords),
                  !isNegative(match.range, in: ns, value: found) else { continue }
            return normalized(found)
        }
        return nil
    }

    /// The one sign-in link in a body; none when there are several different ones.
    public static func signInLink(html: String?, text: String?) -> String? {
        var links: Set<String> = []
        if let html {
            let ns = html as NSString
            for match in anchor.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
                let href = decodeEntities(ns.substring(with: match.range(at: 2)))
                let label = decodeEntities(SearchText.strip(ns.substring(with: match.range(at: 3))))
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if isSignInLabel(label), isSecure(href) { links.insert(href) }
            }
        } else if let text {
            let lines = text.components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let context = (index > 0 ? lines[index - 1] + " " : "") + line
                guard context.range(of: signInWords, options: [.regularExpression, .caseInsensitive]) != nil,
                      context.range(of: "unsubscribe", options: .caseInsensitive) == nil else { continue }
                let ns = line as NSString
                for match in url.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                    links.insert(ns.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: ".,;)>]")))
                }
            }
        }
        return links.count == 1 ? links.first : nil
    }

    /// Plain text for detection, keeping line breaks between blocks so separate numbers don't run together.
    public static func text(html: String?, text: String?) -> String {
        if let text, !text.isEmpty { return text }
        guard let html else { return "" }
        let broken = html.replacingOccurrences(of: #"(?i)<br\s*/?>|</(p|div|tr|td|th|li|h[1-6]|table)>"#, with: "\n", options: .regularExpression)
        return decodeEntities(SearchText.strip(broken))
    }

    /// Splits a six or eight digit code in half, as it's usually read: 482 913.
    public static func display(_ code: String) -> String {
        guard code.allSatisfy(\.isASCIIDigit), code.count == 6 || code.count == 8 else { return code }
        let half = code.index(code.startIndex, offsetBy: code.count / 2)
        return "\(code[..<half]) \(code[half...])"
    }

    // MARK: Codes

    private static let candidate = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])([0-9]{3,4}[ -][0-9]{3,4}|[A-Z0-9]{2,4}-[A-Z0-9]{2,4}|[A-Z0-9]{4,8})(?![\p{L}\p{N}])"#)
    private static let keyword = try! NSRegularExpression(pattern: #"\b(?:(\w+)\s+)?(codes?|verification|verify|otp|one[- ]time|passcode|pin|2fa|two[- ]factor|sign[- ]in|log[- ]in|login|authenticat\w*)\b"#, options: .caseInsensitive)
    /// Words before "code" that make it something other than a one-time code.
    private static let otherCodes: Set<String> = ["zip", "post", "postal", "area", "country", "promo", "promotional", "discount", "coupon", "voucher", "gift", "source", "qr", "dress", "error", "status", "tracking", "product", "tax", "sort", "swift", "bank", "branch", "airport", "booking", "referral", "offer"]
    /// Nouns just before a number that make it a reference rather than a code.
    private static let references: Set<String> = ["order", "invoice", "ref", "reference", "booking", "tracking", "account", "acct", "phone", "call", "tel", "telephone", "mobile", "fax", "postcode", "abn", "acn", "member", "membership", "customer", "ticket", "case", "issue", "pr", "build", "pipeline", "version", "flight", "room", "unit", "suite", "receipt", "transaction", "policy", "claim", "item", "sku", "model", "serial", "page", "step", "no", "number", "#"]
    private static let promoWords = try! NSRegularExpression(pattern: #"%|\b(off|discount|promo|coupon|voucher|save|checkout|gift card|referral)\b"#, options: .caseInsensitive)
    private static let months = try! NSRegularExpression(pattern: #"\b(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\b"#, options: .caseInsensitive)

    private static func keywordRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        return keyword.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let word = ns.substring(with: match.range(at: 2)).lowercased()
            if word.hasPrefix("code"), match.range(at: 1).location != NSNotFound,
               otherCodes.contains(ns.substring(with: match.range(at: 1)).lowercased()) { return nil }
            return match.range(at: 2)
        }
    }

    private static func isCodeShaped(_ value: String) -> Bool {
        let compact = value.filter { $0 != " " && $0 != "-" }
        guard (4 ... 8).contains(compact.count) else { return false }
        if compact.allSatisfy(\.isASCIIDigit) { return true }
        return !value.contains(" ") && compact.contains(where: \.isASCIIDigit) && compact.contains(where: \.isLetter)
    }

    private static func nearKeyword(_ range: NSRange, _ keywords: [NSRange]) -> Bool {
        keywords.contains { keyword in
            let before = range.location - (keyword.location + keyword.length)
            let after = keyword.location - (range.location + range.length)
            return (0 ... 40).contains(before) || (0 ... 30).contains(after)
        }
    }

    private static func isNegative(_ range: NSRange, in text: NSString, value: String) -> Bool {
        let start = range.location, end = range.location + range.length
        let previous = start > 0 ? text.substring(with: NSRange(location: start - 1, length: 1)) : ""
        let next = end < text.length ? text.substring(with: NSRange(location: end, length: 1)) : ""
        let afterNext = end + 1 < text.length ? text.substring(with: NSRange(location: end + 1, length: 1)) : ""
        if value.range(of: #"^[A-Z]{2,10}-[0-9]+$"#, options: .regularExpression) != nil { return true }
        if "#$£€¥+/.:,-@=_*[".contains(previous) && !previous.isEmpty { return true }
        if "/:%)_@".contains(next) && !next.isEmpty { return true }
        if ".,-".contains(next) && !next.isEmpty && afterNext.first?.isNumber == true { return true }
        // Part of a longer run of numbers, as in a phone number.
        let lookBehind = text.substring(with: NSRange(location: max(0, start - 3), length: start - max(0, start - 3)))
        let lookAhead = text.substring(with: NSRange(location: end, length: min(3, text.length - end)))
        if lookBehind.range(of: #"[0-9)][ -]?$"#, options: .regularExpression) != nil, previous != "" { return true }
        if lookAhead.range(of: #"^[ -][0-9(]"#, options: .regularExpression) != nil { return true }
        let windowStart = max(0, start - 30), windowEnd = min(text.length, end + 30)
        let window = text.substring(with: NSRange(location: windowStart, length: windowEnd - windowStart))
        if promoWords.firstMatch(in: window, range: NSRange(location: 0, length: (window as NSString).length)) != nil { return true }
        if value.count == 4, let year = Int(value), (1900 ... 2099).contains(year) {
            let wideStart = max(0, start - 50), wideEnd = min(text.length, end + 50)
            let wide = text.substring(with: NSRange(location: wideStart, length: wideEnd - wideStart))
            if months.firstMatch(in: wide, range: NSRange(location: 0, length: (wide as NSString).length)) != nil { return true }
        }
        let before = text.substring(with: NSRange(location: max(0, start - 40), length: start - max(0, start - 40)))
        let words = before.lowercased().split { !$0.isLetter && $0 != "#" }.suffix(2)
        if let last = words.last, references.contains(String(last)) { return true }
        if words.count == 2, ["no", "number", "#"].contains(String(words.last!)), references.contains(String(words.first!)) { return true }
        return false
    }

    private static func normalized(_ value: String) -> String {
        let digits = value.filter { $0 != " " && $0 != "-" }
        return digits.allSatisfy(\.isASCIIDigit) ? digits : value.replacingOccurrences(of: " ", with: "")
    }

    // MARK: Links

    private static let anchor = try! NSRegularExpression(pattern: #"<a\b[^>]*?\bhref\s*=\s*(["'])(.*?)\1[^>]*>(.*?)</a\s*>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let url = try! NSRegularExpression(pattern: #"https://[^\s<>"']+"#, options: .caseInsensitive)
    private static let signInWords = #"\b(sign ?in|log ?in|sign me in|log me in|magic link|verify|confirm)\b"#

    private static func isSignInLabel(_ label: String) -> Bool {
        guard !label.isEmpty, label.count <= 40 else { return false }
        let lower = label.lowercased()
        guard !["unsubscribe", "preferences", "privacy", "help", "support"].contains(where: lower.contains) else { return false }
        return lower.range(of: signInWords, options: .regularExpression) != nil
    }

    private static func isSecure(_ href: String) -> Bool {
        URL(string: href)?.scheme?.lowercased() == "https"
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
