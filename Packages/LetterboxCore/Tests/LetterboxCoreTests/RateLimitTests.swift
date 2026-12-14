import Foundation
import Testing
@testable import LetterboxCore

struct RateLimitTests {
    func seed(_ server: FakeGmailServer, _ email: String, threads: Int) {
        server.addAccount(email)
        server.issueRefreshToken(for: email)
        let now = Date.now
        server.seed((0 ..< threads).map { index in
            FakeGmailServer.Message(id: "\(email)-\(index)", labelIDs: index % 5 == 0 ? ["SENT"] : ["INBOX"], date: now.addingTimeInterval(Double(-index * 600)))
        }, to: email)
    }

    func engine(_ server: FakeGmailServer, _ email: String, cache: MailCache, pacer: RequestPacer.Settings, limit: Int) -> (SyncEngine, RequestPacer) {
        let pacer = RequestPacer(settings: pacer)
        let client = GmailClient(transport: server, tokens: StaticToken(token: "access-\(email)"), retry: RetryPolicy(maxRetries: 8), pacer: pacer)
        return (SyncEngine(accountID: email, client: client, cache: cache, limit: limit), pacer)
    }

    @Test func quotaUnitsFollowGooglesTable() {
        #expect(GmailQuota.cost(method: "GET", path: "/gmail/v1/users/me/threads/abc") == 10)
        #expect(GmailQuota.cost(method: "GET", path: "/gmail/v1/users/me/threads") == 10)
        #expect(GmailQuota.cost(method: "GET", path: "/gmail/v1/users/me/messages/abc") == 5)
        #expect(GmailQuota.cost(method: "GET", path: "/gmail/v1/users/me/history") == 2)
        #expect(GmailQuota.cost(method: "GET", path: "/gmail/v1/users/me/labels") == 1)
        #expect(GmailQuota.cost(method: "GET", path: "/gmail/v1/users/me/profile") == 1)
        #expect(GmailQuota.cost(method: "POST", path: "/gmail/v1/users/me/messages/send") == 100)
        #expect(GmailQuota.cost(method: "POST", path: "/gmail/v1/users/me/messages/batchModify") == 50)
    }

    // Quotas are scaled up ten times so the test takes seconds; pace is about half the limit, as in the app (150 of 250).
    @Test func firstSyncOfTwoAccountsStaysUnderTheQuota() async throws {
        let server = FakeGmailServer()
        seed(server, "one@example.com", threads: 300)
        seed(server, "two@example.com", threads: 300)
        server.enforceQuota(unitsPerSecond: 2500)
        let cache = try MailCache.inMemory()
        let settings = RequestPacer.Settings(unitsPerSecond: 1200, burst: 1200, minimumUnitsPerSecond: 200)
        let (one, _) = engine(server, "one@example.com", cache: cache, pacer: settings, limit: 300)
        let (two, _) = engine(server, "two@example.com", cache: cache, pacer: settings, limit: 300)
        async let first = one.sync()
        async let second = two.sync()
        _ = try await (first, second)
        #expect(server.rateLimitErrors == 0)
        #expect(try cache.messages(accountIDs: ["one@example.com"]).count == 300)
        #expect(try cache.messages(accountIDs: ["two@example.com"]).count == 300)
        #expect(try cache.isWindowComplete(for: "one@example.com"))
    }

    @Test func aPaceThatIsTooFastAdaptsAndStillFinishes() async throws {
        let server = FakeGmailServer()
        seed(server, "fast@example.com", threads: 300)
        server.enforceQuota(unitsPerSecond: 2500)
        let cache = try MailCache.inMemory()
        let (engine, pacer) = engine(server, "fast@example.com", cache: cache, pacer: RequestPacer.Settings(unitsPerSecond: 8000, burst: 3000, minimumUnitsPerSecond: 200, maxPause: 1), limit: 300)
        try await engine.sync()
        #expect(try cache.messages().count == 300)
        #expect(server.rateLimitErrors > 0)
        #expect(server.rateLimitErrors < 20)
        #expect(await pacer.escalations > 0)
    }

    func clockedPacer(_ settings: RequestPacer.Settings) -> (RequestPacer, MutableClock, RecordedSleeps) {
        let clock = MutableClock(.at("2026-12-14T00:00:00Z"))
        let sleeps = RecordedSleeps()
        let pacer = RequestPacer(settings: settings, now: clock.now, sleep: { delay in
            sleeps.record(delay)
            clock.advance(delay)
        })
        return (pacer, clock, sleeps)
    }

