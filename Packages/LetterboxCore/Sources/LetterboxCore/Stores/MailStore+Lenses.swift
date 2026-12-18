import Foundation

extension MailStore {
    /// The lens folder being viewed, if any.
    public var lensFolder: AppConfig.Folder? {
        guard search == nil, case .folder(let name, _) = selection else { return nil }
        return config.sidebar.folders.first { $0.name == name && $0.lens != nil }
    }

    /// Who "you" are in lens mail; nil when no folder has a lens, so the reader shows plain threads.
    public var lensIdentity: LensIdentity? {
        config.sidebar.folders.contains { $0.lens != nil } ? LensIdentity(config: config) : nil
    }

    /// Each account's label ids in a folder.
    func lensLabels(_ folder: AppConfig.Folder) -> [String: Set<String>] {
        Dictionary(grouping: folder.labels(in: accounts), by: \.accountID).mapValues { Set($0.map(\.label.id)) }
    }

    /// Every label id of a folder, across accounts, for archiving out of it.
    func lensLabelIDs(_ folder: AppConfig.Folder) -> [String] {
        folder.labels(in: accounts).map(\.label.id)
    }

    /// One target per thread of the item; flag and mark unread touch only the newest thread, as for a single thread.
    func lensTargets(_ item: LensItem, newestOnly: Bool = false) -> [ActionTarget] {
        let threads = newestOnly ? Array(item.threads.prefix(1)) : item.threads
        return threads.map { thread in
            ActionTarget(accountID: thread.accountID, threadID: thread.threadID, newestMessageID: thread.newestMessageID,
                         messages: labelMessages.filter { $0.accountID == thread.accountID && $0.threadID == thread.threadID })
        }
    }

    /// The lens folder's rows, cut at the same frontier as a plain folder so later pages never land above them.
    func lensConversations(_ folder: AppConfig.Folder) -> (items: [Conversation], others: [Conversation]) {
        let frontier = liveConversations().frontier
        let rows = Conversation.buildLens(from: liveMessages(), labels: lensLabels(folder), records: snapshot.lensRecords, me: LensIdentity(config: config))
        guard let frontier else { return rows }
        return (rows.items.filter { $0.date >= frontier }, rows.others.filter { $0.date >= frontier })
    }

    /// The reader's Archive All: every email of the item out of Inbox and the lens folders' labels, undoable.
    @discardableResult
    public func archive(_ item: LensItem) async -> ActionReceipt? {
        guard let services else { return nil }
        let labels = config.sidebar.folders.filter { $0.lens == item.lens }.flatMap(lensLabelIDs)
        do {
            let receipt = try await services.actions.enqueue(.archiveOut(of: labels), targets: lensTargets(item))
            if let receipt { applyInMemory(receipt.effects) }
            return receipt
        } catch {
            Log.sync.error("Couldn't archive a lens item: \(error.localizedDescription, privacy: .public)")
            notice = "Couldn't archive: \(error.localizedDescription)"
            return nil
        }
    }

    /// Archives cached items that have reached a state their folder's `auto_archive` names, once per state.
    func autoArchiveLensItems() {
        guard let services, !snapshot.lensRecords.isEmpty else { return }
        let me = LensIdentity(config: config)
        for folder in config.sidebar.folders where folder.lens != nil && !folder.autoArchive.isEmpty {
            let labels = lensLabels(folder)
            guard !labels.isEmpty else { continue }
            let rows = Conversation.buildLens(from: snapshot.messages, labels: labels, records: snapshot.lensRecords, me: me).items
            let due = rows.compactMap(\.lens).filter { item in
                guard let record = snapshot.lensRecords[item.key], folder.autoArchive.contains(record.state), record.autoArchived != record.state else { return false }
                return !autoArchiving.contains(item.key) && !snapshot.messages.contains { $0.lensKey == item.key && $0.hasCode }
            }
            guard !due.isEmpty else { continue }
            autoArchiving.formUnion(due.map(\.key))
            let ids = lensLabelIDs(folder)
            let cache = services.cache
            Task {
                do {
                    let receipt = try await services.actions.enqueue(.archiveOut(of: ids), targets: due.flatMap { lensTargets($0) })
                    if let receipt { applyInMemory(receipt.effects) }
                    for item in due { try cache.markAutoArchived(item.key, state: item.state) }
                    Log.sync.info("Auto-archived \(due.count) lens items")
                } catch {
                    Log.sync.error("Couldn't auto-archive lens items: \(error.localizedDescription, privacy: .public)")
                }
                autoArchiving.subtract(due.map(\.key))
            }
        }
    }
}
