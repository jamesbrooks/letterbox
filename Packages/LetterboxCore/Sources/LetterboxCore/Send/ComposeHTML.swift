import Foundation
import SwiftSoup

/// HTML work for outgoing mail: inline images, the plain-text alternative and quoting.
public enum ComposeHTML {
    /// Turns `data:` images into `cid:` references with matching inline attachments.
    public static func extractInlineImages(_ html: String) -> (html: String, images: [OutgoingAttachment]) {
        guard html.contains("data:") else { return (html, []) }
        do {
            let document = try SwiftSoup.parseBodyFragment(html)
            document.outputSettings().prettyPrint(pretty: false)
            var images: [OutgoingAttachment] = []
            var byURL: [String: String] = [:]
            for image in try document.select("img[src^=data:]").array() {
                let source = try image.attr("src")
                if let existing = byURL[source] {
                    try image.attr("src", "cid:\(existing)")
                    continue
                }
                guard let (mimeType, data) = decodeDataURL(source) else { continue }
                let contentID = "\(UUID().uuidString.lowercased())@letterbox"
                let ext = mimeType.split(separator: "/").last.map { $0 == "jpeg" ? "jpg" : String($0) } ?? "png"
                images.append(OutgoingAttachment(filename: "image-\(images.count + 1).\(ext)", mimeType: mimeType, data: data, contentID: contentID))
                byURL[source] = contentID
                try image.attr("src", "cid:\(contentID)")
            }
            return (try document.body()?.html() ?? html, images)
        } catch {
            Log.send.error("Couldn't read compose HTML for images: \(error.localizedDescription, privacy: .public)")
            return (html, [])
        }
    }

    static func decodeDataURL(_ url: String) -> (String, Data)? {
        guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
        let meta = url[url.index(url.startIndex, offsetBy: 5) ..< comma]
        guard meta.hasSuffix(";base64") else { return nil }
        let mimeType = String(meta.dropLast(7)).lowercased()
        guard mimeType.hasPrefix("image/"), let data = Data(base64Encoded: String(url[url.index(after: comma)...])) else { return nil }
        return (mimeType, data)
    }

    /// Readable plain text for the `text/plain` alternative.
    public static func plainText(_ html: String) -> String {
        guard let document = try? SwiftSoup.parseBodyFragment(html), let body = document.body() else { return html }
        var output = ""
        render(body, into: &output)
        let collapsed = output
            .replacingOccurrences(of: "[ \\t]+\n", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let blockTags: Set<String> = ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "tr", "table", "pre", "hr", "section", "article", "header", "footer"]

    private static func render(_ node: Node, into output: inout String) {
        if let text = node as? TextNode {
            let value = text.getWholeText().replacingOccurrences(of: "[\\s\u{00A0}]+", with: " ", options: .regularExpression)
            if output.hasSuffix("\n") || output.isEmpty {
                output += value.drop { $0 == " " }
            } else {
                output += value
            }
            return
        }
        guard let element = node as? Element else { return }
        let tag = element.tagName().lowercased()
        switch tag {
        case "br":
            output += "\n"
            return
        case "style", "script", "head", "title":
            return
        case "blockquote":
            var inner = ""
            for child in element.getChildNodes() { render(child, into: &inner) }
            let quoted = inner.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n")
            newline(&output)
            output += quoted + "\n"
            return
        case "img":
            if let alt = try? element.attr("alt"), !alt.isEmpty { output += alt }
            return
        default:
            break
        }
        let isBlock = blockTags.contains(tag)
        if isBlock { newline(&output) }
        if tag == "li" { output += "• " }
        for child in element.getChildNodes() { render(child, into: &output) }
        if tag == "a", let href = try? element.attr("href"), !href.isEmpty, !href.hasPrefix("mailto:"), !href.hasPrefix("cid:") {
            let label = (try? element.text()) ?? ""
            if label != href { output += " <\(href)>" }
        }
        if isBlock { newline(&output) }
    }

    private static func newline(_ output: inout String) {
        if !output.isEmpty && !output.hasSuffix("\n") { output += "\n" }
    }

    static func escape(_ text: String) -> String {
        BodyRenderer.escape(text)
    }

    /// The original message, sanitised, with its inline images as `data:` URLs, ready to sit inside a quote.
    public static func quotable(html: String?, text: String?, inlineImages: [String: String]) -> String {
        if let html, !html.isEmpty {
            return BodyRenderer.sanitizedFragment(html, inlineImages: inlineImages)
        }
        let lines = (text ?? "").replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return "<div>" + lines.map { $0.isEmpty ? "<br>" : BodyRenderer.linkify($0) }.joined(separator: "<br>") + "</div>"
    }

    /// True when the HTML sets its own text or background colours, which only read well on a light page.
    public static func setsOwnColours(_ html: String) -> Bool {
        html.contains(/(?i)\b(bg)?color\s*=|(^|[\s;"'{])(color|background(-color)?)\s*:/)
    }

    /// The editor's starting HTML for a reply: blank lines to type in, then the attribution and the quoted original.
    public static func replyBody(original: OriginalMessage, quoted: String) -> String {
        let name = original.from.map { $0.name.map { "\($0) <\(original.from!.address)>" } ?? $0.address } ?? "Unknown sender"
        let when = original.date.formatted(.dateTime.day().month(.wide).year().hour().minute())
        return "<div><br></div><div><br></div><div>On \(escape(when)), \(escape(name)) wrote:</div><blockquote type=\"cite\">\(quoted)</blockquote>"
    }

    /// The editor's starting HTML for a forward, in Mail's style.
    public static func forwardBody(original: OriginalMessage, quoted: String) -> String {
        var rows = ["<b>From:</b> \(escape(original.from?.formatted ?? ""))",
                    "<b>Subject:</b> \(escape(original.subject))",
                    "<b>Date:</b> \(escape(original.date.formatted(date: .long, time: .shortened)))",
                    "<b>To:</b> \(escape(original.to.map(\.formatted).joined(separator: ", ")))"]
        if !original.cc.isEmpty { rows.append("<b>Cc:</b> \(escape(original.cc.map(\.formatted).joined(separator: ", ")))") }
        return "<div><br></div><div><br></div><div>Begin forwarded message:</div><br><blockquote type=\"cite\"><div>\(rows.joined(separator: "<br>"))</div><br>\(quoted)</blockquote>"
    }
}
