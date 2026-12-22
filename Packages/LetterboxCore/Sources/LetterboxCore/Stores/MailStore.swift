import Foundation
import GRDB
import Observation

public enum AccountStatus: Equatable, Sendable {
    var isFilling: Bool { if case .filling = self { true } else { false } }

    case signedOut
    case signingIn
    case syncing
    /// First download of the recent window: messages so far and the target.
    case filling(Int, Int)
    case ready
    case needsSignIn
    case failed(String)
}

public struct AccountState: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var gmail: String
    public var status: AccountStatus
    public var labels: [GmailLabel] = []

    public var isSyncing: Bool {
        switch status {
        case .syncing, .filling: true
        default: false
        }
    }

    public init(id: String, name: String, gmail: String, status: AccountStatus, labels: [GmailLabel] = []) {
        self.id = id
        self.name = name
        self.gmail = gmail
        self.status = status
        self.labels = labels
    }
}

public enum MailboxSelection: Hashable, Sendable {
    case unified(Mailbox)
    case account(String, Mailbox)
    case label(String, GmailLabel)
    /// A config folder combining labels from more than one place.
    case folder(String, [AccountLabel])
}

public struct AccountLabel: Hashable, Sendable {
    public var accountID: String
    public var label: GmailLabel

    public init(accountID: String, label: GmailLabel) {
        self.accountID = accountID
        self.label = label
    }
}

extension AppConfig.Folder {
    /// The labels this folder names that the accounts have, matched by name, case aside.
    public func labels(in accounts: [AccountState]) -> [AccountLabel] {
        labels.compactMap { reference in
            let account = accounts.first { $0.id == reference.accountID }
            let label = account?.labels.first { label in
                [label.name, LabelNames.display(label), label.id].contains { $0.caseInsensitiveCompare(reference.name) == .orderedSame }
            }
            return label.map { AccountLabel(accountID: reference.accountID, label: $0) }
        }
    }

    /// What choosing the folder shows: a single label as itself, several merged; nil while none are found.
    public func selection(in accounts: [AccountState]) -> MailboxSelection? {
        let found = labels(in: accounts)
        switch found.count {
        case 0: return nil
        case 1: return LabelNames.selection(for: found[0].label, accountID: found[0].accountID)
        default: return .folder(name, found)
        }
    }
}

public struct ListRow: Identifiable, Equatable, Sendable {
    public var conversation: Conversation
    public var time: String
    public var group: DayGroup
    /// The chip's code or link: only from the last day, since codes go stale in minutes.
    public var signIn: SignIn?
    public var id: String { conversation.id }
    /// Distinct per section, so a row that moves between day groups gets a fresh view.
    public var viewID: String { "\(group.rawValue)/\(conversation.id)" }
}

extension ListRow {
    static let signInLifetime: TimeInterval = 24 * 60 * 60

    init(conversation: Conversation, time: String, group: DayGroup, now: Date) {
        self.init(conversation: conversation, time: time, group: group)
        if let message = conversation.signInMessage, now.timeIntervalSince(message.date) < Self.signInLifetime { signIn = message.signIn }
    }
}

public struct ListSection: Identifiable, Equatable, Sendable {
    public var group: DayGroup
    public var rows: [ListRow]
    public var id: Int { group.rawValue }
}

@MainActor
@Observable
public final class MailStore {
    public private(set) var accounts: [AccountState] = []
    public private(set) var sections: [ListSection] = []
    public private(set) var listCount = 0
    /// Unread conversations in each account's Inbox: the one number the sidebar, list header and Dock badge show.
    public private(set) var inboxUnread: [String: Int] = [:]
    /// Conversations in each user label, by account then label id, as Gmail last counted them.
    public private(set) var labelCounts: [String: [String: LabelCount]] = [:]
    private var localListUnread = 0
    public private(set) var isOffline = false
    /// The list is waiting on a load; cached rows, if any, stay on screen meanwhile.
    public private(set) var isLoadingList = false
    private var labelProgress = 0.0
    /// Fetching the next page of a label or folder as the list reaches its end.
    public private(set) var isLoadingMore = false
    /// Where Gmail's next page starts for each live label that has more.
    private var labelTokens: [AccountLabel: String] = [:]
    public private(set) var hasLoadedCache = false
    public private(set) var snapshot = MailSnapshot.empty
    public var selection: MailboxSelection = .unified(.inbox) {
        didSet { if selection != oldValue { selectionChanged() } }
    }
    /// Selected rows in the list; the reader follows `focus`.
    public var listSelection = ListSelection() {
        didSet { if listSelection.focus != oldValue.focus { focusChanged() } }
    }
    /// Row ids in list order, across day groups.
    public private(set) var rowIDs: [String] = []
    public var unreadOnly = false {
        didSet {
            guard unreadOnly != oldValue else { return }
            keepVisible = []
            rebuildList()
        }
    }
    public private(set) var pendingActionCount = 0
    /// Health of Pub/Sub push, for the status dot.
    public private(set) var pushStatus = PushStatus.disabled
    /// Watch renewals failing in a way that stops badge pushes, one line per account (the phone only).
    public private(set) var watchProblems: [String] = []
    /// Posts new-mail alerts; the app sets it.
    @ObservationIgnored public var notifier: (@MainActor ([MailNotification]) -> Void)?
    /// The one place that says a new code or sign-in link arrived; the newest wins.
    public private(set) var arrivedSignIn: ArrivedSignIn?
    /// A change Gmail refused, shown until dismissed.
    public var notice: String?
    /// Messages in the outbox, oldest first: waiting out the undo window, sending, or failed.
    public private(set) var outbox: [OutboxSummary] = []
    /// The message whose Undo Send is on offer, until its window closes.
    public private(set) var undoableSend: OutboxSummary?
    /// An SMTP server that needs its password before queued mail can go.
    public var passwordNeeded: (server: String, username: String)?
    /// What's typed in the search field; the list shows results while it isn't blank.
    public var searchText = "" {
        didSet { if searchText != oldValue { searchTextChanged() } }
    }
    /// Search every mailbox of both accounts (Mail's "All Mailboxes"), or only the selected one.
    public var searchAllMailboxes = true {
        didSet { if searchAllMailboxes != oldValue { restartSearch() } }
    }
    public internal(set) var gmailSearch = GmailSearchStatus.idle
    /// Wait after the last keystroke before asking Gmail.
    @ObservationIgnored public var gmailSearchDelay: Duration = .milliseconds(400)
    @ObservationIgnored var search: SearchSession?
    @ObservationIgnored var searchTasks = SearchTasks()
    @ObservationIgnored var selectionBeforeSearch: ListSelection?

    public let services: MailServices?
    /// Whether this device pulls Gmail notices from the Pub/Sub subscription; the phone must not, or the Mac would miss them.
    public let pullsPubSub: Bool
    public var isConfigured: Bool { services != nil }
    public var isDemo: Bool { services?.isDemo ?? false }

