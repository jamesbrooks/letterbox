import Foundation
import Observation

public enum CardBody: Sendable, Equatable {
    case loading
    case loaded(LoadedBody)
    case failed(String)

    public var loaded: LoadedBody? {
        if case .loaded(let body) = self { body } else { nil }
    }
}

/// The open conversation as Mail-style cards; bodies load only when a card asks for one.
@MainActor
@Observable
public final class ReaderStore {
    public private(set) var conversation: Conversation?
    /// The visible messages in display order.
    public private(set) var messages: [CachedMessage] = []
    public private(set) var isLoading = false
    /// The card the toolbar's reply and forward answer; it starts as the card the thread opens at.
    public private(set) var focusedID: String?
    /// The card to bring into view once, bumped each time a thread opens.
    public private(set) var scrollRequest: ScrollRequest?
    public private(set) var bodies: [String: CardBody] = [:]
    public private(set) var details: [String: MessageDetails] = [:]
    /// Last measured body heights, so a card without a web view keeps its size.
    public private(set) var heights: [String: Double] = [:]
    /// Messages shown in full in a folded thread; the rest are one-line rows.
    public private(set) var expandedIDs: Set<String> = []
    /// Messages whose quoted history is showing.
    public private(set) var historyShownIDs: Set<String> = []
    /// Set when the thread opens, so opening or closing a row never moves others in or out of the fold.
    private var foldedIDs: Set<String> = []

    @ObservationIgnored private let loader: BodyLoader?
    @ObservationIgnored private var threadTask: Task<Void, Never>?
    @ObservationIgnored private var bodyTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var chronological: [CachedMessage] = []
    @ObservationIgnored private var requests = 0
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var openedAt: Date?
    @ObservationIgnored private var zooms: [String: Double] = [:]
    /// Bodies of recently read messages, so reopening one within a couple of minutes needs no cache read or sanitising.
    @ObservationIgnored private var recentBodies = ExpiringCache<String, RecentBody>(countLimit: 30, costLimit: 8_000_000, lifetime: 120) { $0.body.rendered.html.utf8.count + ($0.body.rendered.trimmed?.html.utf8.count ?? 0) }
    /// Measured layouts of recently read messages, so a reopened card starts at its real size.
    @ObservationIgnored private var recentLayouts = ExpiringCache<String, CardLayout>(countLimit: 300, lifetime: 600)

    private struct RecentBody {
        var palette: ReaderPalette
        var body: LoadedBody
    }

    private struct CardLayout {
        var height: Double
        var zoom: Double
    }

    public var newestFirst = false {
        didSet {
            guard newestFirst != oldValue else { return }
            messages = ConversationLayout.ordered(chronological, newestFirst: newestFirst)
        }
    }

    @ObservationIgnored public var palette = ReaderPalette.light {
        didSet {
            guard palette != oldValue else { return }
            for (id, state) in bodies where state.loaded != nil {
                bodies[id] = nil
                if let message = messages.first(where: { $0.messageID == id }) { requestBody(message) }
            }
        }
    }

    public struct ScrollRequest: Equatable, Sendable {
        public var messageID: String
        public var token: Int
    }

    public init(loader: BodyLoader?, now: @escaping @Sendable () -> Date = Date.init) {
        self.loader = loader
        self.now = now
    }

    public var focused: CachedMessage? {
        messages.first { $0.messageID == focusedID } ?? messages.last
    }

    /// The focused card's message, kept under its old name for the toolbar and draft bar.
    public var shown: CachedMessage? { focused }

    public func show(_ conversation: Conversation?) {
        guard conversation?.id != self.conversation?.id else { return }
        reset()
        self.conversation = conversation
        guard let conversation else { return }
        openedAt = now()
        set(ConversationLayout.visible([conversation.message], opened: conversation.message))
        focusedID = conversation.message.messageID
        expandedIDs = [conversation.message.messageID]
        logIfReady()
        guard let loader else { return }
        isLoading = true
        threadTask = Task { [weak self] in
            let thread = (try? await loader.thread(accountID: conversation.accountID, threadID: conversation.threadID)) ?? []
            guard let self, !Task.isCancelled, self.conversation?.id == conversation.id else { return }
            let visible = ConversationLayout.visible(thread.filter { !$0.has("TRASH") || conversation.message.has("TRASH") }, opened: conversation.message)
            self.set(visible)
            let target = ConversationLayout.initialTarget(visible, opened: conversation.message, firstUnreadID: conversation.firstUnreadMessageID)
            self.focusedID = target?.messageID
            self.expandedIDs = ConversationLayout.expanded(visible, unread: conversation.unreadMessageIDs, target: target?.messageID)
            self.foldedIDs = ConversationLayout.folded(self.chronological.map(\.messageID), expanded: self.expandedIDs)
            self.isLoading = false
            self.logIfReady()
            if let target {
                self.requests += 1
                self.scrollRequest = ScrollRequest(messageID: target.messageID, token: self.requests)
            }
        }
    }

