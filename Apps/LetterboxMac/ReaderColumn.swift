import AppKit
import LetterboxCore
import SwiftUI

struct ReaderColumn: View {
    @Environment(\.theme) private var theme
    @Environment(ConfigStore.self) private var configStore
    @FocusState private var searchFocused: Bool
    @State private var actionsWidth: CGFloat = 0
    /// In a narrow reader, search was opened from its button and covers the actions until it ends.
    @State private var searchOpen = false
    let model: AppModel?
    /// The width the window gives the reader, which its content mustn't push past.
    let width: CGFloat

    private var reader: ReaderStore? { model?.reader }
    private var mail: MailStore? { model?.mail }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(background: theme.color(.toolbar), leading: 10, trailing: 10) {
                if let find = model?.find, find.isOpen {
                    FindBar(find: find)
                } else {
                    toolbar
                }
            }
            .onChange(of: model?.searchRequests) { _, _ in openSearch() }

            if let error = configStore.error {
                ConfigErrorBanner(error: error, folder: configStore.folder.root)
                    .padding(EdgeInsets(top: 16, leading: 28, bottom: 0, trailing: 28))
            }
            Group {
                if let reader, let conversation = reader.conversation {
                    ConversationView(reader: reader, model: model)
                        .id(conversation.id)
                } else {
                    EmptyState(title: "No Message Selected", detail: "")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: reader?.conversation?.id) { _, _ in model?.find.close() }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let mail, mail.listSelection.count > 1 {
                    SelectionBar(count: mail.listSelection.count, archiveShortcut: shortcut(.archive)) { model?.archive() }
                }
            }
        }
        .background(theme.color(.reader))
    }

    @ViewBuilder private var toolbar: some View {
            if !actionsHidden { actions }
            Spacer(minLength: 12)
            if searchCollapsed {
                IconButton(systemImage: "magnifyingglass", label: "Search (\(shortcut(.search)))", action: openSearch)
                    .foregroundStyle(theme.color(.secondaryText))
                    .disabled(mail?.isConfigured != true)
            } else {
                searchField
            }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            IconButton(systemImage: "square.and.pencil", label: "New Message (\(shortcut(.newMessage)))") { model?.compose(.new) }
                .disabled(mail?.isConfigured != true)
            Color.clear.frame(width: 10)
            Group {
                IconButton(systemImage: "arrowshape.turn.up.left", label: "Reply (\(shortcut(.reply)))") { model?.compose(.reply) }
                IconButton(systemImage: "arrowshape.turn.up.left.2", label: "Reply All (\(shortcut(.replyAll)))") { model?.compose(.replyAll) }
                IconButton(systemImage: "arrowshape.turn.up.right", label: "Forward (\(shortcut(.forward)))") { model?.compose(.forward) }
            }
            .disabled(model?.replyTarget == nil)
            Color.clear.frame(width: 10)
            Group {
                IconButton(systemImage: "archivebox", label: "Archive (\(shortcut(.archive)))") { model?.archive() }
                IconButton(systemImage: "trash", label: "Delete (\(shortcut(.delete)))") { model?.delete() }
                IconButton(systemImage: flagged ? "flag.fill" : "flag", label: "\(flagged ? "Unflag" : "Flag") (\(shortcut(.flag)))") { model?.toggleFlag() }
                    .foregroundStyle(Metrics.flag)
            }
            .disabled(mail?.listSelection.isEmpty != false)
        }
        .foregroundStyle(theme.color(.secondaryText))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { actionsWidth = $0 }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.color(.secondaryText))
            TextField("Search mail", text: Binding(get: { mail?.searchText ?? "" }, set: { mail?.searchText = $0 }))
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .focused($searchFocused)
                .accessibilityIdentifier("searchField")
                .disabled(mail?.isConfigured != true)
                .onChange(of: searchFocused) { _, focused in
                    model?.isSearchFocused = focused
                    if !focused, mail?.searchText.isEmpty != false { searchOpen = false }
                }
                .onExitCommand { endSearch() }
            if mail?.searchText.isEmpty == false {
                Button(action: endSearch) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(theme.color(.secondaryText))
                }
                .buttonStyle(.plain)
                .help("Clear Search")
            }
        }
        .padding(.horizontal, 12)
        .frame(minWidth: Metrics.minSearchWidth, maxWidth: actionsHidden ? .infinity : 400)
        .frame(height: 32)
        .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 8))
    }
}

