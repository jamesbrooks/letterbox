import LetterboxCore
import SwiftUI

/// Rereads the open thread when mail arrives in it; its own view, so list changes don't rebuild the messages.
struct ThreadUpdates: View {
    let reader: ReaderStore
    let mail: MailStore

    private struct State: Equatable {
        var count: Int
        var newestID: String
    }

    private var state: State? {
        guard let id = reader.conversation?.id, let current = mail.conversation(id: id) else { return nil }
        return State(count: current.count, newestID: current.message.messageID)
    }

    var body: some View {
        Color.clear.onChange(of: state) { old, new in
            if old != nil, new != nil { reader.refresh() }
        }
    }
}

/// Stands for the messages between two closed rows; clicking it lists them all.
struct FoldRow: View {
    @Environment(\.theme) private var theme
    let count: Int
    let inset: CGFloat
    /// The circle's, matching the avatars above and below it.
    let size: CGFloat
    let unfold: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: unfold) {
            ZStack(alignment: .leading) {
                VStack(spacing: 4) {
                    theme.color(.divider).frame(height: 1)
                    theme.color(.divider).frame(height: 1)
                }
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.color(isHovered ? .accent : .secondaryText))
                    .frame(width: size, height: size)
                    .background(theme.color(.reader), in: Circle())
                    .overlay(Circle().strokeBorder(theme.color(isHovered ? .accent : .divider)))
                    .padding(.leading, inset)
            }
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Show \(count) more messages")
        .accessibilityLabel("Show \(count) more messages")
    }
}

/// Shows or hides the earlier conversation quoted under a message.
struct HistoryButton: View {
    @Environment(\.theme) private var theme
    let isShown: Bool
    let toggle: () -> Void
    #if os(iOS)
    private let verticalPadding: CGFloat = 13
    #else
    private let verticalPadding: CGFloat = 4
    #endif

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(theme.color(.secondaryText))
                .frame(width: 34, height: 18)
                .background(theme.color(.searchField), in: Capsule())
                .padding(.vertical, verticalPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isShown ? "Hide Quoted Text" : "Show Quoted Text")
        .accessibilityLabel(isShown ? "Hide Quoted Text" : "Show Quoted Text")
    }
}
