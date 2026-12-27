import LetterboxCore
import QuickLook
import SwiftUI
import WebKit

/// The thread, with messages already read folded to rows; bodies and web views only near the visible area.
struct ConversationScreen: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    /// The conversation on screen: the one opened, then the next one after each Archive, Delete or Move.
    @State private var conversation: Conversation

    init(model: AppModel, conversation: Conversation) {
        self.model = model
        _conversation = State(initialValue: conversation)
    }
    @State private var visible: Set<String> = []
    @State private var position = ScrollPosition(idType: String.self)
    @State private var offset: CGFloat = 0
    /// The card a thread opened at, held in place while heights settle until the reader scrolls.
    @State private var pinned: String?
    @State private var preview: URL?

    private var reader: ReaderStore { model.reader }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(conversation.subject)
                    .font(.title2.bold())
                    .padding(.horizontal, MessageCard.inset)
                    .padding(.top, 8)
                Text(countLabel)
                    .accessibilityIdentifier("open-\(conversation.id)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(theme.color(.secondaryText))
                    .padding(EdgeInsets(top: 4, leading: MessageCard.inset, bottom: isThread ? 12 : 16, trailing: MessageCard.inset))
                    .id("header")
                let live = live
                ForEach(reader.threadItems) { item in
                    switch item {
                    case .message(let message): row(message, isLive: live.contains(message.messageID))
                    case .fold(_, let count): FoldRow(count: count, inset: MessageCard.inset, size: MessageCard.avatar) { change { reader.unfold() } }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollPosition($position)
        .background(theme.color(.reader))
        .background { ThreadUpdates(reader: reader, mail: model.mail) }
        .accessibilityIdentifier("reader")
        .accessibilityLabel(countLabel)
        .navigationBarTitleDisplayMode(.inline)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in offset = y }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting || phase == .decelerating { pinned = nil }
        }
        .task(id: reader.scrollRequest) {
            guard let request = reader.scrollRequest, contains(request.messageID) else { return }
            pinned = request.messageID
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            place(request.messageID)
        }
        .onChange(of: reader.heights) { old, new in keepPlace(old: old, new: new) }
        .onAppear { open(conversation) }
        .onChange(of: conversation.id) { open(conversation) }
        .toolbar { bottomBar }
        .quickLookPreview($preview)
    }

    private func row(_ message: CachedMessage, isLive: Bool) -> some View {
        let id = message.messageID
        return VStack(spacing: 0) {
            if isThread { theme.color(.divider).frame(height: 1) }
            if isThread, !reader.expandedIDs.contains(id) {
                ClosedRow(message: message) { change { reader.toggle(message) } }
            } else {
                MessageCard(
                    message: message,
                    reader: reader,
                    inThread: isThread,
                    isLive: isLive,
                    preview: $preview,
                    edit: { model.editDraft(message) },
                    close: { change { reader.toggle(message) } },
                    compose: { model.compose($0, to: message) }
                )
            }
        }
        .id(id)
        .onScrollVisibilityChange(threshold: 0.01) { isVisible in
            if isVisible { visible.insert(id) } else { visible.remove(id) }
        }
    }

    /// Opening or closing something means the reader has taken over from the opening position.
    private func change(_ action: () -> Void) {
        pinned = nil
        action()
    }

    private func open(_ conversation: Conversation) {
        var selection = ListSelection()
        selection.select(conversation.id)
        model.mail.listSelection = selection
        reader.show(conversation)
    }

    /// The conversation as the list has it now, so flag and read state stay current.
    private var current: Conversation {
        model.mail.conversation(id: conversation.id) ?? conversation
    }

    @ToolbarContentBuilder private var bottomBar: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            Button("Archive", systemImage: "archivebox") { act(.archive) }
                .accessibilityIdentifier("conversationArchive")
            Spacer()
            MoveMenu(model: model, ids: [conversation.id]) { advance() }
            Spacer()
            Button("Delete", systemImage: "trash") { act(.delete) }
            Spacer()
            let flagged = current.isFlagged
            Button(flagged ? "Unflag" : "Flag", systemImage: flagged ? "flag.slash" : "flag") { act(flagged ? .unflag : .flag) }
            Spacer()
            Button("Mark as Unread", systemImage: "envelope.badge") { act(.markUnread) }
                .disabled(current.isUnread)
            Spacer()
            Menu {
                Button("Reply", systemImage: "arrowshape.turn.up.left") { model.compose(.reply) }
                Button("Reply All", systemImage: "arrowshape.turn.up.left.2") { model.compose(.replyAll) }
                Button("Forward", systemImage: "arrowshape.turn.up.right") { model.compose(.forward) }
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            .disabled(reader.messages.isEmpty)
            .accessibilityIdentifier("conversationReply")
        }
    }

    /// Archive, Delete and Move open the next conversation in the list, as Mail does, or go back when none is left.
    private func act(_ action: MailAction) {
        let next = action.removesFromList ? model.mail.nextConversation(after: conversation.id) : nil
        model.run(action, on: [conversation.id])
        if action.removesFromList { show(next) }
    }

    private func advance() {
        show(model.mail.nextConversation(after: conversation.id))
    }

    private func show(_ next: Conversation?) {
        if let next {
            pinned = nil
            conversation = next
        } else {
            dismiss()
        }
    }

    private var isThread: Bool { reader.messages.count > 1 }

    private var countLabel: String {
        let count = max(reader.messages.count, 1)
        return count == 1 ? "1 Message" : "\(count) Messages"
    }

    private func scroll(to id: String) {
        if id == reader.messages.first?.messageID {
            position.scrollTo(edge: .top)
        } else {
            position.scrollTo(id: id, anchor: .top)
        }
    }

    /// Where a thread opens: the top while only closed rows sit above the message, so they stay in view.
    private func place(_ id: String) {
        if reader.hasOpenMessage(before: id) { scroll(to: id) } else { position.scrollTo(edge: .top) }
    }

    /// Bodies settling above the visible cards would push them down, so the offset moves by the same amount.
    private func keepPlace(old: [String: Double], new: [String: Double]) {
        if let pinned {
            place(pinned)
            return
        }
        let ids = reader.messages.map(\.messageID)
        guard let firstVisible = ids.firstIndex(where: visible.contains) else { return }
        var delta = 0.0
        for id in ids[..<firstVisible] {
            guard let height = new[id], height != old[id] else { continue }
            delta += height - (old[id] ?? MessageCard.estimatedHeight)
        }
        if abs(delta) >= 1 { position.scrollTo(y: offset + delta) }
    }

    /// Cards that hold a web view: those on screen plus one either side.
    private var live: Set<String> {
        let request = reader.scrollRequest.map(\.messageID).flatMap { contains($0) ? $0 : nil }
        return ConversationLayout.live(ids: reader.messages.map(\.messageID).filter(reader.expandedIDs.contains), visible: visible, target: request ?? reader.focusedID)
    }

    private func contains(_ id: String) -> Bool { reader.messages.contains { $0.messageID == id } }
}

