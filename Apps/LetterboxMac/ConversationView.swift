import AppKit
import LetterboxCore
import SwiftUI
import WebKit

/// Scroll geometry read when revealing a find match or keeping place; not observed, so scrolling doesn't rebuild the cards.
@MainActor
final class ConversationGeometry {
    var offset: CGFloat = 0
    var viewportHeight: CGFloat = 0
    var bodyFrames: [String: CGRect] = [:]
}

/// The thread, with messages already read folded to rows, in a plain `VStack` (a lazy one's size guesses looped on tall cards); web views only near the visible area.
struct ConversationView: View {
    @Environment(\.theme) private var theme
    let reader: ReaderStore
    let model: AppModel?
    @State private var visible: Set<String> = []
    @State private var hovered: String?
    @State private var position = ScrollPosition(idType: String.self)
    /// The card a thread opened at, held in place while heights settle until the reader scrolls.
    @State private var pinned: String?
    @State private var geometry = ConversationGeometry()
    nonisolated static let space = "conversation"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(EdgeInsets(top: 18, leading: MessageCard.inset, bottom: isThread ? 12 : 16, trailing: MessageCard.inset))
                    .id("header")
                let live = live
                ForEach(reader.threadItems) { item in
                    switch item {
                    case .message(let message): row(message, isLive: live.contains(message.messageID))
                    case .fold(_, let count): FoldRow(count: count) { change { reader.unfold() } }
                    }
                }
            }
            .scrollTargetLayout()
            .coordinateSpace(.named(Self.space))
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollPosition($position)
        .accessibilityIdentifier("reader")
        .accessibilityLabel(reader.messages.count == 1 ? "1 Message" : "\(reader.messages.count) Messages")
        .clipped()
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { [geometry] _, y in geometry.offset = y }
        .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { [geometry] _, height in geometry.viewportHeight = height }
        .background { if let mail = model?.mail { ThreadUpdates(reader: reader, mail: mail) } }
        .task(id: model?.find.reveal) { await reveal() }
        .onChange(of: loadedCount) { _, _ in model?.find.refresh(jumpToFirst: false) }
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
    }

    @ViewBuilder private var header: some View {
        let count = Text(reader.messages.count == 1 ? "1 Message" : "\(reader.messages.count) Messages")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(theme.color(.secondaryText))
        if isThread, let conversation = reader.conversation {
            VStack(alignment: .leading, spacing: 3) {
                Text(conversation.subject)
                    .font(.system(size: 17, weight: .semibold))
                    .textSelection(.enabled)
                count
            }
        } else {
            count
        }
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
                    model: model,
                    inThread: isThread,
                    isLive: isLive,
                    showsActions: hovered == id || (hovered == nil && reader.focusedID == id),
                    geometry: geometry,
                    close: { change { reader.toggle(message) } }
                )
                .onDisappear { [geometry] in geometry.bodyFrames[id] = nil }
            }
        }
        .id(id)
        .onScrollVisibilityChange(threshold: 0.01) { isVisible in
            if isVisible { visible.insert(id) } else { visible.remove(id) }
        }
        .onHover { inside in
            if inside { hovered = id } else if hovered == id { hovered = nil }
        }
    }

    /// Opening or closing something means the reader has taken over from the opening position.
    private func change(_ action: () -> Void) {
        pinned = nil
        action()
    }

    private func contains(_ id: String) -> Bool { reader.messages.contains { $0.messageID == id } }

    private var isThread: Bool { reader.messages.count > 1 }

    private var loadedCount: Int { reader.bodies.values.filter { $0.loaded != nil }.count }

    /// Brings the current find match into view: its card first if it's off screen, then the match itself.
    private func reveal() async {
        guard let find = model?.find, let match = find.reveal?.match, contains(match.messageID) else { return }
        pinned = nil
        let id = match.messageID
        if geometry.bodyFrames[id] == nil || !live.contains(id) { scroll(to: id) }
        for _ in 0 ..< 40 {
            if let frame = geometry.bodyFrames[id], let y = await find.offset(of: match, bodyHeight: frame.height) {
                guard !Task.isCancelled else { return }
                let target = frame.minY + y
                let offset = geometry.offset, viewportHeight = geometry.viewportHeight
                if target < offset + 40 || target > offset + viewportHeight - 60 {
                    position.scrollTo(y: max(0, target - viewportHeight / 3))
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
        }
    }

    /// The first message opens at the very top, so the count and padding above it stay in view.
    private func scroll(to id: String) {
        if id == reader.messages.first?.messageID {
            position.scrollTo(edge: .top)
        } else {
            position.scrollTo(id: id, anchor: .top)
        }
    }

    /// Where a thread opens: the top while only closed rows sit above the message, so they stay in view.
    private func place(_ id: String) {
        if reader.messages.prefix(while: { $0.messageID != id }).contains(where: { reader.expandedIDs.contains($0.messageID) }) {
            scroll(to: id)
        } else {
            position.scrollTo(edge: .top)
        }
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
        if abs(delta) >= 1 { position.scrollTo(y: geometry.offset + delta) }
    }

    /// Cards that hold a web view: those on screen plus one either side, so scrolling never meets an empty card.
    private var live: Set<String> {
        if model?.readerParked == true { return [] }
        let request = reader.scrollRequest.map(\.messageID).flatMap { contains($0) ? $0 : nil }
        return ConversationLayout.live(ids: reader.messages.map(\.messageID).filter(reader.expandedIDs.contains), visible: visible, target: request ?? reader.focusedID)
    }
}

/// Rereads the open thread when mail arrives in it; its own view, so list changes don't rebuild the messages.
private struct ThreadUpdates: View {
    let reader: ReaderStore
    let mail: MailStore

    private struct State: Equatable {
        var count: Int
        var newestID: String
    }

    private var state: State? {
        guard let id = reader.conversation?.id, let current = mail.conversation(id: id) else { return nil }
        return State(count: current.count, newestID: current.message.messageID)
    }

    var body: some View {
        Color.clear.onChange(of: state) { old, new in
            if old != nil, new != nil { reader.refresh() }
        }
    }
}

/// A message that isn't open: who, the start of what they wrote, and when.
private struct ClosedRow: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: MessageCard.gap) {
                Avatar(name: message.from?.displayName ?? "?")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(message.from?.displayName ?? "Unknown Sender")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer(minLength: 8)
                        if message.hasAttachment {
                            Image(systemName: "paperclip")
                                .accessibilityLabel("Has attachment")
                                .foregroundStyle(theme.color(.secondaryText))
                        }
                        Text(message.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 12))
                            .foregroundStyle(theme.color(.secondaryText))
                    }
                    Text(message.snippet)
                        .foregroundStyle(theme.color(.secondaryText))
                }
                .lineLimit(1)
            }
            .padding(.horizontal, MessageCard.inset)
            .padding(.vertical, 12)
            .background(isHovered ? theme.color(.text).opacity(0.04) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityHint("Opens the message")
    }
}

