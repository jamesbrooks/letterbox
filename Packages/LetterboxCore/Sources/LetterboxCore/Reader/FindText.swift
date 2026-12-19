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
        count([query], inText: text)
    }

    public static func count(_ needles: [String], inText text: String) -> Int {
        utf16Matches(of: needles, in: text).count
    }

    public static func ranges(of query: String, in text: String) -> [Range<String.Index>] {
        ranges(of: [query], in: text)
    }

    /// Every needle's matches in plain text, in order and not overlapping, ignoring case.
    public static func ranges(of needles: [String], in text: String) -> [Range<String.Index>] {
        utf16Matches(of: needles, in: text).compactMap { match in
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

    /// All needles' matches by start, a longer one first at the same start, dropping any that overlap an earlier one; the script does the same.
    static func utf16Matches(of needles: [String], in text: String) -> [Range<Int>] {
        var all: [Range<Int>] = []
        for needle in needles { all += utf16Matches(of: needle, in: text) }
        all.sort { (a: Range<Int>, b: Range<Int>) -> Bool in a.lowerBound == b.lowerBound ? a.count > b.count : a.lowerBound < b.lowerBound }
        var result: [Range<Int>] = []
        for match in all where match.lowerBound >= (result.last?.upperBound ?? 0) { result.append(match) }
        return result
    }

    /// Where a quoted passage sits in the text, case and runs of whitespace aside: the text's own words there, or nil.
    public static func locate(_ passage: String, in text: String) -> String? {
        let lowered = text.lowercased()
        guard lowered.utf16.count == text.utf16.count else { return nil }
        let (needle, _) = collapsed(Array(passage.lowercased().utf16))
        let trimmed = Array(needle.drop { $0 == 0x20 }.reversed().drop { $0 == 0x20 }.reversed())
        guard trimmed.filter({ $0 != 0x20 }).count >= 2 else { return nil }
        let (haystack, offsets) = collapsed(Array(lowered.utf16))
        guard trimmed.count <= haystack.count else { return nil }
        var index = 0
        while index + trimmed.count <= haystack.count {
            if haystack[index] == trimmed[0], Array(haystack[index ..< index + trimmed.count]) == trimmed {
                let utf16 = text.utf16
                let start = utf16.index(utf16.startIndex, offsetBy: offsets[index])
                let end = utf16.index(utf16.startIndex, offsetBy: offsets[index + trimmed.count - 1] + 1)
                guard let lower = start.samePosition(in: text), let upper = end.samePosition(in: text) else { return nil }
                return String(text[lower ..< upper])
            }
            index += 1
        }
        return nil
    }

    /// Runs of whitespace as one space, with each unit's offset in the original.
    private static func collapsed(_ units: [UInt16]) -> ([UInt16], [Int]) {
        var output: [UInt16] = []
        var offsets: [Int] = []
        for (offset, unit) in units.enumerated() {
            let space = Unicode.Scalar(unit).map { $0.properties.isWhitespace } ?? false
            if space {
                if output.last != 0x20 {
                    output.append(0x20)
                    offsets.append(offset)
                }
            } else {
                output.append(unit)
                offsets.append(offset)
            }
        }
        return (output, offsets)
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

    /// Highlights every one of `needles` in the page, the `current`th match (or none, at -1) in yellow; returns that match's top in page pixels, or -1.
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
    const wanted = needles.map((needle) => needle.toLowerCase()).filter((needle) => needle.length > 0);
    if (!wanted.length || !document.body) return -1;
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
    const hits = [];
    for (const needle of wanted) {
      let index = lowered.indexOf(needle);
      while (index !== -1) { hits.push([index, needle.length]); index = lowered.indexOf(needle, index + needle.length); }
    }
    hits.sort((a, b) => a[0] === b[0] ? b[1] - a[1] : a[0] - b[0]);
    const all = new Highlight(), currentHighlight = new Highlight();
    let found = 0, top = -1, end = 0;
    for (const [index, length] of hits) {
      if (index < end) continue;
      end = index + length;
      const range = document.createRange();
      const [startNode, startOffset] = locate(index);
      const [endNode, endOffset] = locate(index + length - 1);
      range.setStart(startNode, startOffset);
      range.setEnd(endNode, endOffset + 1);
      if (found === current) {
        currentHighlight.add(range);
        top = range.getBoundingClientRect().top + window.scrollY;
      } else {
        all.add(range);
      }
      found += 1;
    }
    CSS.highlights.set('lb-find', all);
    CSS.highlights.set('lb-find-current', currentHighlight);
    return top;
    """
}
