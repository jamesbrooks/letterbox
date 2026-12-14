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
    public private(set) var presentation = ConversationPresentation.mailStack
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

    @ObservationIgnored private let loader: BodyLoader?
    @ObservationIgnored private var threadTask: Task<Void, Never>?
    @ObservationIgnored private var bodyTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var chronological: [CachedMessage] = []
    @ObservationIgnored private var requests = 0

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

    public init(loader: BodyLoader?) {
        self.loader = loader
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
        set(ConversationLayout.visible([conversation.message], opened: conversation.message))
        focusedID = conversation.message.messageID
        guard let loader else { return }
        isLoading = true
        threadTask = Task { [weak self] in
            let thread = (try? await loader.thread(accountID: conversation.accountID, threadID: conversation.threadID)) ?? []
            guard let self, !Task.isCancelled, self.conversation?.id == conversation.id else { return }
            let visible = ConversationLayout.visible(thread.filter { !$0.has("TRASH") || conversation.message.has("TRASH") }, opened: conversation.message)
            self.set(visible)
            self.presentation = ConversationPresentation.choose(for: conversation, messages: visible)
            let target = ConversationLayout.initialTarget(visible, opened: conversation.message, firstUnreadID: conversation.firstUnreadMessageID)
            self.focusedID = target?.messageID
            self.isLoading = false
            if let target {
                self.requests += 1
                self.scrollRequest = ScrollRequest(messageID: target.messageID, token: self.requests)
            }
        }
    }

    /// Re-reads the open thread from the cache, as after undoing a per-card delete.
    public func reload() {
        guard let conversation, let loader else { return }
        threadTask?.cancel()
        threadTask = Task { [weak self] in
            let thread = (try? await loader.thread(accountID: conversation.accountID, threadID: conversation.threadID)) ?? []
            guard let self, !Task.isCancelled, self.conversation?.id == conversation.id else { return }
            self.set(ConversationLayout.visible(thread.filter { !$0.has("TRASH") }, opened: conversation.message))
        }
    }

    /// Takes a deleted message's card out of the stack.
    public func remove(messageID: String) {
        guard chronological.count > 1 else { return }
        if focusedID == messageID {
            let index = messages.firstIndex { $0.messageID == messageID } ?? 0
            let rest = messages.filter { $0.messageID != messageID }
            focusedID = rest[min(index, rest.count - 1)].messageID
        }
        set(chronological.filter { $0.messageID != messageID })
    }

    public func focus(_ message: CachedMessage) {
        if focusedID != message.messageID { focusedID = message.messageID }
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
        }
    }

    public func setHeight(_ height: Double, for messageID: String) {
        guard abs((heights[messageID] ?? 0) - height) >= 1 else { return }
        heights[messageID] = height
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

    private func set(_ visible: [CachedMessage]) {
        chronological = ConversationLayout.ordered(visible, newestFirst: false)
        messages = ConversationLayout.ordered(chronological, newestFirst: newestFirst)
    }

    private func reset() {
        threadTask?.cancel()
        bodyTasks.values.forEach { $0.cancel() }
        bodyTasks = [:]
        bodies = [:]
        details = [:]
        heights = [:]
        chronological = []
        messages = []
        focusedID = nil
        isLoading = false
        presentation = .mailStack
    }
}
