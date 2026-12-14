import Foundation

public struct PushStatus: Equatable, Sendable {
    public enum State: Equatable, Sendable { case off, connecting, healthy, degraded }

    public var state: State
    public var detail: String

    public init(_ state: State, _ detail: String) {
        self.state = state
        self.detail = detail
    }

    public static let disabled = PushStatus(.off, "Push is turned off in config.toml; checking every few minutes.")
}

/// A signed-in account Letterbox keeps a Gmail watch on.
public struct PushAccount: Sendable {
    public var id: String
    public var name: String
    public var gmail: String
    public var client: GmailClient

    public init(id: String, name: String, gmail: String, client: GmailClient) {
        self.id = id
        self.name = name
        self.gmail = gmail
        self.client = client
    }
}

/// Sets up Pub/Sub, keeps each account's Gmail watch fresh, and pulls notices, triggering that account's sync for each.
public actor PushCoordinator {
    public struct Timing: Sendable {
        public var firstBackoff: TimeInterval = 2
        public var maxBackoff: TimeInterval = 300
        /// How long to wait before retrying setup or a watch that failed while pulls still work.
        public var retryFailedSetup: TimeInterval = 600
        /// An empty pull faster than this is followed by `emptyPause`, so a server that answers at once can't spin the loop.
        public var quickEmptyPull: TimeInterval = 2
        public var emptyPause: TimeInterval = 5

        public init() {}
    }

    private let setup: PushSetup
    private let cache: MailCache
    private let trigger: @Sendable (String) -> Void
    private let report: @Sendable (PushStatus) -> Void
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let timing: Timing

    private var accounts: [PushAccount] = []
    private var loop: Task<Void, Never>?
    private var isSetUp = false
    private var nextSetupAttempt = Date.distantPast
    private var setupProblem: String?
    private var watchProblems: [String: String] = [:]
    private var watchRetryAt: [String: Date] = [:]
    private var pullProblem: String?
    private var hasPulled = false
    public private(set) var failures = 0
    private var lastStatus: PushStatus?

    public init(setup: PushSetup, cache: MailCache, timing: Timing = Timing(), now: @escaping @Sendable () -> Date = { .now }, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }, trigger: @escaping @Sendable (String) -> Void, report: @escaping @Sendable (PushStatus) -> Void) {
        self.setup = setup
        self.cache = cache
        self.timing = timing
        self.now = now
        self.sleep = sleep
        self.trigger = trigger
        self.report = report
    }

    public var isRunning: Bool { loop != nil }

    public func setAccounts(_ accounts: [PushAccount]) {
        self.accounts = accounts
        watchProblems = watchProblems.filter { id, _ in accounts.contains { $0.id == id } }
    }

    public func start() {
        guard loop == nil else { return }
        publish()
        loop = Task { await self.run() }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Restarts at once with the backoff cleared; used after wake and when the network returns.
    public func restart() {
        stop()
        failures = 0
        watchRetryAt = [:]
        nextSetupAttempt = .distantPast
        start()
    }

    public func networkChanged(available: Bool) {
        if available {
            restart()
        } else {
            stop()
            pullProblem = "Offline; push resumes when the network is back."
            publish()
        }
    }

    private func run() async {
        while !Task.isCancelled {
            let delay = await cycle()
            guard !Task.isCancelled else { return }
            if delay > 0 { try? await sleep(delay) }
        }
    }

    /// One pass: setup if needed, renew due watches, one pull. Returns how long to wait before the next pass.
    @discardableResult
    public func cycle() async -> TimeInterval {
        if !isSetUp && now() >= nextSetupAttempt {
            do {
                try await setup.ensure()
                isSetUp = true
                setupProblem = nil
            } catch is CancellationError {
                return 0
            } catch {
                nextSetupAttempt = now().addingTimeInterval(timing.retryFailedSetup)
                setupProblem = "Couldn't set up Pub/Sub: \(error.localizedDescription)"
                Log.push.error("\(self.setupProblem ?? "", privacy: .public)")
            }
        }
        await renewWatches()
        let started = now()
        if isSetUp && !hasPulled && failures == 0 {
            hasPulled = true
            publish()
        }
        do {
            let received = try await setup.client.pull(setup.resources.subscription)
            failures = 0
            pullProblem = nil
            hasPulled = true
            publish()
            try await handle(received)
            if received.isEmpty && now().timeIntervalSince(started) < timing.quickEmptyPull { return timing.emptyPause }
            return 0
        } catch is CancellationError {
            return 0
        } catch {
            if Task.isCancelled { return 0 }
            failures += 1
            if case PubSubError.notFound = error {
                isSetUp = false
                nextSetupAttempt = .distantPast
            }
            pullProblem = "Can't reach Pub/Sub: \(error.localizedDescription)"
            Log.push.error("Pull failed (\(self.failures)): \(error.localizedDescription, privacy: .public)")
            publish()
            return backoff(failures)
        }
    }

    public func backoff(_ failures: Int) -> TimeInterval {
        min(timing.firstBackoff * pow(2, Double(max(failures - 1, 0))), timing.maxBackoff)
    }

    func handle(_ received: [ReceivedMessage]) async throws {
        guard !received.isEmpty else { return }
        var triggered: [String] = []
        for item in received {
            guard let notice = GmailPushNotice(base64: item.message.data) else {
                Log.push.info("Ignoring a Pub/Sub message that isn't a Gmail notice")
                continue
            }
            guard let account = accounts.first(where: { $0.gmail.caseInsensitiveCompare(notice.emailAddress) == .orderedSame }) else {
                Log.push.info("Ignoring a notice for an address Letterbox doesn't sync")
                continue
            }
            if !triggered.contains(account.id) { triggered.append(account.id) }
        }
        for id in triggered { trigger(id) }
        try await setup.client.acknowledge(setup.resources.subscription, ackIDs: received.map(\.ackId))
    }

    public func renewWatches() async {
        let topic = setup.resources.topic
        for account in accounts {
            let current = now()
            if let retry = watchRetryAt[account.id], retry > current { continue }
            let state = try? cache.watchState(for: account.id)
            guard WatchSchedule.needsRenewal(state, topic: topic, now: current) else { continue }
            do {
                let response = try await account.client.watch(topic: topic)
                let expiration = response.expirationDate ?? current.addingTimeInterval(7 * 24 * 3600)
                try cache.setWatchState(WatchState(topic: topic, renewedAt: current, expiration: expiration), for: account.id)
                watchProblems[account.id] = nil
                watchRetryAt[account.id] = nil
                Log.push.info("Renewed the Gmail watch for \(account.id, privacy: .public)")
            } catch is CancellationError {
                return
            } catch {
                watchProblems[account.id] = "Couldn't watch \(account.name): \(error.localizedDescription)"
                watchRetryAt[account.id] = current.addingTimeInterval(timing.retryFailedSetup)
                Log.push.error("Watch failed for \(account.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        publish()
    }

    public var status: PushStatus {
        if let pullProblem { return PushStatus(.degraded, "\(pullProblem) Checking every few minutes instead.") }
        if let setupProblem { return PushStatus(.degraded, setupProblem) }
        if let problem = accounts.compactMap({ watchProblems[$0.id] }).first { return PushStatus(.degraded, problem) }
        if !hasPulled { return PushStatus(.connecting, "Connecting to Google Pub/Sub…") }
        return PushStatus(.healthy, "Push is on: new mail arrives as it lands.")
    }

    private func publish() {
        let status = status
        guard status != lastStatus else { return }
        lastStatus = status
        report(status)
    }
}