/// Stands for the messages between two closed rows; clicking it lists them all.
private struct FoldRow: View {
    @Environment(\.theme) private var theme
    let count: Int
    let unfold: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: unfold) {
            ZStack(alignment: .leading) {
                VStack(spacing: 4) {
                    theme.color(.divider).frame(height: 1)
                    theme.color(.divider).frame(height: 1)
                }
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.color(isHovered ? .accent : .secondaryText))
                    .frame(width: MessageCard.avatar, height: MessageCard.avatar)
                    .background(theme.color(.reader), in: Circle())
                    .overlay(Circle().strokeBorder(theme.color(isHovered ? .accent : .divider)))
                    .padding(.leading, MessageCard.inset)
            }
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Show \(count) more messages")
        .accessibilityLabel("Show \(count) more messages")
    }
}

private struct MessageCard: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let reader: ReaderStore
    let model: AppModel?
    let inThread: Bool
    let isLive: Bool
    let showsActions: Bool
    let geometry: ConversationGeometry
    let close: () -> Void
    @State private var showsDetails = false
    static let estimatedHeight = 120.0
    static let inset: CGFloat = 22
    static let avatar: CGFloat = 38
    static let gap: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(message: message, details: showsDetails ? reader.details[message.messageID] : nil, showsDetails: $showsDetails, close: inThread ? close : nil)
                .onChange(of: showsDetails) { _, shown in if shown { reader.loadDetails(for: message) } }
            if !inThread { divider.padding(.top, 10) }
            VStack(alignment: .leading, spacing: 0) { details }
                .padding(.leading, inThread ? Self.avatar + Self.gap : 0)
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, inThread ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) {
            if inThread, showsActions { actionBar.offset(y: -14) }
        }
        .zIndex(1)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { if reader.expandedIDs.contains(message.messageID) { reader.focus(message) } })
        .onChange(of: isLive, initial: true) { _, live in if live { reader.requestBody(message) } }
    }

    @ViewBuilder private var details: some View {
        if message.has("DRAFT") {
            DraftBar { model?.editDraft(message) }
                .padding(.top, 12)
        }
        if let model, let signIn = reader.signIn(for: message) {
            SignInBar(message: message, signIn: signIn, model: model)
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
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ConversationView.space)) } action: { [geometry, id = message.messageID] in geometry.bodyFrames[id] = $0 }
            .padding(.top, 12)
        if body?.loaded?.rendered.trimmed != nil {
            HistoryButton(isShown: showsHistory) { reader.setHistory(!showsHistory, for: message.messageID) }
                .padding(.top, 8)
        }
        if let attachments = body?.loaded?.attachments, !attachments.isEmpty {
            AttachmentStrip(attachments: attachments, message: message, reader: reader)
                .padding(.top, 12)
        }
    }

    private var divider: some View {
        theme.color(.divider)
            .frame(height: 1)
            .frame(maxWidth: .infinity)
            .overlay {
                if showsActions { actionBar }
            }
            .zIndex(1)
    }

    private var actionBar: some View {
        HStack(spacing: 0) {
            IconButton(systemImage: "trash", label: "Delete This Message") { model?.deleteMessage(message) }
            IconButton(systemImage: "arrowshape.turn.up.left", label: "Reply") { model?.compose(.reply, to: message) }
            IconButton(systemImage: "arrowshape.turn.up.left.2", label: "Reply All") { model?.compose(.replyAll, to: message) }
            IconButton(systemImage: "arrowshape.turn.up.right", label: "Forward") { model?.compose(.forward, to: message) }
        }
        .foregroundStyle(theme.color(.secondaryText))
        .padding(.horizontal, 4)
        .background(theme.color(.reader), in: Capsule())
        .overlay(Capsule().strokeBorder(theme.color(.divider)))
    }

    /// The query and current match for a plain-text body while the find bar is open.
    private var plainFind: (query: String, current: Int?)? {
        guard let find = model?.find, find.isOpen, !find.query.isEmpty else { return nil }
        let match = find.currentMatch
        return (find.query, match?.messageID == message.messageID ? match?.index : nil)
    }

    @ViewBuilder private func content(_ body: CardBody?, _ rendered: RenderedBody?) -> some View {
        let height = max(reader.heights[message.messageID] ?? Self.estimatedHeight, 20)
        switch body {
        case .loaded where rendered?.plainText != nil:
            PlainTextBody(lines: rendered?.plainText ?? [], find: plainFind)
        case .loaded(let loaded):
            let rendered = rendered ?? loaded.rendered
            let styled = rendered.isStyled
            Group {
                if isLive {
                    MessageWebView(html: rendered.html, messageID: message.messageID, reader: reader, find: model?.find)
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
        case .loading:
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        case nil:
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
    }
}

/// Shows or hides the earlier conversation quoted under a message.
private struct HistoryButton: View {
    @Environment(\.theme) private var theme
    let isShown: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(theme.color(.secondaryText))
                .frame(width: 34, height: 18)
                .background(theme.color(.searchField), in: Capsule())
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isShown ? "Hide Quoted Text" : "Show Quoted Text")
        .accessibilityLabel(isShown ? "Hide Quoted Text" : "Show Quoted Text")
    }
}

