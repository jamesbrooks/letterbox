import AppKit
import LetterboxCore
import WebKit

/// Mail's find bar (⌘F) for the open conversation: matches across every body, the current one highlighted in yellow.
@MainActor
@Observable
final class ReaderFind {
    struct Match: Equatable {
        var messageID: String
        /// Its place among the matches in that message.
        var index: Int
    }

    /// A match to bring into view, with a serial so asking twice still scrolls.
    struct Reveal: Equatable {
        var match: Match
        var serial: Int
    }

    private(set) var isOpen = false
    var query = "" {
        didSet { if query != oldValue { refresh(jumpToFirst: true) } }
    }
    private(set) var matches: [Match] = []
    private(set) var current: Int?
    private(set) var reveal: Reveal?
    /// Bumped to put keyboard focus in the find field.
    private(set) var focusRequests = 0
    var isFieldFocused = false

    @ObservationIgnored private weak var reader: ReaderStore?
    @ObservationIgnored private var webViews: [String: WeakWebView] = [:]
    @ObservationIgnored private var texts: [String: (html: String, text: String)] = [:]
    @ObservationIgnored private var serial = 0

    private struct WeakWebView {
        weak var view: ReaderWebView?
    }

    var currentMatch: Match? { current.map { matches[$0] } }

    func open(reader: ReaderStore) {
        if self.reader !== reader { texts = [:] }
        self.reader = reader
        for message in reader.messages { reader.requestBody(message) }
        isOpen = true
        focusRequests += 1
        refresh(jumpToFirst: false)
        if currentMatch != nil { requestReveal() }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        query = ""
        refresh(jumpToFirst: false)
    }

    func next() { step(1) }
    func previous() { step(-1) }

    /// Recounts after the query, the conversation or its bodies change.
    func refresh(jumpToFirst: Bool) {
        let previous = currentMatch
        var found: [Match] = []
        if isOpen, !query.isEmpty, let reader {
            for message in reader.messages {
                guard let body = reader.bodies[message.messageID]?.loaded else { continue }
                let count = FindText.count(query, inText: text(for: message.messageID, body.rendered))
                found += (0 ..< count).map { Match(messageID: message.messageID, index: $0) }
            }
        }
        matches = found
        if found.isEmpty {
            current = nil
        } else if jumpToFirst || previous == nil {
            current = 0
        } else {
            current = previous.flatMap { found.firstIndex(of: $0) } ?? 0
        }
        applyAll()
        if jumpToFirst, currentMatch != nil { requestReveal() }
    }

    private func text(for id: String, _ body: RenderedBody) -> String {
        if let cached = texts[id], cached.html == body.html { return cached.text }
        let text = FindText.searchableText(body)
        texts[id] = (body.html, text)
        return text
    }

    private func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        current = ((current ?? (delta > 0 ? -1 : 0)) + delta + matches.count) % matches.count
        applyAll()
        requestReveal()
    }

    private func requestReveal() {
        guard let match = currentMatch else { return }
        open(match)
        serial += 1
        reveal = Reveal(match: match, serial: serial)
    }

    /// Opens the message holding a match, and its quoted history when the match is in there.
    private func open(_ match: Match) {
        guard let reader, let body = reader.bodies[match.messageID]?.loaded?.rendered else { return }
        reader.expand(match.messageID)
        if body.trimmed != nil, match.index >= FindText.count(query, in: body.shown(withHistory: false)) {
            reader.setHistory(true, for: match.messageID)
        }
    }

    // MARK: Web views

    func register(_ webView: ReaderWebView, for messageID: String) {
        webViews[messageID] = WeakWebView(view: webView)
        if (isOpen && !query.isEmpty) || webView.hasFindHighlights { apply(to: webView, messageID: messageID) }
    }

    func unregister(_ webView: ReaderWebView, for messageID: String) {
        if webViews[messageID]?.view === webView { webViews[messageID] = nil }
    }

    private func applyAll() {
        for (id, entry) in webViews {
            if let view = entry.view { apply(to: view, messageID: id) } else { webViews[id] = nil }
        }
    }

    @discardableResult
    private func apply(to webView: ReaderWebView, messageID: String) -> Task<Double?, Never> {
        let text = isOpen ? query : ""
        let index = currentMatch?.messageID == messageID ? currentMatch?.index ?? -1 : -1
        webView.hasFindHighlights = !text.isEmpty
        return Task { @MainActor in
            let value = try? await webView.callAsyncJavaScript(FindText.highlightScript, arguments: ["query": text, "current": index], contentWorld: .defaultClient)
            guard let number = value as? NSNumber, number.doubleValue >= 0 else { return nil }
            return number.doubleValue
        }
    }

    /// How far down its body the match sits, once that body is on screen.
    func offset(of match: Match, bodyHeight: Double) async -> Double? {
        guard let body = reader?.bodies[match.messageID]?.loaded else { return nil }
        if let lines = body.rendered.shown(withHistory: reader?.historyShownIDs.contains(match.messageID) == true).plainText {
            let text = FindText.plainText(lines)
            let ranges = FindText.ranges(of: query, in: text)
            guard match.index < ranges.count, !text.isEmpty else { return nil }
            let fraction = Double(text.utf16.distance(from: text.startIndex, to: ranges[match.index].lowerBound)) / Double(text.utf16.count)
            return fraction * bodyHeight
        }
        guard let view = webViews[match.messageID]?.view, view.page != nil else { return nil }
        return await apply(to: view, messageID: match.messageID).value
    }
}
