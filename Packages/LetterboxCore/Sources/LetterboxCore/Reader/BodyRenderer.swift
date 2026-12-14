import Foundation
import SwiftSoup

public struct RenderedBody: Sendable, Equatable {
    public var html: String
    public var blockedRemoteContent: Bool
    /// True when the sender set colours or backgrounds, so the body keeps its own look on a light card.
    public var isStyled: Bool = false
}

/// Theme colours (as CSS) used for mail that sets no colours of its own.
public struct ReaderPalette: Sendable, Equatable {
    public var text: String
    public var secondaryText: String
    public var accent: String
    public var card: String
    public var isDark: Bool

    public init(text: String, secondaryText: String, accent: String, card: String, isDark: Bool) {
        self.text = text
        self.secondaryText = secondaryText
        self.accent = accent
        self.card = card
        self.isDark = isDark
    }

    public static let light = ReaderPalette(text: "#1d1d1f", secondaryText: "#6e6e73", accent: "#0a66d8", card: "#ffffff", isDark: false)
}

public enum BodyRenderer {
    static let removedTags = ["script", "iframe", "frame", "frameset", "object", "embed", "applet", "base", "meta", "link", "form", "input", "button", "textarea", "select", "portal", "svg"]
    static let urlAttributes = ["href", "src", "action", "formaction", "xlink:href", "background", "poster", "srcset", "data"]

    public static func contentSecurityPolicy(allowRemote: Bool) -> String {
        let remote = allowRemote ? " https: http:" : ""
        return "default-src 'none'; style-src 'unsafe-inline'\(remote); img-src data:\(remote); font-src data:\(remote); media-src 'none'; script-src 'none'; form-action 'none'"
    }

    public static func render(html: String?, text: String?, inlineImages: [String: String] = [:], allowRemote: Bool, palette: ReaderPalette = .light) -> RenderedBody {
        if let html, !html.isEmpty {
            return sanitize(html, inlineImages: inlineImages, allowRemote: allowRemote, palette: palette)
        }
        return RenderedBody(html: wrap(plainTextHTML(text ?? ""), allowRemote: false, styled: false, palette: palette, extraHead: ""), blockedRemoteContent: false)
    }

    static let colourDeclaration = #"(^|[;{\s])(background(-color|-image)?|color)\s*:"#

    /// Whether the sender set text colours or backgrounds anywhere; such mail would be unreadable on a dark reader.
    static func setsOwnColours(_ document: Document) throws -> Bool {
        if try !document.select("[bgcolor], [background], font[color], body[text], body[link]").isEmpty() { return true }
        for element in try document.select("[style]").array() where try element.attr("style").range(of: colourDeclaration, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        for style in try document.select("style").array() where try style.html().range(of: colourDeclaration, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }

    public static func sanitize(_ html: String, inlineImages: [String: String] = [:], allowRemote: Bool, palette: ReaderPalette = .light) -> RenderedBody {
        var blocked = false
        do {
            let document = try SwiftSoup.parse(html)
            let styled = try setsOwnColours(document)
            for tag in removedTags { try document.select(tag).remove() }
            var styles: [String] = []
            for style in try document.select("style").array() {
                var css = try style.html()
                if !allowRemote, containsRemoteURL(css) {
                    blocked = true
                    css = stripRemoteURLs(css)
                }
                css = css.replacingOccurrences(of: "@import", with: "@-letterbox-blocked-import", options: .caseInsensitive)
                styles.append(css)
                try style.remove()
            }
            for element in try document.getAllElements().array() {
                guard let attributes = element.getAttributes() else { continue }
                for attribute in attributes.asList() {
                    let key = attribute.getKey().lowercased()
                    let value = attribute.getValue().trimmingCharacters(in: .whitespacesAndNewlines)
                    if key.hasPrefix("on") {
                        try element.removeAttr(attribute.getKey())
                    } else if urlAttributes.contains(key) {
                        let lower = value.lowercased()
                        if lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") || (lower.hasPrefix("data:") && key == "href") {
                            try element.removeAttr(attribute.getKey())
                        } else if lower.hasPrefix("cid:") {
                            let cid = String(value.dropFirst(4))
                            if let data = inlineImages[cid] ?? inlineImages[cid.removingPercentEncoding ?? cid] {
                                try element.attr(attribute.getKey(), data)
                            } else {
                                try element.removeAttr(attribute.getKey())
                            }
                        } else if key != "href", !allowRemote, isRemote(lower) {
                            blocked = true
                            try element.removeAttr(attribute.getKey())
                            try element.attr("data-letterbox-blocked", "true")
                        }
                    } else if key == "style", !allowRemote, containsRemoteURL(value) {
                        blocked = true
                        try element.attr(attribute.getKey(), stripRemoteURLs(value))
                    }
                }
            }
            let head = styles.map { "<style>\($0)</style>" }.joined()
            var body = try document.body()?.html() ?? ""
            if let element = document.body() {
                var style = try element.attr("style")
                if let bgcolor = try? element.attr("bgcolor"), !bgcolor.isEmpty { style += ";background-color:\(bgcolor)" }
                if let text = try? element.attr("text"), !text.isEmpty { style += ";color:\(text)" }
                if !style.isEmpty { body = "<div class=\"lb-body\" style=\"\(escape(style))\">\(body)</div>" }
            }
            return RenderedBody(html: wrap(body, allowRemote: allowRemote, styled: styled, palette: palette, extraHead: head), blockedRemoteContent: blocked, isStyled: styled)
        } catch {
            Log.ui.error("Couldn't sanitise a message body: \(error.localizedDescription, privacy: .public)")
            return RenderedBody(html: wrap(plainTextHTML(html), allowRemote: false, styled: false, palette: palette, extraHead: ""), blockedRemoteContent: false)
        }
    }

    /// The body's HTML without scripts, frames, forms, handlers or `javascript:` links, `cid:` images inlined, for quoting in a reply.
    public static func sanitizedFragment(_ html: String, inlineImages: [String: String]) -> String {
        do {
            let document = try SwiftSoup.parse(html)
            document.outputSettings().prettyPrint(pretty: false)
            for tag in removedTags { try document.select(tag).remove() }
            for element in try document.getAllElements().array() {
                guard let attributes = element.getAttributes() else { continue }
                for attribute in attributes.asList() {
                    let key = attribute.getKey().lowercased()
                    let value = attribute.getValue().trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = value.lowercased()
                    if key.hasPrefix("on") {
                        try element.removeAttr(attribute.getKey())
                    } else if urlAttributes.contains(key) {
                        if lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") || (lower.hasPrefix("data:") && key == "href") {
                            try element.removeAttr(attribute.getKey())
                        } else if lower.hasPrefix("cid:") {
                            let cid = String(value.dropFirst(4))
                            if let data = inlineImages[cid] ?? inlineImages[cid.removingPercentEncoding ?? cid] {
                                try element.attr(attribute.getKey(), data)
                            } else {
                                try element.removeAttr(attribute.getKey())
                            }
                        }
                    }
                }
            }
            let styles = try document.head()?.select("style").array().map { try $0.outerHtml() }.joined() ?? ""
            return styles + (try document.body()?.html() ?? "")
        } catch {
            return plainTextHTML(html)
        }
    }