/// Mail with no HTML part, drawn natively so it needs no web view or WebKit process.
private struct PlainTextBody: View {
    @Environment(\.theme) private var theme
    let lines: [PlainTextLine]
    let find: (query: String, current: Int?)?

    var body: some View {
        Text(attributed)
            .font(.system(size: 14))
            .lineSpacing(4)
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
        guard let find else { return result }
        let text = String(result.characters)
        for (index, range) in FindText.ranges(of: find.query, in: text).enumerated() {
            guard let found = Range(range, in: result) else { continue }
            result[found].backgroundColor = index == find.current ? .yellow : Color(white: 0.84)
            result[found].foregroundColor = .black
        }
        return result
    }
}

private struct CardHeader: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let details: MessageDetails?
    @Binding var showsDetails: Bool
    /// Closes the message in a thread; its text can't be selected then, since a click closes it.
    let close: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: MessageCard.gap) {
            if let close, details == nil {
                summary
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Closes the message")
            } else {
                summary.textSelection(.enabled)
            }
            VStack(alignment: .trailing, spacing: 4) {
                Text(message.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.secondaryText))
                Button(showsDetails ? "Hide" : "Details") { showsDetails.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.accent))
            }
        }
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: MessageCard.gap) {
            Avatar(name: message.from?.displayName ?? "?")
            VStack(alignment: .leading, spacing: 2) {
                Text(message.from?.displayName ?? "Unknown Sender")
                    .font(.system(size: 15, weight: .bold))
                if close == nil { Text(message.subject.isEmpty ? "(No Subject)" : message.subject) }
                if let details {
                    VStack(alignment: .leading, spacing: 2) {
                        line("From", details.from.map { [$0] } ?? [])
                        line("To", details.to)
                        line("Cc", details.cc)
                        line("Bcc", details.bcc)
                        line("Reply-To", details.replyTo)
                        Text("Date: \(details.date.formatted(date: .complete, time: .standard))")
                    }
                    .foregroundStyle(theme.color(.secondaryText))
                } else {
                    Text(recipients)
                        .foregroundStyle(theme.color(.secondaryText))
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
        }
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
            .font(.system(size: size * 0.34, weight: .semibold))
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
        HStack(spacing: 10) {
            Image(systemName: "photo.badge.exclamationmark")
                .foregroundStyle(theme.color(.secondaryText))
            Text("Remote images are blocked.")
                .foregroundStyle(theme.color(.secondaryText))
            Spacer(minLength: 0)
            Button("Load Images") { reader.allowImages(.message, for: message) }
            if !message.fromAddress.isEmpty {
                Button("Always Load from Sender") { reader.allowImages(.sender, for: message) }
                    .help("Always load images in mail from \(message.fromAddress)")
            }
        }
        .controlSize(.small)
    }
}

