import Foundation
import SwiftSoup

public struct RenderedBody: Sendable, Equatable {
    public var html: String
    public var blockedRemoteContent: Bool
    /// True when the sender set backgrounds, so the body keeps its own look on a light card.
    public var isStyled: Bool = false
    /// Mail with no HTML part, line by line, so the reader can show it without a web view.
    public var plainText: [PlainTextLine]?
    /// The same mail without the earlier conversation quoted at its end, when it has any.
    public var trimmed: TrimmedBody?

    /// What a reader that hides quoted history draws.
    public func shown(withHistory: Bool) -> RenderedBody {
        guard !withHistory, let trimmed else { return self }
        return RenderedBody(html: trimmed.html, blockedRemoteContent: trimmed.blockedRemoteContent, isStyled: trimmed.isStyled, plainText: trimmed.plainText)
    }
}

public struct TrimmedBody: Sendable, Equatable {
    public var html: String
    public var blockedRemoteContent: Bool
    public var isStyled: Bool
    public var plainText: [PlainTextLine]?

    init(_ body: RenderedBody) {
        html = body.html
        blockedRemoteContent = body.blockedRemoteContent
        isStyled = body.isStyled
        plainText = body.plainText
    }
}

public struct PlainTextLine: Sendable, Equatable {
    public var text: AttributedString
    public var isQuote: Bool
}

/// Theme colours (as CSS) used for mail that sets no colours of its own.
public struct ReaderPalette: Sendable, Equatable {
    public var text: String
    public var secondaryText: String
    public var accent: String
    public var card: String
    /// The reader's own background, which unstyled mail sits on.
    public var background: String
    public var isDark: Bool

    public init(text: String, secondaryText: String, accent: String, card: String, background: String, isDark: Bool) {
        self.text = text
        self.secondaryText = secondaryText
        self.accent = accent
        self.card = card
        self.background = background
        self.isDark = isDark
    }

    public static let light = ReaderPalette(text: "#1d1d1f", secondaryText: "#6e6e73", accent: "#0a66d8", card: "#ffffff", background: "#ffffff", isDark: false)
}

public enum BodyRenderer {
    static let removedTags = ["script", "iframe", "frame", "frameset", "object", "embed", "applet", "base", "meta", "link", "form", "input", "button", "textarea", "select", "portal", "svg"]
    static let urlAttributes = ["href", "src", "action", "formaction", "xlink:href", "background", "poster", "srcset", "data"]

    public static func contentSecurityPolicy(allowRemote: Bool) -> String {
        let remote = allowRemote ? " https: http:" : ""
        return "default-src 'none'; style-src 'unsafe-inline'\(remote); img-src data:\(remote); font-src data:\(remote); media-src 'none'; script-src 'none'; form-action 'none'"
    }

    public static func render(html: String?, text: String?, inlineImages: [String: String] = [:], allowRemote: Bool, palette: ReaderPalette = .light, trimsHistory: Bool = true) -> RenderedBody {
        if let html, !html.isEmpty {
            var body = sanitize(html, inlineImages: inlineImages, allowRemote: allowRemote, palette: palette)
            if trimsHistory, let own = QuotedHistory.removed(fromHTML: html) {
                body.trimmed = TrimmedBody(sanitize(own, inlineImages: inlineImages, allowRemote: allowRemote, palette: palette))
            }
            return body
        }
        var body = plainBody(text ?? "", palette: palette)
        let lines = (text ?? "").replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if trimsHistory, let count = QuotedHistory.ownLineCount(in: lines) {
            body.trimmed = TrimmedBody(plainBody(lines[..<count].joined(separator: "\n"), palette: palette))
        }
        return body
    }

    private static func plainBody(_ text: String, palette: ReaderPalette) -> RenderedBody {
        RenderedBody(html: wrap(plainTextHTML(text), allowRemote: false, styled: false, palette: palette, extraHead: ""), blockedRemoteContent: false, plainText: plainTextLines(text))
    }

