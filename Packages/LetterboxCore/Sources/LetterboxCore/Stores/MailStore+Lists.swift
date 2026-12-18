import Foundation

extension MailStore {
    /// Leaves the message's list; a web-only list comes back as a page for the app to open.
    public func unsubscribe(from message: CachedMessage) async throws -> UnsubscribeOutcome {
        guard let services else { throw UnsubscribeError.notAList }
        let outcome = try await services.unsubscriber.unsubscribe(message, accounts: config.accounts)
        Log.send.info("Unsubscribed from a list by \(outcome.record.method.rawValue, privacy: .public)")
        return outcome
    }

    /// Cached Inbox conversations from the same list (same List-Id, else same sender).
    public func listConversations(_ listKey: String) -> [Conversation] {
        let threads = Set(snapshot.messages.filter { $0.listKey == listKey }.map { "\($0.accountID)/\($0.threadID)" })
        guard !threads.isEmpty else { return [] }
        return snapshot.conversations(.inbox, accountID: nil).filter { threads.contains($0.id) }
    }

    /// Archives every cached Inbox conversation from the list through the action queue, so it can be undone.
    @discardableResult
    public func archiveList(_ listKey: String) async -> ActionReceipt? {
        guard let services else { return nil }
        let conversations = listConversations(listKey)
        guard !conversations.isEmpty else { return nil }
        do {
            let receipt = try await services.actions.enqueue(.archive, targets: conversations.map { ActionTarget($0) })
            if let receipt { applyInMemory(receipt.effects) }
            return receipt
        } catch {
            Log.sync.error("Couldn't archive a list: \(error.localizedDescription, privacy: .public)")
            notice = "Couldn't archive: \(error.localizedDescription)"
            return nil
        }
    }

    /// Fetches the bodies of new mail that looks like it carries a code, so the code reaches the row and the notification.
    func detectCodes(_ messageIDs: [String], accountID: String, cache: MailCache) async {
        guard let loader = services?.bodyLoader else { return }
        let messages = await Task.detached { (try? cache.messages(messageIDs, accountID: accountID)) ?? [] }.value
        for message in messages where !message.hasCode && !message.has("SENT") && CodeDetector.isLikely(subject: message.subject) {
            do {
                try await loader.detectCode(in: message)
            } catch {
                Log.sync.info("Couldn't fetch a body to look for a code: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