    @Test func aLimitHitPausesEveryRequestForTheAccount() async throws {
        let (pacer, clock, sleeps) = clockedPacer(RequestPacer.Settings(unitsPerSecond: 100, burst: 100, minimumUnitsPerSecond: 20))
        let permit = try await pacer.acquire(10)
        await pacer.rateLimited(permit, kind: .rate, retryAfter: 5)
        async let a = pacer.acquire(10)
        async let b = pacer.acquire(10)
        let (first, second) = try await (a, b)
        await pacer.succeeded(first)
        await pacer.succeeded(second)
        #expect(sleeps.delays.first == 5)
        #expect(clock.now() >= .at("2026-12-14T00:00:05Z"))
        #expect(await pacer.currentRate == 52)
    }

    @Test func aBurstOfLimitRepliesEscalatesOnce() async throws {
        let (pacer, clock, _) = clockedPacer(RequestPacer.Settings(unitsPerSecond: 100, burst: 100, minimumUnitsPerSecond: 20, maxInFlight: 8))
        let start = clock.now()
        var permits: [RequestPacer.Permit] = []
        for _ in 0 ..< 6 { permits.append(try await pacer.acquire(10)) }
        for permit in permits { await pacer.rateLimited(permit, kind: .rate, retryAfter: nil) }
        #expect(await pacer.limitHits == 6)
        #expect(await pacer.escalations == 1)
        #expect(await pacer.currentRate == 50)
        #expect(await pacer.pausedUntilDate == start.addingTimeInterval(1))

        let after = try await pacer.acquire(10)
        #expect(clock.now() >= start.addingTimeInterval(1))
        await pacer.rateLimited(after, kind: .rate, retryAfter: nil)
        #expect(await pacer.escalations == 2)
        #expect(await pacer.currentRate == 25)
    }

    @Test func pausesDoubleUpToTheCapUnlessGoogleAsksForLonger() async throws {
        let (pacer, clock, _) = clockedPacer(RequestPacer.Settings(unitsPerSecond: 100, burst: 100))
        var pauses: [TimeInterval] = []
        for _ in 0 ..< 7 {
            let permit = try await pacer.acquire(1)
            await pacer.rateLimited(permit, kind: .concurrency, retryAfter: nil)
            pauses.append(await pacer.pausedUntilDate.timeIntervalSince(clock.now()))
        }
        #expect(pauses == [1, 2, 4, 8, 16, 32, 32])
        #expect(await pacer.currentMaxInFlight == 2)
        #expect(await pacer.currentRate == 100)
        let permit = try await pacer.acquire(1)
        await pacer.rateLimited(permit, kind: .rate, retryAfter: 120)
        #expect(await pacer.pausedUntilDate.timeIntervalSince(clock.now()) == 120)

        let next = try await pacer.acquire(1)
        await pacer.succeeded(next)
        let again = try await pacer.acquire(1)
        await pacer.rateLimited(again, kind: .rate, retryAfter: nil)
        #expect(await pacer.pausedUntilDate.timeIntervalSince(clock.now()) == 1)
    }

    @Test func concurrencyCapRecoversAfterSuccesses() async throws {
        let (pacer, _, _) = clockedPacer(RequestPacer.Settings(unitsPerSecond: 1000, burst: 1000, maxInFlight: 4))
        await pacer.rateLimited(try await pacer.acquire(1), kind: .concurrency, retryAfter: nil)
        #expect(await pacer.currentMaxInFlight == 3)
        for _ in 0 ..< 25 { await pacer.succeeded(try await pacer.acquire(1)) }
        #expect(await pacer.currentMaxInFlight == 4)
    }

