import LetterboxCore
import SwiftUI

/// iOS Mail's Mailboxes: the unified mailboxes, then each account's folders and labels.
struct MailboxesView: View {
    @Environment(\.theme) private var theme
    let app: AppState
    let model: AppModel
    @State private var showsSettings = false

    private var mail: MailStore { model.mail }

    var body: some View {
        List {
            Section {
                ForEach(app.configStore?.config.sidebar.favourites ?? AppConfig().sidebar.favourites, id: \.self) { favourite in
                    favouriteRow(favourite)
                }
            }
            .listRowBackground(theme.color(.list))
            ForEach(mail.accounts) { account in
                Section {
                    if account.labels.isEmpty {
                        Text(placeholder(account))
                            .foregroundStyle(theme.color(.secondaryText))
                    }
                    ForEach(LabelNames.sidebarLabels(account.labels)) { label in
                        NavigationLink(value: Route.mailbox(LabelNames.selection(for: label, accountID: account.id))) {
                            HStack {
                                Label(LabelNames.display(label), systemImage: icon(for: label))
                                Spacer()
                                if let count = (label.id == "INBOX" ? mail.unreadCount(.inbox, accountID: account.id) : mail.unreadCount(labelID: label.id, accountID: account.id))?.nonZero {
                                    Text("\(count)").foregroundStyle(theme.color(.secondaryText))
                                }
                            }
                        }
                        .markAllReadMenu(LabelNames.selection(for: label, accountID: account.id), mail: mail)
                    }
                } header: {
                    AccountHeader(account: account, mail: mail)
                }
                .listRowBackground(theme.color(.list))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(theme.color(.sidebar))
        .accessibilityIdentifier("mailboxes")
        .navigationTitle("Mailboxes")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Settings", systemImage: "gearshape") { showsSettings = true }
            }
            ToolbarSpacer(placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                ComposeButton(model: model)
            }
        }
        .safeAreaInset(edge: .top) { Banners(app: app, mail: mail) }
        .sheet(isPresented: $showsSettings) { SettingsView(app: app, model: model) }
    }

    /// Drafts and Flagged show only when they hold mail, and a folder only once its labels are found.
    @ViewBuilder private func favouriteRow(_ favourite: AppConfig.Favourite) -> some View {
        switch favourite {
        case .mailbox(.inbox): row(.inbox, systemImage: "tray", count: mail.unreadCount(.inbox))
        case .mailbox(.sent): row(.sent, systemImage: "paperplane", count: nil)
        case .mailbox(let mailbox):
            if mail.count(mailbox) > 0 { row(mailbox, systemImage: mailbox == .drafts ? "doc" : "flag", count: mail.count(mailbox)) }
        case .folder(let folder):
            if let selection = folder.selection(in: mail.accounts) {
                NavigationLink(value: Route.mailbox(selection)) {
                    HStack {
                        Label(folder.name, systemImage: folder.icon)
                        Spacer()
                        if let count = mail.unreadCount(folder).nonZero {
                            Text("\(count)").foregroundStyle(theme.color(.secondaryText))
                        }
                    }
                }
                .accessibilityIdentifier("folder-\(folder.name)")
                .markAllReadMenu(selection, mail: mail)
            }
        }
    }

    private func row(_ mailbox: Mailbox, systemImage: String, count: Int?) -> some View {
        NavigationLink(value: Route.mailbox(.unified(mailbox))) {
            HStack {
                Label(mailbox.title, systemImage: systemImage)
                Spacer()
                if let count = count?.nonZero {
                    Text("\(count)").foregroundStyle(theme.color(.secondaryText))
                }
            }
        }
        .accessibilityIdentifier("mailbox-\(mailbox.rawValue)")
        .markAllReadMenu(.unified(mailbox), mail: mail)
    }

    private func placeholder(_ account: AccountState) -> String {
        switch account.status {
        case .signedOut, .needsSignIn: "Sign in to see folders"
        default: mail.isConfigured ? "Loading folders…" : "Folders appear after sign-in"
        }
    }

    private func icon(for label: GmailLabel) -> String {
        switch label.id {
        case "INBOX": "tray"
        case "SENT": "paperplane"
        case "DRAFT": "doc"
        case "STARRED": "flag"
        case "SPAM": "xmark.bin"
        case "TRASH": "trash"
        default: "tag"
        }
    }
}

private struct AccountHeader: View {
    @Environment(\.theme) private var theme
    let account: AccountState
    let mail: MailStore

    var body: some View {
        HStack(spacing: 8) {
            Text(account.name)
            Spacer()
            switch account.status {
            case .syncing, .signingIn:
                ProgressView().controlSize(.small)
            case .filling(let messages, let limit):
                ProgressView(value: Double(min(messages, limit)), total: Double(max(limit, 1)))
                    .frame(width: 44)
            case .signedOut where mail.isConfigured, .needsSignIn:
                SignInButton(mail: mail, accountID: account.id, title: "Sign In")
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityLabel(message)
            default:
                EmptyView()
            }
        }
    }
}

extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}
