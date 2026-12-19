#if os(macOS)
import Foundation
import Observation

/// The reader's Summary strip for the open thread: hidden, offered, working, shown or failed.
@MainActor
@Observable
public final class SummaryStore {
    public enum State: Equatable, Sendable {
        case hidden
        /// `summary = "click"`: the strip offers a Summarise button.
        case offer
        case working
        case done(ThreadSummary)
        case failed(AIError)
    }

    public private(set) var state = State.hidden
    @ObservationIgnored public var config = AppConfig()
    @ObservationIgnored private let summarizer: ThreadSummarizer?
    @ObservationIgnored private let thread: @Sendable (Conversation) async throws -> [CachedMessage]
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private var trigger: String?
    @ObservationIgnored private var conversation: Conversation?
    @ObservationIgnored private var messages: [CachedMessage] = []

    public init(summarizer: ThreadSummarizer?, thread: @escaping @Sendable (Conversation) async throws -> [CachedMessage]) {
        self.summarizer = summarizer
        self.thread = thread
    }

    public convenience init(runner: ClaudeRunner?, loader: BodyLoader?) {
        let summarizer = runner.flatMap { runner in loader.map { ThreadSummarizer(runner: runner, loader: $0) } }
        self.init(summarizer: summarizer) { conversation in
            guard let loader else { return [] }
            return try await loader.thread(accountID: conversation.accountID, threadID: conversation.threadID)
        }
    }

    /// Follows the open thread's row, so a new message in it summarises again.
    public func show(_ conversation: Conversation?) {
        let trigger = conversation.map { "\($0.id)|\($0.message.messageID)|\($0.count)|\(config.ai.enabled)|\(config.ai.summary.rawValue)" }
        guard trigger != self.trigger else { return }
        self.trigger = trigger
        task?.cancel()
        self.conversation = conversation
        messages = []
        state = .hidden
        guard let conversation, conversation.lens == nil, config.ai.enabled, let summarizer else { return }
        let ai = config.ai
        let thread = thread
        task = Task { [weak self] in
            let messages = (try? await thread(conversation)) ?? []
            guard !Task.isCancelled else { return }
            if let stored = await summarizer.stored(messages) {
                guard !Task.isCancelled else { return }
                self?.messages = messages
                self?.state = .done(stored)
                return
            }
            guard await summarizer.isEligible(messages, minimum: ai.summaryMinMessages), !Task.isCancelled, let self else { return }
            self.messages = messages
            if ai.summary == .auto { self.summarise() } else { self.state = .offer }
        }
    }

    /// Asks for the summary now: the click in click mode, and Try Again after an error.
    public func summarise() {
        guard let summarizer, let conversation, !messages.isEmpty else { return }
        task?.cancel()
        state = .working
        let messages = messages
        let minimum = config.ai.summaryMinMessages
        let reader = Self.readerNames(config, accountID: conversation.accountID)
        task = Task { [weak self] in
            let state: State
            do {
                switch try await summarizer.summarise(messages, minimum: minimum, reader: reader) {
                case .notNeeded: state = .hidden
                case .summary(let summary): state = .done(summary)
                }
            } catch is CancellationError {
                return
            } catch let error as AIError {
                state = .failed(error)
            } catch {
                state = .failed(.failed(error.localizedDescription))
            }
            guard !Task.isCancelled, let self, self.conversation?.id == conversation.id else { return }
            self.state = state
        }
    }

    /// The account's identities as "Name <address>", for "asked of you".
    static func readerNames(_ config: AppConfig, accountID: String) -> [String] {
        let account = config.accounts.first { $0.id == accountID }
        return (account?.identities ?? []).map { $0.name.isEmpty ? $0.address : "\($0.name) <\($0.address)>" }
    }
}
#endif
