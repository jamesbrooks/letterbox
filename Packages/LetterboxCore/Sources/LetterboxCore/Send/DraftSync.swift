import Foundation

/// Keeps a compose window's Gmail draft in step: create, then update; recreate if it vanished; move when From changes account.
public struct DraftSync: Sendable {
    let clients: @Sendable (String) -> GmailClient?
    let now: @Sendable () -> Date

    public init(clients: @escaping @Sendable (String) -> GmailClient?, now: @escaping @Sendable () -> Date = { .now }) {
        self.clients = clients
        self.now = now
    }

    /// Saves the draft and returns it with its Gmail draft id. `savedIn` is the account the previous save went to.
    public func save(_ draft: ComposeDraft, savedIn: String?) async throws -> ComposeDraft {
        guard let client = clients(draft.accountID) else { throw AuthError.signInRequired }
        var draft = draft
        if let id = draft.gmailDraftID, let previous = savedIn, previous != draft.accountID {
            try? await clients(previous)?.deleteDraft(id: id)
            draft.gmailDraftID = nil
        }
        let raw = draft.raw(date: now())
        if let id = draft.gmailDraftID {
            do {
                _ = try await client.updateDraft(id: id, raw: raw, threadID: draft.threadID)
                return draft
            } catch GmailError.notFound {
                draft.gmailDraftID = nil
            }
        }
        let created: DraftRef
        do {
            created = try await client.createDraft(raw: raw, threadID: draft.threadID)
        } catch GmailError.notFound where draft.threadID != nil {
            created = try await client.createDraft(raw: raw, threadID: nil)
        }
        draft.gmailDraftID = created.id
        return draft
    }

    /// Removes the Gmail draft, for Don't Save or a discarded message.
    public func delete(_ draft: ComposeDraft) async throws {
        guard let id = draft.gmailDraftID, let client = clients(draft.accountID) else { return }
        do {
            try await client.deleteDraft(id: id)
        } catch GmailError.notFound {
        }
    }
}
