import Foundation
import Observation

@MainActor
@Observable
public final class ReaderStore {
    public private(set) var conversation: Conversation?
    public private(set) var messages: [CachedMessage] = []
    public private(set) var shown: CachedMessage?
    public private(set) var body: LoadedBody?
    public private(set) var isLoading = false
    public private(set) var error: String?

    @ObservationIgnored private let loader: BodyLoader?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored public var palette = ReaderPalette.light {
        didSet {
            guard palette != oldValue, shown != nil else { return }
            task?.cancel()
            task = Task { await loadBody() }
        }
    }

    public init(loader: BodyLoader?) {
        self.loader = loader
    }

    /// Messages above the shown one, oldest first; they appear folded.
    public var earlier: [CachedMessage] {
        guard let shown, let index = messages.firstIndex(of: shown) else { return [] }
        return Array(messages[..<index])
    }

    /// Messages after the shown one when an earlier message has been unfolded.
    public var later: [CachedMessage] {
        guard let shown, let index = messages.firstIndex(of: shown) else { return [] }
        return Array(messages[(index + 1)...])
    }

    public func show(_ conversation: Conversation?) {
        guard conversation?.id != self.conversation?.id else { return }
        task?.cancel()
        self.conversation = conversation
        body = nil
        error = nil
        guard let conversation, let loader else {
            messages = []
            shown = nil
            return
        }
        messages = [conversation.message]
        shown = conversation.message
        isLoading = true
        task = Task { [weak self] in
            let thread = (try? await loader.thread(accountID: conversation.accountID, threadID: conversation.threadID)) ?? []
            guard let self, !Task.isCancelled else { return }
            let visible = thread.filter { !$0.has("DRAFT") || $0 == conversation.message }
            if !visible.isEmpty {
                self.messages = visible
                self.shown = visible.contains(conversation.message) && conversation.message.has("DRAFT") ? conversation.message : visible.last
            }
            await self.loadBody()
        }
    }

    public func unfold(_ message: CachedMessage) {
        guard message != shown else { return }
        task?.cancel()
        shown = message
        body = nil
        task = Task { await loadBody() }
    }

    public func allowImages(_ allowance: ImageAllowance) {
        guard let shown, let loader else { return }
        task?.cancel()
        task = Task {
            try? await loader.allowImages(allowance, for: shown)
            await loadBody()
        }
    }

    public func download(_ attachment: AttachmentInfo) async throws -> URL {
        guard let shown, let loader else { throw GmailError.notFound }
        return try await loader.download(attachment, of: shown)
    }

    private func loadBody() async {
        guard let shown, let loader else { return }
        isLoading = true
        error = nil
        do {
            let loaded = try await loader.load(shown, palette: palette)
            guard !Task.isCancelled, shown == self.shown else { return }
            body = loaded
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        isLoading = false
    }
}