    /// Picks up mail that reached the open thread after it was selected.
    public func refresh() {
        if !isLoading { reload() }
    }

    /// Re-reads the open thread from the cache, as after undoing a per-card delete; messages new to it start open.
    public func reload() {
        guard let conversation, let loader else { return }
        threadTask?.cancel()
        threadTask = Task { [weak self] in
            let thread = (try? await loader.thread(accountID: conversation.accountID, threadID: conversation.threadID)) ?? []
            guard let self, !Task.isCancelled, self.conversation?.id == conversation.id else { return }
            let known = Set(self.chronological.map(\.messageID))
            self.set(ConversationLayout.visible(thread.filter { !$0.has("TRASH") }, opened: conversation.message))
            self.expandedIDs.formUnion(self.chronological.map(\.messageID).filter { !known.contains($0) })
        }
    }

    /// Takes a deleted message's card out of the stack.
    public func remove(messageID: String) {
        guard chronological.count > 1 else { return }
        if focusedID == messageID {
            let index = messages.firstIndex { $0.messageID == messageID } ?? 0
            let rest = messages.filter { $0.messageID != messageID }
            let next = rest.last { expandedIDs.contains($0.messageID) } ?? rest[min(index, rest.count - 1)]
            focusedID = next.messageID
            expand(next.messageID)
        }
        set(chronological.filter { $0.messageID != messageID })
    }

    public func focus(_ message: CachedMessage) {
        if focusedID != message.messageID { focusedID = message.messageID }
    }

    public var threadItems: [ThreadItem] { ConversationLayout.items(messages, folded: foldedIDs) }

    public func toggle(_ message: CachedMessage) {
        let id = message.messageID
        if expandedIDs.remove(id) == nil {
            expand(id)
            focusedID = id
        } else if focusedID == id, let open = chronological.last(where: { expandedIDs.contains($0.messageID) }) {
            focusedID = open.messageID
        }
    }

    /// Opens a message, listing the whole thread if it was folded away.
    public func expand(_ id: String) {
        expandedIDs.insert(id)
        if foldedIDs.contains(id) { unfold() }
    }

    /// Lists every message until the thread is selected again.
    public func unfold() { foldedIDs = [] }

    public func setHistory(_ shown: Bool, for id: String) {
        if shown {
            historyShownIDs.insert(id)
            zooms[id] = nil
        } else {
            historyShownIDs.remove(id)
            let layout = recentLayouts.value(for: id, now: now())
            zooms[id] = layout?.zoom
            if let layout { heights[id] = layout.height }
        }
    }

    /// Whether anything above a message is open, so a thread can't simply start at the top.
    public func hasOpenMessage(before id: String) -> Bool {
        messages.prefix { $0.messageID != id }.contains { expandedIDs.contains($0.messageID) }
    }

    /// Loads a card's body once; later calls reuse it until another thread opens.
    public func requestBody(_ message: CachedMessage) {
        guard let loader, bodies[message.messageID] == nil else { return }
        bodies[message.messageID] = .loading
        let palette = palette
        bodyTasks[message.messageID] = Task { [weak self] in
            let state: CardBody
            do {
                state = .loaded(try await loader.load(message, palette: palette))
            } catch is CancellationError {
                return
            } catch {
                state = .failed(error.localizedDescription)
            }
            guard let self, !Task.isCancelled, self.bodies[message.messageID] == .loading else { return }
            self.bodies[message.messageID] = state
            self.bodyTasks[message.messageID] = nil
            if let body = state.loaded { self.recentBodies.set(RecentBody(palette: palette, body: body), for: message.messageID, now: self.now()) }
            self.logIfReady()
        }
    }

