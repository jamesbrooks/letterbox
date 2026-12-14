import AppKit
import LetterboxCore
import SwiftUI
import WebKit

struct ConversationView: View {
    @Environment(\.theme) private var theme
    let reader: ReaderStore
    @State private var bodyHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let shown = reader.shown {
                    MessageHeader(message: shown)
                        .padding(.bottom, 16)
                        .overlay(alignment: .bottom) { theme.color(.divider).frame(height: 1) }
                    if !reader.earlier.isEmpty {
                        FoldedMessages(messages: reader.earlier, reader: reader)
                            .padding(.top, 10)
                    }
                    if reader.body?.rendered.blockedRemoteContent == true {
                        RemoteImagesBar(reader: reader, sender: shown.fromAddress)
                            .padding(.top, 12)
                    }
                    messageBody
                        .padding(.top, 16)
                    if let attachments = reader.body?.attachments, !attachments.isEmpty {
                        AttachmentStrip(attachments: attachments, reader: reader)
                            .padding(.top, 14)
                    }
                    if !reader.later.isEmpty {
                        FoldedMessages(messages: reader.later, reader: reader)
                            .padding(.top, 10)
                    }
                }
            }
            .padding(EdgeInsets(top: 22, leading: 28, bottom: 22, trailing: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder private var messageBody: some View {
        if let body = reader.body {
            let styled = body.rendered.isStyled
            MessageWebView(html: body.rendered.html, height: $bodyHeight)
                .frame(height: max(bodyHeight, 20))
                .frame(maxWidth: styled ? 680 : .infinity)
                .background(styled ? theme.color(.emailBackground) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: styled ? 8 : 0))
                .frame(maxWidth: .infinity, alignment: styled ? .center : .leading)
        } else if let error = reader.error {
            VStack(alignment: .leading, spacing: 4) {
                Text("Couldn't load this message").fontWeight(.semibold)
                Text(error).foregroundStyle(theme.color(.secondaryText))
            }
        } else if reader.isLoading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        }
    }
}

private struct MessageHeader: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Avatar(name: message.from?.displayName ?? "?")
            VStack(alignment: .leading, spacing: 2) {
                Text(message.from?.displayName ?? "Unknown Sender")
                    .font(.system(size: 15, weight: .bold))
                    .textSelection(.enabled)
                Text(message.subject.isEmpty ? "(No Subject)" : message.subject)
                    .textSelection(.enabled)
                Text(recipients)
                    .foregroundStyle(theme.color(.secondaryText))
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Text(message.date.formatted(date: .abbreviated, time: .shortened))
                .font(.system(size: 12))
                .foregroundStyle(theme.color(.secondaryText))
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

private struct FoldedMessages: View {
    @Environment(\.theme) private var theme
    let messages: [CachedMessage]
    let reader: ReaderStore

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(messages) { message in
                    Button { reader.unfold(message) } label: {
                        HStack(spacing: 10) {
                            Avatar(name: message.from?.displayName ?? "?", size: 24)
                            Text(message.from?.displayName ?? "Unknown Sender")
                                .fontWeight(.semibold)
                                .lineLimit(1)
                                .layoutPriority(1)
                            Text(message.snippet)
                                .foregroundStyle(theme.color(.secondaryText))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(message.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.system(size: 11.5))
                                .foregroundStyle(theme.color(.secondaryText))
                        }
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .bottom) { theme.color(.divider).frame(height: 1) }
                }
            }
        }
        .frame(maxHeight: min(CGFloat(messages.count) * 39, 160))
    }
}

private struct RemoteImagesBar: View {
    @Environment(\.theme) private var theme
    let reader: ReaderStore
    let sender: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.badge.exclamationmark")
                .foregroundStyle(theme.color(.secondaryText))
            Text("Remote images are blocked.")
                .foregroundStyle(theme.color(.secondaryText))
            Spacer(minLength: 0)
            Button("Load Images") { reader.allowImages(.message) }
            if !sender.isEmpty {
                Button("Always Load from Sender") { reader.allowImages(.sender) }
                    .help("Always load images in mail from \(sender)")
            }
        }
        .controlSize(.small)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
    }
}

private struct AttachmentStrip: View {
    @Environment(\.theme) private var theme
    let attachments: [AttachmentInfo]
    let reader: ReaderStore

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.self) { attachment in
                    Button {
                        Task {
                            if let url = try? await reader.download(attachment) { NSWorkspace.shared.open(url) }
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
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
    }
}

/// The single reader web view: no JavaScript in pages, no persistent storage, links open in the browser, sized to its content.
struct MessageWebView: NSViewRepresentable {
    let html: String
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> ReaderWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = true
        let webView = ReaderWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        webView.onWidthChange = { [weak coordinator = context.coordinator, weak webView] in
            guard let webView else { return }
            coordinator?.measure(webView)
        }
        return webView
    }

    func updateNSView(_ webView: ReaderWebView, context: Context) {
        context.coordinator.height = $height
        guard context.coordinator.loadedHTML != html else { return }
        context.coordinator.loadedHTML = html
        webView.loadHTMLString(html, baseURL: nil)
    }

    static func dismantleNSView(_ webView: ReaderWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.onWidthChange = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedHTML: String?
        var height: Binding<CGFloat>

        init(height: Binding<CGFloat>) {
            self.height = height
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url {
                if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
                return .cancel
            }
            return action.navigationType == .other && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            measure(webView)
        }

        func measure(_ webView: WKWebView) {
            Task { @MainActor in
                let value = try? await webView.callAsyncJavaScript("return document.documentElement.scrollHeight", contentWorld: .defaultClient)
                guard let number = value as? NSNumber else { return }
                let measured = ceil(CGFloat(truncating: number))
                if abs(measured - height.wrappedValue) >= 1 { height.wrappedValue = measured }
            }
        }
    }
}

/// Passes vertical scrolling to the reader's scroll view, since the web view is as tall as its content.
final class ReaderWebView: WKWebView {
    var onWidthChange: (() -> Void)?
    private var lastWidth: CGFloat = 0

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
