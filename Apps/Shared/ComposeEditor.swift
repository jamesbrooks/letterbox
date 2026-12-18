import LetterboxCore
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// One message being written: its store and editor, released together when it closes.
@MainActor
@Observable
final class ComposeSession: Identifiable {
    let store: ComposeStore
    let squire: SquireEditor
    let fallback: FallbackEditor
    var passwordPrompt: PasswordPrompt?
    #if os(macOS)
    @ObservationIgnored weak var window: NSWindow?
    #endif

    nonisolated let id: UUID

    init(store: ComposeStore, theme: Theme) {
        self.store = store
        id = store.id
        squire = SquireEditor(initialHTML: store.initialHTML, theme: theme.composerVariables(lightPage: ComposeHTML.setsOwnColours(store.initialHTML)), focusOnLoad: !store.draft.to.isEmpty)
        fallback = FallbackEditor(initialHTML: store.initialHTML)
        squire.onChange = { [weak store] in store?.edited() }
        squire.onAttachment = { [weak store] in store?.addAttachments([$0]) }
        store.currentHTML = { [weak self] in
            guard let self else { return "" }
            return await self.editor.html()
        }
    }

    var editor: any ComposeEditor { squire.failed ? fallback : squire }
}

/// What the compose window needs from an editor, whichever one is in use.
@MainActor
protocol ComposeEditor: AnyObject {
    func html() async -> String
    func run(_ command: String, _ argument: String?)
}

struct FormatState: Equatable {
    var bold = false, italic = false, underline = false, strike = false
    var unorderedList = false, orderedList = false, quote = false, link = false
    var fontFamily = "", fontSize = "", color = ""
}

/// Squire in a WKWebView. Its scripts run in their own content world, so the page's no-script CSP and any pasted HTML can't touch them.
@MainActor
@Observable
final class SquireEditor: NSObject, ComposeEditor, WKNavigationDelegate, WKScriptMessageHandler {
    private(set) var state = FormatState()
    private(set) var isReady = false
    private(set) var failed = false

    @ObservationIgnored private(set) var webView: WKWebView?
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onAttachment: ((OutgoingAttachment) -> Void)?
    @ObservationIgnored private let initialHTML: String
    @ObservationIgnored private let theme: [String: String]
    @ObservationIgnored private var lastHTML: String
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    private let world = WKContentWorld.defaultClient

    @ObservationIgnored private let focusOnLoad: Bool

