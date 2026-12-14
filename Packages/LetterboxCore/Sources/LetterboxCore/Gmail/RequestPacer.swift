import Foundation

/// Gmail's per-method quota units (developers.google.com/workspace/gmail/api/reference/quota).
public enum GmailQuota {
    /// Google allows 250 units per user per second.
    public static let perUserPerSecond = 250.0

    public static func cost(method: String, path: String) -> Double {
        let parts = path.split(separator: "/").map(String.init)
        guard let users = parts.firstIndex(of: "me") else { return 5 }
        let resource = Array(parts[(users + 1)...])
        let post = method == "POST"
        switch (resource.first, resource.count) {
        case ("profile", _), ("labels", _): return 1
        case ("history", _): return 2
        case ("watch", _), ("stop", _): return 100
        case ("threads", 1): return 10
        case ("threads", 2): return 10
        case ("threads", _): return 10
        case ("messages", 1): return post ? 25 : 5
        case ("messages", 2) where resource[1] == "batchModify": return 50
        case ("messages", 2) where resource[1] == "send": return 100
        case ("messages", _): return 5
        case ("drafts", _): return method == "PUT" ? 15 : method == "GET" ? 5 : 10
        default: return 5
        }
    }

    /// A log-safe name for a call, without ids: "GET threads/{id}".
    public static func operation(method: String, path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard let users = parts.firstIndex(of: "me") else { return method }
        let resource = parts[(users + 1)...].enumerated().map { $0.offset % 2 == 1 && !["batchModify", "send", "modify", "trash", "untrash", "attachments"].contains($0.element) ? "{id}" : $0.element }
        return "\(method) \(resource.joined(separator: "/"))"
    }
}

/// Small, user-facing calls (history, labels, watch, actions, bodies) go first; the window fill runs as background.
public enum RequestPriority: Sendable {
    case interactive, background
}

/// Which of Gmail's per-user limits a reply says was hit.
public enum RateLimitKind: Sendable, Equatable {
    case concurrency, rate
}

