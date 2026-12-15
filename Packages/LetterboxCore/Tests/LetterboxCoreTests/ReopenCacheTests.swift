import Foundation
import Testing
@testable import LetterboxCore

@MainActor
struct ReopenCacheTests {
    let t0 = Date.at("2026-12-15T08:00:00Z")

    @Test func cacheEvictsTheLeastRecentlyUsedPastItsCount() {
        var cache = ExpiringCache<String, Int>(countLimit: 2, lifetime: 60)
        cache.set(1, for: "a", now: t0)
        cache.set(2, for: "b", now: t0.addingTimeInterval(1))
        #expect(cache.value(for: "a", now: t0.addingTimeInterval(2)) == 1)
        cache.set(3, for: "c", now: t0.addingTimeInterval(3))
        #expect(cache.count == 2)
        #expect(cache.value(for: "b", now: t0.addingTimeInterval(4)) == nil)
        #expect(cache.value(for: "a", now: t0.addingTimeInterval(4)) == 1)
        #expect(cache.value(for: "c", now: t0.addingTimeInterval(4)) == 3)
    }

    @Test func cacheKeepsItsTotalCostUnderTheLimit() {
        var cache = ExpiringCache<String, String>(countLimit: 10, costLimit: 10, lifetime: 60) { $0.utf8.count }
        cache.set("aaaa", for: "a", now: t0)
        cache.set("bbbb", for: "b", now: t0.addingTimeInterval(1))
        cache.set("cccc", for: "c", now: t0.addingTimeInterval(2))
        #expect(cache.totalCost == 8)
        #expect(cache.value(for: "a", now: t0.addingTimeInterval(3)) == nil)
        cache.set(String(repeating: "x", count: 11), for: "big", now: t0.addingTimeInterval(3))
        #expect(cache.value(for: "big", now: t0.addingTimeInterval(3)) == nil)
        #expect(cache.totalCost == 8)
        cache.set("bb", for: "b", now: t0.addingTimeInterval(4))
        #expect(cache.totalCost == 6)
    }

    @Test func cacheEntriesExpireAfterTheirLastUse() {
        var cache = ExpiringCache<String, Int>(countLimit: 10, lifetime: 60)
        cache.set(1, for: "a", now: t0)
        cache.set(2, for: "b", now: t0)
        #expect(cache.value(for: "a", now: t0.addingTimeInterval(50)) == 1)
        #expect(cache.value(for: "a", now: t0.addingTimeInterval(100)) == 1)
        #expect(cache.value(for: "b", now: t0.addingTimeInterval(100)) == nil)
        cache.removeExpired(now: t0.addingTimeInterval(200))
        #expect(cache.count == 0)
    }

    @Test func shelfGivesAnItemBackOnlyForItsKeyAndInTime() {
        var shelf = ReuseShelf<String, Int>(limit: 2, lifetime: 90)
        #expect(shelf.put(1, for: "a", now: t0).isEmpty)
        #expect(shelf.put(2, for: "b", now: t0.addingTimeInterval(10)).isEmpty)
        #expect(shelf.put(3, for: "c", now: t0.addingTimeInterval(20)) == [1])
        #expect(shelf.take("a", now: t0.addingTimeInterval(20)) == nil)
        #expect(shelf.take("c", now: t0.addingTimeInterval(30)) == 3)
        #expect(shelf.take("c", now: t0.addingTimeInterval(30)) == nil)
        #expect(shelf.nextExpiry == t0.addingTimeInterval(100))
        #expect(shelf.take("b", now: t0.addingTimeInterval(100)) == nil)
        #expect(shelf.removeExpired(now: t0.addingTimeInterval(100)) == [2])
        #expect(shelf.count == 0)
    }

    @Test func shelfRecyclesTheOldestFirst() {
        var shelf = ReuseShelf<String, Int>(limit: 3, lifetime: 90)
        _ = shelf.put(1, for: "a", now: t0)
        _ = shelf.put(2, for: "b", now: t0)
        #expect(shelf.takeOldest() == 1)
        #expect(shelf.put(3, for: "b", now: t0) == [])
        #expect(shelf.count == 1)
        #expect(shelf.take("b", now: t0) == 3)
    }
}

