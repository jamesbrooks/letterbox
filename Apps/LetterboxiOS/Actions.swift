import LetterboxCore
import SwiftUI

/// What the toast says about the last action, and whether Undo can still reverse it.
struct ActionToast: Identifiable, Equatable {
    let id = UUID()
    let text: String
}

extension AppModel {
    /// Runs an action on `ids`, registers its undo with the window (shake to undo) and shows the toast.
    func run(_ action: MailAction, on ids: [String]) {
        guard !ids.isEmpty else { return }
        let count = ids.count
        perform(name: action.name, toast: Self.toastText(action, count: count)) { await self.mail.perform(action, on: ids) }
    }

    func move(_ ids: [String], to label: GmailLabel, accountID: String) {
        let count = ids.filter { mail.conversation(id: $0)?.accountID == accountID }.count
        guard count > 0 else { return }
        let text = "Moved \(count == 1 ? "" : "\(count) conversations ")to \(LabelNames.display(label))"
        perform(name: "Move", toast: text) { await self.mail.move(to: label, accountID: accountID, ids: ids) }
    }

    func undoLastAction() {
        dismissToast()
        undoManager?.undo()
    }

    func dismissToast() {
        toastTimer?.cancel()
        toast = nil
    }

    private func perform(name: String, toast text: String, _ work: @escaping @MainActor () async -> ActionReceipt?) {
        let step = Task { @MainActor in await work() }
        if let undoManager { mail.registerUndo(step, name: name, with: undoManager) }
        let toast = ActionToast(text: text)
        self.toast = toast
        toastTimer?.cancel()
        toastTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, self?.toast == toast else { return }
            self?.toast = nil
        }
    }

    private static func toastText(_ action: MailAction, count: Int) -> String {
        let done = switch action {
        case .archive, .archiveOut: "Archived"
        case .delete, .deleteMessage: "Moved to Bin"
        case .markRead: "Marked as read"
        case .markUnread: "Marked as unread"
        case .flag: "Flagged"
        case .unflag: "Unflagged"
        case .move: "Moved"
        }
        return count == 1 ? done : "\(done) \(count) conversations"
    }
}

/// The last action with Undo, above the bottom bar.
struct ActionToastView: View {
    @Environment(\.theme) private var theme
    let model: AppModel

    var body: some View {
        if let toast = model.toast {
            HStack(spacing: 12) {
                Text(toast.text)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Undo") { model.undoLastAction() }
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("toastUndo")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 16)
            .padding(.bottom, 64)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(toast.id)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("actionToast")
        }
    }
}
