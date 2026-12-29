import LetterboxCore
import PhotosUI
import SwiftUI
import UIKit
import WebKit

enum ComposeField: Hashable {
    case to, cc, bcc, subject

    var label: String {
        switch self {
        case .to: "To:"
        case .cc: "Cc:"
        case .bcc: "Bcc:"
        case .subject: "Subject:"
        }
    }
}

/// iOS Mail's compose sheet: recipients, From, subject, then Squire with a bar for formatting, photos, files and links.
struct ComposeView: View {
    @Environment(\.theme) private var theme
    let model: AppModel
    let session: ComposeSession
    @FocusState private var focus: ComposeField?
    @State private var typed: [ComposeField: String] = [:]
    @State private var expanded = false
    @State private var showsFormat = false
    @State private var showsFiles = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var showsLink = false
    @State private var linkURL = ""
    @State private var confirmCancel = false
    @State private var confirmNoSubject = false
    @State private var problem: String?

    private var store: ComposeStore { session.store }
    private var editorReady: Bool { session.squire.isReady && !session.squire.failed }

    var body: some View {
        @Bindable var session = session
        NavigationStack {
            VStack(spacing: 0) {
                header
                if !suggestions.isEmpty {
                    suggestionList
                } else if session.squire.failed {
                    fallbackEditor
                } else {
                    SquireView(editor: session.squire)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(theme.color(.reader))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if !store.draft.attachments.isEmpty { AttachmentList(store: store) }
                    bottomBar
                }
            }
            .navigationTitle(store.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
        }
        .interactiveDismissDisabled(store.hasContent)
        .onAppear { expanded = !store.draft.cc.isEmpty || !store.draft.bcc.isEmpty }
        .task {
            try? await Task.sleep(for: .milliseconds(450))
            if store.draft.to.isEmpty && focus == nil { focus = .to }
        }
        .onDisappear { model.composeClosed(session) }
        .onChange(of: focus) { old, _ in
            if let old, old != .subject { commit(old) }
        }
        .onChange(of: photos) { _, items in insertPhotos(items) }
        .sheet(isPresented: $showsFormat) {
            FormatSheet(editor: session.squire)
                .environment(\.theme, theme)
        }
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { store.addAttachments(await OutgoingAttachment.load(urls)) }
        }
        .alert("Add Link", isPresented: $showsLink) {
            TextField("https://", text: $linkURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
            Button("Add") {
                let url = linkURL.trimmingCharacters(in: .whitespaces)
                session.squire.run("link", url.isEmpty ? nil : (url.contains(":") ? url : "https://\(url)"))
                linkURL = ""
            }
            Button("Remove Link") { session.squire.run("link", nil) }
            Button("Cancel", role: .cancel) { linkURL = "" }
        }
        .alert("Send this message without a subject?", isPresented: $confirmNoSubject) {
            Button("Send Anyway") { send(allowingNoSubject: true) }
            Button("Cancel", role: .cancel) { focus = .subject }
        }
        .alert("This message can't be sent yet", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .passwordAlert($session.passwordPrompt) { password, prompt in
            do {
                try store.setPassword(password, server: prompt.server)
                send()
            } catch {
                problem = "Couldn't save the password in the Keychain: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Header

    private var header: some View {
        @Bindable var store = session.store
        return VStack(spacing: 0) {
            RecipientRow(field: .to, addresses: $store.draft.to, text: text(.to), focus: $focus, changed: store.edited)
            if expanded {
                RecipientRow(field: .cc, addresses: $store.draft.cc, text: text(.cc), focus: $focus, changed: store.edited)
                RecipientRow(field: .bcc, addresses: $store.draft.bcc, text: text(.bcc), focus: $focus, changed: store.edited)
                FieldRow(label: "From:") { fromMenu }
            } else {
                Button {
                    expanded = true
                    focus = .cc
                } label: {
                    FieldRow(label: "Cc/Bcc, From:") {
                        Text(store.draft.from.address)
                            .foregroundStyle(theme.color(.text))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("composeExpand")
            }
            FieldRow(label: "Subject:") {
                TextField("", text: $store.draft.subject)
                    .focused($focus, equals: .subject)
                    .submitLabel(.next)
                    .onChange(of: store.draft.subject) { _, _ in store.edited() }
                    .accessibilityIdentifier("composeSubject")
            }
        }
    }

    private var fromMenu: some View {
        Menu {
            ForEach(Array(store.fromChoices.enumerated()), id: \.offset) { _, choice in
                Button {
                    store.setFrom(choice)
                } label: {
                    Text(choice.from.formatted)
                    Text(store.accountName(choice.accountID))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(store.draft.from.address).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
        }
        .accessibilityIdentifier("composeFrom")
    }

    private func text(_ field: ComposeField) -> Binding<String> {
        Binding(get: { typed[field] ?? "" }, set: { typed[field] = $0 })
    }

    private func addresses(_ field: ComposeField) -> Binding<[EmailAddress]> {
        @Bindable var store = session.store
        return switch field {
        case .to: $store.draft.to
        case .cc: $store.draft.cc
        default: $store.draft.bcc
        }
    }

    /// Turns what was typed in a recipient field into tokens.
    private func commit(_ field: ComposeField) {
        guard field != .subject, let text = typed[field], !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let parsed = EmailAddress.parseList(text)
        typed[field] = ""
        guard !parsed.isEmpty else { return }
        addresses(field).wrappedValue += parsed
        store.edited()
    }

    // MARK: Suggestions

    private var suggestionField: ComposeField? {
        guard let focus, focus != .subject, !(typed[focus] ?? "").trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return focus
    }

    private var suggestions: [EmailAddress] {
        guard let field = suggestionField else { return [] }
        return Array(store.suggestions(for: (typed[field] ?? "").trimmingCharacters(in: .whitespaces)).prefix(30))
    }

    private var suggestionList: some View {
        List(suggestions, id: \.address) { address in
            Button {
                guard let field = suggestionField else { return }
                typed[field] = ""
                addresses(field).wrappedValue.append(address)
                store.edited()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(address.name ?? address.address).foregroundStyle(theme.color(.text))
                    if address.name != nil {
                        Text(address.address).font(.footnote).foregroundStyle(theme.color(.secondaryText))
                    }
                }
            }
            .listRowBackground(theme.color(.reader))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("composeSuggestions")
    }

    // MARK: Editor and bars

    private var fallbackEditor: some View {
        @Bindable var fallback = session.fallback
        return VStack(alignment: .leading, spacing: 6) {
            Text("The rich text editor couldn't load, so this is a plain editor. Any quoted message is added below your text when it's sent.")
                .font(.footnote)
                .foregroundStyle(theme.color(.secondaryText))
            TextEditor(text: $fallback.text)
                .scrollContentBackground(.hidden)
                .onChange(of: fallback.text) { _, _ in store.edited() }
        }
        .padding(16)
    }

    private var bottomBar: some View {
        HStack(spacing: 28) {
            Button("Format", systemImage: "textformat") { showsFormat = true }
                .disabled(!editorReady)
            PhotosPicker(selection: $photos, maxSelectionCount: 10, matching: .images) {
                Label("Photos", systemImage: "photo.on.rectangle")
            }
            .disabled(!editorReady)
            Button("Attach Files", systemImage: "paperclip") { showsFiles = true }
            Button("Link", systemImage: "link") { showsLink = true }
                .disabled(!editorReady)
            Spacer()
            if let status = store.status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(theme.color(.secondaryText))
                    .lineLimit(1)
            }
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(theme.color(.toolbar))
        .overlay(alignment: .top) { theme.color(.divider).frame(height: 1) }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", systemImage: "xmark") { cancel() }
                .accessibilityIdentifier("composeCancel")
                .confirmationDialog("Save this message as a draft?", isPresented: $confirmCancel, titleVisibility: .hidden) {
                    Button("Delete Draft", role: .destructive) { close { await store.discard() } }
                    Button("Save Draft") { close { await store.saveDraft() } }
                }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Send", systemImage: "arrow.up") { send() }
                .buttonStyle(.glassProminent)
                .disabled(store.isSending)
                .accessibilityIdentifier("composeSend")
        }
    }

    private func cancel() {
        if store.hasContent { confirmCancel = true } else { model.composing = nil }
    }

    private func close(_ work: @escaping @MainActor () async -> Void) {
        Task {
            await work()
            model.composing = nil
        }
    }

    private func send(allowingNoSubject: Bool = false) {
        guard !store.isSending else { return }
        for field in [ComposeField.to, .cc, .bcc] { commit(field) }
        Task {
            switch await store.send(allowingNoSubject: allowingNoSubject) {
            case .queued(let id):
                model.composing = nil
                model.mail.sendQueued(id)
            case .needsPassword(let server, let username):
                session.passwordPrompt = PasswordPrompt(server: server, username: username)
            case .needsSubject:
                confirmNoSubject = true
            case .invalid(let reason):
                problem = reason
            }
        }
    }

    /// Photos go into the message inline, as JPEG no larger than 2048 px on the long side.
    private func insertPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        photos = []
        Task {
            for item in items {
                guard let data = try? await item.loadTransferable(type: Data.self), let url = await Self.inlineImage(data) else { continue }
                session.squire.run("image", url)
            }
        }
    }

    @concurrent static func inlineImage(_ data: Data) async -> String? {
        guard let image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width * image.scale, image.size.height * image.scale)
        let scale = min(1, 2048 / max(longest, 1))
        let size = CGSize(width: (image.size.width * image.scale * scale).rounded(), height: (image.size.height * image.scale * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }
}

private struct FieldRow<Content: View>: View {
    @Environment(\.theme) private var theme
    let label: String
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .foregroundStyle(theme.color(.secondaryText))
                .fixedSize()
            content
        }
        .padding(.vertical, 11)
        .padding(.trailing, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { theme.color(.divider).frame(height: 1) }
        .padding(.leading, 16)
        .contentShape(Rectangle())
    }
}

/// Recipient tokens with a text field after them; comma, semicolon or return makes a token, and tapping one offers Remove.
private struct RecipientRow: View {
    @Environment(\.theme) private var theme
    let field: ComposeField
    @Binding var addresses: [EmailAddress]
    @Binding var text: String
    var focus: FocusState<ComposeField?>.Binding
    let changed: () -> Void

    var body: some View {
        FieldRow(label: field.label) {
            TokenFlow {
                ForEach(Array(addresses.enumerated()), id: \.offset) { index, address in
                    Menu {
                        Text(address.formatted)
                        Button("Remove", systemImage: "xmark", role: .destructive) {
                            addresses.remove(at: index)
                            changed()
                        }
                    } label: {
                        Text(address.displayName)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(theme.color(.searchField), in: Capsule())
                            .foregroundStyle(theme.color(.accent))
                    }
                }
                TextField("", text: $text)
                    .focused(focus, equals: field)
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .onSubmit { commit(keepFocus: true) }
                    .onChange(of: text) { _, value in
                        if value.contains(",") || value.contains(";") { commit(keepFocus: true) }
                    }
                    .accessibilityIdentifier("compose-\(field)")
            }
        }
        .onTapGesture { focus.wrappedValue = field }
    }

    private func commit(keepFocus: Bool) {
        let parsed = EmailAddress.parseList(text)
        text = ""
        if !parsed.isEmpty {
            addresses += parsed
            changed()
        }
        if keepFocus { focus.wrappedValue = field }
    }
}

/// Lays tokens out in wrapping lines; the last child, the text field, takes the rest of its line.
private struct TokenFlow: Layout {
    var spacing: CGFloat = 6
    var minimumFieldWidth: CGFloat = 90

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let frames = arrange(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let isField = index == subviews.count - 1
            var size = subview.sizeThatFits(isField ? ProposedViewSize(width: width, height: nil) : .unspecified)
            size.width = min(size.width, width)
            if isField {
                if width - x < minimumFieldWidth, x > 0 {
                    x = 0
                    y += lineHeight + spacing
                    lineHeight = 0
                }
                size.width = width - x
            } else if x + size.width > width, x > 0 {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}

private struct AttachmentList: View {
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
                        Button("Remove \(attachment.filename)", systemImage: "xmark.circle.fill") { store.removeAttachment(attachment.id) }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(theme.color(.secondaryText))
                    }
                    .font(.footnote)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(theme.color(.searchField), in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .background(theme.color(.reader))
    }
}

/// The Aa sheet, after iOS Mail's: styles, font, size, colour, lists, quote level and alignment.
private struct FormatSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let editor: SquireEditor

    var body: some View {
        let state = editor.state
        VStack(spacing: 14) {
            HStack {
                Text("Format").font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
            }
            HStack(spacing: 8) {
                tile("bold", "Bold", state.bold, "bold")
                tile("italic", "Italic", state.italic, "italic")
                tile("underline", "Underline", state.underline, "underline")
                tile("strikethrough", "Strikethrough", state.strike, "strike")
            }
            HStack(spacing: 8) {
                Menu {
                    ForEach(ComposeFormats.fonts, id: \.0) { name, value in Button(name) { editor.run("font", value) } }
                } label: {
                    Text(fontName(state.fontFamily))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 10))
                }
                ForEach(Array(ComposeFormats.sizes.enumerated()), id: \.offset) { index, size in
                    Button {
                        editor.run("size", size.1)
                    } label: {
                        Text("A")
                            .font(.system(size: [12, 15, 19, 23][index]))
                            .frame(width: 44, height: 44)
                            .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityLabel(size.0)
                }
            }
            HStack(spacing: 10) {
                ForEach(ComposeFormats.colours, id: \.0) { name, value in
                    Button {
                        editor.run("color", value)
                    } label: {
                        Circle()
                            .fill(value.isEmpty ? theme.color(.text) : Color(hex: value))
                            .frame(width: 30, height: 30)
                            .overlay(Circle().strokeBorder(theme.color(.divider)))
                    }
                    .accessibilityLabel(name)
                    .frame(maxWidth: .infinity)
                }
            }
            HStack(spacing: 8) {
                tile("list.bullet", "Bulleted List", state.unorderedList, "unorderedList")
                tile("list.number", "Numbered List", state.orderedList, "orderedList")
                tile("increase.indent", "Quote", state.quote, "quote")
                tile("decrease.indent", "Remove Quote Level", false, "unquote")
            }
            HStack(spacing: 8) {
                tile("text.alignleft", "Align Left", false, "align", "left")
                tile("text.aligncenter", "Centre", false, "align", "center")
                tile("text.alignright", "Align Right", false, "align", "right")
            }
        }
        .padding(20)
        .foregroundStyle(theme.color(.text))
        .presentationDetents([.height(390)])
        .presentationBackgroundInteraction(.enabled)
    }

    private func tile(_ image: String, _ label: String, _ active: Bool, _ command: String, _ argument: String? = nil) -> some View {
        Button {
            editor.run(command, argument)
        } label: {
            Image(systemName: image)
                .font(.title3)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(active ? theme.color(.accent).opacity(0.25) : theme.color(.searchField), in: RoundedRectangle(cornerRadius: 10))
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func fontName(_ family: String) -> String {
        let lowered = family.lowercased()
        return ComposeFormats.fonts.dropFirst().first { lowered.contains($0.0.lowercased()) }?.0 ?? "Default Font"
    }
}

private extension Color {
    init(hex: String) {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
}

struct SquireView: UIViewRepresentable {
    let editor: SquireEditor

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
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

    func updateUIView(_ uiView: UIView, context: Context) {}
}