/// A message that isn't open: who, the start of what they wrote, and when.
private struct ClosedRow: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 10) {
                Avatar(name: message.from?.displayName ?? "?")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(message.from?.displayName ?? "Unknown Sender")
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 6)
                        if message.hasAttachment {
                            Image(systemName: "paperclip")
                                .accessibilityLabel("Has attachment")
                                .font(.footnote)
                                .foregroundStyle(theme.color(.secondaryText))
                        }
                        Text(DayGrouping().timeLabel(for: message.date))
                            .font(.footnote)
                            .foregroundStyle(theme.color(.secondaryText))
                            .layoutPriority(1)
                    }
                    Text(message.snippet)
                        .font(.subheadline)
                        .foregroundStyle(theme.color(.secondaryText))
                }
                .lineLimit(1)
            }
            .padding(.horizontal, MessageCard.inset)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the message")
    }
}

private struct MessageCard: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let reader: ReaderStore
    let inThread: Bool
    let isLive: Bool
    @Binding var preview: URL?
    let edit: () -> Void
    let close: () -> Void
    let compose: (ComposeKind) -> Void
    @State private var showsDetails = false
    static let estimatedHeight = 120.0
    static let inset: CGFloat = 16
    static let avatar: CGFloat = 38

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(message: message, details: showsDetails ? reader.details[message.messageID] : nil, showsDetails: $showsDetails, close: inThread ? close : nil, compose: compose)
                .onChange(of: showsDetails) { _, shown in if shown { reader.loadDetails(for: message) } }
            if !inThread {
                theme.color(.divider)
                    .frame(height: 1)
                    .padding(.top, 10)
            }
            if message.has("DRAFT") {
                HStack {
                    Text("This message is a draft.")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.color(.secondaryText))
                    Spacer(minLength: 0)
                    Button("Edit", systemImage: "square.and.pencil", action: edit)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("editDraft")
                }
                .padding(.top, 12)
            }
            let body = reader.bodies[message.messageID]
            let showsHistory = reader.historyShownIDs.contains(message.messageID)
            let rendered = body?.loaded?.rendered.shown(withHistory: showsHistory)
            if rendered?.blockedRemoteContent == true {
                RemoteImagesBar(reader: reader, message: message)
                    .padding(.top, 12)
            }
            content(body, rendered)
                .padding(.top, 12)
            if body?.loaded?.rendered.trimmed != nil {
                HistoryButton(isShown: showsHistory) { reader.setHistory(!showsHistory, for: message.messageID) }
            }
            if let attachments = body?.loaded?.attachments, !attachments.isEmpty {
                AttachmentStrip(attachments: attachments, message: message, reader: reader, preview: $preview)
                    .padding(.top, 12)
            }
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, inThread ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { if reader.expandedIDs.contains(message.messageID) { reader.focus(message) } })
        .onAppear { reader.requestBody(message) }
    }

    @ViewBuilder private func content(_ body: CardBody?, _ rendered: RenderedBody?) -> some View {
        let height = max(reader.heights[message.messageID] ?? Self.estimatedHeight, 20)
        switch body {
        case .loaded where rendered?.plainText != nil:
            PlainTextBody(lines: rendered?.plainText ?? [])
        case .loaded(let loaded):
            let rendered = rendered ?? loaded.rendered
            let styled = rendered.isStyled
            Group {
                if isLive {
                    MessageWebView(html: rendered.html, messageID: message.messageID, reader: reader)
                } else {
                    Color.clear
                }
            }
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .background(styled ? theme.color(.emailBackground) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: styled && inThread ? 8 : 0))
            .padding(.horizontal, styled && !inThread ? -Self.inset : 0)
        case .failed(let error):
            VStack(alignment: .leading, spacing: 4) {
                Text("Couldn't load this message").fontWeight(.semibold)
                Text(error).foregroundStyle(theme.color(.secondaryText))
            }
        case .loading, nil:
            ProgressView()
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
    }
}

