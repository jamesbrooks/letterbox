import Foundation
import GRDB

public enum ActionEvent: Sendable, Equatable {
    /// Gmail refused the change for good; the cache has been put back.
    case failed(name: String, reason: String, accountID: String, reverted: [MessageChange])
    case offline
    case sent(accountID: String)
}

/// What an action or an undo changed, and what would reverse it.
public struct ActionReceipt: Sendable, Equatable {
    public var name: String
    /// Undoing these items reverses the step; an item without an id is re-queued as is.
    var items: [PendingAction]
    /// Label changes made to messages by this step, per account, for lists held outside the cache.
    public var effects: [String: [MessageChange]]
}

/// Persistent, ordered queue of Gmail changes. The cache changes first; Gmail follows, with retries.
public actor ActionQueue {
    public static let maxAttempts = 8

    private let cache: MailCache
    private let clients: @Sendable (String) -> GmailClient?
    private let now: @Sendable () -> Date
    private var handler: (@Sendable (ActionEvent) -> Void)?
    private var inFlight: Int64?
    private var running: Task<Void, Never>?
    private var rerun = false
    private var wake: Task<Void, Never>?

    public init(cache: MailCache, clients: @escaping @Sendable (String) -> GmailClient?, now: @escaping @Sendable () -> Date = { .now }) {
        self.cache = cache
        self.clients = clients
        self.now = now
    }

    public func setHandler(_ handler: @escaping @Sendable (ActionEvent) -> Void) {
        self.handler = handler
    }

    // MARK: Enqueue and undo

    /// Applies the action to the cache and queues the Gmail call, one queued action per account.
    @discardableResult
    public func enqueue(_ action: MailAction, targets: [ActionTarget]) throws -> ActionReceipt? {
        let items = try cache.writer.write { db -> [PendingAction] in
            var items: [PendingAction] = []
            let accounts = Dictionary(grouping: targets, by: \.accountID)
            for accountID in accounts.keys.sorted() {
                let threads = try accounts[accountID]!.map { target in
                    let cached = try CachedMessage
                        .filter(Column("accountID") == accountID && Column("threadID") == target.threadID)
                        .order(Column("date"))
                        .fetchAll(db)
                    return (target: target, messages: cached.isEmpty ? target.messages : cached)
                }
                guard var pending = PendingAction.make(action, accountID: accountID, threads: threads) else { continue }
                try Self.insert(&pending, db: db)
                items.append(pending)
            }
            return items
        }
        guard !items.isEmpty else {
            Log.sync.info("\(action.name, privacy: .public) changed nothing for \(targets.count) conversations")
            return nil
        }
        Log.sync.info("Queued \(action.name, privacy: .public) for \(targets.count) conversations")
        kick()
        return ActionReceipt(name: action.name, items: items, effects: Self.effects(items))
    }

    /// Reverses a receipt: waiting actions are dropped locally, sent ones get an inverse queued. Returns the redo.
    public func undo(_ receipt: ActionReceipt) throws -> ActionReceipt {
        let inFlight = inFlight
        let (redo, applied) = try cache.writer.write { db -> ([PendingAction], [PendingAction]) in
            var redo: [PendingAction] = []
            var applied: [PendingAction] = []
            for item in receipt.items.reversed() {
                if item.id == nil {
                    var again = item
                    try Self.insert(&again, db: db)
                    redo.append(again)
                    applied.append(again)
                } else if item.id != inFlight, let stored = try PendingAction.fetchOne(db, key: item.id), stored.sentAt == nil {
                    try stored.delete(db)
                    for change in stored.changes { try MailCache.apply(change.inverted, accountID: stored.accountID, db: db) }
                    var again = stored
                    again.id = nil
                    again.attempts = 0
                    again.notBefore = .distantPast
                    redo.append(again)
                    applied.append(PendingAction(accountID: stored.accountID, operation: stored.operation, threadIDs: [], messageIDs: [], addLabels: [], removeLabels: [], changes: stored.changes.map(\.inverted), name: stored.name))
                } else {
                    for var inverse in item.inverses() {
                        try Self.insert(&inverse, db: db)
                        redo.append(inverse)
                        applied.append(inverse)
                    }
                }
            }
            return (redo, applied)
        }
        kick()
        return ActionReceipt(name: receipt.name, items: redo, effects: Self.effects(applied))
    }

    private static func insert(_ action: inout PendingAction, db: Database) throws {
        for change in action.changes { try MailCache.apply(change, accountID: action.accountID, db: db) }
        try action.insert(db)
    }

    private static func effects(_ items: [PendingAction]) -> [String: [MessageChange]] {
        Dictionary(grouping: items, by: \.accountID).mapValues { $0.flatMap(\.changes) }
    }

    // MARK: Draining

    private func kick() {
        Task { await self.drain() }
    }

    /// Sends what's due, oldest first; an account stops at its first action that can't go yet, keeping order.
    public func drain() async {
        if let running {
            rerun = true
            await running.value
            return
        }
        let task = Task { await self.drainUntilQuiet() }
        running = task
        await task.value
    }

    private func drainUntilQuiet() async {
        repeat {
            rerun = false
            await drainOnce()
        } while rerun
        running = nil
    }

    private func drainOnce() async {
        let actions: [PendingAction]
        do {
            actions = try cache.pendingActions()
        } catch {
            Log.sync.error("Couldn't read queued actions: \(error.localizedDescription, privacy: .public)")
            return
        }
        var blocked = Set<String>()
        var sent = Set<String>()
        var earliest: Date?
        for action in actions where !blocked.contains(action.accountID) {
            guard let id = action.id else { continue }
            if action.notBefore > now() {
                blocked.insert(action.accountID)
                earliest = min(earliest ?? action.notBefore, action.notBefore)
                continue
            }
            guard let client = clients(action.accountID) else {
                blocked.insert(action.accountID)
                continue
            }
            inFlight = id
            defer { inFlight = nil }
            do {
                try await perform(action, client: client)
                try markSent(id)
                sent.insert(action.accountID)
            } catch {
                if error.isOffline {
                    handler?(.offline)
                    break
                }
                switch error {
                case AuthError.signInRequired:
                    blocked.insert(action.accountID)
                case GmailError.notFound:
                    Log.sync.info("Dropped \(action.name, privacy: .public): Gmail no longer has the message")
                    try? remove(id)
                case let error where Self.isTransient(error) && action.attempts + 1 < Self.maxAttempts:
                    let next = retry(action, after: error)
                    blocked.insert(action.accountID)
                    earliest = min(earliest ?? next, next)
                default:
                    fail(action, error: error)
                }
            }
        }
        for accountID in sent { handler?(.sent(accountID: accountID)) }
        scheduleWake(at: earliest)
    }

    private func perform(_ action: PendingAction, client: GmailClient) async throws {
        switch action.operation {
        case .threadModify:
            for thread in action.threadIDs {
                try await ignoringMissing { try await client.modifyThread(id: thread, adding: action.addLabels, removing: action.removeLabels) }
            }
        case .messageModify:
            try await client.batchModify(messageIDs: action.messageIDs, adding: action.addLabels, removing: action.removeLabels)
        case .trash:
            for thread in action.threadIDs {
                try await ignoringMissing { try await client.trashThread(id: thread) }
            }
        case .untrash:
            for thread in action.threadIDs {
                try await ignoringMissing { try await client.untrashThread(id: thread) }
            }
            if !action.addLabels.isEmpty && !action.messageIDs.isEmpty {
                try await client.batchModify(messageIDs: action.messageIDs, adding: action.addLabels, removing: [])
            }
        case .trashMessages:
            for message in action.messageIDs {
                try await ignoringMissing { try await client.trashMessage(id: message) }
            }
        case .untrashMessages:
            for message in action.messageIDs {
                try await ignoringMissing { try await client.untrashMessage(id: message) }
            }
            if !action.addLabels.isEmpty {
                try await client.batchModify(messageIDs: action.messageIDs, adding: action.addLabels, removing: [])
            }
        }
    }

    private func ignoringMissing(_ call: () async throws -> Void) async throws {
        do {
            try await call()
        } catch GmailError.notFound {
        }
    }

    private static func isTransient(_ error: any Error) -> Bool {
        switch error {
        case GmailError.rateLimited: true
        case GmailError.http(let status, _): status >= 500 || status == 429
        case is URLError: true
        default: false
        }
    }

    static func backoff(attempt: Int) -> TimeInterval {
        min(30 * pow(2, Double(attempt - 1)), 900)
    }

    private func retry(_ action: PendingAction, after error: any Error) -> Date {
        var action = action
        action.attempts += 1
        action.notBefore = now().addingTimeInterval(Self.backoff(attempt: action.attempts))
        Log.sync.info("\(action.name, privacy: .public) failed (\(error.localizedDescription, privacy: .public)); try \(action.attempts) of \(Self.maxAttempts)")
        let updated = action
        try? cache.writer.write { db in try updated.update(db) }
        return action.notBefore
    }

    private func fail(_ action: PendingAction, error: any Error) {
        Log.sync.error("\(action.name, privacy: .public) failed for good: \(error.localizedDescription, privacy: .public)")
        let reverted = action.changes.map(\.inverted)
        do {
            try cache.writer.write { db in
                _ = try PendingAction.deleteOne(db, key: action.id)
                for change in reverted { try MailCache.apply(change, accountID: action.accountID, db: db) }
            }
        } catch {
            Log.sync.error("Couldn't revert \(action.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        handler?(.failed(name: action.name, reason: error.localizedDescription, accountID: action.accountID, reverted: reverted))
    }

    private func markSent(_ id: Int64) throws {
        let date = now()
        try cache.writer.write { db in
            guard var action = try PendingAction.fetchOne(db, key: id) else { return }
            action.sentAt = date
            try action.update(db)
        }
    }

    private func remove(_ id: Int64) throws {
        _ = try cache.writer.write { db in try PendingAction.deleteOne(db, key: id) }
    }

    private func scheduleWake(at date: Date?) {
        wake?.cancel()
        guard let date else { return }
        let delay = max(date.timeIntervalSince(now()), 0.1)
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.drain()
        }
    }
}
