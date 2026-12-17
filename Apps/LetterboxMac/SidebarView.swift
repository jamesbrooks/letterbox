import LetterboxCore
import SwiftUI

struct SidebarView: View {
    @Environment(\.theme) private var theme
    @Environment(ConfigStore.self) private var configStore
    @AppStorage(UIStateKey.expandedAccounts) private var expandedAccounts = ""
    let mail: MailStore?
    var toggleSidebar: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Spacer()
                if let mail { PushStatusDot(status: mail.pushStatus) }
                IconButton(systemImage: "sidebar.left", label: "Hide Sidebar (⌃⌘S)", action: toggleSidebar)
                    .foregroundStyle(theme.color(.secondaryText))
            }
            .frame(height: Metrics.headerHeight)
            .background(TitleBarArea())
            .zIndex(1)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(configStore.config.sidebar.favourites, id: \.self) { favourite in
                        favouriteRow(favourite)
                    }

                    theme.color(.divider)
                        .frame(height: 1)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 10)

                    ForEach(mail?.accounts ?? configStore.config.accounts.map { AccountState(id: $0.id, name: $0.name, gmail: $0.gmail, status: .signedOut) }) { account in
                        AccountSection(account: account, mail: mail, isExpanded: isExpanded(account.id)) {
                            toggle(account.id)
                        }
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(theme.color(.sidebar))
    }

    /// Drafts and Flagged show only when they hold mail, and a folder only once its labels are found.
    @ViewBuilder private func favouriteRow(_ favourite: AppConfig.Favourite) -> some View {
        switch favourite {
        case .mailbox(.inbox): mailboxRow(.inbox, systemImage: "tray", count: mail?.unreadCount(.inbox))
        case .mailbox(.sent): mailboxRow(.sent, systemImage: "paperplane", count: nil)
        case .mailbox(let mailbox):
            if let mail, mail.count(mailbox) > 0 {
                mailboxRow(mailbox, systemImage: mailbox == .drafts ? "doc" : "flag", count: mail.count(mailbox))
            }
        case .folder(let folder):
            if let selection = folder.selection(in: mail?.accounts ?? []) {
                SidebarRow(title: folder.name, systemImage: folder.icon, count: mail?.unreadCount(folder).nonZero, isSelected: mail?.selection == selection) {
                    mail?.selection = selection
                }
                .markAllReadMenu(selection, mail: mail)
            }
        }
    }

    private func mailboxRow(_ mailbox: Mailbox, systemImage: String, count: Int?) -> some View {
        SidebarRow(title: mailbox.title, systemImage: systemImage, count: count.flatMap { $0 > 0 ? $0 : nil }, isSelected: mail?.selection == .unified(mailbox)) {
            mail?.selection = .unified(mailbox)
        }
        .markAllReadMenu(.unified(mailbox), mail: mail)
    }

    private var expandedIDs: Set<String> {
        Set(expandedAccounts.split(separator: ",").map(String.init))
    }

    private func isExpanded(_ id: String) -> Bool { expandedIDs.contains(id) }

    private func toggle(_ id: String) {
        var ids = expandedIDs
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
        expandedAccounts = ids.sorted().joined(separator: ",")
    }
}

private struct PushStatusDot: View {
    @Environment(\.theme) private var theme
    let status: PushStatus

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .padding(6)
            .contentShape(Rectangle())
            .help(status.detail)
            .accessibilityLabel("Push: \(status.detail)")
    }

    private var color: Color {
        switch status.state {
        case .healthy: Color(nsColor: .systemGreen)
        case .degraded: Metrics.flag
        case .connecting, .off: theme.color(.secondaryText).opacity(0.5)
        }
    }
}

private struct SidebarRow: View {
    @Environment(\.theme) private var theme
    let title: String
    let systemImage: String?
    let count: Int?
    let isSelected: Bool
    var indent: CGFloat = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 13))
                        .frame(width: 16, height: 16)
                        .foregroundStyle(theme.color(.sidebarIcon))
                }
                Text(title)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let count {
                    Text("\(count)").opacity(0.75)
                }
            }
            .foregroundStyle(isSelected ? theme.color(.sidebarSelectionText) : theme.color(systemImage == nil ? .secondaryText : .text))
            .padding(.vertical, systemImage == nil ? 5 : 7)
            .padding(.leading, 10 + indent)
            .padding(.trailing, 10)
            .background(isSelected ? theme.color(.sidebarSelection) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AccountSection: View {
    @Environment(\.theme) private var theme
    let account: AccountState
    let mail: MailStore?
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 12, height: 12)
                        .foregroundStyle(theme.color(.groupLabel))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text(account.name)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            statusAccessory
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)

        if isExpanded {
            if account.labels.isEmpty {
                Text(placeholder)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.secondaryText))
                    .padding(EdgeInsets(top: 5, leading: 28, bottom: 5, trailing: 10))
            }
            ForEach(LabelNames.sidebarLabels(account.labels)) { label in
                let selection = LabelNames.selection(for: label, accountID: account.id)
                SidebarRow(
                    title: LabelNames.display(label),
                    systemImage: nil,
                    count: label.id == "INBOX" ? mail?.unreadCount(.inbox, accountID: account.id).nonZero : mail?.unreadCount(labelID: label.id, accountID: account.id)?.nonZero,
                    isSelected: mail?.selection == selection,
                    indent: 18
                ) {
                    mail?.selection = selection
                }
                .font(.system(size: 13))
                .markAllReadMenu(selection, mail: mail)
            }
        }
    }

    private var placeholder: String {
        switch account.status {
        case .signedOut, .needsSignIn: "Sign in to see folders"
        default: mail?.isConfigured == false ? "Folders appear after sign-in" : "Loading folders…"
        }
    }

    @ViewBuilder private var statusAccessory: some View {
        switch account.status {
        case .syncing, .signingIn:
            ProgressView().controlSize(.mini)
        case .filling(let messages, let limit):
            ProgressView(value: Double(min(messages, limit)), total: Double(max(limit, 1)))
                .progressViewStyle(.linear)
                .controlSize(.mini)
                .frame(width: 36)
                .help("Downloading recent mail: \(messages) of \(limit) messages")
        case .signedOut where mail?.isConfigured == true:
            SignInButton(mail: mail, accountID: account.id, title: "Sign In")
        case .needsSignIn:
            SignInButton(mail: mail, accountID: account.id, title: "Sign In")
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Metrics.flag)
                .help(message)
        default:
            EmptyView()
        }
    }
}

extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}
