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

/// Mail's conversation stack in a plain `VStack` (a lazy one's size guesses looped on tall cards); web views only near the visible area.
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
        stack
    }

    private var stack: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: isThread ? 10 : 16) {
                if let item = reader.presentation.lensItem {
                    LensCard(item: item, model: model)
                        .padding(.top, 18)
                }
                if let summary = model?.summary, summary.state != .hidden {
                    SummaryStrip(summary: summary)
                        .padding(.top, 18)
                }
                Text(reader.messages.count == 1 ? "1 Message" : "\(reader.messages.count) Messages")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.color(.secondaryText))
                    .padding(.leading, MessageCard.singleInset)
                    .padding(.top, 18)
                    .id("header")
                let live = live
                ForEach(reader.messages, id: \.messageID) { message in
                    MessageCard(
                        message: message,
                        reader: reader,
                        model: model,
                        inThread: isThread,
                        isLive: live.contains(message.messageID),
                        isFocused: isThread && reader.focusedID == message.messageID,
                        showsActions: hovered == message.messageID || (hovered == nil && reader.focusedID == message.messageID),
                        geometry: geometry
                    )
                    .id(message.messageID)
                    .onScrollVisibilityChange(threshold: 0.01) { isVisible in
                        if isVisible { visible.insert(message.messageID) } else { visible.remove(message.messageID) }
                    }
                    .onHover { inside in
                        if inside { hovered = message.messageID } else if hovered == message.messageID { hovered = nil }
                    }
                }
            }
            .scrollTargetLayout()
            .coordinateSpace(.named(Self.space))
            .padding(EdgeInsets(top: 0, leading: MessageCard.edge, bottom: 22, trailing: MessageCard.edge))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollPosition($position)
        .accessibilityIdentifier("reader")
        .accessibilityLabel(reader.messages.count == 1 ? "1 Message" : "\(reader.messages.count) Messages")
        .clipped()
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { [geometry] _, y in geometry.offset = y }
        .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { [geometry] _, height in geometry.viewportHeight = height }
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
            scroll(to: request.messageID)
        }
        .onChange(of: reader.heights) { old, new in keepPlace(old: old, new: new) }
        .onChange(of: summaryRow, initial: true) { _, _ in model?.summary.show(summaryConversation) }
    }

    /// The open thread's live row, so the summary follows new messages; the snapshot the reader opened if the row has gone.
    private var summaryConversation: Conversation? {
        guard let opened = reader.conversation else { return nil }
        return model?.mail.conversation(id: opened.id) ?? opened
    }

    private var summaryRow: String {
        summaryConversation.map { "\($0.id)|\($0.message.messageID)|\($0.count)" } ?? ""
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

    /// Bodies settling above the visible cards would push them down, so the offset moves by the same amount.
    private func keepPlace(old: [String: Double], new: [String: Double]) {
        if let pinned {
            scroll(to: pinned)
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
        return ConversationLayout.live(ids: reader.messages.map(\.messageID), visible: visible, target: request ?? reader.focusedID)
    }
}

private struct MessageCard: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let reader: ReaderStore
    let model: AppModel?
    /// As in Mail.app, only threads of two or more draw each message as a card; a lone message sits on the reader.
    let inThread: Bool
    let isLive: Bool
    let isFocused: Bool
    let showsActions: Bool
    let geometry: ConversationGeometry
    @State private var showsDetails = false
    static let estimatedHeight = 120.0
    static let edge: CGFloat = 8
    static let singleInset: CGFloat = 22
    static let cardInset: CGFloat = 18

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(message: message, details: showsDetails ? reader.details[message.messageID] : nil, showsDetails: $showsDetails)
                .onChange(of: showsDetails) { _, shown in if shown { reader.loadDetails(for: message) } }
            divider
                .padding(.top, 10)
            if message.has("DRAFT") {
                DraftBar { model?.editDraft(message) }
                    .padding(.top, 12)
            }
            let banners = reader.banners(for: message)
            if banners.code != nil || banners.signInLink != nil {
                CodeBar(banners: banners)
                    .padding(.top, 12)
            }
            if let invite = banners.invite {
                InviteBar(invite: invite, clashes: banners.clashes, message: message, reader: reader)
                    .padding(.top, 12)
            }
            if banners.unsubscribe != nil {
                ListBar(message: message, banners: banners, reader: reader, model: model)
                    .padding(.top, 12)
            }
            let body = reader.bodies[message.messageID]
            if body?.loaded?.rendered.blockedRemoteContent == true {
                RemoteImagesBar(reader: reader, message: message)
                    .padding(.top, 12)
            }
            content(body)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ConversationView.space)) } action: { [geometry, id = message.messageID] in geometry.bodyFrames[id] = $0 }
                .padding(.top, 12)
            if let attachments = body?.loaded?.attachments, !attachments.isEmpty {
                AttachmentStrip(attachments: attachments, message: message, reader: reader)
                    .padding(.top, 12)
            }
        }
        .padding(.horizontal, inThread ? Self.cardInset : Self.singleInset)
        .padding(.vertical, inThread ? 16 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if inThread { RoundedRectangle(cornerRadius: 12).fill(theme.color(.messageCard)) }
        }
        .overlay {
            if isFocused { RoundedRectangle(cornerRadius: 12).strokeBorder(theme.color(.accent).opacity(0.7), lineWidth: 1.5) }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { reader.focus(message) })
        .onChange(of: isLive, initial: true) { _, live in if live { reader.requestBody(message) } }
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
        .background(inThread ? theme.color(.messageCard) : theme.color(.reader), in: Capsule())
        .overlay(Capsule().strokeBorder(theme.color(.divider)))
    }

    /// The query and current match for a plain-text body while the find bar is open.
    private var plainFind: (needles: [String], current: Int?)? {
        guard let find = model?.find, find.isOpen, !find.needles.isEmpty else { return nil }
        let match = find.currentMatch
        return (find.needles, match?.messageID == message.messageID ? match?.index : nil)
    }

    @ViewBuilder private func content(_ body: CardBody?) -> some View {
        let height = max(reader.heights[message.messageID] ?? Self.estimatedHeight, 20)
        switch body {
        case .loaded(let loaded) where loaded.rendered.plainText != nil:
            PlainTextBody(lines: loaded.rendered.plainText ?? [], find: plainFind)
        case .loaded(let loaded):
            let styled = loaded.rendered.isStyled
            Group {
                if isLive {
                    MessageWebView(html: loaded.rendered.html, messageID: message.messageID, reader: reader, find: model?.find)
                } else {
                    Color.clear
                }
            }
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .background(styled ? theme.color(.emailBackground) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: styled && inThread ? 8 : 0))
            .padding(.horizontal, styled && !inThread ? -Self.singleInset : 0)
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

/// Mail with no HTML part, drawn natively so it needs no web view or WebKit process.
private struct PlainTextBody: View {
    @Environment(\.theme) private var theme
    let lines: [PlainTextLine]
    let find: (needles: [String], current: Int?)?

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
        for (index, range) in FindText.ranges(of: find.needles, in: text).enumerated() {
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

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Avatar(name: message.from?.displayName ?? "?")
            VStack(alignment: .leading, spacing: 2) {
                Text(message.from?.displayName ?? "Unknown Sender")
                    .font(.system(size: 15, weight: .bold))
                    .textSelection(.enabled)
                Text(message.subject.isEmpty ? "(No Subject)" : message.subject)
                    .textSelection(.enabled)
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
                    .textSelection(.enabled)
                } else {
                    Text(recipients)
                        .foregroundStyle(theme.color(.secondaryText))
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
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
    var size: CGFloat = 38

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

/// Mail's mailing list banner: unsubscribe, then offer to archive the rest of the list.
private struct ListBar: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let banners: MessageBanners
    let reader: ReaderStore
    let model: AppModel?
    @State private var confirming = false
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        BannerBar {
            Image(systemName: "envelope.badge")
                .foregroundStyle(theme.color(.secondaryText))
            Text(problem ?? status)
                .foregroundStyle(problem == nil ? theme.color(.secondaryText) : Metrics.flag)
                .lineLimit(2)
            Spacer(minLength: 0)
            if working {
                ProgressView().controlSize(.small)
            } else if justLeft {
                let count = model?.mail.listConversations(banners.listKey).count ?? 0
                if count > 0 {
                    BannerButton(title: count == 1 ? "Archive 1 Message" : "Archive \(count) Messages", systemImage: "archivebox") {
                        model?.archiveList(banners.listKey)
                    }
                    .help("Archive the conversations from \(banners.listName) in your Inbox")
                }
            } else {
                BannerButton(title: "Unsubscribe", systemImage: nil) {
                    if banners.unsubscribe?.needsConfirmation == true { confirming = true } else { run() }
                }
            }
        }
        .confirmationDialog("Unsubscribe from \(banners.listName)?", isPresented: $confirming) {
            Button("Unsubscribe") { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmation)
        }
    }

    private var justLeft: Bool { reader.unsubscribedThisSession(banners.listKey) }

    private var status: String {
        guard let record = banners.unsubscribed else { return "This message is from a mailing list." }
        if justLeft { return record.method == .web ? "Opened the unsubscribe page." : "Unsubscribed." }
        return "You unsubscribed on \(record.date.formatted(.dateTime.day().month(.abbreviated)))."
    }

    private var confirmation: String {
        if case .mail(let mail) = banners.unsubscribe?.method {
            return "Letterbox will send an unsubscribe message to \(mail.to.joined(separator: ", "))."
        }
        return "Letterbox will ask the list to stop sending you mail."
    }

    private func run() {
        working = true
        problem = nil
        Task {
            problem = await model?.unsubscribe(from: message)
            working = false
        }
    }
}

/// The thread's TL;DR from Claude: up to three lines, a Summarise button in click mode, or why it couldn't.
private struct SummaryStrip: View {
    @Environment(\.theme) private var theme
    let summary: SummaryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                Text("Summary")
                    .font(.system(size: 12, weight: .semibold))
                if summary.state == .working {
                    ProgressView().controlSize(.mini)
                }
                Spacer(minLength: 0)
                switch summary.state {
                case .offer:
                    BannerButton(title: "Summarise", systemImage: nil) { summary.summarise() }
                        .help("Ask Claude for a short summary of this conversation")
                case .failed:
                    BannerButton(title: "Try Again", systemImage: nil) { summary.summarise() }
                default:
                    EmptyView()
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(theme.color(.secondaryText))
            switch summary.state {
            case .done(let result):
                ForEach(Array(result.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 13))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            case .failed(let error):
                Text(error.reason)
                    .font(.system(size: 12))
                    .foregroundStyle(Metrics.flag)
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color(.toolbar), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("summary")
    }
}

/// A lens item's state above its emails: pill, where it lives, title, live review and build state, a timeline from the emails, and its actions.
private struct LensCard: View {
    @Environment(\.theme) private var theme
    let item: LensItem
    let model: AppModel?

    var body: some View {
        let item = model?.mail.current(self.item) ?? self.item
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                LensPill(item: item)
                Text(place(item))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.secondaryText))
                    .textSelection(.enabled)
                if item.live?.isDraft == true {
                    Text("Draft")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.color(.secondaryText))
                }
                Spacer(minLength: 0)
            }
            Text(item.lens == .builds || item.lens == .orders ? item.detailLine : item.provider == .asana ? item.heading : item.title)
                .font(.system(size: 15, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if item.lens == .tasks, !item.isDigest {
                HStack(spacing: 14) {
                    Label(item.assigneeLine ?? "Assignee not in the emails", systemImage: "person")
                    if let due = item.dueLine {
                        Label(due, systemImage: "calendar")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.color(.secondaryText))
            }
            if item.lens == .orders {
                OrderDetails(item: item)
            }
            if let live = item.live {
                LiveDetails(live: live, state: item.state, provider: item.provider)
            }
            if item.lens == .pullRequests, let notice = model?.mail.liveNotices[item.provider] {
                Label(notice, systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.color(.secondaryText))
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(item.timeline) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle()
                            .fill(entry.isUnread ? theme.color(.accent) : theme.color(.divider))
                            .frame(width: 6, height: 6)
                        Text(entry.text)
                            .font(.system(size: 12, weight: entry.isUnread ? .semibold : .regular))
                        Spacer(minLength: 8)
                        Text(entry.date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                            .font(.system(size: 11))
                            .foregroundStyle(theme.color(.secondaryText))
                    }
                }
            }
            HStack(spacing: 8) {
                if item.lens == .orders {
                    if let url = item.order?.trackingURL.flatMap(URL.init(string:)) {
                        BannerButton(title: "Track Package", systemImage: "shippingbox") { NSWorkspace.shared.open(url) }
                            .help(url.absoluteString)
                    }
                    if let url = item.order?.orderURL.flatMap(URL.init(string:)) {
                        BannerButton(title: "Open Order", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(url) }
                            .help(url.absoluteString)
                    }
                } else if let url = item.url {
                    BannerButton(title: "Open in \(item.provider.name)", systemImage: "arrow.up.right.square") {
                        NSWorkspace.shared.open(url)
                    }
                    .help(url.absoluteString)
                }
                BannerButton(title: "Archive All", systemImage: "archivebox") {
                    model?.archive(item)
                }
                .help("Archive all \(item.emailCount) emails about this \(item.noun)")
                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color(.searchField).opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.stateTitle) \(item.noun) \(item.heading)")
        .task(id: item.key) { if item.lens == .pullRequests { model?.mail.refreshLive(item) } }
    }

    /// "team/repo #12", "team/repo · main on Bitbucket", "HB-12 · example.atlassian.net", "Asana · Website".
    private func place(_ item: LensItem) -> String {
        switch item.lens {
        case .pullRequests: "\(item.repo) #\(item.number)"
        case .builds: "\(item.repo) · \(item.branch ?? "") on \(item.provider.name)"
        case .tasks: item.provider == .asana ? ["Asana", item.task?.project].compactMap { $0 }.joined(separator: " · ") : "\(item.issue ?? "") · \(item.repo)"
        case .orders: [item.heading, item.order?.numberLine].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// When an order arrives or arrived, and who carries it.
private struct OrderDetails: View {
    @Environment(\.theme) private var theme
    let item: LensItem

    var body: some View {
        let lines = [item.arrivalLine(now: .now), item.order?.carrier.map { "With \($0)" }].compactMap { $0 }
        if !lines.isEmpty {
            Label(lines.joined(separator: " · "), systemImage: item.state == .delivered ? "checkmark.circle" : "calendar")
                .font(.system(size: 12))
                .foregroundStyle(theme.color(.secondaryText))
        }
    }
}

/// A calendar invite in the message: when, where, who, whether it changed, what it clashes with, and a way into Calendar.
private struct InviteBar: View {
    @Environment(\.theme) private var theme
    let invite: Invite
    let clashes: [Invite]
    let message: CachedMessage
    let reader: ReaderStore
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: invite.isCancelled ? "calendar.badge.minus" : "calendar")
                    .foregroundStyle(theme.color(.secondaryText))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if let badge {
                            Text(badge)
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .foregroundStyle(.white)
                                .background(invite.isCancelled ? LensPill.colour(.declined) : theme.color(.accent), in: Capsule())
                        }
                        Text(invite.summary.isEmpty ? "Event" : invite.summary)
                            .font(.system(size: 12, weight: .semibold))
                            .strikethrough(invite.isCancelled)
                    }
                    Text(invite.when())
                        .textSelection(.enabled)
                    if let location = invite.location {
                        Text(location)
                            .foregroundStyle(theme.color(.secondaryText))
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    if let people {
                        Text(people)
                            .foregroundStyle(theme.color(.secondaryText))
                    }
                    ForEach(clashes, id: \.self) { clash in
                        Label("Clashes with \(clash.summary.isEmpty ? "another event" : clash.summary), \(clash.when())", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.orange)
                    }
                    if let problem {
                        Text(problem).foregroundStyle(Metrics.flag)
                    }
                }
                Spacer(minLength: 0)
                BannerButton(title: "Open in Calendar", systemImage: "calendar.badge.plus") { open() }
                    .help("Open the invite in Calendar to answer it")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color(.toolbar), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .combine)
    }

    private var badge: String? {
        if invite.isCancelled { return "Cancelled" }
        if invite.isReply { return "Reply" }
        if invite.isUpdate { return "Updated" }
        return nil
    }

    /// "Organised by Mia Torres · 4 people · Repeats weekly", or for a reply who answered.
    private var people: String? {
        if invite.isReply, let attendee = invite.attendees.first {
            let answer = switch attendee.status {
            case "ACCEPTED": "accepted"
            case "DECLINED": "declined"
            case "TENTATIVE": "said maybe"
            default: "replied"
            }
            return "\(attendee.displayName) \(answer)"
        }
        var parts: [String] = []
        if let organizer = invite.organizer { parts.append("Organised by \(organizer.displayName)") }
        if !invite.attendees.isEmpty { parts.append(invite.attendees.count == 1 ? "1 person invited" : "\(invite.attendees.count) people invited") }
        if let repeats = invite.repeats { parts.append(repeats == "YES" ? "Repeats" : "Repeats \(repeats.lowercased())") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func open() {
        problem = nil
        Task {
            do {
                NSWorkspace.shared.open(try await reader.inviteFile(for: message))
            } catch {
                problem = "Couldn't open the invite: \(error.localizedDescription)"
            }
        }
    }
}

/// What Bitbucket or GitHub last said: branches, reviewers with their verdicts, build, mergeability and who closed it.
private struct LiveDetails: View {
    @Environment(\.theme) private var theme
    let live: LivePullRequest
    let state: LensState
    let provider: LensProvider

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                Text("\(live.source) → \(live.destination)")
                    .font(.system(size: 11).monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .font(.system(size: 11))
            .foregroundStyle(theme.color(.secondaryText))
            HStack(spacing: 10) {
                if !live.reviewers.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(live.reviewers, id: \.name) { ReviewerBadge(reviewer: $0) }
                    }
                }
                if let build = live.build { buildLabel(build) }
                if state == .open, let mergeable = live.mergeable { mergeLabel(mergeable) }
                Spacer(minLength: 0)
            }
            if let closedBy = live.closedBy {
                Text("\(state == .merged ? "Merged" : "\(provider == .github ? "Closed" : "Declined")") by \(closedBy)")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.secondaryText))
            }
        }
    }

    private func buildLabel(_ build: LivePullRequest.Build) -> some View {
        let (title, image, colour): (String, String, Color) = switch build {
        case .passed: ("Build passed", "checkmark.circle.fill", LensPill.colour(.open))
        case .failed: ("Build failed", "xmark.circle.fill", LensPill.colour(.declined))
        case .running: ("Building", "clock", theme.color(.secondaryText))
        }
        return Label(title, systemImage: image)
            .font(.system(size: 11))
            .foregroundStyle(colour)
    }

    @ViewBuilder
    private func mergeLabel(_ mergeable: LivePullRequest.Mergeable) -> some View {
        switch mergeable {
        case .conflict: Label("Conflicts", systemImage: "exclamationmark.triangle.fill").foregroundStyle(LensPill.colour(.declined)).font(.system(size: 11))
        case .behind: Label("Behind \(live.destination)", systemImage: "arrow.down.circle").foregroundStyle(theme.color(.secondaryText)).font(.system(size: 11))
        case .blocked: Label("Blocked", systemImage: "lock").foregroundStyle(theme.color(.secondaryText)).font(.system(size: 11))
        case .clean: Label("Ready to merge", systemImage: "checkmark").foregroundStyle(LensPill.colour(.open)).font(.system(size: 11))
        }
    }
}

