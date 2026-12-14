import AppKit
import LetterboxCore
import SwiftUI
import WebKit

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
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        webView.allowsMagnification = false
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
        webView.window?.makeFirstResponder(webView)
        webView.callAsyncJavaScript("letterbox.focus()", in: nil, in: world) { _ in }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            isReady = true
            watchdog?.cancel()
            if focusOnLoad, let webView { webView.window?.makeFirstResponder(webView) }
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

struct SquireView: NSViewRepresentable {
    let editor: SquireEditor

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        if let webView = editor.webView {
            webView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(webView)
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                webView.topAnchor.constraint(equalTo: container.topAnchor),
                webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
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