/// Mail with no HTML part, drawn natively so it needs no web view.
private struct PlainTextBody: View {
    @Environment(\.theme) private var theme
    let lines: [PlainTextLine]

    var body: some View {
        Text(attributed)
            .font(.body)
            .foregroundStyle(theme.color(.text))
            .tint(theme.color(.accent))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var attributed: AttributedString {
        var result = AttributedString()
        for (index, line) in lines.enumerated() {
            var text = line.text
            if line.isQuote { text.foregroundColor = theme.color(.secondaryText) }
            result += text
            if index + 1 < lines.count { result += AttributedString("\n") }
        }
        return result
    }
}

private struct CardHeader: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let details: MessageDetails?
    @Binding var showsDetails: Bool
    /// Closes the message in a thread.
    let close: (() -> Void)?
    let compose: (ComposeKind) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(name: message.from?.displayName ?? "?")
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(message.from?.displayName ?? "Unknown Sender")
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(message.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.footnote)
                        .foregroundStyle(theme.color(.secondaryText))
                        .lineLimit(1)
                }
                if let details {
                    VStack(alignment: .leading, spacing: 2) {
                        line("From", details.from.map { [$0] } ?? [])
                        line("To", details.to)
                        line("Cc", details.cc)
                        line("Bcc", details.bcc)
                        line("Reply-To", details.replyTo)
                        Text("Date: \(details.date.formatted(date: .complete, time: .standard))")
                    }
                    .font(.footnote)
                    .foregroundStyle(theme.color(.secondaryText))
                    .textSelection(.enabled)
                } else {
                    Text(recipients)
                        .font(.footnote)
                        .foregroundStyle(theme.color(.secondaryText))
                        .lineLimit(2)
                }
                HStack {
                    Button(showsDetails ? "Hide" : "Details") { showsDetails.toggle() }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.color(.accent))
                    if close != nil {
                        Spacer(minLength: 0)
                        replyMenu
                    }
                }
                .font(.footnote)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if details == nil { close?() } }
        .accessibilityAction(named: "Close Message") { close?() }
    }

    private var replyMenu: some View {
        Menu {
            Button("Reply", systemImage: "arrowshape.turn.up.left") { compose(.reply) }
            Button("Reply All", systemImage: "arrowshape.turn.up.left.2") { compose(.replyAll) }
            Button("Forward", systemImage: "arrowshape.turn.up.right") { compose(.forward) }
        } label: {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.body)
                .foregroundStyle(theme.color(.secondaryText))
                .padding(12)
                .contentShape(Rectangle())
        }
        .padding(-12)
        .accessibilityLabel("Reply to This Message")
    }

    @ViewBuilder private func line(_ name: String, _ addresses: [EmailAddress]) -> some View {
        if !addresses.isEmpty {
            Text("\(name): " + addresses.map { address in address.name.map { "\($0) <\(address.address)>" } ?? address.address }.joined(separator: ", "))
        }
    }

    private var recipients: String {
        var line = "To: " + (message.to.isEmpty ? "undisclosed recipients" : message.to.map(\.displayName).joined(separator: ", "))
        if !message.cc.isEmpty { line += "  Cc: " + message.cc.map(\.displayName).joined(separator: ", ") }
        return line
    }
}