    static func isRemote(_ value: String) -> Bool {
        value.hasPrefix("http:") || value.hasPrefix("https:") || value.hasPrefix("//") || value.contains("http://") || value.contains("https://")
    }

    static func containsRemoteURL(_ css: String) -> Bool {
        css.range(of: #"url\(\s*['"]?\s*(https?:|//)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func stripRemoteURLs(_ css: String) -> String {
        css.replacingOccurrences(of: #"url\(\s*['"]?\s*(https?:|//)[^)]*\)"#, with: "none", options: [.regularExpression, .caseInsensitive])
    }

    public static func plainTextHTML(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let rendered = lines.map { line -> String in
            let html = linkify(line)
            return line.hasPrefix(">") ? "<span class=\"lb-quote\">\(html)</span>" : html
        }
        return "<div class=\"lb-plain\">\(rendered.joined(separator: "\n"))</div>"
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func linkify(_ text: String) -> String {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return escape(text) }
        let source = text as NSString
        var result = ""
        var location = 0
        for match in detector.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let url = match.url, ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { continue }
            result += escape(source.substring(with: NSRange(location: location, length: match.range.location - location)))
            result += "<a href=\"\(escape(url.absoluteString))\">\(escape(source.substring(with: match.range)))</a>"
            location = match.range.location + match.range.length
        }
        return result + escape(source.substring(from: location))
    }

    static func wrap(_ body: String, allowRemote: Bool, styled: Bool, palette: ReaderPalette, extraHead: String) -> String {
        let base: String
        if styled {
            base = "html{background:\(palette.card)}body{margin:0;padding:16px;font:14px/1.5 -apple-system,BlinkMacSystemFont,sans-serif;color:#1d1d1f;background:\(palette.card);overflow-wrap:break-word}a{color:#0a66d8}"
        } else {
            base = "html,body{background:transparent}body{margin:0;padding:0;font:14px/1.55 -apple-system,BlinkMacSystemFont,sans-serif;color:\(palette.text);overflow-wrap:break-word}a{color:\(palette.accent)}.lb-quote{color:\(palette.secondaryText)}blockquote{border-left-color:\(palette.secondaryText)!important;color:\(palette.secondaryText)}"
        }
        let scheme = styled || !palette.isDark ? "light" : "dark"
        return """
        <!doctype html><html><head><meta charset="utf-8">\
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy(allowRemote: allowRemote))">\
        <meta name="color-scheme" content="\(scheme)">\
        <style>img{max-width:100%;height:auto}.lb-plain{white-space:pre-wrap}.lb-quote{color:#6e6e73}\
        blockquote{margin:0 0 0 .6em;padding-left:.8em;border-left:2px solid #d2d2d7;color:#424245}\(base)</style>\
        \(extraHead)</head><body>\(body)</body></html>
        """
    }
}
