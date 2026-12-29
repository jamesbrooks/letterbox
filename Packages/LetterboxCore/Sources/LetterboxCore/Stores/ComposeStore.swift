import Foundation
import Observation

public enum SendOutcome: Equatable, Sendable {
    case queued(Int64)
    /// The SMTP server for this From has no password yet.
    case needsPassword(server: String, username: String)
    case needsSubject
    case invalid(String)
}

/// One compose window's state: fields, From choices, attachments, debounced Gmail draft saves and sending.
@MainActor
@Observable
public final class ComposeStore: Identifiable {
    public let id = UUID()
    public var draft: ComposeDraft
    /// What the editor starts with; the editor owns the HTML after that.
    public private(set) var initialHTML: String
    public private(set) var fromChoices: [SenderChoice] = []
    public private(set) var status: String?
    public private(set) var isSending = false
    public var showsBcc: Bool

    /// Supplies the editor's current HTML; set by the editor once it has loaded.
    @ObservationIgnored public var currentHTML: (@MainActor () async -> String)?
    @ObservationIgnored private let services: MailServices
    @ObservationIgnored private let accounts: [AppConfig.Account]
    @ObservationIgnored private let undoSeconds: Int
    @ObservationIgnored private var savedIn: String?
    @ObservationIgnored private var savedSignature: Int?
    @ObservationIgnored private var editedSinceOpen = false
    @ObservationIgnored private var autosave: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored let autosaveDelay: Duration

    public init(draft: ComposeDraft, services: MailServices, config: AppConfig, autosaveDelay: Duration = .seconds(2)) {
        self.draft = draft
        self.services = services
        accounts = config.accounts
        undoSeconds = config.compose.undoSendSeconds
        initialHTML = draft.html
        showsBcc = !draft.bcc.isEmpty
        self.autosaveDelay = autosaveDelay
        savedIn = draft.gmailDraftID == nil ? nil : draft.accountID
        if draft.kind == .draft { editedSinceOpen = true }
        fromChoices = services.composeFactory(accounts: accounts).fromChoices(including: draft)
        let accounts = accounts
        let contacts = services.contacts
        Task.detached(priority: .utility) { await contacts.rebuild(accounts: accounts) }
    }

    public var title: String {
        draft.subject.isEmpty ? "New Message" : draft.subject
    }

    public func accountName(_ id: String) -> String {
        accounts.first { $0.id == id }?.name ?? id
    }

    public var selectedFrom: SenderChoice? {
        fromChoices.first { $0.accountID == draft.accountID && $0.from.address.lowercased() == draft.from.address.lowercased() }
    }

    /// Switching to another account's identity drops the thread, which only exists in the original account.
    public func setFrom(_ choice: SenderChoice) {
        if choice.accountID != draft.accountID { draft.threadID = nil }
        draft.accountID = choice.accountID
        draft.from = choice.from
        draft.sendVia = choice.identity.sendVia
        edited()
    }

    public func suggestions(for text: String) -> [EmailAddress] {
        let used = Set((draft.to + draft.cc + draft.bcc).map { $0.address.lowercased() })
        return services.contacts.suggestions(for: text, excluding: used)
    }

    public func addAttachments(_ attachments: [OutgoingAttachment]) {
        guard !attachments.isEmpty else { return }
        draft.attachments += attachments
        edited()
    }

    public func removeAttachment(_ id: UUID) {
        draft.attachments.removeAll { $0.id == id }
        edited()
    }

    /// Call after any change; the Gmail draft is saved once typing pauses.
    public func edited() {
        editedSinceOpen = true
        autosave?.cancel()
        let delay = autosaveDelay
        autosave = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.saveDraft()
        }
    }

    public var hasUnsavedChanges: Bool {
        editedSinceOpen && savedSignature != signature(html: draft.html)
    }

    /// Whether closing should offer to save: something was typed or changed.
    public var hasContent: Bool { editedSinceOpen }

    public func saveDraft() async {
        autosave?.cancel()
        if let saving { await saving.value }
        guard editedSinceOpen else { return }
        if let currentHTML { draft.html = await currentHTML() }
        let current = signature(html: draft.html)
        guard current != savedSignature else { return }
        let snapshot = draft
        let previous = savedIn
        let drafts = services.drafts
        let task = Task { [weak self] in
            do {
                let saved = try await drafts.save(snapshot, savedIn: previous)
                guard let self else { return }
                self.draft.gmailDraftID = saved.gmailDraftID
                self.savedIn = saved.accountID
                self.savedSignature = current
                self.status = "Draft saved"
            } catch {
                Log.send.info("Draft save failed: \(error.localizedDescription, privacy: .public)")
                self?.status = error.isOffline ? "Offline; draft kept here" : "Couldn't save the draft"
            }
        }
        saving = task
        await task.value
        saving = nil
    }

    /// Don't Save: removes the Gmail draft if one was made.
    public func discard() async {
        autosave?.cancel()
        if let saving { await saving.value }
        let snapshot = draft
        try? await services.drafts.delete(snapshot)
    }

    public func send(allowingNoSubject: Bool = false) async -> SendOutcome {
        autosave?.cancel()
        if let saving { await saving.value }
        if let currentHTML { draft.html = await currentHTML() }
        guard draft.recipientCount > 0 else { return .invalid(ComposeError.noRecipients.localizedDescription) }
        if let bad = (draft.to + draft.cc + draft.bcc).first(where: { !Self.looksValid($0.address) }) {
            return .invalid(ComposeError.invalidAddress(bad.address).localizedDescription)
        }
        if case .smtp(let name) = draft.route {
            guard let server = services.currentConfig.smtp[name] else { return .invalid(SMTPError.notConfigured(name).localizedDescription) }
            let stored = (try? services.passwords.password(for: server.username)) ?? nil
            if stored?.isEmpty ?? true { return .needsPassword(server: name, username: server.username) }
        }
        if !allowingNoSubject, draft.subject.allSatisfy(\.isWhitespace) { return .needsSubject }
        isSending = true
        defer { isSending = false }
        do {
            let id = try await services.outbox.enqueue(draft, delay: TimeInterval(undoSeconds))
            return .queued(id)
        } catch {
            return .invalid("Couldn't queue the message: \(error.localizedDescription)")
        }
    }

    public func setPassword(_ password: String, server: String) throws {
        guard let config = services.currentConfig.smtp[server] else { return }
        try services.passwords.setPassword(password, for: config.username)
        Task { await services.outbox.passwordChanged() }
    }

    static func looksValid(_ address: String) -> Bool {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !address.contains(" ")
    }

    private func signature(html: String) -> Int {
        var hasher = Hasher()
        hasher.combine(draft.accountID)
        hasher.combine(draft.from)
        hasher.combine(draft.to)
        hasher.combine(draft.cc)
        hasher.combine(draft.bcc)
        hasher.combine(draft.subject)
        hasher.combine(html)
        hasher.combine(draft.attachments.map(\.id))
        return hasher.finalize()
    }
}