private struct AttachmentStrip: View {
    @Environment(\.theme) private var theme
    let attachments: [AttachmentInfo]
    let message: CachedMessage
    let reader: ReaderStore

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.self) { attachment in
                    Button {
                        Task {
                            if let url = try? await reader.download(attachment, of: message) { NSWorkspace.shared.open(url) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "paperclip")
                            Text(attachment.filename).lineLimit(1)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file))
                                .foregroundStyle(theme.color(.secondaryText))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 7))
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
    private var parked = false

    /// Drops every spare view so its content process exits; views given back while parked are dropped too.
    func park() {
        parked = true
        trimTask?.cancel()
        trimTask = nil
        idle.removeAll()
        while let view = recent.takeOldest() { view.stopLoading() }
    }

    func unpark() { parked = false }

    private lazy var configuration: WKWebViewConfiguration = {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = true
        return configuration
    }()

    /// The view that last showed this page if it's still kept, else a blank one.
    func take(_ page: ReaderWebView.Page) -> ReaderWebView {
        if let view = recent.take(page, now: .now) { return view }
        if let view = idle.popLast() ?? recent.takeOldest() {
            view.page = nil
            return view
        }
        let view = ReaderWebView(frame: .zero, configuration: configuration)
        view.setValue(false, forKey: "drawsBackground")
        view.underPageBackgroundColor = .clear
        return view
    }

    func give(_ view: ReaderWebView) {
        view.navigationDelegate = nil
        view.onWidthChange = nil
        view.onImage = nil
        view.removeFromSuperview()
        if parked {
            view.stopLoading()
            return
        }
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
            view.page = nil
            guard idle.count < maxIdle else { continue }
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

/// One card's body: no JavaScript in pages, no persistent storage, links open in the browser, sized to its content and never scrolled inside.
struct MessageWebView: NSViewRepresentable {
    let html: String
    let messageID: String
    let reader: ReaderStore
    let find: ReaderFind?

    func makeCoordinator() -> Coordinator { Coordinator(messageID: messageID, reader: reader, find: find) }

    func makeNSView(context: Context) -> NSView {
        let slot = NSView()
        let page = ReaderWebView.Page(messageID: messageID, html: html)
        let webView = ReaderWebViewPool.shared.take(page)
        if webView.page == page { context.coordinator.loadedHTML = html }
        webView.frame = slot.bounds
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = context.coordinator
        webView.onWidthChange = { [weak coordinator = context.coordinator, weak webView] in
            guard let webView else { return }
            coordinator?.measure(webView)
        }
        webView.onImage = { [weak coordinator = context.coordinator] image, action in
            coordinator?.handle(image, action)
        }
        slot.addSubview(webView)
        context.coordinator.webView = webView
        if webView.page == page { find?.register(webView, for: messageID) }
        return slot
    }

    func updateNSView(_ slot: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.messageID = messageID
        guard coordinator.loadedHTML != html, let webView = coordinator.webView else { return }
        coordinator.loadedHTML = html
        webView.page = nil
        webView.loadHTMLString(html, baseURL: nil)
    }

    static func dismantleNSView(_ slot: NSView, coordinator: Coordinator) {
        guard let webView = coordinator.webView else { return }
        coordinator.webView = nil
        coordinator.find?.unregister(webView, for: coordinator.messageID)
        ReaderWebViewPool.shared.give(webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedHTML: String?
        var messageID: String
        weak var webView: ReaderWebView?
        let reader: ReaderStore
        weak var find: ReaderFind?

        init(messageID: String, reader: ReaderStore, find: ReaderFind?) {
            self.messageID = messageID
            self.reader = reader
            self.find = find
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url {
                if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
                return .cancel
            }
            return action.navigationType == .other && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let html = loadedHTML, let view = webView as? ReaderWebView {
                view.page = ReaderWebView.Page(messageID: messageID, html: html)
                find?.register(view, for: messageID)
            }
            measure(webView)
        }

        func handle(_ image: ReaderWebView.Image, _ action: ReaderWebView.ImageAction) {
            guard let message = reader.messages.first(where: { $0.messageID == messageID }) else { return }
            Task {
                do {
                    let file = try await reader.imageFile(source: image.source, contentID: image.contentID, of: message)
                    switch action {
                    case .open:
                        NSWorkspace.shared.open(file)
                    case .saveToDownloads:
                        let downloads = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                        let saved = try BodyLoader.copy(file, into: downloads)
                        DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: saved.path(percentEncoded: false))
                    }
                } catch {
                    NSApp.presentError(error)
                }
            }
        }

        func measure(_ webView: WKWebView) {
            let id = messageID
            Task { @MainActor in
                let value = try? await webView.callAsyncJavaScript(BodyRenderer.fitAndHeightScript, contentWorld: .defaultClient)
                guard let number = value as? NSNumber, self.messageID == id else { return }
                reader.setHeight(ceil(Double(truncating: number)), for: id)
            }
        }
    }
}

/// Passes vertical scrolling to the reader's scroll view, since the web view is as tall as its content.
final class ReaderWebView: WKWebView {
    /// A finished page: the message it shows and the HTML it was given.
    struct Page: Equatable {
        var messageID: String
        var html: String
    }

    /// The page this view has drawn, kept while it waits on the pool's shelf.
    var page: Page?
    var hasFindHighlights = false
    var onWidthChange: (() -> Void)?
    private var lastWidth: CGFloat = 0

    struct Image {
        var source: String
        var contentID: String?
    }

    enum ImageAction {
        case open, saveToDownloads
    }

    var onImage: ((Image, ImageAction) -> Void)?
    /// Where the context menu was opened, in page coordinates.
    private var menuPoint: CGPoint?
    private static let replacedImageItems: Set<String> = ["WKMenuItemIdentifierOpenImageInNewWindow", "WKMenuItemIdentifierDownloadImage"]

    /// WebKit's image items can't work here (pages can't navigate or download), so they become Mail's attachment items.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let first = menu.items.firstIndex(where: { Self.replacedImageItems.contains($0.identifier?.rawValue ?? "") }) else { return }
        for item in menu.items where Self.replacedImageItems.contains(item.identifier?.rawValue ?? "") { menu.removeItem(item) }
        let point = convert(event.locationInWindow, from: nil)
        menuPoint = CGPoint(x: point.x, y: isFlipped ? point.y : bounds.height - point.y)
        let open = NSMenuItem(title: "Open Attachment", action: #selector(openImage), keyEquivalent: "")
        let save = NSMenuItem(title: "Save to Downloads Folder", action: #selector(saveImage), keyEquivalent: "")
        for (offset, item) in [open, save].enumerated() {
            item.target = self
            menu.insertItem(item, at: min(first + offset, menu.items.count))
        }
    }

    @objc private func openImage() { imageAtMenuPoint { [weak self] in self?.onImage?($0, .open) } }
    @objc private func saveImage() { imageAtMenuPoint { [weak self] in self?.onImage?($0, .saveToDownloads) } }

    private func imageAtMenuPoint(_ found: @escaping (Image) -> Void) {
        guard let point = menuPoint else { return }
        let script = "const img = document.elementFromPoint(x, y)?.closest('img'); return img ? [img.currentSrc || img.src, img.getAttribute('data-letterbox-cid') || ''] : null"
        Task { @MainActor in
            guard let result = try? await callAsyncJavaScript(script, arguments: ["x": point.x, "y": point.y], contentWorld: .defaultClient) as? [String],
                  result.count == 2, !result[0].isEmpty else { return }
            found(Image(source: result[0], contentID: result[1].isEmpty ? nil : result[1]))
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastWidth) >= 1 {
            lastWidth = newSize.width
            onWidthChange?()
        }
    }
}
