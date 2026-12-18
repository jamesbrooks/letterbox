import Foundation

/// A `mailto:` unsubscribe address with the subject and body the list asks for.
public struct UnsubscribeMail: Sendable, Equatable {
    public var to: [String]
    public var subject: String
    public var body: String

    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == "mailto", let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = components.queryItems ?? []
        let value = { (name: String) in items.first { $0.name.lowercased() == name }?.value ?? "" }
        to = (components.path.removingPercentEncoding ?? components.path).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("@") }
        guard !to.isEmpty else { return nil }
        subject = value("subject")
        body = value("body")
    }
}

/// How a list asks to be left: RFC 2369 `List-Unsubscribe`, with RFC 8058 one-click when `List-Unsubscribe-Post` says so.
public struct ListUnsubscribe: Sendable, Equatable {
    public enum Method: Sendable, Equatable {
        /// Letterbox POSTs `List-Unsubscribe=One-Click` to the link.
        case oneClick(URL)
        /// Letterbox sends a message to the address.
        case mail(UnsubscribeMail)
        /// Only a web page; it opens in the browser.
        case web(URL)
    }

    public var links: [URL]
    public var method: Method

    public init?(header: String?, post: String?) {
        guard let header else { return nil }
        let unfolded = header.replacingOccurrences(of: #"\r?\n[ \t]*"#, with: " ", options: .regularExpression)
        var items: [String] = []
        if unfolded.contains("<") {
            let ns = unfolded as NSString
            let bracketed = try! NSRegularExpression(pattern: "<([^>]*)>")
            items = bracketed.matches(in: unfolded, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        } else {
            items = unfolded.split(separator: ",").map(String.init)
        }
        links = items.compactMap { item in
            let trimmed = item.filter { !$0.isWhitespace }
            guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["mailto", "https", "http"].contains(scheme) else { return nil }
            return url
        }
        let https = links.first { $0.scheme?.lowercased() == "https" }
        let isOneClick = post?.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("List-Unsubscribe=One-Click") == .orderedSame } ?? false
        if isOneClick, let https {
            method = .oneClick(https)
        } else if let mail = links.lazy.compactMap(UnsubscribeMail.init).first {
            method = .mail(mail)
        } else if let web = https ?? links.first(where: { $0.scheme?.lowercased() == "http" }) {
            method = .web(web)
        } else {
            return nil
        }
    }

    /// Whether unsubscribing happens inside Letterbox and so asks first; a web page needs no confirmation.
    public var needsConfirmation: Bool {
        if case .web = method { return false }
        return true
    }

    /// What identifies the list: the `List-Id` value, else the sender.
    public static func key(listID: String?, fromAddress: String) -> String {
        if let id = listIdentifier(listID) { return "list:\(id)" }
        return "sender:\(fromAddress.lowercased())"
    }

    /// The part of a `List-Id` in angle brackets, or the whole value when there are none.
    static func listIdentifier(_ listID: String?) -> String? {
        guard let listID = listID?.trimmingCharacters(in: .whitespacesAndNewlines), !listID.isEmpty else { return nil }
        if let open = listID.lastIndex(of: "<"), let close = listID[open...].firstIndex(of: ">") {
            let inner = listID[listID.index(after: open) ..< close].trimmingCharacters(in: .whitespaces)
            if !inner.isEmpty { return inner.lowercased() }
        }
        return listID.lowercased()
    }

    /// A name for the list: the `List-Id` phrase, else the sender's name or address.
    public static func name(listID: String?, from: EmailAddress?) -> String {
        if let listID, let open = listID.firstIndex(of: "<") {
            let phrase = listID[..<open].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
            if !phrase.isEmpty { return phrase }
        }
        return from?.displayName ?? "this list"
    }
}
