import AppKit
import LetterboxCore
import SwiftUI
import UniformTypeIdentifiers

/// One compose window: its store and editor, released together when it closes.
@MainActor
@Observable
final class ComposeSession {
    let store: ComposeStore
    let squire: SquireEditor
    let fallback: FallbackEditor
    var passwordPrompt: PasswordPrompt?
    @ObservationIgnored weak var window: NSWindow?

    init(store: ComposeStore, theme: Theme) {
        self.store = store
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

/// Opens compose windows like Mail's and asks about the draft when one closes.
@MainActor
final class ComposeWindows: NSObject, NSWindowDelegate {
    private var sessions: [ObjectIdentifier: ComposeSession] = [:]
    private var closing: Set<ObjectIdentifier> = []
    weak var model: AppModel?

    var count: Int { sessions.count }

    func session(for window: NSWindow?) -> ComposeSession? {
        window.flatMap { sessions[ObjectIdentifier($0)] }
    }

    static func isCompose(_ window: NSWindow?) -> Bool {
        window?.identifier?.rawValue.hasPrefix("compose") == true
    }

    func open(_ draft: ComposeDraft, services: MailServices, config: AppConfig, theme: Theme) {
        let store = ComposeStore(draft: draft, services: services, config: config)
        let session = ComposeSession(store: store, theme: theme)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 680), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("compose-\(store.id.uuidString)")
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.title = store.title
        window.minSize = NSSize(width: 520, height: 360)
        window.delegate = self
        window.contentView = NSHostingView(rootView: ComposeView(session: session, send: { [weak self, weak window] in self?.send(from: window) })
            .environment(\.theme, theme)
            .preferredColorScheme(theme.colorScheme))
        window.appearance = NSAppearance(named: theme.colorScheme == .dark ? .darkAqua : .aqua)
        if let main = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            let origin = NSPoint(x: main.frame.midX - 390 + CGFloat(sessions.count * 24), y: main.frame.midY - 340 - CGFloat(sessions.count * 24))
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
        session.window = window
        sessions[ObjectIdentifier(window)] = session
        window.makeKeyAndOrderFront(nil)
        Log.ui.info("Opened a compose window (\(draft.kind.rawValue, privacy: .public))")
    }

    /// Queues the message; the window closes and Undo Send appears in the main window.
    func send(from window: NSWindow?) {
        guard let window, let session = session(for: window), !session.store.isSending else { return }
        Task {
            switch await session.store.send() {
            case .queued(let id):
                closing.insert(ObjectIdentifier(window))
                window.close()
                model?.mail.sendQueued(id)
            case .needsPassword(let server, let username):
                session.passwordPrompt = PasswordPrompt(server: server, username: username)
            case .invalid(let reason):
                let alert = NSAlert()
                alert.messageText = "This message can't be sent yet"
                alert.informativeText = reason
                alert.beginSheetModal(for: window) { _ in }
            }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model?.isComposeKey = true
    }

    func windowDidResignKey(_ notification: Notification) {
        model?.isComposeKey = NSApp.keyWindow.map(Self.isCompose) ?? false
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        let key = ObjectIdentifier(window)
        guard let session = sessions[key], !closing.contains(key), session.store.hasContent else { return true }
        let alert = NSAlert()
        alert.messageText = "Do you want to save this message as a draft?"
        alert.informativeText = "If you don't save it, it's deleted from Drafts too."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don't Save")
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor in
                switch response {
                case .alertFirstButtonReturn: await session.store.saveDraft()
                case .alertThirdButtonReturn: await session.store.discard()
                default: return
                }
                self?.closing.insert(key)
                window.close()
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let key = ObjectIdentifier(window)
        sessions[key]?.squire.tearDown()
        window.contentView = nil
        window.delegate = nil
        sessions[key] = nil
        closing.remove(key)
        model?.isComposeKey = false
        Log.ui.info("Closed a compose window; \(self.sessions.count) open")
    }
}

struct PasswordPrompt: Identifiable, Equatable {
    var server: String
    var username: String
    var id: String { server }
}

extension Theme {
    /// A light page, like Mail's, when the draft carries the sender's own colours in a dark theme.
    func composerVariables(lightPage: Bool) -> [String: String] {
        guard lightPage, colorScheme == .dark else {
            return ["--text": self[.text].css, "--secondary": self[.secondaryText].css, "--accent": self[.accent].css, "--background": "transparent"]
        }
        let light = ReaderPalette.light
        return ["--text": light.text, "--secondary": light.secondaryText, "--accent": light.accent, "--background": self[.emailBackground].css, "color-scheme": "light"]
    }
}

// MARK: - View

struct ComposeView: View {
    @Environment(\.theme) private var theme
    let session: ComposeSession
    let send: () -> Void
    @State private var showsLinkPrompt = false
    @State private var linkURL = ""
    @State private var isDropTarget = false

    private var store: ComposeStore { session.store }

    var body: some View {
        @Bindable var store = session.store
        VStack(spacing: 0) {
            topBar
            header
            if session.squire.failed {
                fallbackEditor
            } else {
                FormattingBar(editor: session.squire, insertImage: insertImage, addLink: { showsLinkPrompt = true })
                Divider()
                SquireView(editor: session.squire)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !store.draft.attachments.isEmpty {
                AttachmentsBar(store: store)
            }
        }
        .background(theme.color(.reader))
        .foregroundStyle(theme.color(.text))
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            addFiles(from: providers)
            return true
        }
        .sheet(item: Binding(get: { session.passwordPrompt }, set: { session.passwordPrompt = $0 })) { prompt in
            PasswordSheet(prompt: prompt) { password in
                do {
                    try store.setPassword(password, server: prompt.server)
                    session.passwordPrompt = nil
                    send()
                } catch {
                    session.passwordPrompt = nil
                }
            }
        }
        .alert("Add Link", isPresented: $showsLinkPrompt) {
            TextField("https://", text: $linkURL)
            Button("Add") {
                let url = linkURL.trimmingCharacters(in: .whitespaces)
                session.squire.run("link", url.isEmpty ? nil : (url.contains(":") ? url : "https://\(url)"))
                linkURL = ""
            }
            Button("Remove Link") { session.squire.run("link", nil) }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: store.draft.subject) { _, _ in session.window?.title = store.title }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Spacer()
            if let status = store.status {
                Text(status).font(.system(size: 11)).foregroundStyle(theme.color(.secondaryText))
            }
            IconButton(systemImage: "paperclip", label: "Attach Files…") { attachFiles() }
            Button(action: send) {
                Label("Send", systemImage: "paperplane.fill")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 14))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.color(.accent))
            .help("Send (⇧⌘D)")
            .disabled(store.isSending)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }

