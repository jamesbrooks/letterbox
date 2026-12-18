import LetterboxCore
import SwiftUI
import UIKit

extension AppModel {
    /// A new message, or a reply, reply all or forward to `message`.
    func compose(_ kind: ComposeKind, to message: CachedMessage? = nil) {
        guard let services = mail.services, let config else { return }
        let factory = services.composeFactory(accounts: config.accounts)
        if kind == .new {
            guard let draft = factory.new(accountID: mail.composeAccountID) else {
                mail.notice = "Add an identity under [[accounts.identities]] in config.toml to send mail."
                return
            }
            openCompose(draft)
            return
        }
        guard let message = message ?? reader.focused else { return }
        Task {
            do {
                openCompose(try await factory.respond(kind, to: message))
            } catch {
                mail.notice = "Couldn't open the message for \(kind == .forward ? "forwarding" : "replying"): \(error.localizedDescription)"
            }
        }
    }

    func editDraft(_ message: CachedMessage) {
        guard let services = mail.services, let config else { return }
        let factory = services.composeFactory(accounts: config.accounts)
        Task {
            do {
                openCompose(try await factory.reopen(message))
            } catch {
                mail.notice = "Couldn't open the draft: \(error.localizedDescription)"
            }
        }
    }

    func openCompose(_ draft: ComposeDraft) {
        guard let services = mail.services, let config, composing == nil else { return }
        composing = ComposeSession(store: ComposeStore(draft: draft, services: services, config: config), theme: theme)
        Log.ui.info("Opened compose (\(draft.kind.rawValue, privacy: .public))")
    }

    /// The sheet has gone: free the editor's web view.
    func composeClosed(_ session: ComposeSession) {
        session.squire.tearDown()
        if composing === session { composing = nil }
    }

    func undoSend() {
        guard let id = mail.undoableSend?.id else { return }
        Task {
            if let draft = await mail.undoSend(id) { openCompose(draft) }
        }
    }

    func editFailedSend(_ id: Int64) {
        Task {
            if let draft = await mail.discardSend(id) { openCompose(draft) }
        }
    }

    func saveSMTPPassword(_ password: String, server name: String) throws {
        guard let services = mail.services, let server = config?.smtp[name] else { return }
        try services.passwords.setPassword(password, for: server.username)
        mail.smtpPasswordSaved()
    }

    /// Keeps the app running after it goes to the background until the outbox has nothing left to go, or iOS ends the time.
    func finishOutboxInBackground() {
        guard let outbox = mail.services?.outbox, mail.outbox.contains(where: { $0.state != .failed && !$0.waitingForPassword }) else { return }
        let application = UIApplication.shared
        let deadline = Date.now.addingTimeInterval(min(application.backgroundTimeRemaining, 28))
        let ending = BackgroundTaskEnd()
        let work = Task { await outbox.finishPending(until: deadline) }
        ending.id = application.beginBackgroundTask(withName: "Send mail") {
            work.cancel()
            ending.end()
        }
        Task {
            await work.value
            ending.end()
            Log.send.info("Background sending finished")
        }
    }
}

/// Ends a background task exactly once, from whichever of expiry or completion comes first.
@MainActor
private final class BackgroundTaskEnd {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Undo Send while its window is open, and messages that couldn't be sent, above the bottom bar.
struct OutboxToasts: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.mail.outbox.filter { $0.state == .failed }) { item in
                Toast {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Not sent: \(subject(item.subject))").font(.subheadline.weight(.semibold)).lineLimit(1)
                        if let error = item.lastError { Text(error).font(.caption).lineLimit(2) }
                    }
                    Spacer(minLength: 8)
                    Menu {
                        Button(item.accepted ? "Retry Copy" : "Retry") { model.mail.retrySend(item.id) }
                        if !item.accepted { Button("Edit") { model.editFailedSend(item.id) } }
                        Button("Discard", role: .destructive) { Task { _ = await model.mail.discardSend(item.id) } }
                    } label: {
                        Text("Options").font(.subheadline.weight(.semibold))
                    }
                }
            }
            if let pending = model.mail.undoableSend {
                Toast {
                    Text("Sending “\(subject(pending.subject))”")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Undo") { model.undoSend() }
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("undoSend")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sendToast")
            }
        }
    }

    private func subject(_ subject: String) -> String {
        subject.isEmpty ? "(No Subject)" : subject
    }
}

private struct Toast<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) { content }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Asks for an SMTP server's password and keeps it in the Keychain.
struct PasswordAlert: ViewModifier {
    @Binding var prompt: PasswordPrompt?
    let save: (String, PasswordPrompt) -> Void
    @State private var password = ""

    func body(content: Content) -> some View {
        content.alert("Password for \(prompt?.username ?? "")", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }), presenting: prompt) { prompt in
            SecureField("Password", text: $password)
            Button("Save and Send") {
                let entered = password
                password = ""
                if !entered.isEmpty { save(entered, prompt) }
            }
            Button("Cancel", role: .cancel) { password = "" }
        } message: { prompt in
            Text("Letterbox sends this address's mail through \(prompt.server). The password is kept in your Keychain.")
        }
    }
}

extension View {
    func passwordAlert(_ prompt: Binding<PasswordPrompt?>, save: @escaping (String, PasswordPrompt) -> Void) -> some View {
        modifier(PasswordAlert(prompt: prompt, save: save))
    }
}