@MainActor
struct ReaderReopenTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let clock = VirtualClock(Date.at("2026-12-15T08:00:00Z"))
    let services: MailServices
    let start = Date.at("2026-12-13T08:00:00Z")

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount(email)
        server.seed([
            FakeGmailServer.Message(id: "r1", threadID: "rt", labelIDs: ["INBOX"], from: "Ana <ana@example.com>", subject: "Plans", date: start, html: "<p>One</p>"),
            FakeGmailServer.Message(id: "r2", threadID: "rt", labelIDs: ["INBOX"], from: "Ana <ana@example.com>", subject: "Re: Plans", date: start.addingTimeInterval(60), html: "<p>Two</p>"),
            FakeGmailServer.Message(id: "o1", threadID: "ot", labelIDs: ["INBOX"], from: "Ben <ben@example.com>", subject: "Other", date: start.addingTimeInterval(120), text: "Other"),
        ], to: email)
    }

    func conversation(_ threadID: String) async throws -> Conversation {
        if try services.cache.messages().isEmpty {
            try tokens.setRefreshToken(server.issueRefreshToken(for: email), for: "personal")
            try await services.service(for: "personal", limit: 100).engine.sync()
        }
        return try #require(Conversation.build(from: try services.cache.messages(), labelID: "INBOX").first { $0.threadID == threadID })
    }

    /// Reads both cards of the thread and measures them, then opens another thread.
    func readThenLeave(_ reader: ReaderStore) async throws {
        reader.show(try await conversation("rt"))
        #expect(await waitUntil { reader.messages.count == 2 })
        reader.messages.forEach(reader.requestBody)
        #expect(await waitUntil { reader.bodies.values.allSatisfy { $0.loaded != nil } && reader.bodies.count == 2 })
        reader.setHeight(412, zoom: 0.8, for: "r2")
        reader.setHeight(96, for: "r1")
        reader.show(try await conversation("ot"))
    }

    @Test func reopeningAThreadFillsItsCardsAtOnce() async throws {
        let reader = ReaderStore(loader: services.bodyLoader, now: clock.now)
        try await readThenLeave(reader)
        #expect(reader.bodies["r2"] == nil)
        clock.advance(60)
        server.resetRequests()

        reader.show(try await conversation("rt"))
        #expect(reader.bodies["r2"]?.loaded?.rendered.html.contains("Two") == true)
        #expect(reader.heights["r2"] == 412)
        #expect(reader.zoom(for: "r2") == 0.8)
        #expect(await waitUntil { reader.messages.count == 2 })
        #expect(reader.bodies["r1"]?.loaded != nil)
        #expect(reader.heights["r1"] == 96)
        #expect(server.requestCount(pathContains: "/messages/") == 0)
    }

    @Test func bodiesExpireAfterTwoMinutesAndLayoutsAfterTen() async throws {
        let reader = ReaderStore(loader: services.bodyLoader, now: clock.now)
        try await readThenLeave(reader)
        clock.advance(121)
        reader.show(try await conversation("rt"))
        #expect(reader.bodies["r2"] == nil)
        #expect(reader.heights["r2"] == 412)

        reader.show(try await conversation("ot"))
        clock.advance(601)
        reader.show(try await conversation("rt"))
        #expect(reader.heights["r2"] == nil)
    }

    @Test func aNewPaletteDoesNotReuseOldBodies() async throws {
        let reader = ReaderStore(loader: services.bodyLoader, now: clock.now)
        try await readThenLeave(reader)
        reader.palette = ReaderPalette(text: "#ffffff", secondaryText: "#aaaaaa", accent: "#0a84ff", card: "#2c2c2e", background: "#1c1c1e", isDark: true)
        reader.show(try await conversation("rt"))
        #expect(reader.bodies["r2"] == nil)
        #expect(reader.heights["r2"] == 412)
    }
}
