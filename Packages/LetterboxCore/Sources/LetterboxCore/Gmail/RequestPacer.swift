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
        case ("drafts", _): return post ? 10 : 5
        default: return 5
        }
    }
}

/// Token bucket in Gmail quota units, one per account. A rate-limit reply pauses every request for that account,
/// halves the rate, and the rate creeps back as requests succeed.
public actor RequestPacer {
    public struct Settings: Sendable {
        public var unitsPerSecond: Double
        public var burst: Double
        public var minimumUnitsPerSecond: Double
        public var maxPause: TimeInterval

        public init(unitsPerSecond: Double = 150, burst: Double = 250, minimumUnitsPerSecond: Double = 20, maxPause: TimeInterval = 64) {
            self.unitsPerSecond = unitsPerSecond
            self.burst = burst
            self.minimumUnitsPerSecond = minimumUnitsPerSecond
            self.maxPause = maxPause
        }
    }

    private let settings: Settings
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var rate: Double
    private var tokens: Double
    private var updated: Date
    private var pausedUntil: Date = .distantPast
    private var strikes = 0
    public private(set) var limitHits = 0

    public init(settings: Settings = Settings(), now: @escaping @Sendable () -> Date = { .now }, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.settings = settings
        self.now = now
        self.sleep = sleep
        rate = settings.unitsPerSecond
        tokens = settings.burst
        updated = now()
    }

    public var currentRate: Double { rate }

    /// Waits until `units` of quota are available, then spends them.
    public func acquire(_ units: Double) async throws {
        while true {
            let current = now()
            if pausedUntil > current {
                let generation = limitHits
                try await sleep(pausedUntil.timeIntervalSince(current))
                if generation == limitHits { pausedUntil = .distantPast }
                continue
            }
            refill(at: current)
            if tokens >= units {
                tokens -= units
                return
            }
            try await sleep((units - tokens) / rate)
        }
    }

    /// Gmail said slow down: pause the whole account and lower the rate.
    public func rateLimited(retryAfter: TimeInterval?) {
        limitHits += 1
        strikes += 1
        let backoff = min(pow(2, Double(strikes - 1)), settings.maxPause)
        let pause = max(retryAfter ?? 0, backoff)
        pausedUntil = max(pausedUntil, now().addingTimeInterval(pause))
        rate = max(rate / 2, settings.minimumUnitsPerSecond)
        Log.sync.info("Gmail rate limit hit; pausing \(pause, format: .fixed(precision: 1)) s at \(self.rate, format: .fixed(precision: 0)) units/s")
    }

    public func succeeded() {
        strikes = 0
        if rate < settings.unitsPerSecond {
            rate = min(rate + settings.unitsPerSecond * 0.01, settings.unitsPerSecond)
        }
    }

    private func refill(at date: Date) {
        tokens = min(tokens + date.timeIntervalSince(updated) * rate, settings.burst)
        updated = date
    }
}
