import LetterboxCore
import SwiftUI

extension View {
    /// Mail's Mark All as Read on a sidebar row; it asks before acting, since it can't be undone.
    func markAllReadMenu(_ mailbox: MailboxSelection, mail: MailStore?) -> some View {
        contextMenu {
            Button("Mark All as Read", systemImage: "envelope.open") { mail?.markAllReadRequest = mailbox }
                .disabled(mail?.unreadCount(of: mailbox) == 0)
        }
    }

    /// Asks before Mark All as Read, which acts on Gmail and can't be undone.
    func markAllReadConfirmation(_ mail: MailStore?) -> some View {
        let request = mail?.markAllReadRequest
        return alert(
            request.flatMap { mail?.markAllReadPrompt(for: $0) } ?? "",
            isPresented: Binding(get: { request != nil }, set: { if !$0 { mail?.markAllReadRequest = nil } })
        ) {
            Button("Mark All as Read") {
                guard let mail, let request else { return }
                Task { await mail.markAllRead(request) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This marks them read in Gmail and can't be undone.")
        }
    }
}