    init(initialHTML: String, theme: [String: String], focusOnLoad: Bool) {
        self.initialHTML = initialHTML
        self.focusOnLoad = focusOnLoad
        self.theme = theme
        lastHTML = initialHTML
        super.init()
        guard let folder = Bundle.main.url(forResource: "Composer", withExtension: nil),
              let squire = try? String(contentsOf: folder.appending(path: "squire.js"), encoding: .utf8),
              let bridge = try? String(contentsOf: folder.appending(path: "composer.js"), encoding: .utf8) else {
            Log.ui.error("The composer bundle is missing; using the plain editor")
            failed = true
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let content = configuration.userContentController
        content.addUserScript(WKUserScript(source: squire, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        content.addUserScript(WKUserScript(source: bridge, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        content.add(WeakMessageHandler(self), contentWorld: world, name: "composer")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsMagnification = false
        #else
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.keyboardDismissMode = .interactive
        #endif
        webView.navigationDelegate = self
        self.webView = webView
        webView.loadFileURL(folder.appending(path: "composer.html"), allowingReadAccessTo: folder)
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, !self.isReady else { return }
            Log.ui.error("Squire didn't start within 5 s; using the plain editor")
            self.fail()
        }
    }

    /// Frees the web view when the window closes.
    func tearDown() {
        watchdog?.cancel()
        guard let webView else { return }
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.configuration.userContentController.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        self.webView = nil
    }

    private func fail() {
        failed = true
        tearDown()
    }

    func html() async -> String {
        guard isReady, let webView else { return lastHTML }
        if let html = try? await webView.callAsyncJavaScript("return letterbox.getHTML()", contentWorld: world) as? String {
            lastHTML = html
        }
        return lastHTML
    }

    func run(_ command: String, _ argument: String? = nil) {
        guard isReady, let webView else { return }
        webView.callAsyncJavaScript("letterbox.run(command, argument)", arguments: ["command": command, "argument": argument ?? NSNull()], in: nil, in: world) { _ in }
    }

    func focus() {
        guard isReady, let webView else { return }
        takeFocus(webView)
        webView.callAsyncJavaScript("letterbox.focus()", in: nil, in: world) { _ in }
    }

    private func takeFocus(_ webView: WKWebView) {
        #if os(macOS)
        webView.window?.makeFirstResponder(webView)
        #else
        webView.becomeFirstResponder()
        #endif
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            isReady = true
            watchdog?.cancel()
            if focusOnLoad, let webView { takeFocus(webView) }
            webView?.callAsyncJavaScript("letterbox.theme(theme); letterbox.setHTML(html, focus)", arguments: ["theme": theme, "html": initialHTML, "focus": focusOnLoad], in: nil, in: world) { result in
                if case .failure(let error) = result { Log.ui.error("Couldn't load the draft into Squire: \(error.localizedDescription, privacy: .public)") }
            }
        case "change":
            onChange?()
        case "state":
            var next = FormatState()
            next.bold = body["bold"] as? Bool ?? false
            next.italic = body["italic"] as? Bool ?? false
            next.underline = body["underline"] as? Bool ?? false
            next.strike = body["strike"] as? Bool ?? false
            next.unorderedList = body["unorderedList"] as? Bool ?? false
            next.orderedList = body["orderedList"] as? Bool ?? false
            next.quote = body["quote"] as? Bool ?? false
            next.link = body["link"] as? Bool ?? false
            next.fontFamily = body["fontFamily"] as? String ?? ""
            next.fontSize = body["fontSize"] as? String ?? ""
            next.color = body["color"] as? String ?? ""
            if next != state { state = next }
        case "attachment":
            guard let name = body["name"] as? String, let mime = body["mimeType"] as? String, let url = body["data"] as? String,
                  let comma = url.firstIndex(of: ","), let data = Data(base64Encoded: String(url[url.index(after: comma)...])) else { return }
            onAttachment?(OutgoingAttachment(filename: name, mimeType: mime, data: data))
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if navigationAction.navigationType == .other, navigationAction.request.url?.lastPathComponent == "composer.html" { return .allow }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        Log.ui.error("Composer page failed: \(error.localizedDescription, privacy: .public)")
        fail()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        Log.ui.error("Composer page failed to load: \(error.localizedDescription, privacy: .public)")
        fail()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Log.ui.error("The composer's web content process ended; using the plain editor")
        fail()
    }
}

/// Keeps WebKit from holding the editor alive through its message handler.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// The fallback when Squire can't load: native rich text for the new part, with any quoted original kept as it was.
@MainActor
@Observable
final class FallbackEditor: ComposeEditor {
    var text = AttributedString()
    @ObservationIgnored let quoted: String

    init(initialHTML: String) {
        quoted = initialHTML
    }

    func html() async -> String {
        let attributed = NSAttributedString(text)
        guard attributed.length > 0, let data = try? attributed.data(from: NSRange(location: 0, length: attributed.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.html]),
              let document = String(data: data, encoding: .utf8) else { return quoted }
        let body = document.range(of: "<body>").flatMap { start in document.range(of: "</body>").map { String(document[start.upperBound ..< $0.lowerBound]) } } ?? document
        return body + quoted
    }

    func run(_ command: String, _ argument: String?) {}
}

/// An SMTP server that needs its password before a message can go.
struct PasswordPrompt: Identifiable, Equatable {
    var server: String
    var username: String
    var id: String { server }
}

/// The formatting choices offered on both platforms, kept to a few so sent mail stays simple.
enum ComposeFormats {
    static let fonts = [("System", ""), ("Helvetica", "Helvetica, Arial, sans-serif"), ("Georgia", "Georgia, serif"), ("Times", "'Times New Roman', Times, serif"), ("Menlo", "Menlo, Monaco, monospace")]
    static let sizes = [("Small", "12px"), ("Normal", ""), ("Large", "18px"), ("Huge", "24px")]
    static let colours = [("Default", ""), ("Red", "#d0312d"), ("Orange", "#e67e22"), ("Green", "#2e8b57"), ("Blue", "#1f6fd1"), ("Purple", "#8e44ad"), ("Grey", "#7f8c8d")]
}

extension Theme {
    /// A light page, like Mail's, when the draft carries the sender's own colours in a dark theme.
    func composerVariables(lightPage: Bool) -> [String: String] {
        #if os(iOS)
        let size = ["--font-size": "17px"]
        #else
        let size: [String: String] = [:]
        #endif
        guard lightPage, colorScheme == .dark else {
            return size.merging(["--text": self[.text].css, "--secondary": self[.secondaryText].css, "--accent": self[.accent].css, "--background": "transparent"]) { $1 }
        }
        let light = ReaderPalette.light
        return size.merging(["--text": light.text, "--secondary": light.secondaryText, "--accent": light.accent, "--background": self[.emailBackground].css, "color-scheme": "light"]) { $1 }
    }
}

extension OutgoingAttachment {
    /// Reads picked files into attachments, typed by extension.
    @concurrent static func load(_ urls: [URL]) async -> [OutgoingAttachment] {
        urls.compactMap { url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return nil }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return OutgoingAttachment(filename: url.lastPathComponent, mimeType: type, data: data)
        }
    }
}
