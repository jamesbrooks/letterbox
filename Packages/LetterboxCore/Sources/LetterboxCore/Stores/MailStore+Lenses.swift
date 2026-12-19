import Foundation

extension MailStore {
    /// The lens folder being viewed, if any.
    public var lensFolder: AppConfig.Folder? {
        guard search == nil, case .folder(let name, _) = selection else { return nil }
        return config.sidebar.folders.first { $0.name == name && $0.lens != nil }
    }

    /// Who "you" are in lens mail; nil when no folder has a lens and no lens is inline, so the reader shows plain threads.
    public var lensIdentity: LensIdentity? {
        config.sidebar.folders.contains { $0.lens != nil } || !config.lenses.inline.isEmpty ? LensIdentity(config: config) : nil
    }

    /// The lenses `[lenses] inline` shows outside lens folders.
    public var inlineLensKinds: Set<LensKind> {
        Set(config.lenses.inline)
    }

    /// Rows outside lens folders with their inline lens items; `extra` holds fetched mail the cache doesn't.
    func withInlineLenses(_ conversations: [Conversation], extra: [CachedMessage] = []) -> [Conversation] {
        let kinds = inlineLensKinds
        guard !kinds.isEmpty, !conversations.isEmpty else { return conversations }
        return Conversation.withInlineLenses(conversations, kinds: kinds, index: snapshot.lensIndex, extra: extra.isEmpty ? .empty : LensIndex(messages: extra),
                                             records: snapshot.lensRecords, me: LensIdentity(config: config))
    }

    /// The lenses the configured folders show.
    public var lensKinds: Set<LensKind> {
        Set(config.sidebar.folders.compactMap(\.lens).flatMap(\.shows))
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
        let rows = Conversation.buildLens(from: liveMessages(), labels: lensLabels(folder), records: snapshot.lensRecords, me: LensIdentity(config: config), lens: folder.lens)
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

    /// The list group of a row in a lens folder; build items sit together in a pull requests folder.
    nonisolated static func lensGroup(_ conversation: Conversation, folder: AppConfig.Folder) -> DayGroup {
        guard let item = conversation.lens else { return .otherMail }
        return folder.lens == .pullRequests && item.lens == .builds ? .builds : item.group
    }

    /// Archives cached items that have reached a state their folder's `auto_archive` names, once per state, and settles builds that pass again.
    func autoArchiveLensItems() {
        guard let services, !snapshot.lensRecords.isEmpty else { return }
        let me = LensIdentity(config: config)
        let passes = snapshot.lensRecords.values.contains { $0.lens == .builds && $0.state == .passing && $0.autoArchived != .passing }
        for folder in config.sidebar.folders where folder.lens != nil && (passes || !folder.autoArchive.isEmpty) {
            let labels = lensLabels(folder)
            guard !labels.isEmpty else { continue }
            let rows = Conversation.buildLens(from: snapshot.messages, labels: labels, records: snapshot.lensRecords, me: me, lens: folder.lens).items
            settlePasses(rows.compactMap(\.lens).filter { $0.lens == .builds }, folder: folder, services: services)
            guard !folder.autoArchive.isEmpty else { continue }
            let due = rows.compactMap(\.lens).filter { item in
                guard item.lens != .builds, let record = snapshot.lensRecords[item.key], folder.autoArchive.contains(record.effectiveState), record.autoArchived != record.effectiveState else { return false }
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

    /// A pass after failures marks the branch read and, with `auto_archive = ["passing"]`, archives the threads of the old runs; once per pass.
    private func settlePasses(_ items: [LensItem], folder: AppConfig.Folder, services: MailServices) {
        let due = items.filter { item in
            guard let record = snapshot.lensRecords[item.key], record.state == .passing, record.autoArchived != .passing else { return false }
            return !autoArchiving.contains(item.key)
        }
        guard !due.isEmpty else { return }
        autoArchiving.formUnion(due.map(\.key))
        let ids = lensLabelIDs(folder)
        let archive = folder.autoArchive.contains(.passing)
        let cache = services.cache
        let passThreads = Dictionary(uniqueKeysWithValues: due.compactMap { item -> (String, String)? in
            guard let pass = item.events.last(where: { $0.kind == .buildPassed }),
                  let message = snapshot.messages.first(where: { $0.accountID == pass.accountID && $0.messageID == pass.messageID }) else { return nil }
            return (item.key, "\(message.accountID)/\(message.threadID)")
        })
        let fixed = due.filter { $0.streak?.lastOther != nil }
        let reading = fixed.filter(\.isUnread).flatMap { lensTargets($0) }
        let old = archive ? fixed.flatMap { item in lensTargets(item).filter { "\($0.accountID)/\($0.threadID)" != passThreads[item.key] } } : []
        Task {
            do {
                if !reading.isEmpty, let receipt = try await services.actions.enqueue(.markRead, targets: reading) { applyInMemory(receipt.effects) }
                if !old.isEmpty, let receipt = try await services.actions.enqueue(.archiveOut(of: ids), targets: old) { applyInMemory(receipt.effects) }
                for item in due { try cache.markAutoArchived(item.key, state: .passing) }
                if !fixed.isEmpty { Log.sync.info("Settled \(fixed.count) builds that pass again") }
            } catch {
                Log.sync.error("Couldn't settle passing builds: \(error.localizedDescription, privacy: .public)")
            }
            autoArchiving.subtract(due.map(\.key))
        }
    }

    // MARK: Live state

    /// The item as the cache now has it, so an open card follows live refreshes.
    public func current(_ item: LensItem) -> LensItem {
        item.with(snapshot.lensRecords[item.key])
    }

    /// Asks Bitbucket or GitHub for the item's state when its card opens.
    public func refreshLive(_ item: LensItem) {
        refreshLive([item.key], reason: .opened)
    }

    func refreshLive(_ keys: [String], reason: LensLiveRefresher.Reason) {
        guard let refresher = services?.liveRefresher, !keys.isEmpty, let me = lensIdentity,
              lensKinds.contains(.pullRequests) || inlineLensKinds.contains(.pullRequests) else { return }
        Task { await refresher.refresh(keys, reason: reason, me: me) }
    }

    /// Settings saved or removed the Bitbucket token.
    public func bitbucketAccessChanged() {
        liveAccessChanged([.bitbucket])
    }

    /// New, changed or removed tokens: drop the notices and let the next ask fetch again.
    func liveAccessChanged(_ providers: Set<LensProvider>) {
        guard let refresher = services?.liveRefresher else { return }
        Task {
            for provider in providers { await refresher.accessChanged(provider) }
            rebuildList()
        }
    }

    func observeLiveNotices(_ services: MailServices) {
        guard let refresher = services.liveRefresher else { return }
        let handler: @Sendable ([LensProvider: String]) -> Void = { [weak self] notices in
            Task { @MainActor in
                if self?.liveNotices != notices { self?.liveNotices = notices }
            }
        }
        Task { await refresher.setNoticeHandler(handler) }
    }

    /// Items whose newest email is newer than before, or that are new.
    static func lensKeysWithNewMail(old: [String: LensItemRecord], new: [String: LensItemRecord]) -> [String] {
        new.values.filter { record in old[record.key].map { $0.updated < record.updated } ?? true }.map(\.key).sorted()
    }
}
