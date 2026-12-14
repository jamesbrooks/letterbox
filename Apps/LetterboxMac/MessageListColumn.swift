import LetterboxCore
import SwiftUI

struct MessageListColumn: View {
    @Environment(\.theme) private var theme
    let mail: MailStore?
    @Binding var selectedID: Conversation.ID?
    let sidebarCollapsed: Bool
    let toggleSidebar: () -> Void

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
                    Text(countLine)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.color(.groupLabel))
                }
                Spacer(minLength: 10)
                if mail?.isOffline == true {
                    Text("Offline")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(theme.color(.searchField), in: Capsule())
                        .foregroundStyle(theme.color(.secondaryText))
                        .help("Letterbox can't reach Google. Changes will sync when you're back online.")
                        .padding(.trailing, 6)
                }
                IconButton(systemImage: "line.3.horizontal.decrease", label: "Filter")
                    .foregroundStyle(theme.color(.secondaryText))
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

    private var countLine: String {
        guard let mail else { return " " }
        return "\(mail.listCount) \(mail.listCount == 1 ? "message" : "messages"), \(mail.listUnread) unread"
    }

    @ViewBuilder private var content: some View {
        if let mail {
            if !mail.isConfigured {
                EmptyState(title: "Not Connected to Google", detail: "Letterbox needs a Google OAuth client ID. Follow docs/setup/google-cloud.md, put the ID in Config/Local.xcconfig and rebuild.")
            } else if !mail.sections.isEmpty {
                MessageTable(sections: mail.sections, selectedID: $selectedID)
                    .id(mail.selection)
            } else if mail.isLoadingList || (mail.accounts.contains { $0.status == .syncing } && mail.listCount == 0) {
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
