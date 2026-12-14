import Foundation
import GRDB
import Observation

public enum AccountStatus: Equatable, Sendable {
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
}

public struct ListRow: Identifiable, Equatable, Sendable {
    public var conversation: Conversation
    public var time: String
    public var group: DayGroup
    public var id: String { conversation.id }
    /// Distinct per section, so a row that moves between day groups gets a fresh view.
    public var viewID: String { "\(group.rawValue)/\(conversation.id)" }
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
    public private(set) var listUnread = 0
    public private(set) var isOffline = false
    public private(set) var isLoadingList = false
    public private(set) var hasLoadedCache = false
    public private(set) var snapshot = MailSnapshot.empty
    public var selection: MailboxSelection = .unified(.inbox) {
        didSet { if selection != oldValue { selectionChanged() } }
    }

    public let services: MailServices?
    public var isConfigured: Bool { services != nil }
    public var isDemo: Bool { services?.isDemo ?? false }

    @ObservationIgnored private var config = AppConfig()
    @ObservationIgnored private var grouping = DayGrouping()
    @ObservationIgnored private var labelMessages: [CachedMessage] = []
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var labelTask: Task<Void, Never>?
    @ObservationIgnored private var schedulers: [String: SyncScheduler] = [:]
    @ObservationIgnored private var loggedFirstList = false
    @ObservationIgnored private var labelObservation: Task<Void, Never>?

    public init(services: MailServices?) {
        self.services = services
    }

    // MARK: Config and lifecycle

    public func apply(_ config: AppConfig) {
        let accountsChanged = config.accounts.map(\.id) != self.config.accounts.map(\.id) || config.accounts.map(\.gmail) != self.config.accounts.map(\.gmail)
        let pollChanged = config.sync.pollMinutes != self.config.sync.pollMinutes
        self.config = config
        services?.setBodyLimit(megabytes: config.sync.bodyCacheMB)
        if accountsChanged || accounts.isEmpty {
            accounts = config.accounts.map { account in
                let previous = accounts.first { $0.id == account.id }
                let signedIn = services?.hasRefreshToken(account.id) ?? false
                return AccountState(id: account.id, name: account.name, gmail: account.gmail, status: previous?.status ?? (signedIn ? .ready : .signedOut), labels: previous?.labels ?? [])
            }
            startObserving()
            observeLabels()
            syncAll()
        }
        for account in config.accounts {
            if let service = services?.existingService(for: account.id) {
                Task { await service.engine.setLimit(config.sync.recentMessages) }
            }
        }
        if pollChanged || poller == nil { startPolling() }
    }

    private func startObserving() {
        observation?.cancel()
        guard let services else { return }
        let ids = config.accounts.map(\.id)
        let observation = ValueObservation
            .tracking { db in try MailCache.messagesRequest(ids).fetchAll(db) }
            .map { MailSnapshot(messages: $0) }
        self.observation = Task { [weak self] in
            do {
                for try await snapshot in observation.values(in: services.cache.writer) {
                    guard let self else { return }
                    self.snapshot = snapshot
                    self.hasLoadedCache = true
                    self.rebuildList()
                }
            } catch {
                Log.sync.error("Cache observation stopped: \(error.localizedDescription, privacy: .public)")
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
                }
            } catch {
                Log.sync.error("Label observation stopped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Sync

    public func syncAll() {
        for account in accounts where account.status != .signedOut && account.status != .needsSignIn && account.status != .signingIn {
            requestSync(account.id)
        }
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
        let wasOffline = isOffline
        isOffline = !available
        if available && wasOffline { syncAll() }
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
        if account != accounts[index] { accounts[index] = account }
    }

    // MARK: List

    public func dayChanged(now: Date = .now) {
        grouping = DayGrouping(now: now)
        rebuildList()
    }

    public var title: String {
        switch selection {
        case .unified(let mailbox): mailbox.title
        case .account(let id, let mailbox): "\(mailbox.title) – \(accounts.first { $0.id == id }?.name ?? id)"
        case .label(_, let label): LabelNames.display(label)
        }
    }

    public func unreadCount(_ mailbox: Mailbox, accountID: String? = nil) -> Int {
        snapshot.unreadCount(mailbox, accountID: accountID)
    }

    public func count(_ mailbox: Mailbox, accountID: String? = nil) -> Int {
        snapshot.conversations(mailbox, accountID: accountID).count
    }

    private func selectionChanged() {
        labelTask?.cancel()
        labelMessages = []
        if case .label(let accountID, let label) = selection, let services {
            sections = []
            isLoadingList = true
            let service = services.service(for: accountID, limit: config.sync.recentMessages)
            labelTask = Task { [weak self] in
                let messages = (try? await service.engine.fetchLabel(label.id)) ?? []
                guard let self, !Task.isCancelled else { return }
                self.labelMessages = messages
                self.isLoadingList = false
                self.rebuildList()
            }
            return
        }
        isLoadingList = false
        rebuildList()
    }

    private func rebuildList() {
        let conversations: [Conversation]
        switch selection {
        case .unified(let mailbox): conversations = snapshot.conversations(mailbox, accountID: nil)
        case .account(let id, let mailbox): conversations = snapshot.conversations(mailbox, accountID: id)
        case .label(_, let label): conversations = Conversation.build(from: labelMessages, labelID: label.id)
        }
        grouping.now = .now
        let label = grouping.timeLabeler()
        let newSections = grouping.sections(conversations, date: \.date).map { section in
            ListSection(group: section.group, rows: section.items.map { ListRow(conversation: $0, time: label($0.date), group: section.group) })
        }
        if newSections != sections { sections = newSections }
        if !loggedFirstList && !newSections.isEmpty {
            loggedFirstList = true
            Log.ui.info("First list shown with \(conversations.count) conversations")
        }
        listCount = conversations.count
        listUnread = conversations.reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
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
}
