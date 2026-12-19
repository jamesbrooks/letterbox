import LetterboxCore
import SwiftUI

/// One mailbox's conversations in day groups, with Mail's rows, swipe to archive and Edit mode.
struct MessageListView: View {
    @Environment(\.theme) private var theme
    let app: AppState
    let model: AppModel
    let selection: MailboxSelection
    @State private var editMode = EditMode.inactive
    @State private var selected: Set<String> = []
    @State private var leaving: Set<String> = []
    @State private var confirmDelete = false

    private var mail: MailStore { model.mail }
    private var isEditing: Bool { editMode.isEditing }

    var body: some View {
        List(selection: isEditing ? $selected : .constant([])) {
            ForEach(mail.sections) { section in
                Section {
                    ForEach(section.rows, id: \.viewID) { row in
                        NavigationLink(value: Route.conversation(row.conversation)) {
                            MessageRow(row: row, highlights: highlights)
                        }
                        .tag(row.id)
                        .accessibilityIdentifier("row-\(row.id)")
                        .listRowBackground(theme.color(.list).overlay(isEditing && selected.contains(row.id) ? Color(.systemFill) : .clear))
                        .listRowSeparatorTint(theme.color(.divider))
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button {
                                leaving = [row.id]
                                model.run(.archive, on: [row.id])
                            } label: {
                                Label("Archive", systemImage: "archivebox")
                            }
                            .tint(.purple)
                        }
                    }
                } header: {
                    Text(section.group.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.color(.groupLabel))
                }
            }
            if mail.canLoadMore, mail.selection == selection {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(theme.color(.list))
                    .listRowSeparator(.hidden)
                    .onAppear { mail.loadMore() }
                    .id(mail.listCount)
            }
            if mail.isSearching, mail.selection == selection, searchHasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(theme.color(.list))
                    .listRowSeparator(.hidden)
                    .onAppear { mail.reachedEndOfList() }
                    .id("search-\(mail.listCount)-\(mail.gmailSearch == .searching)")
            }
        }
        .listStyle(.plain)
        .animation(leaving.isEmpty ? nil : .default, value: mail.rowIDs)
        .scrollContentBackground(.hidden)
        .background(theme.color(.list))
        .accessibilityIdentifier("messageList")
        .environment(\.editMode, $editMode)
        .refreshable { await mail.syncAllAndWait() }
        .overlay { emptyState }
        .searchable(text: Binding(get: { mail.searchText }, set: { mail.searchText = $0 }), prompt: "Search")
        .searchScopes(Binding(get: { mail.searchAllMailboxes }, set: { setSearchAllMailboxes($0) }), activation: .onSearchPresentation) {
            Text("All Mailboxes").tag(true)
            Text(mail.mailboxTitle).tag(false)
        }
        .navigationTitle(title)
        .navigationSubtitle(isEditing ? "" : countLine)
        .toolbarTitleDisplayMode(.inlineLarge)
        .navigationBarBackButtonHidden(isEditing)
        .toolbar { toolbar }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                ListProgressBar(progress: mail.selection == selection ? mail.listProgress : nil, accent: theme.color(.accent))
                Banners(app: app, mail: mail)
            }
        }
        .onChange(of: mail.rowIDs) { _, rows in
            if !selected.isEmpty { selected.formIntersection(rows) }
            if !leaving.isEmpty, !rows.contains(where: leaving.contains) { leaving = [] }
        }
        .onAppear {
            if mail.selection != selection { mail.selection = selection }
            mail.listSelection.clear()
            model.reader.show(nil)
        }
        .onDisappear {
            endEditing()
            leaving = []
        }
    }

    private var title: String {
        guard mail.selection == selection else { return "" }
        guard isEditing else { return mail.mailboxTitle }
        return selected.isEmpty ? "Select Messages" : "\(selected.count) Selected"
    }

    /// The selection in list order, which the core's actions expect.
    private var selectedIDs: [String] {
        mail.rowIDs.filter(selected.contains)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(isEditing ? "Done" : "Edit") {
                withAnimation { isEditing ? endEditing() : (editMode = .active) }
            }
            .fontWeight(isEditing ? .semibold : .regular)
            .disabled(!isEditing && mail.rowIDs.isEmpty)
            .accessibilityIdentifier("editButton")
        }
        if !isEditing {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                ComposeButton(model: model)
            }
        }
        if isEditing {
            ToolbarItem(placement: .topBarLeading) {
                if selected.count == mail.rowIDs.count && !selected.isEmpty {
                    Button("Deselect All") { selected = [] }
                } else {
                    Button("Select All") { selected = Set(mail.rowIDs) }
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Delete", systemImage: "trash") { confirmDelete = true }
                    .disabled(selected.isEmpty)
                    .accessibilityIdentifier("bulkDelete")
                    .confirmationDialog(deleteTitle, isPresented: $confirmDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { act(.delete) }
                    } message: {
                        Text("They'll go to the Bin.")
                    }
                Spacer()
                Button("Archive", systemImage: "archivebox") { act(.archive) }
                    .disabled(selected.isEmpty)
                    .accessibilityIdentifier("bulkArchive")
            }
        }
    }

    private var deleteTitle: String {
        selected.count == 1 ? "Delete 1 Conversation?" : "Delete \(selected.count) Conversations?"
    }

    private func act(_ action: MailAction) {
        leaving = selected
        model.run(action, on: selectedIDs)
        endEditing()
    }

    private func endEditing() {
        selected = []
        editMode = .inactive
    }

    private var highlights: [String] {
        mail.isSearching ? mail.highlightTerms : []
    }

    private var searchHasMore: Bool {
        switch mail.gmailSearch {
        case .searching, .done(more: true): true
        default: false
        }
    }

    private func setSearchAllMailboxes(_ all: Bool) {
        mail.searchAllMailboxes = all
        UserDefaults.standard.set(all, forKey: AppModel.searchAllMailboxesKey)
    }

    private var countLine: String {
        guard mail.selection == selection else { return "" }
        if mail.isSearching {
            let results = "\(mail.listCount) \(mail.listCount == 1 ? "result" : "results")"
            switch mail.gmailSearch {
            case .searching: return results + " · Searching older mail…"
            case .failed(let reason): return results + " · " + reason
            default: return results
            }
        }
        var line = "\(mail.listTotal.formatted()) \(mail.listTotal == 1 ? "message" : "messages"), \(mail.listUnread.formatted()) unread"
        if mail.isOffline {
            line += mail.pendingActionCount > 0 ? " · Offline, \(mail.pendingActionCount) waiting" : " · Offline"
        } else if mail.pendingActionCount > 0 {
            line += " · \(mail.pendingActionCount) waiting"
        }
        return line
    }

    @ViewBuilder private var emptyState: some View {
        if !mail.sections.isEmpty {
            EmptyView()
        } else if mail.isSearching {
            if mail.gmailSearch == .searching || mail.gmailSearch == .idle {
                ProgressView("Searching…")
            } else {
                ContentUnavailableView.search(text: mail.searchText)
            }
        } else if !mail.isConfigured {
            ContentUnavailableView("Not Connected to Google", systemImage: "key", description: Text("Letterbox needs the iPhone's Google OAuth client ID. Put GOOGLE_IOS_CLIENT_ID in Config/Local.xcconfig and rebuild."))
        } else if mail.isLoadingList || (mail.accounts.contains { $0.isSyncing } && mail.listCount == 0) {
            Color.clear
        } else if mail.accounts.allSatisfy({ $0.status == .signedOut }) {
            ContentUnavailableView("No Accounts Signed In", systemImage: "person.crop.circle", description: Text("Sign in from Mailboxes or Settings."))
        } else {
            ContentUnavailableView("No Messages", systemImage: "tray")
        }
    }
}

