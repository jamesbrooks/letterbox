import LetterboxCore
import SwiftUI

struct MessageListColumn: View {
    @Environment(\.theme) private var theme
    let model: AppModel?
    let sidebarCollapsed: Bool
    let toggleSidebar: () -> Void

    private var mail: MailStore? { model?.mail }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(background: theme.color(.list), leading: 16, trailing: 12) {
                if sidebarCollapsed {
                    Color.clear.frame(width: Metrics.trafficLightsWidth - 10)
                    IconButton(systemImage: "sidebar.left", label: "Show Sidebar (⌃⌘S)", action: toggleSidebar)
                        .foregroundStyle(theme.color(.secondaryText))
                        .padding(.trailing, 10)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(mail?.title ?? "Inbox")
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                        .accessibilityIdentifier("mailboxTitle")
                    Text(countLine)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.color(.groupLabel))
                }
                .allowsHitTesting(false)
                Spacer(minLength: 10)
                if mail?.isOffline == true {
                    Text(offlineText)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(theme.color(.searchField), in: Capsule())
                        .foregroundStyle(theme.color(.secondaryText))
                        .help("Letterbox can't reach Google. Changes will sync when you're back online.")
                        .padding(.trailing, 6)
                }
                let filtering = mail?.unreadOnly == true
                IconButton(systemImage: filtering ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle", label: filtering ? "Show All Messages" : "Show Only Unread Messages") {
                    mail?.unreadOnly.toggle()
                }
                .foregroundStyle(filtering ? theme.color(.accent) : theme.color(.secondaryText))
            }

            if let mail, mail.isSearching {
                SearchScopeBar(mail: mail)
            }

            if let mail, let notice = mail.notice {
                NoticeBanner(text: notice) { mail.notice = nil }
            }

            if let mail {
                ForEach(mail.accounts.filter { $0.status == .needsSignIn }) { account in
                    SignInBanner(mail: mail, account: account)
                }
            }
            content
        }
        .background(theme.color(.list))
    }

    private var offlineText: String {
        let pending = mail?.pendingActionCount ?? 0
        return pending > 0 ? "Offline · \(pending) waiting" : "Offline"
    }

    private var countLine: String {
        guard let mail else { return " " }
        if mail.isSearching {
            let results = "\(mail.listCount) \(mail.listCount == 1 ? "result" : "results")"
            switch mail.gmailSearch {
            case .searching: return results + " · Searching Gmail…"
            case .failed(let reason): return results + " · " + reason
            default: return results
            }
        }
        return "\(mail.listTotal.formatted()) \(mail.listTotal == 1 ? "message" : "messages"), \(mail.listUnread.formatted()) unread"
    }

    @ViewBuilder private var content: some View {
        if let mail {
            if !mail.isConfigured {
                EmptyState(title: "Not Connected to Google", detail: "Letterbox needs a Google OAuth client ID. Follow SETUP.md, put the ID in Config/Local.xcconfig and rebuild.")
            } else if !mail.sections.isEmpty {
                if let model {
                    MessageTable(sections: mail.sections, selection: mail.listSelection, highlights: mail.highlightTerms, focusRequest: model.listFocusRequest, mail: mail, model: model)
                        .id(mail.selection)
                        .overlay(alignment: .bottom) {
                            if mail.isLoadingMore {
                                ProgressView().controlSize(.small).padding(10)
                            }
                        }
                }
            } else if mail.isSearching {
                EmptyState(title: mail.gmailSearch == .searching || mail.gmailSearch == .idle ? "Searching…" : "No Results", detail: "")
            } else if mail.isLoadingList || (mail.accounts.contains { $0.isSyncing } && mail.listCount == 0) {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if mail.accounts.allSatisfy({ $0.status == .signedOut }) {
                EmptyState(title: "No Accounts Signed In", detail: "Click Sign In next to an account in the sidebar.")
            } else {
                EmptyState(title: "No Messages", detail: "")
            }
        } else {
            Color.clear
        }
    }
}

/// Mail's search scope: every mailbox of both accounts, or only the one selected.
private struct SearchScopeBar: View {
    @Environment(\.theme) private var theme
    let mail: MailStore

    var body: some View {
        HStack(spacing: 6) {
            Text("Search:")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.color(.secondaryText))
            chip("All Mailboxes", selected: mail.searchAllMailboxes) { choose(true) }
            chip(mail.mailboxTitle, selected: !mail.searchAllMailboxes) { choose(false) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
        .overlay(alignment: .bottom) { theme.color(.divider).frame(height: 1) }
    }

    private func choose(_ all: Bool) {
        mail.searchAllMailboxes = all
        UserDefaults.standard.set(all, forKey: UIStateKey.searchAllMailboxes)
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(selected ? theme.color(.searchField) : .clear, in: Capsule())
                .foregroundStyle(selected ? theme.color(.text) : theme.color(.secondaryText))
        }
        .buttonStyle(.plain)
    }
}

private struct NoticeBanner: View {
    @Environment(\.theme) private var theme
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Metrics.flag)
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            IconButton(systemImage: "xmark", label: "Dismiss", action: dismiss)
                .foregroundStyle(theme.color(.secondaryText))
        }
        .padding(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 2))
        .background(Metrics.flag.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .padding(EdgeInsets(top: 8, leading: 10, bottom: 4, trailing: 10))
    }
}

private struct SignInBanner: View {
    @Environment(\.theme) private var theme
    let mail: MailStore
    let account: AccountState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .foregroundStyle(Metrics.flag)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(account.name) needs you to sign in again")
                    .fontWeight(.semibold)
                Text("Google ended the sign-in for \(account.gmail).")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.color(.secondaryText))
            }
            Spacer(minLength: 0)
            SignInButton(mail: mail, accountID: account.id, title: "Sign In Again")
        }
        .padding(10)
        .background(Metrics.flag.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .padding(EdgeInsets(top: 8, leading: 10, bottom: 4, trailing: 10))
    }
}

struct EmptyState: View {
    @Environment(\.theme) private var theme
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.color(.secondaryText))
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.color(.groupLabel))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
