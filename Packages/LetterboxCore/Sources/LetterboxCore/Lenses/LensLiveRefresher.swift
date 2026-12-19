import Foundation

/// Fetches live pull request state into the cache: throttled per item, a few at a time, never in the way of the email state.
public actor LensLiveRefresher {
    public enum Reason: Sendable {
        case newMail, opened, folderShown

        /// How long since the last try before this reason fetches again.
        var minimumAge: TimeInterval {
            switch self {
            case .newMail: 0
            case .opened: 60
            case .folderShown: 300
            }
        }
    }

    public static let maxRunning = 4

    let cache: MailCache
    /// Read on every use, so a config reload's tokens apply at once.
    let clients: @Sendable () -> LiveClients
    let now: @Sendable () -> Date
    private var me = LensIdentity(names: [])
    private var lastTry: [String: Date] = [:]
    private var queue: [LiveTarget] = []
    private var inFlight: Set<String> = []
    /// Keys asked for again while in flight, fetched once more when they land.
    private var again: Set<String> = []
    private var running = 0
    private var notices: [LensProvider: String] = [:]
    private var onNotices: (@Sendable ([LensProvider: String]) -> Void)?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// The most fetches that ran at once; tests check the limit with it.
    public private(set) var peakRunning = 0

    public init(cache: MailCache, clients: @escaping @Sendable () -> LiveClients, now: @escaping @Sendable () -> Date = { .now }) {
        self.cache = cache
        self.clients = clients
        self.now = now
    }

    public init(cache: MailCache, bitbucket: BitbucketClient?, github: GitHubClient?, now: @escaping @Sendable () -> Date = { .now }) {
        let fixed = LiveClients(bitbucket: bitbucket, github: github)
        self.init(cache: cache, clients: { fixed }, now: now)
    }

    public func setNoticeHandler(_ handler: @escaping @Sendable ([LensProvider: String]) -> Void) {
        onNotices = handler
        handler(notices)
    }

    public func refresh(_ keys: [String], reason: Reason, me: LensIdentity) {
        self.me = me
        let time = now()
        for key in keys {
            guard let target = LiveTarget(key: key), source(for: target.provider) else { continue }
            if inFlight.contains(key) {
                if reason == .newMail { again.insert(key) }
                continue
            }
            if queue.contains(where: { $0.key == key }) { continue }
            if let last = lastTry[key], time.timeIntervalSince(last) < reason.minimumAge { continue }
            lastTry[key] = time
            queue.append(target)
        }
        pump()
    }

    /// New or removed credentials: fetch that provider's items again on the next ask.
    public func accessChanged(_ provider: LensProvider) {
        lastTry = lastTry.filter { LiveTarget(key: $0.key)?.provider != provider }
        setNotice(nil, for: provider)
    }

    public func waitUntilIdle() async {
        if running == 0 && queue.isEmpty { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func source(for provider: LensProvider) -> Bool {
        let clients = clients()
        return switch provider {
        case .bitbucket: clients.bitbucket != nil
        case .github: clients.github != nil
        case .jira, .asana, .shop: false
        }
    }

    private func pump() {
        while running < Self.maxRunning, !queue.isEmpty {
            let target = queue.removeFirst()
            running += 1
            peakRunning = max(peakRunning, running)
            inFlight.insert(target.key)
            Task { await self.fetch(target) }
        }
        if running == 0 && queue.isEmpty {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    private func fetch(_ target: LiveTarget) async {
        let started = now()
        do {
            let clients = clients()
            let live: LivePullRequest
            switch (target.provider, clients.bitbucket, clients.github) {
            case (.bitbucket, let bitbucket?, _): live = try await bitbucket.pullRequest(target, me: me, now: started)
            case (.github, _, let github?): live = try await github.pullRequest(target, now: started)
            default: throw LiveStateError.failed("No source for \(target.provider)")
            }
            try cache.setLive(live, for: target.key)
            setNotice(nil, for: target.provider)
        } catch LiveStateError.unavailable(let message) {
            setNotice(message, for: target.provider)
        } catch {
            Log.sync.error("Couldn't fetch live state for a pull request: \(String(describing: error), privacy: .public)")
        }
        running -= 1
        inFlight.remove(target.key)
        if again.remove(target.key) != nil {
            lastTry[target.key] = now()
            queue.append(target)
        }
        pump()
    }

    private func setNotice(_ message: String?, for provider: LensProvider) {
        guard notices[provider] != message else { return }
        notices[provider] = message
        onNotices?(notices)
    }
}

/// The clients live state is read through right now; nil turns a provider off without a notice.
public struct LiveClients: Sendable {
    public var bitbucket: BitbucketClient?
    public var github: GitHubClient?

    public init(bitbucket: BitbucketClient?, github: GitHubClient?) {
        self.bitbucket = bitbucket
        self.github = github
    }
}