private struct Avatar: View {
    @Environment(\.theme) private var theme
    let name: String
    var size: CGFloat = MessageCard.avatar

    var body: some View {
        Text(initials)
            .font(.system(size: size * 0.36, weight: .semibold))
            .frame(width: size, height: size)
            .background(theme.color(.avatar), in: Circle())
            .accessibilityHidden(true)
    }

    private var initials: String {
        let words = name.filter { $0.isLetter || $0 == " " }.split(separator: " ").prefix(2)
        return words.compactMap(\.first).map(String.init).joined().uppercased()
    }
}

private struct RemoteImagesBar: View {
    @Environment(\.theme) private var theme
    let reader: ReaderStore
    let message: CachedMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Remote images are blocked.", systemImage: "photo.badge.exclamationmark")
                .foregroundStyle(theme.color(.secondaryText))
            HStack(spacing: 16) {
                Button("Load Images") { reader.allowImages(.message, for: message) }
                if !message.fromAddress.isEmpty {
                    Button("Always Load from Sender") { reader.allowImages(.sender, for: message) }
                }
            }
        }
        .font(.footnote)
    }
}

private struct AttachmentStrip: View {
    @Environment(\.theme) private var theme
    let attachments: [AttachmentInfo]
    let message: CachedMessage
    let reader: ReaderStore
    @Binding var preview: URL?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.self) { attachment in
                    Button {
                        Task { preview = try? await reader.download(attachment, of: message) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "paperclip")
                            Text(attachment.filename).lineLimit(1)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file))
                                .foregroundStyle(theme.color(.secondaryText))
                        }
                        .font(.footnote)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A few reader web views shared by every card: a card takes one while near the screen and gives it back after.
/// The last two finished pages stay drawn for 90 seconds, so reopening one of them shows it at once.
@MainActor
final class ReaderWebViewPool {
    static let shared = ReaderWebViewPool()
    private var idle: [ReaderWebView] = []
    private let maxIdle = 1
    private var recent = ReuseShelf<ReaderWebView.Page, ReaderWebView>(limit: 2, lifetime: 90)
    private var trimTask: Task<Void, Never>?

    private lazy var configuration: WKWebViewConfiguration = {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = true
        configuration.dataDetectorTypes = []
        return configuration
    }()

    /// The view that last showed this page if it's still kept, else a blank one.
    func take(_ page: ReaderWebView.Page) -> ReaderWebView {
        if let view = recent.take(page, now: .now) { return view }
        if let view = idle.popLast() ?? recent.takeOldest() {
            view.forget()
            return view
        }
        let view = ReaderWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        return view
    }

    func give(_ view: ReaderWebView) {
        view.navigationDelegate = nil
        view.onWidthChange = nil
        view.removeFromSuperview()
        if let page = view.page {
            recycle(recent.put(view, for: page, now: .now))
            scheduleTrim()
        } else {
            view.stopLoading()
            recycle([view])
        }
    }

    private func recycle(_ views: [ReaderWebView]) {
        for view in views {
            view.forget()
            guard idle.count < maxIdle else { continue }
            view.pageZoom = 1
            view.loadHTMLString("", baseURL: nil)
            idle.append(view)
        }
    }

    private func scheduleTrim() {
        trimTask?.cancel()
        guard let due = recent.nextExpiry else { return }
        trimTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(due.timeIntervalSinceNow, 0) + 0.5))
            guard let self, !Task.isCancelled else { return }
            recycle(recent.removeExpired(now: .now))
            scheduleTrim()
        }
    }
}

/// One card's body: no JavaScript in pages, no persistent storage, links open outside, sized to its content.
struct MessageWebView: UIViewRepresentable {
    /// Pages are styled at 14 px for the Mac; this zoom brings them to the phone's body text size, as plain-text cards use.
    static var baseZoom: Double { UIFont.preferredFont(forTextStyle: .body).pointSize / 14 }

    let html: String
    let messageID: String
    let reader: ReaderStore

    func makeCoordinator() -> Coordinator { Coordinator(messageID: messageID, reader: reader) }

