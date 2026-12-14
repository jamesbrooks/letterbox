import LetterboxCore
import SwiftUI

struct SidebarView: View {
    @Environment(\.theme) private var theme
    @Environment(ConfigStore.self) private var configStore
    @AppStorage(UIStateKey.expandedAccounts) private var expandedAccounts = ""
    var toggleSidebar: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Spacer()
                IconButton(systemImage: "sidebar.left", label: "Hide Sidebar (⌃⌘S)", action: toggleSidebar)
                    .foregroundStyle(theme.color(.secondaryText))
            }
            .frame(height: Metrics.headerHeight)

            MailboxRow(title: "Inbox", systemImage: "tray", count: nil, isSelected: true)
            MailboxRow(title: "Sent", systemImage: "paperplane", count: nil, isSelected: false)

            theme.color(.divider)
                .frame(height: 1)
                .padding(.vertical, 12)
                .padding(.horizontal, 10)

            ForEach(configStore.config.accounts) { account in
                AccountSection(name: account.name, isExpanded: isExpanded(account.id)) {
                    toggle(account.id)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(theme.color(.sidebar))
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

private struct MailboxRow: View {
    @Environment(\.theme) private var theme
    let title: String
    let systemImage: String
    let count: Int?
    let isSelected: Bool

    var body: some View {
        Button {} label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13))
                    .frame(width: 16, height: 16)
                    .foregroundStyle(theme.color(.sidebarIcon))
                Text(title)
                    .fontWeight(isSelected ? .semibold : .regular)
                Spacer(minLength: 0)
                if let count {
                    Text("\(count)").opacity(0.75)
                }
            }
            .foregroundStyle(isSelected ? theme.color(.sidebarSelectionText) : theme.color(.text))
            .padding(.vertical, 7)
            .padding(.horizontal, 10)
            .background(isSelected ? theme.color(.sidebarSelection) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AccountSection: View {
    @Environment(\.theme) private var theme
    let name: String
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 12, height: 12)
                    .foregroundStyle(theme.color(.groupLabel))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(name)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

        if isExpanded {
            Text("Folders appear after sign-in")
                .font(.system(size: 12))
                .foregroundStyle(theme.color(.secondaryText))
                .padding(EdgeInsets(top: 5, leading: 28, bottom: 5, trailing: 10))
        }
    }
}