    /// A card's code or sign-in link: from its loaded body when there is one, else from the cached row.
    public func signIn(for message: CachedMessage) -> SignIn? {
        bodies[message.messageID]?.loaded?.signIn ?? message.signIn
    }

    /// The fit zoom last measured for a card, so a fresh web view can start at it.
    public func zoom(for messageID: String) -> Double? { zooms[messageID] }

    public func setHeight(_ height: Double, zoom: Double = 1, for messageID: String) {
        zooms[messageID] = zoom
        if !historyShownIDs.contains(messageID) { recentLayouts.set(CardLayout(height: height, zoom: zoom), for: messageID, now: now()) }
        guard abs((heights[messageID] ?? 0) - height) >= 1 else { return }
        heights[messageID] = height
        logIfReady()
    }

    /// Logs how long the opened card took to have its body and final height.
    private func logIfReady() {
        guard let openedAt, let id = focusedID, let body = bodies[id]?.loaded else { return }
        guard body.rendered.plainText != nil || heights[id] != nil else { return }
        self.openedAt = nil
        Log.ui.debug("reader ready in \(Int(self.now().timeIntervalSince(openedAt) * 1000)) ms")
    }

    public func allowImages(_ allowance: ImageAllowance, for message: CachedMessage) {
        guard let loader else { return }
        Task {
            try? await loader.allowImages(allowance, for: message)
            let affected = allowance == .sender ? messages.filter { $0.fromAddress.lowercased() == message.fromAddress.lowercased() } : [message]
            for card in affected where bodies[card.messageID]?.loaded != nil {
                bodies[card.messageID] = nil
                requestBody(card)
            }
        }
    }

    public func loadDetails(for message: CachedMessage) {
        guard details[message.messageID] == nil else { return }
        details[message.messageID] = MessageDetails(cached: message)
        guard let loader else { return }
        Task { [weak self] in
            guard let fetched = try? await loader.details(of: message) else { return }
            self?.details[message.messageID] = fetched
        }
    }

    public func download(_ attachment: AttachmentInfo, of message: CachedMessage) async throws -> URL {
        guard let loader else { throw GmailError.notFound }
        return try await loader.download(attachment, of: message)
    }

    /// A temporary file for an image in a message: its attachment when the image is one, else the image as the page showed it.
    public func imageFile(source: String, contentID: String?, of message: CachedMessage) async throws -> URL {
        guard let loader else { throw GmailError.notFound }
        return try await loader.imageFile(source: source, contentID: contentID, of: message)
    }

    private func set(_ visible: [CachedMessage]) {
        chronological = ConversationLayout.ordered(visible, newestFirst: false)
        fillFromRecent(visible)
        messages = ConversationLayout.ordered(chronological, newestFirst: newestFirst)
    }

    private func fillFromRecent(_ visible: [CachedMessage]) {
        let time = now()
        for message in visible {
            let id = message.messageID
            if bodies[id] == nil, let recent = recentBodies.value(for: id, now: time), recent.palette == palette {
                bodies[id] = .loaded(recent.body)
            }
            if heights[id] == nil, let layout = recentLayouts.value(for: id, now: time) {
                heights[id] = layout.height
                zooms[id] = layout.zoom
            }
        }
    }

    /// Restarts the time limits from the moment a thread closes, since that's when a reopen is likely.
    private func keepRecent() {
        let time = now()
        for (id, state) in bodies {
            if let body = state.loaded { recentBodies.set(RecentBody(palette: palette, body: body), for: id, now: time) }
        }
        for (id, height) in heights where !historyShownIDs.contains(id) {
            recentLayouts.set(CardLayout(height: height, zoom: zooms[id] ?? 1), for: id, now: time)
        }
        recentBodies.removeExpired(now: time)
        recentLayouts.removeExpired(now: time)
    }

    private func reset() {
        keepRecent()
        threadTask?.cancel()
        bodyTasks.values.forEach { $0.cancel() }
        bodyTasks = [:]
        bodies = [:]
        details = [:]
        heights = [:]
        zooms = [:]
        chronological = []
        messages = []
        focusedID = nil
        isLoading = false
        openedAt = nil
        expandedIDs = []
        foldedIDs = []
        historyShownIDs = []
    }
}