    @ObservationIgnored var config = AppConfig()
    @ObservationIgnored private var grouping = DayGrouping()
    @ObservationIgnored private var labelMessages: [CachedMessage] = []
    @ObservationIgnored private var labelFetch: [AccountLabel: (done: Int, total: Int)] = [:]
    @ObservationIgnored private var pinnedByAccount: [String: Set<String>] = [:]
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var labelTask: Task<Void, Never>?
    @ObservationIgnored private var schedulers: [String: SyncScheduler] = [:]
    @ObservationIgnored private var loggedFirstList = false
    @ObservationIgnored private var labelObservation: Task<Void, Never>?
    @ObservationIgnored private var conversationsByID: [String: Conversation] = [:]
    @ObservationIgnored private var keepVisible: Set<String> = []
    @ObservationIgnored private var pendingObservation: Task<Void, Never>?
    @ObservationIgnored private var unreadObservation: Task<Void, Never>?
    @ObservationIgnored private var push: PushCoordinator?
    @ObservationIgnored private var pushKey: String?
    @ObservationIgnored private var watchKeeper: WatchKeeper?
    @ObservationIgnored private var notifiedIDs: Set<String> = []
    @ObservationIgnored private var pendingOpen: String?
    @ObservationIgnored private var networkAvailable: Bool?
    @ObservationIgnored private var outboxObservation: Task<Void, Never>?
    @ObservationIgnored private var undoTimer: Task<Void, Never>?
    @ObservationIgnored private var contactsTimer: Task<Void, Never>?

    public init(services: MailServices?, pullsPubSub: Bool = true) {
        self.services = services
        self.pullsPubSub = pullsPubSub
        guard let services else { return }
        let handler: @Sendable (ActionEvent) -> Void = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        Task { await services.actions.setHandler(handler) }
        observePending(services)
        let outboxHandler: @Sendable (OutboxEvent) -> Void = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        Task {
            await services.outbox.setHandler(outboxHandler)
            try? await services.outbox.recover()
        }
        observeOutbox(services)
        let cache = services.cache
        Task.detached(priority: .background) {
            while ((try? cache.indexBodiesWithoutText()) ?? 0) > 0 {}
        }
    }

    // MARK: Config and lifecycle

    public func apply(_ config: AppConfig) {
        let accountsChanged = config.accounts.map(\.id) != self.config.accounts.map(\.id) || config.accounts.map(\.gmail) != self.config.accounts.map(\.gmail)
        let pollChanged = config.sync.pollMinutes != self.config.sync.pollMinutes
        self.config = config
        services?.setConfig(config)
        services?.setBodyLimit(megabytes: config.sync.bodyCacheMB)
        services?.setLoadsRemoteImages(config.reader.loadRemoteImages)
        if accountsChanged || accounts.isEmpty {
            accounts = config.accounts.map { account in
                let previous = accounts.first { $0.id == account.id }
                let signedIn = services?.hasRefreshToken(account.id) ?? false
                return AccountState(id: account.id, name: account.name, gmail: account.gmail, status: previous?.status ?? (signedIn ? .ready : .signedOut), labels: previous?.labels ?? [])
            }
            startObserving()
            observeLabels()
            syncAll()
            drainActions()
            startContactsRefresh()
        }
        for account in config.accounts {
            if let service = services?.existingService(for: account.id) {
                Task { await service.engine.setLimit(config.sync.recentMessages) }
            }
        }
        if pollChanged || poller == nil { startPolling() }
        updatePinnedLabels()
        configurePush()
    }

