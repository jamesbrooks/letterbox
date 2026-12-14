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
        #expect(await pacer.currentRate < 8000)
    }

    @Test func aLimitHitPausesEveryRequestForTheAccount() async throws {
        let clock = MutableClock(.at("2026-12-14T00:00:00Z"))
        let sleeps = RecordedSleeps()
        let pacer = RequestPacer(settings: RequestPacer.Settings(unitsPerSecond: 100, burst: 100), now: clock.now, sleep: { delay in
            sleeps.record(delay)
            clock.advance(delay)
        })
        try await pacer.acquire(10)
        await pacer.rateLimited(retryAfter: 5)
        async let a: Void = pacer.acquire(10)
        async let b: Void = pacer.acquire(10)
        _ = try await (a, b)
        #expect(sleeps.delays.first == 5)
        #expect(clock.now() >= .at("2026-12-14T00:00:05Z"))
        #expect(await pacer.currentRate == 50)

        await pacer.rateLimited(retryAfter: nil)
        await pacer.rateLimited(retryAfter: nil)
        let before = clock.now()
        try await pacer.acquire(1)
        #expect(clock.now().timeIntervalSince(before) >= 2)
        #expect(await pacer.currentRate == 20)
        for _ in 0 ..< 10 { await pacer.succeeded() }
        #expect(await pacer.currentRate == 30)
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
