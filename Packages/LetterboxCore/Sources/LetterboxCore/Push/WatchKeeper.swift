import Foundation

/// Keeps each account's Gmail watch on the topic alive by `WatchSchedule`; a failed watch waits before it's tried again.
public actor WatchKeeper {
    private let cache: MailCache
    private let retryAfter: TimeInterval
    private let now: @Sendable () -> Date
    private var problems: [String: String] = [:]
    private var retryAt: [String: Date] = [:]
    private var lasting: [String: String] = [:]
    private var failures: [String: Int] = [:]
    private let quietFailures: Int
    private var isRenewing = false

    /// `quietFailures`: transient failures in a row before `lastingProblems` reports them.
    public init(cache: MailCache, retryAfter: TimeInterval = 600, quietFailures: Int = 3, now: @escaping @Sendable () -> Date = { .now }) {
        self.cache = cache
        self.retryAfter = retryAfter
        self.quietFailures = quietFailures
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
                lasting[account.id] = nil
                failures[account.id] = nil
                Log.push.info("Renewed the Gmail watch for \(account.id, privacy: .public)")
            } catch is CancellationError {
                return
            } catch {
                problems[account.id] = "Couldn't watch \(account.name): \(error.localizedDescription)"
                retryAt[account.id] = current.addingTimeInterval(retryAfter)
                noteFailure(error, for: account)
                Log.push.error("Watch failed for \(account.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The first watch problem among these accounts.
    public func problem(for accounts: [PushAccount]) -> String? {
        accounts.compactMap { problems[$0.id] }.first
    }

    /// Failures that stop badge pushes, worded for a banner: refusals at once, transient ones after `quietFailures` in a row, never offline or sign-in.
    public func lastingProblems(for accounts: [PushAccount]) -> [String] {
        accounts.compactMap { lasting[$0.id] }
    }

    private func noteFailure(_ error: any Error, for account: PushAccount) {
        if error.isOffline || error as? AuthError == .signInRequired { return }
        let refusal: String? = switch error as? GmailError {
        case .notFound: "it can't find the push topic"
        case .http(403, _): "permission denied on the push topic"
        case .http(let status, let message) where (400..<500).contains(status) && status != 429: message.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        default: nil
        }
        if let refusal {
            lasting[account.id] = "Google won't send new-mail updates for \(account.name): \(refusal)."
            return
        }
        let count = (failures[account.id] ?? 0) + 1
        failures[account.id] = count
        if count >= quietFailures {
            lasting[account.id] = "Google hasn't renewed new-mail updates for \(account.name): \(error.localizedDescription) Still trying."
        }
    }

    public func clearRetries() {
        retryAt = [:]
    }
}