/// A reviewer's initials with a tick for approved or a mark for changes requested.
private struct ReviewerBadge: View {
    @Environment(\.theme) private var theme
    let reviewer: LivePullRequest.Reviewer

    var body: some View {
        Text(reviewer.initials)
            .font(.system(size: 9, weight: .semibold))
            .frame(width: 22, height: 22)
            .background(theme.color(.searchField), in: Circle())
            .overlay(Circle().stroke(reviewer.isMe ? theme.color(.accent) : theme.color(.divider), lineWidth: 1))
            .overlay(alignment: .bottomTrailing) {
                switch reviewer.verdict {
                case .approved: badge("checkmark", LensPill.colour(.open))
                case .changesRequested: badge("exclamationmark", Color.orange)
                case .none: EmptyView()
                }
            }
            .help(help)
            .accessibilityLabel(help)
    }

    private var help: String {
        switch reviewer.verdict {
        case .approved: "\(reviewer.name) approved"
        case .changesRequested: "\(reviewer.name) requested changes"
        case .none: reviewer.requested ? "\(reviewer.name) hasn't reviewed yet" : reviewer.name
        }
    }

    private func badge(_ image: String, _ colour: Color) -> some View {
        Image(systemName: image)
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 11, height: 11)
            .background(colour, in: Circle())
            .offset(x: 3, y: 3)
    }
}

