import LetterboxCore
import SwiftUI

struct MessageListColumn: View {
    @Environment(\.theme) private var theme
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
                    Text("Inbox")
                        .font(.system(size: 14, weight: .bold))
                    Text("0 messages, 0 unread")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.color(.groupLabel))
                }
                Spacer(minLength: 10)
                IconButton(systemImage: "line.3.horizontal.decrease", label: "Filter")
                    .foregroundStyle(theme.color(.secondaryText))
            }

            EmptyState(title: "No Messages", detail: "Mail appears here once your accounts are signed in.")
        }
        .background(theme.color(.list))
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
