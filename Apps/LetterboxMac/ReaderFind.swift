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
        didSet {
            guard query != oldValue else { return }
            if ask.state != .idle { ask.clear() }
            refresh(jumpToFirst: true)
        }
    }
    /// What's highlighted: the query, or the passages behind Claude's answer that are in the bodies.
    private(set) var needles: [String] = []
    let ask: ThreadAskStore
    @ObservationIgnored var aiEnabled: () -> Bool = { false }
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

    init(ask: ThreadAskStore) {
        self.ask = ask
        ask.onFinish = { [weak self] in self?.refresh(jumpToFirst: true) }
    }

    var canAsk: Bool { ask.isAvailable && aiEnabled() }

    /// ⌘Return or the sparkle: asks the typed question about the open thread.
    func askQuestion() {
        guard isOpen, canAsk, let reader, !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        ask.ask(query, about: reader.messages)
        refresh(jumpToFirst: false)
    }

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
        ask.clear()
        refresh(jumpToFirst: false)
    }

    func next() { step(1) }
    func previous() { step(-1) }

    /// Recounts after the query, the conversation or its bodies change.
    func refresh(jumpToFirst: Bool) {
        let previous = currentMatch
        var found: [Match] = []
        needles = currentNeedles()
        if isOpen, !needles.isEmpty, let reader {
            for message in reader.messages {
                guard let body = reader.bodies[message.messageID]?.loaded else { continue }
                let count = FindText.count(needles, inText: text(for: message.messageID, body.rendered))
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

    private func currentNeedles() -> [String] {
        guard isOpen else { return [] }
        switch ask.state {
        case .idle: return query.isEmpty ? [] : [query]
        case .answered(_, let answer):
            guard let reader else { return [] }
            let texts = reader.messages.compactMap { message in reader.bodies[message.messageID]?.loaded.map { text(for: message.messageID, $0.rendered) } }
            return ThreadAsk.needles(answer.passages, in: texts)
        case .working, .failed: return []
        }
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
        serial += 1
        reveal = Reveal(match: match, serial: serial)
    }

    // MARK: Web views

    func register(_ webView: ReaderWebView, for messageID: String) {
        webViews[messageID] = WeakWebView(view: webView)
        if !needles.isEmpty || webView.hasFindHighlights { apply(to: webView, messageID: messageID) }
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
        let needles = needles
        let index = currentMatch?.messageID == messageID ? currentMatch?.index ?? -1 : -1
        webView.hasFindHighlights = !needles.isEmpty
        return Task { @MainActor in
            let value = try? await webView.callAsyncJavaScript(FindText.highlightScript, arguments: ["needles": needles, "current": index], contentWorld: .defaultClient)
            guard let number = value as? NSNumber, number.doubleValue >= 0 else { return nil }
            return number.doubleValue
        }
    }

    /// How far down its body the match sits, once that body is on screen.
    func offset(of match: Match, bodyHeight: Double) async -> Double? {
        guard let body = reader?.bodies[match.messageID]?.loaded else { return nil }
        if let lines = body.rendered.plainText {
            let text = FindText.plainText(lines)
            let ranges = FindText.ranges(of: needles, in: text)
            guard match.index < ranges.count, !text.isEmpty else { return nil }
            let fraction = Double(text.utf16.distance(from: text.startIndex, to: ranges[match.index].lowerBound)) / Double(text.utf16.count)
            return fraction * bodyHeight
        }
        guard let view = webViews[match.messageID]?.view, view.page != nil else { return nil }
        return await apply(to: view, messageID: match.messageID).value
    }
}