    private var header: some View {
        @Bindable var store = session.store
        return VStack(spacing: 0) {
            FieldRow(label: "To:") {
                RecipientField(addresses: $store.draft.to, suggest: store.suggestions, onChange: store.edited, focusOnAppear: store.draft.to.isEmpty)
                    .frame(maxWidth: .infinity, minHeight: 22)
                Button(store.showsBcc ? "Hide Bcc" : "Bcc") { store.showsBcc.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.color(.secondaryText))
            }
            FieldRow(label: "Cc:") {
                RecipientField(addresses: $store.draft.cc, suggest: store.suggestions, onChange: store.edited)
                    .frame(maxWidth: .infinity, minHeight: 22)
            }
            if store.showsBcc {
                FieldRow(label: "Bcc:") {
                    RecipientField(addresses: $store.draft.bcc, suggest: store.suggestions, onChange: store.edited)
                        .frame(maxWidth: .infinity, minHeight: 22)
                }
            }
            FieldRow(label: "Subject:") {
                TextField("", text: $store.draft.subject)
                    .textFieldStyle(.plain)
                    .onChange(of: store.draft.subject) { _, _ in store.edited() }
            }
            FieldRow(label: "From:") {
                Menu {
                    ForEach(Array(store.fromChoices.enumerated()), id: \.offset) { _, choice in
                        Button("\(choice.from.formatted)  –  \(accountName(choice.accountID))") { store.setFrom(choice) }
                    }
                } label: {
                    Text(store.draft.from.formatted)
                }
                .menuStyle(.borderlessButton)
                .accessibilityIdentifier("composeFrom")
                .fixedSize()
                Spacer()
            }
        }
    }

    private func accountName(_ id: String) -> String {
        session.store.accountName(id)
    }

    private var fallbackEditor: some View {
        @Bindable var fallback = session.fallback
        return VStack(alignment: .leading, spacing: 6) {
            Text("The rich text editor couldn't load, so this is a plain editor. Any quoted message is added below your text when it's sent.")
                .font(.system(size: 11))
                .foregroundStyle(theme.color(.secondaryText))
            TextEditor(text: $fallback.text)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .onChange(of: fallback.text) { _, _ in session.store.edited() }
        }
        .padding(16)
    }

    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard let window = session.window else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in session.store.addAttachments(await Self.load(urls)) }
        }
    }

    private func insertImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard let window = session.window else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let image = await Self.load([url]).first else { return }
                session.squire.run("image", "data:\(image.mimeType);base64,\(image.data.base64EncodedString())")
            }
        }
    }

    private func addFiles(from providers: [NSItemProvider]) {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { @Sendable url, _ in
                guard let url else { return }
                Task { @MainActor in session.store.addAttachments(await Self.load([url])) }
            }
        }
    }

    @concurrent static func load(_ urls: [URL]) async -> [OutgoingAttachment] {
        urls.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return OutgoingAttachment(filename: url.lastPathComponent, mimeType: type, data: data)
        }
    }
}