/// Move To: each account's Inbox and labels, for the conversations of that account in `ids`.
struct MoveMenu: View {
    let model: AppModel
    let ids: [String]
    var done: () -> Void = {}

    var body: some View {
        let accounts = Set(ids.compactMap { model.mail.conversation(id: $0)?.accountID })
        Menu {
            ForEach(model.mail.accounts.filter { accounts.contains($0.id) }) { account in
                Section(accounts.count > 1 ? account.name : "") {
                    ForEach(model.mail.moveTargets(accountID: account.id)) { label in
                        Button(LabelNames.display(label)) {
                            model.move(ids, to: label, accountID: account.id)
                            done()
                        }
                    }
                }
            }
        } label: {
            Label("Move", systemImage: "folder")
        }
        .disabled(accounts.isEmpty)
    }
}

/// Mail's row: unread dot, sender and time, subject with thread count and flag, two lines of snippet.
/// A lens item shows its heading, detail line and state pill instead; an inline item or a code adds a pill or Copy chip.
private struct MessageRow: View {
    @Environment(\.theme) private var theme
    let row: ListRow
    let highlights: [String]

    private var conversation: Conversation { row.conversation }

    /// The text with every word starting with a search term marked, as on the Mac.
    private func marked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        for range in SearchHighlight.ranges(of: highlights, in: text) {
            if let marked = Range(range, in: result) { result[marked].backgroundColor = theme.color(.accent).opacity(0.28) }
        }
        return result
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(conversation.isUnread ? theme.color(.accent) : .clear)
                .frame(width: 10, height: 10)
                .padding(.top, 6)
            if let item = conversation.lens {
                lensContent(item)
            } else {
                mailContent
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
        .accessibilityActions {
            if let copy = copyValue, conversation.lens == nil {
                Button(conversation.code == nil ? "Copy Link" : "Copy Code") { UIPasteboard.general.string = copy }
            }
        }
    }

