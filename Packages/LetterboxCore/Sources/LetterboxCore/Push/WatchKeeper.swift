import Foundation

/// Keeps each account's Gmail watch on the topic alive by `WatchSchedule`; a failed watch waits before it's tried again.
public actor WatchKeeper {
    private let cache: MailCache
    private let retryAfter: TimeInterval
    private let now: @Sendable () -> Date
    private var problems: [String: String] = [:]
    private var retryAt: [String: Date] = [:]
    private var isRenewing = false

    public init(cache: MailCache, retryAfter: TimeInterval = 600, now: @escaping @Sendable () -> Date = { .now }) {
        self.cache = cache
        self.retryAfter = retryAfter
        self.now = now
    }

    /// Renews the watches that are due; a call made while another pass runs does nothing.
    public func renew(_ accounts: [PushAccount], topic: String) async {
        guard !isRenewing else { return }
        isRenewing = true
        defer { isRenewing = false }
        for account in accounts {
            let current = now()
            if let retry = retryAt[account.id], retry > current { continue }
            let state = try? cache.watchState(for: account.id)
            guard WatchSchedule.needsRenewal(state, topic: topic, now: current) else { continue }
            do {
                let response = try await account.client.watch(topic: topic)
                let expiration = response.expirationDate ?? current.addingTimeInterval(7 * 24 * 3600)
                try cache.setWatchState(WatchState(topic: topic, renewedAt: current, expiration: expiration), for: account.id)
                problems[account.id] = nil
                retryAt[account.id] = nil
                Log.push.info("Renewed the Gmail watch for \(account.id, privacy: .public)")
            } catch is CancellationError {
                return
            } catch {
                problems[account.id] = "Couldn't watch \(account.name): \(error.localizedDescription)"
                retryAt[account.id] = current.addingTimeInterval(retryAfter)
                Log.push.error("Watch failed for \(account.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The first watch problem among these accounts.
    public func problem(for accounts: [PushAccount]) -> String? {
        accounts.compactMap { problems[$0.id] }.first
    }

    public func clearRetries() {
        retryAt = [:]
    }
}