private struct FieldRow<Content: View>: View {
    @Environment(\.theme) private var theme
    let label: String
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(label)
                .foregroundStyle(theme.color(.secondaryText))
                .fixedSize()
            content
        }
        .padding(.trailing, 16)
        .frame(minHeight: 38)
        .overlay(alignment: .bottom) { theme.color(.divider).frame(height: 1) }
        .padding(.leading, 20)
    }
}

private struct FormattingBar: View {
    @Environment(\.theme) private var theme
    let editor: SquireEditor
    let insertImage: () -> Void
    let addLink: () -> Void

    static let fonts = [("System", ""), ("Helvetica", "Helvetica, Arial, sans-serif"), ("Georgia", "Georgia, serif"), ("Times", "'Times New Roman', Times, serif"), ("Menlo", "Menlo, Monaco, monospace")]
    static let sizes = [("Small", "12px"), ("Normal", ""), ("Large", "18px"), ("Huge", "24px")]
    static let colours = [("Default", ""), ("Red", "#d0312d"), ("Orange", "#e67e22"), ("Green", "#2e8b57"), ("Blue", "#1f6fd1"), ("Purple", "#8e44ad"), ("Grey", "#7f8c8d")]

    var body: some View {
        let state = editor.state
        HStack(spacing: 2) {
            Menu {
                ForEach(Self.fonts, id: \.0) { name, value in Button(name) { editor.run("font", value) } }
            } label: { Image(systemName: "textformat") }
                .menuStyle(.borderlessButton).fixedSize().help("Font")
            Menu {
                ForEach(Self.sizes, id: \.0) { name, value in Button(name) { editor.run("size", value) } }
            } label: { Image(systemName: "textformat.size") }
                .menuStyle(.borderlessButton).fixedSize().help("Size")
            Menu {
                ForEach(Self.colours, id: \.0) { name, value in Button(name) { editor.run("color", value) } }
            } label: { Image(systemName: "paintpalette") }
                .menuStyle(.borderlessButton).fixedSize().help("Colour")
            separator
            toggle("bold", "Bold (⌘B)", state.bold, "bold")
            toggle("italic", "Italic (⌘I)", state.italic, "italic")
            toggle("underline", "Underline (⌘U)", state.underline, "underline")
            toggle("strikethrough", "Strikethrough", state.strike, "strike")
            separator
            toggle("list.bullet", "Bulleted List", state.unorderedList, "unorderedList")
            toggle("list.number", "Numbered List", state.orderedList, "orderedList")
            toggle("text.quote", "Quote", state.quote, "quote")
            FormatButton(systemImage: "decrease.indent", label: "Remove Quote Level", active: false) { editor.run("unquote", nil) }
            separator
            FormatButton(systemImage: "text.alignleft", label: "Align Left", active: false) { editor.run("align", "left") }
            FormatButton(systemImage: "text.aligncenter", label: "Centre", active: false) { editor.run("align", "center") }
            FormatButton(systemImage: "text.alignright", label: "Align Right", active: false) { editor.run("align", "right") }
            separator
            FormatButton(systemImage: "link", label: "Link…", active: state.link, action: addLink)
            FormatButton(systemImage: "photo", label: "Insert Image…", active: false, action: insertImage)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
        .foregroundStyle(theme.color(.secondaryText))
        .disabled(!editor.isReady)
    }

    private var separator: some View {
        theme.color(.divider).frame(width: 1, height: 16).padding(.horizontal, 6)
    }

    private func toggle(_ image: String, _ label: String, _ active: Bool, _ command: String) -> some View {
        FormatButton(systemImage: image, label: label, active: active) { editor.run(command, nil) }
    }
}

private struct FormatButton: View {
    @Environment(\.theme) private var theme
    let systemImage: String
    let label: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13))
                .frame(width: 26, height: 24)
                .background(active ? theme.color(.searchField) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? theme.color(.text) : theme.color(.secondaryText))
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct AttachmentsBar: View {
    @Environment(\.theme) private var theme
    let store: ComposeStore

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(store.draft.attachments) { attachment in
                    HStack(spacing: 6) {
                        Image(systemName: "doc")
                        Text(attachment.filename).lineLimit(1)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file))
                            .foregroundStyle(theme.color(.secondaryText))
                        Button { store.removeAttachment(attachment.id) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .help("Remove \(attachment.filename)")
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .overlay(alignment: .top) { theme.color(.divider).frame(height: 1) }
    }
}

struct PasswordSheet: View {
    let prompt: PasswordPrompt
    let save: (String) -> Void
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Password for \(prompt.username)").font(.headline)
            Text("Letterbox sends this address's mail through \(prompt.server). The password is kept in your Keychain.")
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Password", text: $password)
                .onSubmit { if !password.isEmpty { save(password) } }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save and Send") { save(password) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