    private var mailContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(marked(conversation.sender))
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(row.time)
                    .font(.subheadline)
                    .foregroundStyle(theme.color(.secondaryText))
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marked(conversation.subject))
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let copy = copyValue {
                    CopyChip(title: conversation.code.map { "Copy \(CodeDetector.display($0))" } ?? "Copy Link", value: copy)
                } else if let item = conversation.inlineLens {
                    LensPill(item: item, text: item.inlinePill())
                }
                if conversation.isFlagged {
                    Image(systemName: "flag.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if conversation.count > 1 {
                    Text("\(conversation.count)")
                        .font(.caption)
                        .foregroundStyle(theme.color(.threadCount))
                }
            }
            Text(marked(conversation.snippet))
                .font(.subheadline)
                .foregroundStyle(theme.color(.secondaryText))
                .lineLimit(2)
        }
    }

    /// Heading and time, the detail line and the pill, then the latest event.
    private func lensContent(_ item: LensItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(marked(item.heading))
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 6)
                Text(row.time)
                    .font(.subheadline)
                    .foregroundStyle(theme.color(.secondaryText))
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.detailLine)
                    .font(.subheadline)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if conversation.isFlagged {
                    Image(systemName: "flag.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                LensPill(item: item)
            }
            Text(item.snippetLine)
                .font(.subheadline)
                .foregroundStyle(theme.color(.secondaryText))
                .lineLimit(2)
        }
    }

    private var copyValue: String? { conversation.code ?? conversation.signInLink }

    private var accessibilityText: String {
        var parts: [String?] = [conversation.isUnread ? "Unread" : nil, conversation.isFlagged ? "Flagged" : nil]
        if let item = conversation.lens {
            parts += [item.heading, item.stateTitle, item.detailLine, row.time, item.snippetLine]
        } else {
            parts += [conversation.sender, conversation.subject, row.time, conversation.snippet]
            if let code = conversation.code {
                parts.append("Code \(CodeDetector.display(code))")
            } else if conversation.signInLink == nil, let item = conversation.inlineLens {
                parts.append(item.inlinePill())
            }
        }
        return parts.compactMap { $0 }.joined(separator: ", ")
    }
}

/// "Copy 482 913" on a row: copies without opening the row and says "Copied" for a moment.
private struct CopyChip: View {
    @Environment(\.theme) private var theme
    let title: String
    let value: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = value
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Text(copied ? "Copied" : title)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(theme.color(.accent).opacity(0.18), in: Capsule())
                .padding(.vertical, 12)
                .contentShape(Rectangle())
                .padding(.vertical, -12)
        }
        .buttonStyle(.borderless)
    }
}

/// New Message, at the bottom right as in Mail.
struct ComposeButton: View {
    let model: AppModel

    var body: some View {
        Button("New Message", systemImage: "square.and.pencil") { model.compose(.new) }
            .disabled(!model.mail.isConfigured)
            .accessibilityIdentifier("compose")
    }
}