    private func startObserving() {
        observation?.cancel()
        guard let services else { return }
        let ids = config.accounts.map(\.id)
        observeUnread(services, ids: ids)
        let observation = ValueObservation
            .tracking { db in try MailCache.messagesRequest(ids).fetchAll(db) }
            .map { MailSnapshot(messages: $0) }
        self.observation = Task { [weak self] in
            do {
                for try await snapshot in observation.values(in: services.cache.writer) {
                    guard let self else { return }
                    let started = ContinuousClock.now
                    self.snapshot = snapshot
                    self.hasLoadedCache = true
                    self.rebuildList()
                    if self.search != nil { self.runLocalSearch() }
                    let elapsed = (ContinuousClock.now - started).components
                    let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                    Log.sync.notice("Snapshot reloaded: \(snapshot.messageCount) messages, list rebuilt in \(ms) ms")
                }
            } catch {
                Log.sync.error("Cache observation stopped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func observeUnread(_ services: MailServices, ids: [String]) {
        unreadObservation?.cancel()
        let observation = ValueObservation.tracking { db in
            (Dictionary(uniqueKeysWithValues: try ids.map { ($0, try MailCache.inboxUnread(db, accountID: $0)) }), try MailCache.labelCounts(db, accountIDs: ids))
        }
        unreadObservation = Task { [weak self] in
            do {
                for try await (inbox, labels) in observation.values(in: services.cache.writer) {
                    guard let self else { return }
                    if inbox != self.inboxUnread { self.inboxUnread = inbox }
                    if labels != self.labelCounts { self.labelCounts = labels }
                }
            } catch {
                Log.sync.error("Unread count observation stopped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func startPolling() {
        poller?.cancel()
        let minutes = max(config.sync.pollMinutes, 1)
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(minutes * 60))
                self?.syncAll()
            }
        }
    }

    /// Folders come straight from the cache, so they show before any network and update when sync stores new ones.
    private func observeLabels() {
        labelObservation?.cancel()
        guard let services else { return }
        let ids = accounts.map(\.id)
        let observation = ValueObservation.tracking { db in
            try ids.map { try MailCache.labels(db, accountID: $0) }
        }
        labelObservation = Task { [weak self] in
            do {
                for try await lists in observation.values(in: services.cache.writer) {
                    guard let self else { return }
                    for (id, list) in zip(ids, lists) { self.update(id) { $0.labels = list } }
                    self.updatePinnedLabels()
                }
            } catch {
                Log.sync.error("Label observation stopped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Mark all as read

    /// The labels Mark All as Read clears for a sidebar row; a unified mailbox covers each signed-in account.
    func labelsToMarkRead(_ mailbox: MailboxSelection) -> [AccountLabel] {
        let label = { (accountID: String, id: String) in AccountLabel(accountID: accountID, label: GmailLabel(id: id, name: id, type: "system")) }
        return switch mailbox {
        case .unified(let box): syncableAccountIDs.map { label($0, box.labelID) }
        case .account(let id, let box): [label(id, box.labelID)]
        case .label(let id, let gmailLabel): [AccountLabel(accountID: id, label: gmailLabel)]
        case .folder(_, let labels): labels
        }
    }

    /// The mailbox waiting on Mark All as Read's confirmation.
    public var markAllReadRequest: MailboxSelection?

    /// The confirmation's question, with the count when Gmail has given one.
    public func markAllReadPrompt(for mailbox: MailboxSelection) -> String {
        let name = title(for: mailbox)
        guard let count = unreadCount(of: mailbox) else { return "Mark all conversations in \(name) as read?" }
        return "Mark \(count.formatted()) \(count == 1 ? "conversation" : "conversations") in \(name) as read?"
    }

    /// Unread conversations Mark All as Read would clear, for its confirmation; nil when Gmail hasn't counted them.
    public func unreadCount(of mailbox: MailboxSelection) -> Int? {
        switch mailbox {
        case .unified(.inbox): return inboxUnreadTotal
        case .account(let id, .inbox): return inboxUnread[id] ?? 0
        case .unified(let box): return snapshot.conversations(box, accountID: nil).filter(\.isUnread).count
        case .account(let id, let box): return snapshot.conversations(box, accountID: id).filter(\.isUnread).count
        case .label, .folder:
            let counts = labelsToMarkRead(mailbox).map { unreadCount(labelID: $0.label.id, accountID: $0.accountID) }
            return counts.contains(nil) ? nil : counts.compactMap { $0 }.reduce(0, +)
        }
    }

    /// Marks everything unread in a mailbox read: at once on screen and in the cache, then on Gmail, then a sync confirms Gmail's counts.
    /// If Gmail refuses, exactly what changed locally is put back. There's no undo.
    public func markAllRead(_ mailbox: MailboxSelection) async {
        guard let services else { return }
        let targets = labelsToMarkRead(mailbox)
        var local: [AccountLabel: MailCache.LocalMarkRead] = [:]
        for target in targets {
            local[target] = try? services.cache.markReadLocally(labelID: target.label.id, accountID: target.accountID)
        }
        var shown: [AccountLabel: Set<String>] = [:]
        labelMessages = labelMessages.map { message in
            guard message.isUnread, let target = targets.first(where: { $0.accountID == message.accountID && message.has($0.label.id) }) else { return message }
            shown[target, default: []].insert(message.messageID)
            var message = message
            message.labelIDs.removeAll { $0 == "UNREAD" }
            return message
        }
        rebuildList()

        let jobs = targets.map { ($0, services.service(for: $0.accountID, limit: config.sync.recentMessages).engine) }
        let failures = await withTaskGroup(of: (AccountLabel, String)?.self) { group in
            for (target, engine) in jobs {
                group.addTask {
                    do {
                        _ = try await engine.markAllRead(labelID: target.label.id)
                        return nil
                    } catch {
                        return (target, error.localizedDescription)
                    }
                }
            }
            var failures: [(AccountLabel, String)] = []
            for await failure in group { if let failure { failures.append(failure) } }
            return failures
        }
        for (target, _) in failures {
            if let change = local[target] { try? services.cache.undoMarkRead(change, labelID: target.label.id, accountID: target.accountID) }
            let ids = shown[target] ?? []
            labelMessages = labelMessages.map { message in
                guard message.accountID == target.accountID, ids.contains(message.messageID), !message.isUnread else { return message }
                var message = message
                message.labelIDs.append("UNREAD")
                return message
            }
        }
        if let failure = failures.first?.1 {
            notice = "Couldn't mark all as read: \(failure)"
            rebuildList()
        }
        for accountID in Set(targets.map(\.accountID)) { requestSync(accountID) }
    }

    // MARK: Delete all

    /// The labels Delete All bins: a user label or a folder made only of user labels; nil for anything else.
    public func labelsToDelete(_ mailbox: MailboxSelection) -> [AccountLabel]? {
        let labels: [AccountLabel] = switch mailbox {
        case .label(let id, let label): [AccountLabel(accountID: id, label: label)]
        case .folder(_, let labels): labels
        case .unified, .account: []
        }
        guard !labels.isEmpty, labels.allSatisfy({ $0.label.type != "system" && LabelNames.mailbox(for: $0.label.id) == nil }) else { return nil }
        return labels
    }

    /// The mailbox waiting on Delete All's confirmation.
    public var deleteAllRequest: MailboxSelection?

    /// The confirmation's question, with Gmail's conversation count when it has one.
    public func deleteAllPrompt(for mailbox: MailboxSelection) -> String {
        let name = title(for: mailbox)
        let counts = (labelsToDelete(mailbox) ?? []).map { labelCounts[$0.accountID]?[$0.label.id]?.total }
        guard !counts.isEmpty, !counts.contains(where: { $0 == nil }) else { return "Move all conversations in \(name) to the Bin?" }
        let count = counts.compactMap { $0 }.reduce(0, +)
        return "Move \(count.formatted()) \(count == 1 ? "conversation" : "conversations") in \(name) to the Bin?"
    }

    /// Bins everything in a label or folder: at once on screen and in the cache, then on Gmail, then a sync confirms.
    /// If Gmail refuses, exactly what changed locally is put back. There's no undo; the mail is in the Bin.
    public func deleteAll(_ mailbox: MailboxSelection) async {
        guard let services, let targets = labelsToDelete(mailbox) else { return }
        var local: [AccountLabel: MailCache.LocalTrash] = [:]
        for target in targets {
            local[target] = try? services.cache.trashLocally(labelID: target.label.id, accountID: target.accountID)
        }
        var shown: [AccountLabel: Set<String>] = [:]
        labelMessages = labelMessages.map { message in
            guard !message.has("TRASH"), let target = targets.first(where: { $0.accountID == message.accountID && message.has($0.label.id) }) else { return message }
            shown[target, default: []].insert(message.messageID)
            var message = message
            message.labelIDs.append("TRASH")
            return message
        }
        listSelection.clear()
        rebuildList()

        let jobs = targets.map { ($0, services.service(for: $0.accountID, limit: config.sync.recentMessages).engine) }
        let failures = await withTaskGroup(of: (AccountLabel, String)?.self) { group in
            for (target, engine) in jobs {
                group.addTask {
                    do {
                        _ = try await engine.trashAll(labelID: target.label.id)
                        return nil
                    } catch {
                        return (target, error.localizedDescription)
                    }
                }
            }
            var failures: [(AccountLabel, String)] = []
            for await failure in group { if let failure { failures.append(failure) } }
            return failures
        }
        for (target, _) in failures {
            if let change = local[target] { try? services.cache.undoTrash(change, labelID: target.label.id, accountID: target.accountID) }
            let ids = shown[target] ?? []
            labelMessages = labelMessages.map { message in
                guard message.accountID == target.accountID, ids.contains(message.messageID) else { return message }
                var message = message
                message.labelIDs.removeAll { $0 == "TRASH" }
                return message
            }
        }
        if let failure = failures.first?.1 {
            notice = "Couldn't delete all: \(failure)"
            rebuildList()
        }
        for accountID in Set(targets.map(\.accountID)) { requestSync(accountID) }
    }

    // MARK: Sync

    public func syncAll() {
        for id in syncableAccountIDs { requestSync(id) }
        if !pullsPubSub { Task { await keepWatches() } }
    }

    /// Syncs every account and returns once all of them, and any follow-up runs, have finished.
    public func syncAllAndWait() async {
        let schedulers = syncableAccountIDs.compactMap { scheduler(for: $0) }
        for scheduler in schedulers { await scheduler.request() }
        for scheduler in schedulers { await scheduler.waitUntilIdle() }
        await keepWatches()
    }

    private var syncableAccountIDs: [String] {
        accounts.filter { $0.status != .signedOut && $0.status != .needsSignIn && $0.status != .signingIn }.map(\.id)
    }

    private func requestSync(_ accountID: String) {
        guard let scheduler = scheduler(for: accountID) else { return }
        Task { await scheduler.request() }
    }

    private func scheduler(for accountID: String) -> SyncScheduler? {
        if let existing = schedulers[accountID] { return existing }
        guard let services else { return nil }
        let service = services.service(for: accountID, limit: config.sync.recentMessages)
        let progress: @Sendable (Int, Int) -> Void = { [weak self] messages, limit in
            Task { @MainActor in self?.fillProgressed(service.accountID, messages: messages, limit: limit) }
        }
        Task { await service.engine.setProgressHandler(progress) }
        let scheduler = SyncScheduler { [weak self] in
            await self?.runSync(service)
        }
        schedulers[accountID] = scheduler
        return scheduler
    }

    private func fillProgressed(_ accountID: String, messages: Int, limit: Int) {
        update(accountID) {
            if case .filling = $0.status { $0.status = .filling(messages, limit) }
        }
    }

    private func runSync(_ service: AccountService) async {
        let cache = service.engine.cache
        let accountID = service.accountID
        let complete = await Task.detached { (try? cache.isWindowComplete(for: accountID)) ?? false }.value
        update(service.accountID) { if $0.status != .needsSignIn { $0.status = complete ? .syncing : .filling(0, self.config.sync.recentMessages) } }
        do {
            try await service.engine.sync()
            isOffline = false
            update(service.accountID) { $0.status = .ready }
            await notifyArrivals(service)
        } catch AuthError.signInRequired {
            update(service.accountID) { $0.status = .needsSignIn }
        } catch where error.isOffline {
            isOffline = true
            update(service.accountID) { $0.status = .ready }
        } catch is CancellationError {
        } catch {
            Log.sync.error("Sync failed for \(service.accountID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            update(service.accountID) { $0.status = .failed(error.localizedDescription) }
        }
    }

    public func setNetworkAvailable(_ available: Bool) {
        let previous = networkAvailable
        networkAvailable = available
        if let push, previous != nil, previous != available {
            Task { await push.networkChanged(available: available) }
        }
        let wasOffline = isOffline
        isOffline = !available
        if available && wasOffline {
            syncAll()
            drainActions()
            if let services { Task { await services.outbox.drain() } }
        }
    }

    // MARK: Actions

    public var selectedConversations: [Conversation] {
        listSelection.ordered(in: rowIDs).compactMap { conversationsByID[$0] }
    }

    public var focusedConversation: Conversation? {
        listSelection.focus.flatMap { conversationsByID[$0] }
    }

    public func conversation(id: String) -> Conversation? {
        conversationsByID[id]
    }

    /// Flags the selection unless every conversation in it is already flagged, as Mail does.
    public var selectionIsFlagged: Bool {
        flagAction(for: listSelection.ordered(in: rowIDs)) == .unflag
    }

    public var selectionIsUnread: Bool {
        readAction(for: listSelection.ordered(in: rowIDs)) == .markRead
    }

    /// Unflag when every one of these conversations is flagged, otherwise Flag.
    public func flagAction(for ids: [String]) -> MailAction {
        let conversations = ids.compactMap { conversationsByID[$0] }
        return !conversations.isEmpty && conversations.allSatisfy(\.isFlagged) ? .unflag : .flag
    }

    /// Mark Read when any of these conversations is unread, otherwise Mark Unread.
    public func readAction(for ids: [String]) -> MailAction {
        ids.contains { conversationsByID[$0]?.isUnread == true } ? .markRead : .markUnread
    }

    /// The conversation that takes the place of `id` once it leaves the list.
    public func nextConversation(after id: String) -> Conversation? {
        ListSelection.next(afterRemoving: [id], in: rowIDs).flatMap { conversationsByID[$0] }
    }

    /// Registers a running action with `undoManager`; undoing registers the redo the same way, so both repeat.
    public func registerUndo(_ step: Task<ActionReceipt?, Never>, name: String, with undoManager: UndoManager, after: @escaping @MainActor () -> Void = {}) {
        undoManager.registerUndo(withTarget: self) { store in
            MainActor.assumeIsolated {
                let next = Task { @MainActor in
                    guard let receipt = await step.value else { return nil as ActionReceipt? }
                    let redo = await store.undo(receipt)
                    after()
                    return redo
                }
                store.registerUndo(next, name: name, with: undoManager, after: after)
            }
        }
        undoManager.setActionName(name)
    }

    /// Applies an action to the selected conversations (or `ids`); returns what undo needs.
    @discardableResult
    public func perform(_ action: MailAction, on ids: [String]? = nil) async -> ActionReceipt? {
        guard let services else { return nil }
        let wanted = ids ?? listSelection.ordered(in: rowIDs)
        let conversations = wanted.compactMap { conversationsByID[$0] }
        guard !conversations.isEmpty else {
            Log.sync.info("\(action.name, privacy: .public) skipped: none of \(wanted.count) selected conversations is in the list")
            return nil
        }
        let targets = conversations.map { conversation in
            ActionTarget(conversation, messages: search?.older[conversation.thread] ?? labelMessages.filter { $0.accountID == conversation.accountID && $0.threadID == conversation.threadID })
        }
        do {
            let receipt = try await services.actions.enqueue(action, targets: targets)
            if let receipt { applyInMemory(receipt.effects) }
            return receipt
        } catch {
            Log.sync.error("Couldn't apply \(action.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            notice = "Couldn't \(action.name.lowercased()): \(error.localizedDescription)"
            return nil
        }
    }

    /// Moves one message of a conversation to Bin; the rest of the conversation stays where it is.
    @discardableResult
    public func deleteMessage(_ message: CachedMessage) async -> ActionReceipt? {
        guard let services else { return nil }
        let target = ActionTarget(accountID: message.accountID, threadID: message.threadID, newestMessageID: message.messageID, messages: [message])
        do {
            let receipt = try await services.actions.enqueue(.deleteMessage(message.messageID), targets: [target])
            if let receipt { applyInMemory(receipt.effects) }
            return receipt
        } catch {
            Log.sync.error("Couldn't delete a message: \(error.localizedDescription, privacy: .public)")
            notice = "Couldn't delete the message: \(error.localizedDescription)"
            return nil
        }
    }

    /// Reverses a receipt and returns the receipt that redoes it.
    public func undo(_ receipt: ActionReceipt) async -> ActionReceipt? {
        guard let services else { return nil }
        do {
            let redo = try await services.actions.undo(receipt)
            applyInMemory(redo.effects)
            return redo
        } catch {
            Log.sync.error("Couldn't undo \(receipt.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    public func toggleFlag() async -> ActionReceipt? {
        await perform(flagAction(for: listSelection.ordered(in: rowIDs)))
    }

    public func toggleRead() async -> ActionReceipt? {
        await perform(readAction(for: listSelection.ordered(in: rowIDs)))
    }

    /// Where Move To can send a conversation of this account: Inbox and the account's own labels.
    public func moveTargets(accountID: String) -> [GmailLabel] {
        let labels = accounts.first { $0.id == accountID }?.labels ?? []
        return LabelNames.sidebarLabels(labels).filter { $0.id == "INBOX" || $0.type == "user" }
    }

    /// The label a move takes conversations out of: Inbox or the label being viewed.
    public var moveSource: String? {
        switch selection {
        case .unified(.inbox), .account(_, .inbox): "INBOX"
        case .label(_, let label): label.id
        default: nil
        }
    }

    public func move(to label: GmailLabel, accountID: String, ids: [String]? = nil) async -> ActionReceipt? {
        let conversations = (ids ?? listSelection.ordered(in: rowIDs)).compactMap { conversationsByID[$0] }
        var current = moveSource
        if case .folder(_, let labels) = selection { current = labels.first { $0.accountID == accountID }?.label.id }
        let source = current == label.id ? nil : current
        return await perform(.move(to: label.id, from: source), on: conversations.filter { $0.accountID == accountID }.map(\.id))
    }

    private func focusChanged() {
        guard let conversation = focusedConversation, conversation.isUnread else { return }
        keepVisible.insert(conversation.id)
        Task { await perform(.markRead, on: [conversation.id]) }
    }

    private func applyInMemory(_ effects: [String: [MessageChange]]) {
        if search?.applyToOlder(effects) == true { rebuildList() }
        let accountIDs = Set(liveLabels.map(\.accountID))
        let changes = effects.filter { accountIDs.contains($0.key) }.flatMap { accountID, changes in changes.map { ("\(accountID)/\($0.messageID)", $0) } }
        guard !changes.isEmpty else { return }
        let byID = Dictionary(changes, uniquingKeysWith: { a, _ in a })
        labelMessages = labelMessages.map { message in
            guard let change = byID["\(message.accountID)/\(message.messageID)"] else { return message }
            var message = message
            message.labelIDs = change.applied(to: message.labelIDs)
            return message
        }
        rebuildList()
    }

    private func handle(_ event: ActionEvent) {
        switch event {
        case .offline:
            isOffline = true
        case .sent(let accountID):
            requestSync(accountID)
        case .failed(let name, let reason, let accountID, let reverted):
            notice = "Couldn't \(name.lowercased()), so it was undone. \(reason)"
            applyInMemory([accountID: reverted])
        }
    }

    private func drainActions() {
        guard let services else { return }
        Task { await services.actions.drain() }
    }

    private func observePending(_ services: MailServices) {
        let observation = ValueObservation.tracking { db in try PendingAction.fetchCount(db) }
        pendingObservation = Task { [weak self] in
            do {
                for try await count in observation.values(in: services.cache.writer) {
                    guard let self else { return }
                    if count != self.pendingActionCount { self.pendingActionCount = count }
                }
            } catch {
                Log.sync.error("Pending action observation stopped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Sign-in

    public func signIn(_ accountID: String, using authenticator: any WebAuthenticator) async {
        guard let services, let index = config.accounts.firstIndex(where: { $0.id == accountID }) else { return }
        let account = config.accounts[index]
        update(accountID) { $0.status = .signingIn }
        do {
            let request = services.oauth.authorizationRequest(loginHint: account.gmail, includePubSub: index == 0)
            let callback = try await authenticator.authenticate(url: request.url, callbackScheme: request.callbackScheme)
            let code = try services.oauth.code(fromCallback: callback, expectedState: request.state)
            let tokens = try await services.oauth.exchange(code: code, pkce: request.pkce)
            let probe = GmailClient(transport: services.transport, tokens: FixedToken(token: tokens.accessToken))
            let profile = try await probe.profile()
            guard profile.emailAddress.caseInsensitiveCompare(account.gmail) == .orderedSame else {
                throw AuthError.wrongAccount(expected: account.gmail, actual: profile.emailAddress)
            }
            guard tokens.refreshToken != nil else { throw AuthError.tokenEndpoint(status: 200, message: "Google didn't return a refresh token") }
            let service = services.service(for: accountID, limit: config.sync.recentMessages)
            try await service.tokens.store(tokens)
            Log.auth.info("Signed in \(accountID, privacy: .public)")
            update(accountID) { $0.status = .ready }
            requestSync(accountID)
            configurePush()
            services.refreshContacts(config)
        } catch {
            Log.auth.error("Sign-in for \(accountID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            let wasSignedIn = services.hasRefreshToken(accountID)
            if case AuthError.cancelled = error {
                update(accountID) { $0.status = wasSignedIn ? .needsSignIn : .signedOut }
            } else {
                update(accountID) { $0.status = .failed(error.localizedDescription) }
            }
        }
    }

    private func update(_ accountID: String, _ change: (inout AccountState) -> Void) {
        guard let index = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        var account = accounts[index]
        change(&account)
        guard account != accounts[index] else { return }
        let fillChanged = account.status != accounts[index].status && (account.status.isFilling || accounts[index].status.isFilling)
        accounts[index] = account
        if fillChanged, liveLabels.isEmpty { rebuildList() }
    }

    // MARK: List

    public func dayChanged(now: Date = .now) {
        grouping = DayGrouping(now: now)
        rebuildList()
    }

    public var title: String {
        if search != nil { return "Searching \(searchAllMailboxes ? "All Mailboxes" : mailboxTitle)" }
        return mailboxTitle
    }

    /// The selected mailbox's name, also offered as the search scope.
    public var mailboxTitle: String { title(for: selection) }

    public func title(for mailbox: MailboxSelection) -> String {
        switch mailbox {
        case .unified(let mailbox): mailbox.title
        case .account(let id, let mailbox): "\(mailbox.title) – \(accounts.first { $0.id == id }?.name ?? id)"
        case .label(_, let label): LabelNames.display(label)
        case .folder(let name, _): name
        }
    }

    /// The labels the list fetches live: the label being viewed, or each label of a folder.
    var liveLabels: [AccountLabel] {
        switch selection {
        case .label(let accountID, let label): [AccountLabel(accountID: accountID, label: label)]
        case .folder(_, let labels): labels
        default: []
        }
    }

    /// The favourite folders' labels, which sync keeps in the cache.
    private var pinnedLabels: [AccountLabel] {
        config.sidebar.favourites.flatMap { favourite -> [AccountLabel] in
            if case .folder(let folder) = favourite { folder.labels(in: accounts) } else { [] }
        }
    }

    /// Whether the label or folder being viewed is cached, so it shows before any network.
    private var listIsCached: Bool {
        !liveLabels.isEmpty && liveLabels.allSatisfy { pinnedByAccount[$0.accountID]?.contains($0.label.id) == true }
    }

    private func updatePinnedLabels() {
        guard let services else { return }
        let pinned = Dictionary(grouping: pinnedLabels, by: \.accountID).mapValues { Set($0.map(\.label.id)) }
        guard pinned != pinnedByAccount else { return }
        pinnedByAccount = pinned
        for account in accounts {
            let service = services.service(for: account.id, limit: config.sync.recentMessages)
            let ids = pinned[account.id] ?? []
            Task {
                await service.engine.setPinnedLabels(ids)
                if syncableAccountIDs.contains(account.id) { requestSync(account.id) }
            }
        }
    }

    /// How far the list's load has got, 0 to 1; nil when the list isn't waiting on anything.
    public var listProgress: Double? {
        guard search == nil else { return nil }
        if isLoadingList { return labelProgress }
        guard liveLabels.isEmpty else { return nil }
        let fills = accounts.compactMap { account -> (Int, Int)? in
            if case .filling(let messages, let limit) = account.status { (messages, limit) } else { nil }
        }
        guard !fills.isEmpty else { return nil }
        return Double(fills.reduce(0) { $0 + $1.0 }) / Double(max(fills.reduce(0) { $0 + $1.1 }, 1))
    }

    public func unreadCount(_ mailbox: Mailbox, accountID: String? = nil) -> Int {
        guard mailbox == .inbox else { return snapshot.unreadCount(mailbox, accountID: accountID) }
        if let accountID { return inboxUnread[accountID] ?? 0 }
        return inboxUnreadTotal
    }

    /// A user label's unread conversations; nil for labels Letterbox doesn't count.
    public func unreadCount(labelID: String, accountID: String) -> Int? {
        labelCounts[accountID]?[labelID]?.unread
    }

    /// A config folder's unread conversations: the sum of its labels' counts.
    public func unreadCount(_ folder: AppConfig.Folder) -> Int {
        folder.labels(in: accounts).reduce(0) { $0 + (unreadCount(labelID: $1.label.id, accountID: $1.accountID) ?? 0) }
    }

    /// The unified Inbox's unread count, for the sidebar, the list header and the Dock badge.
    public var inboxUnreadTotal: Int {
        inboxUnread.values.reduce(0, +)
    }

    /// The Dock badge: the unified Inbox count, nothing at zero.
    public var dockBadgeLabel: String? {
        inboxUnreadTotal > 0 ? String(inboxUnreadTotal) : nil
    }

    /// The header's unread figure: the Inbox count for Inbox views, otherwise the list's own.
    public var listUnread: Int {
        if search == nil, let count = liveLabelCount { return count.unread }
        return switch selection {
        case .unified(.inbox): inboxUnreadTotal
        case .account(let id, .inbox): inboxUnread[id] ?? 0
        default: localListUnread
        }
    }

    /// The header's conversation count: Gmail's total for a label or folder, which only loads a page at a time; otherwise the list's own.
    public var listTotal: Int {
        if search == nil, let count = liveLabelCount { return count.total }
        return listCount
    }

    /// Gmail's counts summed over the live labels, once every one of them has been counted.
    private var liveLabelCount: LabelCount? {
        let counts = liveLabels.map { labelCounts[$0.accountID]?[$0.label.id] }
        guard !counts.isEmpty, !counts.contains(where: { $0 == nil }) else { return nil }
        return counts.compactMap { $0 }.reduce(LabelCount(unread: 0, total: 0)) { LabelCount(unread: $0.unread + $1.unread, total: $0.total + $1.total) }
    }

    public func count(_ mailbox: Mailbox, accountID: String? = nil) -> Int {
        snapshot.conversations(mailbox, accountID: accountID).count
    }

    private func selectionChanged() {
        if search != nil {
            selectionBeforeSearch = nil
            searchText = ""
        }
        labelTask?.cancel()
        labelMessages = []
        labelTokens = [:]
        isLoadingMore = false
        listSelection.clear()
        keepVisible = []
        if !liveLabels.isEmpty, services != nil {
            isLoadingList = true
            if listIsCached { rebuildList() } else { sections = [] }
            fetchPages(of: liveLabels)
            return
        }
        isLoadingList = false
        rebuildList()
    }

    /// Whether a label or folder has older conversations Gmail hasn't sent yet.
    public var canLoadMore: Bool { search == nil && !labelTokens.isEmpty }

    /// Fetches the next page of the labels holding the list back; the list calls this as it nears its end.
    public func loadMore() {
        guard canLoadMore, !isLoadingList, !isLoadingMore else { return }
        let (_, frontier, oldest) = liveConversations()
        let behind = labelTokens.keys.filter { label in
            guard let date = oldest[label], let frontier else { return true }
            return date >= frontier
        }
        guard !behind.isEmpty else { return }
        isLoadingMore = true
        fetchPages(of: behind)
    }

    private func fetchPages(of labels: [AccountLabel]) {
        guard let services else { return }
        let cached = listIsCached
        labelFetch = [:]
        labelProgress = 0
        let report: @Sendable (AccountLabel, Int, Int) -> Void = { [weak self] label, done, total in
            Task { @MainActor in self?.fetchProgressed(label, done: done, total: total) }
        }
        let fetches = labels.map { ($0, services.service(for: $0.accountID, limit: config.sync.recentMessages).engine, labelTokens[$0]) }
        labelTask = Task { [weak self] in
            let pages = await withTaskGroup(of: (AccountLabel, LabelPage, Bool)?.self) { group in
                for (label, engine, token) in fetches {
                    group.addTask {
                        let page = try? await engine.fetchLabelPage(label.label.id, pageToken: token) { report(label, $0, $1) }
                        return page.map { (label, $0, token == nil) }
                    }
                }
                var all: [(AccountLabel, LabelPage, Bool)] = []
                for await page in group { if let page { all.append(page) } }
                return all
            }
            guard let self, !Task.isCancelled else { return }
            let stored = pages.filter { cached && $0.2 }
            if !stored.isEmpty {
                let byAccount = Dictionary(grouping: stored, by: \.0.accountID).mapValues { $0.flatMap(\.1.fetched) }
                let cache = services.cache
                await Task.detached { try? cache.replaceThreads(byAccount: byAccount) }.value
                guard !Task.isCancelled else { return }
            }
            var seen = Set(self.labelMessages.map { "\($0.accountID)/\($0.messageID)" })
            for (label, page, first) in pages {
                if !(cached && first) {
                    self.labelMessages += page.messages.filter { seen.insert("\($0.accountID)/\($0.messageID)").inserted }
                }
                self.labelTokens[label] = page.nextPageToken
            }
            self.isLoadingList = false
            self.isLoadingMore = false
            self.rebuildList()
        }
    }

    private func fetchProgressed(_ label: AccountLabel, done: Int, total: Int) {
        guard isLoadingList, liveLabels.contains(label) else { return }
        labelFetch[label] = (done, total)
        let totals = labelFetch.values.reduce((0, 0)) { ($0.0 + $1.done, $0.1 + $1.total) }
        labelProgress = totals.1 == 0 ? 0 : Double(totals.0) / Double(totals.1)
    }

    /// The live labels' conversations newest first, cut at the frontier: the newest of the oldest dates among labels with more to fetch, so a later page never lands above rows already shown.
    private func liveConversations() -> (conversations: [Conversation], frontier: Date?, oldest: [AccountLabel: Date]) {
        var seen = Set<String>()
        var oldest: [AccountLabel: Date] = [:]
        var all: [Conversation] = []
        var source = labelMessages
        if listIsCached {
            let ids = Set(liveLabels.map(\.accountID))
            let fetched = Set(labelMessages.map { "\($0.accountID)/\($0.messageID)" })
            source += snapshot.messages.filter { ids.contains($0.accountID) && !fetched.contains("\($0.accountID)/\($0.messageID)") }
        }
        for label in liveLabels {
            let list = Conversation.build(from: source, labelID: label.label.id, accountIDs: [label.accountID])
            oldest[label] = list.map(\.date).min()
            all += list.filter { seen.insert($0.id).inserted }
        }
        let frontier = labelTokens.keys.compactMap { oldest[$0] }.max()
        let shown = all.filter { conversation in frontier.map { conversation.date >= $0 } ?? true }
        return (shown.sorted { $0.date > $1.date }, frontier, oldest)
    }

    /// During a first fill the list waits for each filling account's first page, then shows rows only down to the oldest each has, so the fill never adds rows above ones on screen.
    private func heldForFill(_ list: [Conversation]) -> [Conversation] {
        let filling = accounts.filter(\.status.isFilling)
        guard !filling.isEmpty else { return list }
        if filling.contains(where: { if case .filling(0, _) = $0.status { true } else { false } }) { return [] }
        let frontier = filling.compactMap { account in list.filter { $0.accountID == account.id }.map(\.date).min() }.max()
        return frontier.map { date in list.filter { $0.date >= date } } ?? list
    }

    func rebuildList() {
        let conversations: [Conversation]
        var older: [Conversation] = []
        if let search {
            conversations = search.local
            older = search.olderConversations()
        } else {
            switch selection {
            case .unified(let mailbox): conversations = heldForFill(snapshot.conversations(mailbox, accountID: nil))
            case .account(let id, let mailbox): conversations = heldForFill(snapshot.conversations(mailbox, accountID: id))
            case .label, .folder: conversations = liveConversations().conversations
            }
        }
        let visible = { (list: [Conversation]) in
            self.unreadOnly ? list.filter { $0.isUnread || self.keepVisible.contains($0.id) || self.listSelection.contains($0.id) } : list
        }
        let local = visible(conversations)
        older = visible(older)
        let shown = local + older
        grouping.now = .now
        let label = grouping.timeLabeler()
        var newSections = grouping.sections(local, date: \.date).map { section in
            ListSection(group: section.group, rows: section.items.map { ListRow(conversation: $0, time: label($0.date), group: section.group, now: grouping.now) })
        }
        if !older.isEmpty {
            newSections.append(ListSection(group: .gmailResults, rows: older.map { ListRow(conversation: $0, time: label($0.date), group: .gmailResults, now: grouping.now) }))
        }
        if newSections != sections { sections = newSections }
        if !loggedFirstList && !newSections.isEmpty {
            loggedFirstList = true
            Log.ui.info("First list shown with \(conversations.count) conversations")
        }
        listCount = shown.count
        localListUnread = shown.reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
        let oldIDs = rowIDs
        let newIDs = newSections.flatMap { $0.rows.map(\.id) }
        conversationsByID = Dictionary(shown.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if newIDs != oldIDs {
            rowIDs = newIDs
            var selection = listSelection
            selection.reconcile(old: oldIDs, new: newIDs)
            if selection != listSelection { listSelection = selection }
        }
        if let pendingOpen, rowIDs.contains(pendingOpen) {
            self.pendingOpen = nil
            var selection = ListSelection()
            selection.select(pendingOpen)
            listSelection = selection
        }
    }
}

// MARK: - Compose and outbox

public struct OutboxSummary: Identifiable, Equatable, Sendable, FetchableRecord, Decodable {
    public var id: Int64
    public var accountID: String
    public var subject: String
    public var state: OutboxState
    public var lastError: String?
    public var waitingForPassword: Bool
    public var accepted: Bool
    public var notBefore: Date
}

extension MailStore {
    /// The account a new message starts from: the one being viewed, else the first.
    public var composeAccountID: String? {
        switch selection {
        case .account(let id, _), .label(let id, _): id
        case .unified, .folder: listSelection.focus.flatMap { conversationsByIDLookup($0)?.accountID } ?? accounts.first?.id
        }
    }

    private func conversationsByIDLookup(_ id: String) -> Conversation? { conversation(id: id) }

    /// Called once a compose window has queued its message, to offer Undo Send.
    public func sendQueued(_ id: Int64) {
        guard let services else { return }
        Task { [weak self] in
            let summary = try? await services.cache.writer.read { db in
                try OutboxSummary.fetchOne(db, sql: "SELECT id, accountID, subject, state, lastError, waitingForPassword, accepted, notBefore FROM outbox WHERE id = ?", arguments: [id])
            }
            guard let self, let summary else { return }
            undoableSend = summary
            undoTimer?.cancel()
            let wait = max(summary.notBefore.timeIntervalSinceNow, 0)
            undoTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, self?.undoableSend?.id == id else { return }
                self?.undoableSend = nil
            }
        }
    }

    /// Takes the message back if it hasn't gone; the draft comes back to reopen.
    public func undoSend(_ id: Int64) async -> ComposeDraft? {
        guard let services else { return nil }
        undoableSend = nil
        let draft = try? await services.outbox.undo(id)
        if draft == nil { notice = "Too late to undo; the message has gone." }
        return draft
    }

    public func retrySend(_ id: Int64) {
        guard let services else { return }
        Task { try? await services.outbox.retry(id) }
    }

    public func discardSend(_ id: Int64) async -> ComposeDraft? {
        guard let services else { return nil }
        return try? await services.outbox.discard(id)
    }

    public func smtpPasswordSaved() {
        passwordNeeded = nil
        guard let services else { return }
        Task { await services.outbox.passwordChanged() }
    }

    func handle(_ event: OutboxEvent) {
        switch event {
        case .sent(let accountID, _):
            requestSync(accountID)
        case .failed(_, let subject, let reason):
            notice = "Couldn't send “\(subject.isEmpty ? "(No Subject)" : subject)”. \(reason)"
        case .needsPassword(let server, let username):
            passwordNeeded = (server, username)
        case .offline:
            isOffline = true
        }
    }

    func observeOutbox(_ services: MailServices) {
        let observation = ValueObservation.tracking { db in
            try OutboxSummary.fetchAll(db, sql: "SELECT id, accountID, subject, state, lastError, waitingForPassword, accepted, notBefore FROM outbox ORDER BY id")
        }
        outboxObservation = Task { [weak self] in
            do {
                for try await items in observation.values(in: services.cache.writer) {
                    guard let self else { return }
                    if items != self.outbox { self.outbox = items }
                    if let pending = self.undoableSend, !items.contains(where: { $0.id == pending.id && $0.state == .queued }) { self.undoableSend = nil }
                }
            } catch {
                Log.send.error("Outbox observation stopped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func startContactsRefresh() {
        guard let services else { return }
        contactsTimer?.cancel()
        let config = config
        contactsTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(services.isDemo ? 1 : 20))
            while !Task.isCancelled, self != nil {
                services.refreshContacts(config)
                try? await Task.sleep(for: .seconds(ContactsService.refreshInterval))
            }
        }
    }
}

// MARK: - Push and notifications

extension MailStore {
    /// Shows a conversation from a notification: the unified Inbox with that conversation selected.
    public func open(conversationID: String?) {
        if search != nil { endSearch(restoringSelection: false) }
        if selection != .unified(.inbox) { selection = .unified(.inbox) }
        guard let conversationID else { return }
        if unreadOnly, conversationsByID[conversationID] == nil { unreadOnly = false }
        pendingOpen = conversationID
        rebuildList()
    }

    public func systemWillSleep() {
        guard let push else { return }
        Task { await push.stop() }
    }

    public func systemDidWake() {
        syncAll()
        guard let push else { return }
        Task { await push.restart() }
    }

    func configurePush() {
        guard let services else { return }
        let personal = config.accounts.first
        guard config.push.enabled else { return stopPush(.disabled) }
        guard let project = config.push.gcpProject, !project.isEmpty else {
            return stopPush(PushStatus(.off, "Set [push] gcp_project in config.toml to turn on push; checking every few minutes."))
        }
        guard pullsPubSub else {
            stopPush(.disabled)
            Task { await keepWatches() }
            return
        }
        guard let personal, services.hasRefreshToken(personal.id), accounts.first?.status != .needsSignIn else {
            return stopPush(PushStatus(.off, "Sign in to \(personal?.name ?? "the first account") to turn on push; checking every few minutes."))
        }
        let key = "\(project)|\(personal.id)"
        if push == nil || key != pushKey {
            stopPush(nil)
            pushKey = key
            let tokens = services.service(for: personal.id, limit: config.sync.recentMessages).tokens
            let setup = PushSetup(client: PubSubClient(transport: services.transport, tokens: tokens), resources: PushResources(project: project))
            push = PushCoordinator(
                setup: setup,
                cache: services.cache,
                trigger: { [weak self] id in Task { @MainActor in self?.pushNotice(for: id) } },
                report: { [weak self] status in Task { @MainActor in self?.pushStatus = status } }
            )
        }
        let watched = config.accounts.filter { services.hasRefreshToken($0.id) }.map { account in
            PushAccount(id: account.id, name: account.name, gmail: account.gmail, client: services.service(for: account.id, limit: config.sync.recentMessages).client)
        }
        guard let push else { return }
        Task {
            await push.setAccounts(watched)
            await push.start()
        }
    }

    /// Without the pull loop (the phone), renews due Gmail watches itself so the relay keeps hearing about changes.
    func keepWatches() async {
        guard !pullsPubSub, let services, !services.isDemo, config.push.enabled, let project = config.push.gcpProject, !project.isEmpty else {
            if !watchProblems.isEmpty { watchProblems = [] }
            return
        }
        let keeper = watchKeeper ?? WatchKeeper(cache: services.cache)
        watchKeeper = keeper
        let watched = config.accounts.filter { services.hasRefreshToken($0.id) && accountStatus($0.id) != .needsSignIn }.map { account in
            PushAccount(id: account.id, name: account.name, gmail: account.gmail, client: services.service(for: account.id, limit: config.sync.recentMessages).client)
        }
        await keeper.renew(watched, topic: PushResources(project: project).topic)
        let problems = await keeper.lastingProblems(for: watched)
        if problems != watchProblems { watchProblems = problems }
    }

    private func accountStatus(_ id: String) -> AccountStatus? {
        accounts.first { $0.id == id }?.status
    }

    private func stopPush(_ status: PushStatus?) {
        if let push { Task { await push.stop() } }
        push = nil
        pushKey = nil
        if let status { pushStatus = status }
    }

    private func pushNotice(for accountID: String) {
        guard let account = accounts.first(where: { $0.id == accountID }), account.status != .signedOut, account.status != .needsSignIn else { return }
        Log.push.debug("Notice for \(accountID, privacy: .public)")
        requestSync(accountID)
    }

    func notifyArrivals(_ service: AccountService) async {
        let arrivals = await service.engine.takeArrivals()
        guard !arrivals.isEmpty else { return }
        await detectSignIns(arrivals, accountID: service.accountID, cache: service.engine.cache)
        guard let account = config.accounts.first(where: { $0.id == service.accountID }), account.notifications else { return }
        let fresh = arrivals.filter { !notifiedIDs.contains("\(account.id)/\($0)") }
        guard !fresh.isEmpty else { return }
        let cache = service.engine.cache
        let accountID = account.id
        let messages = await Task.detached { (try? cache.messages(fresh, accountID: accountID)) ?? [] }.value
        let mine = Set([account.gmail] + account.identities.map(\.address))
        let selected = NewMailNotifications.select(messages, myAddresses: mine)
        if notifiedIDs.count > 5000 { notifiedIDs.removeAll() }
        notifiedIDs.formUnion(fresh.map { "\(accountID)/\($0)" })
        let plan = NewMailNotifications.plan(selected, accountNames: [account.id: account.name])
        guard !plan.isEmpty else { return }
        Log.push.info("Notifying \(selected.count) new messages for \(accountID, privacy: .public)")
        notifier?(plan)
    }
}

/// A code or sign-in link that has just arrived in new mail.
public struct ArrivedSignIn: Equatable, Sendable {
    public var message: CachedMessage
    public var signIn: SignIn
}

extension MailStore {
    /// Looks for codes in new mail, reading the body of likely mail, and announces the newest through `arrivedSignIn`.
    func detectSignIns(_ messageIDs: [String], accountID: String, cache: MailCache) async {
        var messages = await Task.detached { (try? cache.messages(messageIDs, accountID: accountID)) ?? [] }.value
        messages = messages.filter { $0.has("INBOX") && !$0.has("SENT") && !$0.has("DRAFT") }
        if let loader = services?.bodyLoader {
            for (index, message) in messages.enumerated() where BodyLoader.isWorthReading(message) {
                do {
                    if let found = try await loader.detectSignIn(in: message) { messages[index] = found }
                } catch {
                    Log.sync.info("Couldn't fetch a body to look for a code: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        guard let newest = messages.filter({ $0.signIn != nil }).max(by: { $0.date < $1.date }), let signIn = newest.signIn else { return }
        arrivedSignIn = ArrivedSignIn(message: newest, signIn: signIn)
    }
}

struct FixedToken: AccessTokenSource {
    var token: String
    func accessToken() async throws -> String { token }
    func invalidate() async {}
}

public enum LabelNames {
    static let system: [String: String] = ["INBOX": "Inbox", "SENT": "Sent", "DRAFT": "Drafts", "STARRED": "Flagged", "SPAM": "Spam", "TRASH": "Bin"]
    static let order = ["INBOX", "SENT", "DRAFT", "STARRED", "SPAM", "TRASH"]

    public static func display(_ label: GmailLabel) -> String {
        system[label.id] ?? label.name
    }

    /// The labels shown under an account: Gmail's main folders, then visible user labels by name.
    public static func sidebarLabels(_ labels: [GmailLabel]) -> [GmailLabel] {
        let byID = Dictionary(labels.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let systemLabels = order.compactMap { byID[$0] }
        let user = labels
            .filter { $0.type == "user" && $0.labelListVisibility != "labelHide" }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return systemLabels + user
    }

    public static func mailbox(for labelID: String) -> Mailbox? {
        Mailbox.allCases.first { $0.labelID == labelID }
    }

    /// What choosing an account's label shows: its own mailbox for Gmail's main folders, else the label.
    public static func selection(for label: GmailLabel, accountID: String) -> MailboxSelection {
        if let mailbox = mailbox(for: label.id) { return .account(accountID, mailbox) }
        return .label(accountID, label)
    }
}
