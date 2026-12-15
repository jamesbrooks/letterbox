import LetterboxCore
import SwiftUI

/// One mailbox's conversations in day groups, with Mail's rows.
struct MessageListView: View {
    @Environment(\.theme) private var theme
    let app: AppState
    let model: AppModel
    let selection: MailboxSelection

    private var mail: MailStore { model.mail }

    var body: some View {
        List {
            ForEach(mail.sections) { section in
                Section {
                    ForEach(section.rows, id: \.viewID) { row in
                        NavigationLink(value: Route.conversation(row.conversation)) {
                            MessageRow(row: row)
                        }
                        .listRowBackground(theme.color(.list))
                        .listRowSeparatorTint(theme.color(.divider))
                    }
                } header: {
                    Text(section.group.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.color(.groupLabel))
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(theme.color(.list))
        .accessibilityIdentifier("messageList")
        .overlay { emptyState }
        .navigationTitle(mail.selection == selection ? mail.mailboxTitle : "")
        .navigationSubtitle(countLine)
        .toolbarTitleDisplayMode(.inlineLarge)
        .safeAreaInset(edge: .top) { Banners(app: app, mail: mail) }
        .onAppear {
            if mail.selection != selection { mail.selection = selection }
            mail.listSelection.clear()
            model.reader.show(nil)
        }
    }

    private var countLine: String {
        guard mail.selection == selection else { return "" }
        var line = "\(mail.listCount) \(mail.listCount == 1 ? "message" : "messages"), \(mail.listUnread) unread"
        if mail.isOffline {
            line += mail.pendingActionCount > 0 ? " · Offline, \(mail.pendingActionCount) waiting" : " · Offline"
        }
        return line
    }

    @ViewBuilder private var emptyState: some View {
        if !mail.sections.isEmpty {
            EmptyView()
        } else if !mail.isConfigured {
            ContentUnavailableView("Not Connected to Google", systemImage: "key", description: Text("Letterbox needs the iPhone's Google OAuth client ID. Put GOOGLE_IOS_CLIENT_ID in Config/Local.xcconfig and rebuild."))
        } else if mail.isLoadingList || (mail.accounts.contains { $0.isSyncing } && mail.listCount == 0) {
            ProgressView()
        } else if mail.accounts.allSatisfy({ $0.status == .signedOut }) {
            ContentUnavailableView("No Accounts Signed In", systemImage: "person.crop.circle", description: Text("Sign in from Mailboxes or Settings."))
        } else {
            ContentUnavailableView("No Messages", systemImage: "tray")
        }
    }
}

/// Mail's row: unread dot, sender and time, subject with thread count and flag, two lines of snippet.
private struct MessageRow: View {
    @Environment(\.theme) private var theme
    let row: ListRow

    private var conversation: Conversation { row.conversation }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(conversation.isUnread ? theme.color(.accent) : .clear)
                .frame(width: 10, height: 10)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(conversation.sender)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(row.time)
                        .font(.subheadline)
                        .foregroundStyle(theme.color(.secondaryText))
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(conversation.subject)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer(minLength: 0)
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
                Text(conversation.snippet)
                    .font(.subheadline)
                    .foregroundStyle(theme.color(.secondaryText))
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([conversation.isUnread ? "Unread" : nil, conversation.isFlagged ? "Flagged" : nil, conversation.sender, conversation.subject, row.time, conversation.snippet].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }
}