extension ReaderColumn {
    /// Too narrow for the actions and a usable search field side by side, so search becomes a button as in Mail.
    private var compactSearch: Bool { width < actionsWidth + 12 + Metrics.minSearchWidth + 20 }
    private var searchCollapsed: Bool { compactSearch && !searchOpen }
    private var actionsHidden: Bool { compactSearch && searchOpen }

    private func openSearch() {
        searchOpen = true
        Task { @MainActor in searchFocused = true }
    }

    private func endSearch() {
        searchOpen = false
        mail?.endSearch()
        model?.focusList(selectingFirst: false)
    }

    private var flagged: Bool { mail?.selectionIsFlagged == true }

    private func shortcut(_ action: ShortcutAction) -> String {
        (model?.shortcuts ?? Shortcuts())[action].description
    }
}

struct DraftBar: View {
    @Environment(\.theme) private var theme
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("This message is a draft.")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.color(.secondaryText))
            Spacer(minLength: 0)
            Button(action: edit) {
                Label("Edit", systemImage: "square.and.pencil")
                    .font(.system(size: 12))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Open this draft in a compose window")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(theme.color(.toolbar), in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct SelectionBar: View {
    @Environment(\.theme) private var theme
    let count: Int
    let archiveShortcut: String
    let archive: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("\(count) messages selected")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.color(.secondaryText))
            Spacer(minLength: 0)
            Button(action: archive) {
                Label("Archive", systemImage: "archivebox")
                    .font(.system(size: 12))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Archive \(count) messages (\(archiveShortcut))")
        }
        .padding(.horizontal, 28)
        .frame(height: 36)
        .background(theme.color(.toolbar), ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { theme.color(.divider).frame(height: 1) }
    }
}

struct ConfigErrorBanner: View {
    @Environment(\.theme) private var theme
    let error: ConfigError
    let folder: URL

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Metrics.flag)
            VStack(alignment: .leading, spacing: 3) {
                Text("There's a problem in \(error.file)\(error.line.map { ", line \($0)" } ?? "")")
                    .fontWeight(.semibold)
                Text(error.problem)
                    .textSelection(.enabled)
                Text("Letterbox is using the last settings that worked.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.secondaryText))
            }
            Spacer(minLength: 0)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([folder.appending(path: error.file)])
            }
        }
        .padding(12)
        .background(Metrics.flag.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Metrics.flag.opacity(0.45)))
        .accessibilityElement(children: .combine)
    }
}

/// Mail's find bar: the field with its match count, previous and next, and Done.
struct FindBar: View {
    @Environment(\.theme) private var theme
    @Bindable var find: ReaderFind
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(theme.color(.secondaryText))
                TextField("Find", text: $find.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($focused)
                    .accessibilityIdentifier("findField")
                    .onExitCommand { find.close() }
                if !find.query.isEmpty {
                    Text(find.matches.isEmpty ? "Not found" : "\(find.matches.count)")
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(theme.color(.secondaryText))
                    Button { find.query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(theme.color(.secondaryText))
                    }
                    .buttonStyle(.plain)
                    .help("Clear")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(theme.color(.searchField), in: RoundedRectangle(cornerRadius: 8))
            ControlGroup {
                Button { find.previous() } label: { Image(systemName: "chevron.left") }
                    .help("Previous Match (⇧⌘G)")
                Button { find.next() } label: { Image(systemName: "chevron.right") }
                    .help("Next Match (⌘G)")
            }
            .fixedSize()
            .disabled(find.matches.isEmpty)
            Button("Done") { find.close() }
        }
        .controlSize(.regular)
        .onAppear { focused = true }
        .onChange(of: find.focusRequests) { _, _ in focused = true }
        .onChange(of: focused) { _, value in find.isFieldFocused = value }
        .onDisappear { find.isFieldFocused = false }
    }
}