    public static func plainTextLines(_ text: String) -> [PlainTextLine] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { line in
            var attributed = AttributedString(line)
            for (range, url) in links(in: line) {
                if let swiftRange = Range(range, in: line), let lower = AttributedString.Index(swiftRange.lowerBound, within: attributed),
                   let upper = AttributedString.Index(swiftRange.upperBound, within: attributed) {
                    attributed[lower ..< upper].link = url
                }
            }
            return PlainTextLine(text: attributed, isQuote: line.hasPrefix(">"))
        }
    }

    static let inlineTags: Set<String> = ["span", "mark", "a", "b", "strong", "i", "em", "u", "s", "font", "code", "kbd", "tt", "sub", "sup", "small", "abbr", "cite", "q", "ins", "del", "label"]
    static var backgroundDeclaration: Regex<(Substring, Substring)> { #/(?i)(?:^|[;{\s])background(?:-color|-image)?\s*:\s*([^;}]+)/# }

    /// Whether a style sets a visible background.
    static func setsBackground(css: String) -> Bool {
        css.matches(of: backgroundDeclaration).contains { match in
            let value = match.output.1.trimmingCharacters(in: .whitespaces).lowercased()
            return !["transparent", "none", "inherit", "initial", "unset", "none !important", "transparent !important"].contains(value)
                && value.range(of: #"^rgba\([^)]*,\s*0(\.0+)?\s*\)"#, options: .regularExpression) == nil
        }
    }

    /// Whether the sender painted backgrounds on the page, tables, cells or wrappers; small inline highlights don't count.
    static func needsCard(_ document: Document) throws -> Bool {
        for element in try document.select("[bgcolor], [background]").array() where !inlineTags.contains(element.tagName().lowercased()) {
            let value = try element.hasAttr("bgcolor") ? element.attr("bgcolor") : element.attr("background")
            if !value.trimmingCharacters(in: .whitespaces).isEmpty, value.lowercased() != "transparent" { return true }
        }
        for element in try document.select("[style]").array() where !inlineTags.contains(element.tagName().lowercased()) {
            if setsBackground(css: try element.attr("style")) { return true }
        }
        for style in try document.select("style").array() {
            for rule in try style.html().matches(of: #/([^{}]*)\{([^{}]*)\}/#) where setsBackground(css: String(rule.output.2)) {
                let selectors = rule.output.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                let inlineOnly = selectors.allSatisfy { selector in
                    let last = selector.split(whereSeparator: { " >+~".contains($0) }).last.map(String.init) ?? ""
                    let tag = last.prefix { $0.isLetter || $0.isNumber }
                    return inlineTags.contains(String(tag))
                }
                if !inlineOnly { return true }
            }
        }
        return false
    }

    /// Swaps sender text colours that would be hard to read on the reader background.
    static func adaptColours(_ document: Document, palette: ReaderPalette) throws {
        guard let adapter = ColourAdapter(palette: palette) else { return }
        for element in try document.select("[style]").array() {
            let style = try element.attr("style")
            let adapted = adapter.adaptCSS(style)
            if adapted != style { try element.attr("style", adapted) }
        }
        for element in try document.select("font[color]").array() {
            if let colour = adapter.adapt(try element.attr("color")) { try element.attr("color", colour) }
        }
        if let body = document.body(), body.hasAttr("text"), let colour = adapter.adapt(try body.attr("text")) {
            try body.attr("text", colour)
        }
        for style in try document.select("style").array() {
            let css = try style.html()
            let adapted = adapter.adaptCSS(css)
            if adapted != css { try style.html(adapted) }
        }
    }

    public static func sanitize(_ html: String, inlineImages: [String: String] = [:], allowRemote: Bool, palette: ReaderPalette = .light) -> RenderedBody {
        var blocked = false
        do {
            let document = try SwiftSoup.parse(html)
            let styled = try needsCard(document)
            if !styled { try adaptColours(document, palette: palette) }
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
                            let key = inlineImages[cid] != nil ? cid : cid.removingPercentEncoding ?? cid
                            if let data = inlineImages[key] {
                                try element.attr(attribute.getKey(), data)
                                try element.attr("data-letterbox-cid", key)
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

    /// Web and mail links in a line of plain text.
    static func links(in text: String) -> [(NSRange, URL)] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        return detector.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).compactMap { match in
            guard let url = match.url, ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return (match.range, url)
        }
    }

    static func linkify(_ text: String) -> String {
        let source = text as NSString
        var result = ""
        var location = 0
        for (range, url) in links(in: text) {
            result += escape(source.substring(with: NSRange(location: location, length: range.location - location)))
            result += "<a href=\"\(escape(url.absoluteString))\">\(escape(source.substring(with: range)))</a>"
            location = range.location + range.length
        }
        return result + escape(source.substring(from: location))
    }

    /// Script returning a reader page's full height in CSS pixels, counting content that spills past the root box.
    public static let heightScript = "const b = document.body, r = b.getBoundingClientRect(), m = parseFloat(getComputedStyle(b).marginBottom) || 0; return Math.max(document.documentElement.getBoundingClientRect().height, r.top + Math.max(r.height, b.scrollHeight) + m)"

    /// Script that lets fixed-width tables shrink when a page is wider than its view, as Mail wraps them, then returns `heightScript`'s height.
    public static let fitAndHeightScript = "const root = document.documentElement; root.classList.remove('lb-fit'); if (root.scrollWidth > root.clientWidth + 1) root.classList.add('lb-fit'); " + heightScript

    static func wrap(_ body: String, allowRemote: Bool, styled: Bool, palette: ReaderPalette, extraHead: String) -> String {
        let base: String
        if styled {
            base = "html{background:\(palette.card)}body{margin:0;padding:16px;box-sizing:border-box;font:14px -apple-system,BlinkMacSystemFont,sans-serif;color:#1d1d1f;background:\(palette.card);overflow-wrap:break-word}a{color:#0a66d8}"
        } else {
            base = "html,body{background:transparent}body{margin:0;padding:0;font:14px/1.55 -apple-system,BlinkMacSystemFont,sans-serif;color:\(palette.text);overflow-wrap:break-word}a{color:\(palette.accent)}.lb-quote{color:\(palette.secondaryText)}blockquote{border-left-color:\(palette.secondaryText)!important;color:\(palette.secondaryText)}"
        }
        let scheme = styled || !palette.isDark ? "light" : "dark"
        return """
        <!doctype html><html><head><meta charset="utf-8">\
        <meta name="viewport" content="width=device-width">\
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy(allowRemote: allowRemote))">\
        <meta name="color-scheme" content="\(scheme)">\
        <style>img{max-width:100%;height:auto}.lb-plain{white-space:pre-wrap}.lb-quote{color:#6e6e73}\
        blockquote{margin:0 0 0 .6em;padding-left:.8em;border-left:2px solid #d2d2d7;color:#424245}\(base)</style>\
        \(extraHead)<style>:root,:root>body{height:auto!important;min-height:0!important}:root{overflow:hidden!important}:root.lb-fit table,:root.lb-fit td,:root.lb-fit th{width:auto!important;min-width:0!important}:root.lb-fit body *{max-width:100%!important}:root.lb-fit td,:root.lb-fit th{overflow-wrap:anywhere}:root.lb-fit pre{white-space:pre-wrap!important}</style></head><body>\(body)</body></html>
        """
    }
}