    func makeUIView(context: Context) -> UIView {
        let slot = UIView()
        let page = ReaderWebView.Page(messageID: messageID, html: html)
        let webView = ReaderWebViewPool.shared.take(page)
        if webView.page == page {
            context.coordinator.loadedHTML = html
            context.coordinator.isFinished = true
        }
        webView.frame = slot.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = context.coordinator
        webView.onWidthChange = { [weak coordinator = context.coordinator] in
            coordinator?.widthChanged()
        }
        slot.addSubview(webView)
        context.coordinator.webView = webView
        return slot
    }

    func updateUIView(_ slot: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.messageID = messageID
        coordinator.wantedHTML = html
        coordinator.loadIfReady()
    }

    static func dismantleUIView(_ slot: UIView, coordinator: Coordinator) {
        guard let webView = coordinator.webView else { return }
        coordinator.webView = nil
        ReaderWebViewPool.shared.give(webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedHTML: String?
        var wantedHTML: String?
        var isFinished = false
        var messageID: String
        weak var webView: ReaderWebView?
        let reader: ReaderStore

        init(messageID: String, reader: ReaderStore) {
            self.messageID = messageID
            self.reader = reader
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url {
                if ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") { await UIApplication.shared.open(url) }
                return .cancel
            }
            return action.navigationType == .other && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }

        /// The page waits for a width, since `width=device-width` is read when it loads.
        func loadIfReady() {
            guard let webView, let wantedHTML, wantedHTML != loadedHTML, webView.bounds.width > 0 else { return }
            loadedHTML = wantedHTML
            isFinished = false
            webView.forget()
            webView.pageZoom = reader.zoom(for: messageID) ?? MessageWebView.baseZoom
            webView.loadHTMLString(wantedHTML, baseURL: nil)
        }

        func widthChanged() {
            guard let webView else { return }
            if loadedHTML != wantedHTML {
                loadIfReady()
            } else if isFinished, abs(webView.bounds.width - webView.measuredWidth) >= 1 {
                measure(webView, refit: true)
            }
        }


        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isFinished = true
            guard let view = webView as? ReaderWebView else { return }
            if let html = loadedHTML { view.page = ReaderWebView.Page(messageID: messageID, html: html) }
            measure(view, refit: reader.zoom(for: messageID) == nil)
        }

        /// Mail that fits is shown at `baseZoom`; wider mail is zoomed out to fit, as iOS Mail fits newsletters. Then the height is measured.
        func measure(_ webView: ReaderWebView, refit: Bool) {
            let id = messageID
            let available = webView.bounds.width
            guard available > 0 else { return }
            webView.measuredWidth = available
            Task { @MainActor in
                if refit {
                    let base = MessageWebView.baseZoom
                    webView.pageZoom = base
                    if let baseWidth = await contentWidth(webView), baseWidth > available / base + 1 {
                        webView.pageZoom = 1
                        if let width = await contentWidth(webView), width > available + 1 {
                            webView.pageZoom = max(available / width, 0.25)
                        } else {
                            webView.pageZoom = min(max(available / baseWidth, 1), base)
                        }
                    }
                }
                let value = try? await webView.callAsyncJavaScript(BodyRenderer.heightScript, contentWorld: .defaultClient)
                guard let number = value as? NSNumber, self.messageID == id else { return }
                reader.setHeight(ceil(Double(truncating: number) * webView.pageZoom), zoom: webView.pageZoom, for: id)
            }
        }

        private func contentWidth(_ webView: WKWebView) async -> Double? {
            let width = try? await webView.callAsyncJavaScript("return document.documentElement.scrollWidth", contentWorld: .defaultClient) as? NSNumber
            return width.map { Double(truncating: $0) }
        }
    }
}

final class ReaderWebView: WKWebView {
    /// A finished page: the message it shows and the HTML it was given.
    struct Page: Equatable {
        var messageID: String
        var html: String
    }

    /// The page this view has drawn, kept while it waits on the pool's shelf.
    var page: Page?
    /// The width the page was last measured at, so a kept page isn't refitted at the same width.
    var measuredWidth: CGFloat = 0
    /// A new listener hears the next width even when a pooled view comes back at its old width.
    var onWidthChange: (() -> Void)? { didSet { lastWidth = 0 } }
    private var lastWidth: CGFloat = 0

    /// Drops what the view knew about its last page when it goes to another.
    func forget() {
        page = nil
        measuredWidth = 0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastWidth) >= 1 {
            lastWidth = bounds.width
            onWidthChange?()
        }
    }
}