/// Per-account gate for every Gmail call: a cap on requests in flight plus a token bucket in Gmail quota units.
/// A limit reply pauses the whole account once per pause window, however many requests were already in flight.
public actor RequestPacer {
    public struct Settings: Sendable {
        public var unitsPerSecond: Double
        public var burst: Double
        public var minimumUnitsPerSecond: Double
        public var maxPause: TimeInterval
        public var maxInFlight: Int
        public var minimumInFlight: Int
        /// Quota units background requests leave in the bucket for interactive ones.
        public var reservedUnits: Double

        public init(unitsPerSecond: Double = 150, burst: Double = 250, minimumUnitsPerSecond: Double = 40, maxPause: TimeInterval = 32, maxInFlight: Int = 4, minimumInFlight: Int = 2, reservedUnits: Double = 30) {
            self.unitsPerSecond = unitsPerSecond
            self.burst = burst
            self.minimumUnitsPerSecond = minimumUnitsPerSecond
            self.maxPause = maxPause
            self.maxInFlight = maxInFlight
            self.minimumInFlight = minimumInFlight
            self.reservedUnits = reservedUnits
        }
    }

    /// Proof of a granted slot; hand it back through `succeeded`, `rateLimited` or `failed`.
    public struct Permit: Sendable {
        let epoch: Int
    }

    private struct Waiter {
        var id: Int
        var priority: RequestPriority
        var continuation: CheckedContinuation<Void, any Error>
    }

    private let settings: Settings
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var rate: Double
    private var tokens: Double
    private var updated: Date
    private var pausedUntil: Date = .distantPast
    private var strikes = 0
    private var epoch = 0
    private var cap: Int
    private var inFlight = 0
    private var successesSinceCut = 0
    private var waiters: [Waiter] = []
    private var nextWaiterID = 0
    public private(set) var limitHits = 0
    public private(set) var escalations = 0
    public private(set) var peakInFlight = 0

    public init(settings: Settings = Settings(), now: @escaping @Sendable () -> Date = { .now }, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.settings = settings
        self.now = now
        self.sleep = sleep
        rate = settings.unitsPerSecond
        tokens = settings.burst
        updated = now()
        cap = settings.maxInFlight
    }

    public var currentRate: Double { rate }
    public var currentMaxInFlight: Int { cap }
    public var pausedUntilDate: Date { pausedUntil }
    var queuedCount: Int { waiters.count }

    /// Waits for a free slot and `units` of quota, then spends them.
    public func acquire(_ units: Double, priority: RequestPriority = .interactive) async throws -> Permit {
        try await takeSlot(priority)
        do {
            try await waitForQuota(units, priority: priority)
        } catch {
            release()
            throw error
        }
        return Permit(epoch: epoch)
    }

    public func succeeded(_ permit: Permit) {
        release()
        if permit.epoch == epoch { strikes = 0 }
        if rate < settings.unitsPerSecond {
            rate = min(rate + settings.unitsPerSecond * 0.01, settings.unitsPerSecond)
        }
        successesSinceCut += 1
        if cap < settings.maxInFlight && successesSinceCut >= 25 {
            cap += 1
            successesSinceCut = 0
            dispatchWaiters()
        }
    }

    public func failed(_ permit: Permit) {
        release()
    }

    /// Gmail said slow down. Only a request sent since the latest pause began escalates; earlier ones just wait it out.
    public func rateLimited(_ permit: Permit, kind: RateLimitKind, retryAfter: TimeInterval?) {
        release()
        limitHits += 1
        guard permit.epoch == epoch else { return }
        epoch += 1
        escalations += 1
        strikes += 1
        successesSinceCut = 0
        let backoff = min(pow(2, Double(strikes - 1)), settings.maxPause)
        let pause = max(retryAfter ?? 0, backoff)
        pausedUntil = max(pausedUntil, now().addingTimeInterval(pause))
        switch kind {
        case .concurrency: cap = max(cap - 1, settings.minimumInFlight)
        case .rate: rate = max(rate / 2, settings.minimumUnitsPerSecond)
        }
        Log.sync.info("Gmail rate limit hit; pausing \(pause, format: .fixed(precision: 1)) s at \(self.rate, format: .fixed(precision: 0)) units/s, \(self.cap) in flight")
    }

    private func canStart(_ priority: RequestPriority) -> Bool {
        switch priority {
        case .interactive: inFlight < cap
        case .background: inFlight < max(cap - 1, 1)
        }
    }

    private func takeSlot(_ priority: RequestPriority) async throws {
        let blocked = priority == .interactive ? waiters.contains { $0.priority == .interactive } : !waiters.isEmpty
        if !blocked && canStart(priority) {
            start()
            return
        }
        let id = nextWaiterID
        nextWaiterID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: id, priority: priority, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func start() {
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
    }

    private func release() {
        inFlight -= 1
        dispatchWaiters()
    }

    private func dispatchWaiters() {
        while let index = waiters.firstIndex(where: { $0.priority == .interactive }) ?? waiters.indices.first, canStart(waiters[index].priority) {
            start()
            waiters.remove(at: index).continuation.resume()
        }
    }

    private func waitForQuota(_ units: Double, priority: RequestPriority) async throws {
        let needed = priority == .background ? min(units + settings.reservedUnits, settings.burst) : units
        while true {
            try Task.checkCancellation()
            let current = now()
            if pausedUntil > current {
                let pauseEpoch = epoch
                try await sleep(pausedUntil.timeIntervalSince(current))
                if pauseEpoch == epoch { pausedUntil = .distantPast }
                continue
            }
            refill(at: current)
            if tokens >= needed {
                tokens -= units
                return
            }
            try await sleep((needed - tokens) / rate)
        }
    }

    private func refill(at date: Date) {
        tokens = min(tokens + date.timeIntervalSince(updated) * rate, settings.burst)
        updated = date
    }
}
