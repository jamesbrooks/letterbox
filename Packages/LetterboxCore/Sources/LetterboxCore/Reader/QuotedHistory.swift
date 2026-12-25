import Foundation
import SwiftSoup

/// Finds the copy of the earlier conversation at the end of a reply. Anything doubtful returns nil, so the mail shows in full.
enum QuotedHistory {
    static func isForward(subject: String) -> Bool {
        subject.range(of: #"^\s*(fwd?|fw)\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: HTML

    /// The page without its trailing history, or nil when it has none that's safe to hide.
    static func removed(fromHTML html: String) -> String? {
        guard html.range(of: #"type=["']?cite|gmail_quote|moz-cite-prefix|yahoo_quoted|protonmail_quote|divRplyFwdMsg|border-top:\s*solid|Original Message"#, options: [.regularExpression, .caseInsensitive]) != nil,
              let document = try? SwiftSoup.parse(html), let body = document.body() else { return nil }
        document.outputSettings().prettyPrint(pretty: false)
        var scan = Scan()
        scan.walk(body)
        guard let start = scan.start, scan.hasOwnContent, !scan.isInterrupted, !startsForward(text(of: start)) else { return nil }
        do {
            var node = start
            while node !== body {
                while let next = node.nextSibling() { try next.remove() }
                guard let parent = node.parent() else { return nil }
                node = parent
            }
            try start.remove()
            try trimEnd(of: body)
            try removeAttribution(from: body)
            guard try !isBlank(text(of: body)) || !body.select("img").isEmpty() else { return nil }
            return try document.outerHtml()
        } catch {
            return nil
        }
    }

    private struct Scan {
        var start: Node?
        var hasOwnContent = false
        /// The sender wrote something between or after the quotes.
        var isInterrupted = false
        /// Outlook marks where history starts but not where it ends, so everything after belongs to it.
        private var reachedOpenEnd = false

        mutating func walk(_ node: Node) {
            guard !reachedOpenEnd, !isInterrupted else { return }
            if let text = node as? TextNode {
                let content = text.getWholeText()
                guard !isBlank(content) else { return }
                if content.trimmingCharacters(in: .whitespacesAndNewlines).range(of: #"^-{3,}\s*Original Message"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    openEnd(at: node)
                } else {
                    note()
                }
                return
            }
            guard let element = node as? Element else { return }
            let tag = element.tagName().lowercased()
            if FindText.skippedTags.contains(tag) { return }
            if tag == "img" {
                let source = ((try? element.attr("src")) ?? "").lowercased()
                if source.hasPrefix("cid:") || source.hasPrefix("data:") { note() }
                return
            }
            if isOutlookHeader(element) { return openEnd(at: element) }
            if isQuote(element, tag: tag) {
                if start == nil { start = element }
                return
            }
            if isQuoteContainer(element) {
                if start == nil { start = element }
                walkContainer(element)
                return
            }
            for child in element.getChildNodes() { walk(child) }
        }

        /// Gmail puts answers written below a quote inside the quote's own container, after its blockquote.
        private mutating func walkContainer(_ container: Element) {
            let children = container.getChildNodes()
            guard let quote = children.firstIndex(where: { ($0 as? Element)?.tagName().lowercased() == "blockquote" }) else { return }
            for child in children[(quote + 1)...] { walk(child) }
        }

        private mutating func note() {
            if start == nil { hasOwnContent = true } else { isInterrupted = true }
        }

        private mutating func openEnd(at node: Node) {
            if start == nil { start = node }
            reachedOpenEnd = true
        }

        private func isQuote(_ element: Element, tag: String) -> Bool {
            if element.hasClass("moz-cite-prefix") { return true }
            return tag == "blockquote" && (((try? element.attr("type")) ?? "").lowercased() == "cite" || element.hasClass("gmail_quote"))
        }

        private func isQuoteContainer(_ element: Element) -> Bool {
            ["gmail_quote", "yahoo_quoted", "protonmail_quote"].contains { element.hasClass($0) }
        }

        private func isOutlookHeader(_ element: Element) -> Bool {
            if element.id().contains("divRplyFwdMsg") { return true }
            let style = (try? element.attr("style")) ?? ""
            return style.range(of: #"border-top:\s*solid\s+#(E1E1E1|B5C4DF)"#, options: [.regularExpression, .caseInsensitive]) != nil
                && text(of: element).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("From:")
        }
    }

    private static func text(of node: Node) -> String {
        if let text = node as? TextNode { return text.getWholeText() }
        return (try? (node as? Element)?.text()) ?? ""
    }

    private static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.properties.isWhitespace || "\u{200B}\u{200C}\u{200D}\u{FEFF}\u{2060}".unicodeScalars.contains($0) }
    }

    private static func startsForward(_ text: String) -> Bool {
        text.prefix(80).range(of: #"^\W*(begin forwarded message|forwarded message)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func trimEnd(of element: Element) throws {
        while let last = element.getChildNodes().last {
            if let child = last as? Element {
                if ["style", "img"].contains(child.tagName().lowercased()) { return }
                try trimEnd(of: child)
                guard isBlank(text(of: child)), try child.select("img, style").isEmpty() else { return }
            } else if let text = last as? TextNode, !isBlank(text.getWholeText()) {
                return
            }
            try last.remove()
        }
    }

    /// Some clients leave "On … wrote:" outside the quote it introduces.
    private static func removeAttribution(from body: Element) throws {
        var node: Node = body
        while let element = node as? Element, let last = element.getChildNodes().last {
            node = last
            if isAttribution(text(of: node)) {
                try node.remove()
                try trimEnd(of: body)
                return
            }
        }
    }

    private static func isAttribution(_ text: String) -> Bool {
        text.count < 300 && text.range(of: #"^\s*On\s[\s\S]*\d[\s\S]*\swrote:\s*$"#, options: .regularExpression) != nil
    }

    // MARK: Plain text

    /// How many lines come before the trailing history, or nil when there's none that's safe to hide.
    static func ownLineCount(in lines: [String]) -> Int? {
        var end = lines.count
        if let marker = lines.firstIndex(where: { $0.range(of: #"^-{3,}\s*Original Message"#, options: [.regularExpression, .caseInsensitive]) != nil }) {
            end = marker
        } else {
            while end > 0, lines[end - 1].hasPrefix(">") || isBlank(lines[end - 1]) { end -= 1 }
            guard lines[end...].contains(where: { $0.hasPrefix(">") }) else { return nil }
            for length in 1 ... 3 where length <= end && isAttribution(lines[(end - length) ..< end].joined(separator: " ")) {
                end -= length
                break
            }
        }
        while end > 0, isBlank(lines[end - 1]) { end -= 1 }
        let own = lines[..<end]
        guard !own.isEmpty, !own.contains(where: { $0.hasPrefix(">") }) else { return nil }
        return end
    }
}
