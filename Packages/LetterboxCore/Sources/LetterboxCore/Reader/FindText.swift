import Foundation
import SwiftSoup

/// Find in a message (⌘F): the same visible text and matching rules in Swift and in the reader's web views.
public enum FindText {
    static let skippedTags: Set<String> = ["style", "script", "title", "template", "noscript", "head"]

    /// How many times the query appears in what the body shows.
    public static func count(_ query: String, in body: RenderedBody) -> Int {
        count(query, inText: searchableText(body))
    }

    /// What find searches in a body; worth keeping, since reading HTML is the slow part.
    public static func searchableText(_ body: RenderedBody) -> String {
        if let lines = body.plainText { return plainText(lines) }
        return visibleText(html: body.html)
    }

    public static func plainText(_ lines: [PlainTextLine]) -> String {
        lines.map { String($0.text.characters) }.joined(separator: "\n")
    }

    public static func count(_ query: String, inText text: String) -> Int {
        utf16Matches(of: query, in: text).count
    }

    /// Matches in plain text, in order and not overlapping, ignoring case.
    public static func ranges(of query: String, in text: String) -> [Range<String.Index>] {
        utf16Matches(of: query, in: text).compactMap { match in
            let utf16 = text.utf16
            let start = utf16.index(utf16.startIndex, offsetBy: match.lowerBound)
            let end = utf16.index(start, offsetBy: match.count)
            guard let lower = start.samePosition(in: text), let upper = end.samePosition(in: text) else { return nil }
            return lower ..< upper
        }
    }

    /// The text nodes under `<body>` in order, as the highlight script walks them.
    static func visibleText(html: String) -> String {
        guard let document = try? SwiftSoup.parse(html), let body = document.body() else { return "" }
        var output = ""
        collect(body, into: &output)
        return output.replacingOccurrences(of: "\r\n", with: "\n")
    }

    private static func collect(_ node: Node, into output: inout String) {
        if let text = node as? TextNode {
            output += text.getWholeText()
            return
        }
        guard let element = node as? Element else { return }
        if skippedTags.contains(element.tagName().lowercased()) || isHidden(element) { return }
        for child in element.getChildNodes() { collect(child, into: &output) }
    }

    private static func isHidden(_ element: Element) -> Bool {
        let style = (try? element.attr("style")) ?? ""
        return style.range(of: #"display\s*:\s*none"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// UTF-16 offsets, as JavaScript counts them, so both sides find the same matches.
    static func utf16Matches(of query: String, in text: String) -> [Range<Int>] {
        let needle = Array(query.lowercased().utf16)
        let lowered = text.lowercased()
        guard !needle.isEmpty, lowered.utf16.count == text.utf16.count else { return [] }
        let haystack = Array(lowered.utf16)
        var result: [Range<Int>] = []
        var index = 0
        while index + needle.count <= haystack.count {
            if haystack[index] == needle[0], Array(haystack[index ..< index + needle.count]) == needle {
                result.append(index ..< index + needle.count)
                index += needle.count
            } else {
                index += 1
            }
        }
        return result
    }

    /// Highlights `query` in the page, the `current`th match (or none, at -1) in yellow; returns that match's top in page pixels, or -1.
    public static let highlightScript = """
    if (!window.CSS || !CSS.highlights) return -1;
    if (!document.getElementById('lb-find-style')) {
      const style = document.createElement('style');
      style.id = 'lb-find-style';
      style.textContent = '::highlight(lb-find){background-color:#d6d6d6;color:#000000}::highlight(lb-find-current){background-color:#ffff00;color:#000000}';
      document.head.appendChild(style);
    }
    CSS.highlights.delete('lb-find');
    CSS.highlights.delete('lb-find-current');
    const needle = query.toLowerCase();
    if (!needle || !document.body) return -1;
    const skipped = new Set(['STYLE', 'SCRIPT', 'TITLE', 'TEMPLATE', 'NOSCRIPT', 'HEAD']);
    const hidden = (element) => /display\\s*:\\s*none/i.test(element.getAttribute('style') || '');
    const nodes = [];
    const walk = (node) => {
      if (node.nodeType === Node.TEXT_NODE) { nodes.push(node); return; }
      if (node.nodeType !== Node.ELEMENT_NODE || skipped.has(node.tagName.toUpperCase()) || hidden(node)) return;
      for (const child of node.childNodes) walk(child);
    };
    walk(document.body);
    const starts = [];
    let text = '';
    for (const node of nodes) { starts.push(text.length); text += node.data; }
    const lowered = text.toLowerCase();
    if (lowered.length !== text.length) return -1;
    const locate = (offset) => {
      let low = 0, high = nodes.length - 1;
      while (low < high) { const mid = (low + high + 1) >> 1; if (starts[mid] <= offset) low = mid; else high = mid - 1; }
      return [nodes[low], offset - starts[low]];
    };
    const all = new Highlight(), currentHighlight = new Highlight();
    let found = 0, top = -1, index = lowered.indexOf(needle);
    while (index !== -1) {
      const range = document.createRange();
      const [startNode, startOffset] = locate(index);
      const [endNode, endOffset] = locate(index + needle.length - 1);
      range.setStart(startNode, startOffset);
      range.setEnd(endNode, endOffset + 1);
      if (found === current) {
        currentHighlight.add(range);
        top = range.getBoundingClientRect().top + window.scrollY;
      } else {
        all.add(range);
      }
      found += 1;
      index = lowered.indexOf(needle, index + needle.length);
    }
    CSS.highlights.set('lb-find', all);
    CSS.highlights.set('lb-find-current', currentHighlight);
    return top;
    """
}