/// The item's state as a small coloured capsule.
struct LensPill: View {
    let item: LensItem

    var body: some View {
        Text(item.stateTitle)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(.white)
            .background(Self.colour(item), in: Capsule())
    }

    static func colour(_ state: LensState) -> Color {
        switch state {
        case .open, .passing, .delivered: Color(red: 0.12, green: 0.53, blue: 0.24)
        case .merged, .done: Color(red: 0.51, green: 0.31, blue: 0.84)
        case .declined, .failing, .cancelled: Color(red: 0.75, green: 0.22, blue: 0.2)
        case .ordered: Color(red: 0.4, green: 0.44, blue: 0.5)
        case .shipped: Color(red: 0.0, green: 0.4, blue: 0.8)
        case .outForDelivery: Color(red: 0.85, green: 0.45, blue: 0.05)
        }
    }

    /// Open tasks are blue, as in Jira, rather than an open pull request's green; the digest row is grey.
    static func colour(_ item: LensItem) -> Color {
        if item.isDigest { return colour(.ordered) }
        return item.lens == .tasks && item.state == .open ? Color(red: 0.0, green: 0.4, blue: 0.8) : colour(item.state)
    }
}

/// A code or sign-in link found in the message, ready to copy.
private struct CodeBar: View {
    @Environment(\.theme) private var theme
    let banners: MessageBanners
    @State private var copied = false

    var body: some View {
        BannerBar {
            Image(systemName: banners.code == nil ? "link" : "key")
                .foregroundStyle(theme.color(.secondaryText))
            if let code = banners.code {
                Text("Code")
                    .foregroundStyle(theme.color(.secondaryText))
                Text(CodeDetector.display(code))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .textSelection(.enabled)
            } else {
                Text("Sign-in link")
                    .foregroundStyle(theme.color(.secondaryText))
            }
            Spacer(minLength: 0)
            BannerButton(title: copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                Pasteboard.copy(banners.code ?? banners.signInLink?.absoluteString ?? "")
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            .help(banners.code == nil ? "Copy the sign-in link" : "Copy the code")
            if banners.code == nil, let link = banners.signInLink {
                BannerButton(title: "Open", systemImage: "safari") { NSWorkspace.shared.open(link) }
                    .help(link.absoluteString)
            }
        }
    }
}

/// The rounded strip the draft, list and code bars share.
private struct BannerBar<Content: View>: View {
    @Environment(\.theme) private var theme
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) { content }
            .font(.system(size: 12))
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(theme.color(.toolbar), in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct BannerButton: View {
    @Environment(\.theme) private var theme
    let title: String
    let systemImage: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}

enum Pasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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
