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
                row(.inbox, systemImage: "tray", count: mail.unreadCount(.inbox))
                row(.sent, systemImage: "paperplane", count: nil)
                if mail.count(.drafts) > 0 { row(.drafts, systemImage: "doc", count: mail.count(.drafts)) }
                if mail.count(.flagged) > 0 { row(.flagged, systemImage: "flag", count: mail.count(.flagged)) }
            }
            .listRowBackground(theme.color(.list))
            ForEach(mail.accounts) { account in
                Section {
                    if account.labels.isEmpty {
                        Text(placeholder(account))
                            .foregroundStyle(theme.color(.secondaryText))
                    }
                    ForEach(LabelNames.sidebarLabels(account.labels)) { label in
                        NavigationLink(value: Route.mailbox(selection(for: label, in: account))) {
                            HStack {
                                Label(LabelNames.display(label), systemImage: icon(for: label))
                                Spacer()
                                if label.id == "INBOX", let count = mail.unreadCount(.inbox, accountID: account.id).nonZero {
                                    Text("\(count)").foregroundStyle(theme.color(.secondaryText))
                                }
                            }
                        }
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
        }
        .safeAreaInset(edge: .top) { Banners(app: app, mail: mail) }
        .sheet(isPresented: $showsSettings) { SettingsView(app: app, model: model) }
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
    }

    private func placeholder(_ account: AccountState) -> String {
        switch account.status {
        case .signedOut, .needsSignIn: "Sign in to see folders"
        default: mail.isConfigured ? "Loading folders…" : "Folders appear after sign-in"
        }
    }

    private func selection(for label: GmailLabel, in account: AccountState) -> MailboxSelection {
        if let mailbox = LabelNames.mailbox(for: label.id) { return .account(account.id, mailbox) }
        return .label(account.id, label)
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