    @Test func interactiveRequestsGetASlotWhileBackgroundWorkIsQueued() async throws {
        let pacer = RequestPacer(settings: RequestPacer.Settings(unitsPerSecond: 10_000, burst: 10_000, maxInFlight: 4))
        var held: [RequestPacer.Permit] = []
        for _ in 0 ..< 3 { held.append(try await pacer.acquire(10, priority: .background)) }
        let started = Locked(false)
        let queued = Task {
            let permit = try await pacer.acquire(10, priority: .background)
            started.withLock { $0 = true }
            await pacer.succeeded(permit)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(started.withLock { $0 } == false)
        let interactive = try await pacer.acquire(1, priority: .interactive)
        #expect(started.withLock { $0 } == false)
        await pacer.succeeded(interactive)
        try await Task.sleep(for: .milliseconds(50))
        #expect(started.withLock { $0 } == false)
        await pacer.succeeded(held.removeFirst())
        try await queued.value
        #expect(started.withLock { $0 })
        for permit in held { await pacer.succeeded(permit) }
    }

    // Gmail answers 429 "Too many concurrent requests for user" past a few requests in flight, whatever the units.
    @Test func firstSyncOfTwoAccountsStaysUnderTheConcurrencyLimit() async throws {
        let server = FakeGmailServer()
        seed(server, "one@example.com", threads: 200)
        seed(server, "two@example.com", threads: 200)
        server.enforceQuota(unitsPerSecond: 2500)
        server.enforceConcurrency(4, latency: 0.01)
        let cache = try MailCache.inMemory()
        let settings = RequestPacer.Settings(unitsPerSecond: 1200, burst: 1200, minimumUnitsPerSecond: 200)
        let (one, _) = engine(server, "one@example.com", cache: cache, pacer: settings, limit: 200)
        let (two, _) = engine(server, "two@example.com", cache: cache, pacer: settings, limit: 200)
        async let first = one.sync()
        async let second = two.sync()
        _ = try await (first, second)
        #expect(server.rateLimitErrors == 0)
        #expect(server.peakInFlight(for: "one@example.com") <= 4)
        #expect(try cache.messages(accountIDs: ["two@example.com"]).count == 200)
        #expect(try cache.isWindowComplete(for: "one@example.com"))
        #expect(try cache.isWindowComplete(for: "two@example.com"))
    }

    @Test func tooManyRequestsInFlightBacksOffAndFinishes() async throws {
        let server = FakeGmailServer()
        seed(server, "busy@example.com", threads: 200)
        server.enforceConcurrency(2, latency: 0.01)
        let cache = try MailCache.inMemory()
        let (engine, pacer) = engine(server, "busy@example.com", cache: cache, pacer: RequestPacer.Settings(unitsPerSecond: 10_000, burst: 10_000, maxPause: 0.2, maxInFlight: 6, minimumInFlight: 1), limit: 200)
        try await engine.sync()
        #expect(try cache.messages().count == 200)
        #expect(server.rateLimitErrors > 0)
        #expect(await pacer.escalations < server.rateLimitErrors)
    }

    @Test func watchAndHistoryGetThroughWhileTheFillRuns() async throws {
        let server = FakeGmailServer()
        seed(server, "me@example.com", threads: 300)
        server.enforceConcurrency(4, latency: 0.02)
        let cache = try MailCache.inMemory()
        let pacer = RequestPacer(settings: RequestPacer.Settings(unitsPerSecond: 10_000, burst: 10_000))
        let client = GmailClient(transport: server, tokens: StaticToken(token: "access-me@example.com"), retry: RetryPolicy(maxRetries: 8), pacer: pacer)
        let engine = SyncEngine(accountID: "me@example.com", client: client, cache: cache, limit: 300)
        let fill = Task { _ = try await engine.sync() }
        while server.requestCount(pathContains: "/threads/") < 40 { try await Task.sleep(for: .milliseconds(5)) }
        let profile = try await client.profile()
        let asked = Date.now
        _ = try await client.watch(topic: "projects/p/topics/t")
        _ = try await client.history(startHistoryID: profile.historyId)
        let waited = Date.now.timeIntervalSince(asked)
        #expect(try cache.isWindowComplete(for: "me@example.com") == false)
        try await fill.value
        #expect(waited < 0.25)
        #expect(server.rateLimitErrors == 0)
    }

    @Test func historyIDIsSavedAfterTheFirstInboxPageSoAnInterruptedFillResumes() async throws {
        let server = FakeGmailServer()
        seed(server, "me@example.com", threads: 60)
        let cache = try MailCache.inMemory()
        let client = GmailClient(transport: server, tokens: StaticToken(token: "access-me@example.com"), retry: RetryPolicy(sleep: { _ in }))
        let engine = SyncEngine(accountID: "personal", client: client, cache: cache, limit: 1500, firstPageSize: 10, pageSize: 20)
        server.failNext(pathContains: "/threads/me@example.com-30", status: 400)
        await #expect(throws: GmailError.self) { try await engine.sync() }
        #expect(try cache.historyID(for: "personal") != nil)
        #expect(try cache.isWindowComplete(for: "personal") == false)
        #expect(try cache.messages().count >= 10)

        server.add(FakeGmailServer.Message(id: "new", labelIDs: ["INBOX", "UNREAD"]), to: "me@example.com")
        try await engine.sync()
        #expect(try cache.messages().count == 61)
        #expect(try cache.isWindowComplete(for: "personal"))
    }
}
