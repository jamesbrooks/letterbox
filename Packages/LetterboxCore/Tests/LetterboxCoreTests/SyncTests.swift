import Foundation
import GRDB
import Synchronization
import Testing
@testable import LetterboxCore

struct SyncTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let cache: MailCache
    let client: GmailClient
    let base = Date.at("2026-12-14T00:00:00Z")

    init() throws {
        cache = try MailCache.inMemory()
        client = fakeAccount(server, email: email)
    }

    func engine(limit: Int = 1500, firstPage: Int = 25, pageSize: Int = 100) -> SyncEngine {
        SyncEngine(accountID: "personal", client: client, cache: cache, limit: limit, firstPageSize: firstPage, pageSize: pageSize, concurrency: 3)
    }

    func message(_ id: String, thread: String? = nil, labels: [String] = ["INBOX"], minutesAgo: Double) -> FakeGmailServer.Message {
        FakeGmailServer.Message(id: id, threadID: thread, labelIDs: labels, from: "Sender \(id) <\(id)@example.com>", subject: "Subject \(id)", date: base.addingTimeInterval(-minutesAgo * 60))
    }

    @Test func firstSyncPagesTheWindowInboxFirstAndStopsAtTheLimit() async throws {
        var seed: [FakeGmailServer.Message] = []
        for index in 0 ..< 30 { seed.append(message("i\(index)", minutesAgo: Double(index * 10))) }
        for index in 0 ..< 30 { seed.append(message("s\(index)", labels: ["SENT"], minutesAgo: Double(index * 10 + 5))) }
        seed.append(message("archived", labels: ["CATEGORY_PROMOTIONS"], minutesAgo: 1))
        server.seed(seed, to: email)

        let outcome = try await engine(limit: 40, firstPage: 5, pageSize: 10).sync()
        let threadLists = server.requests.filter { $0.url!.path.hasSuffix("/threads") }
        #expect(threadLists.first?.url?.query?.contains("labelIds=INBOX") == true)
        #expect(threadLists.dropFirst().allSatisfy { $0.url!.query!.contains("q=in:inbox") })
        #expect(threadLists.count == 1 + 4)

        let cached = try cache.messages()
        #expect(cached.count == 40)
        #expect(outcome == .refreshed(threads: 40))
        #expect(!cached.contains { $0.messageID == "archived" })
        #expect(cached.contains { $0.messageID == "i0" && $0.subject == "Subject i0" && $0.fromName == "Sender i0" })
        #expect(try cache.historyID(for: "personal") != nil)
        #expect(try cache.labels(for: "personal").contains { $0.id == "INBOX" })
    }

    @Test func threadsKeepAllTheirMessages() async throws {
        server.seed([
            message("a1", thread: "ta", minutesAgo: 30),
            message("a2", thread: "ta", labels: ["SENT"], minutesAgo: 20),
            message("a3", thread: "ta", labels: ["INBOX", "UNREAD"], minutesAgo: 10),
        ], to: email)
        try await engine().sync()
        #expect(try cache.thread("ta", accountID: "personal").map(\.messageID) == ["a1", "a2", "a3"])
    }

    @Test func historyAppliesAddsDeletesAndLabelChanges() async throws {
        server.seed([message("m1", labels: ["INBOX", "UNREAD"], minutesAgo: 30), message("m2", minutesAgo: 20), message("m3", minutesAgo: 10)], to: email)
        let engine = engine()
        try await engine.sync()
        server.resetRequests()

        server.add(message("m4", labels: ["INBOX", "UNREAD"], minutesAgo: 1), to: email)
        server.add(message("m2r", thread: "m2", labels: ["SENT"], minutesAgo: 2), to: email)
        server.add(message("spam", labels: ["SPAM"], minutesAgo: 1), to: email)
        server.changeLabels("m1", in: email, removing: ["UNREAD"])
        server.changeLabels("m3", in: email, adding: ["STARRED"])
        server.delete("m2r", in: email)
        server.delete("m3", in: email)

        let outcome = try await engine.sync()
        #expect(outcome == .incremental(changedThreads: 2, deletedMessages: 2))
        let cached = Dictionary(uniqueKeysWithValues: try cache.messages().map { ($0.messageID, $0) })
        #expect(Set(cached.keys) == ["m1", "m2", "m4"])
        #expect(cached["m1"]?.isUnread == false)
        #expect(cached["m4"]?.isUnread == true)
        #expect(server.requestCount(pathContains: "/threads/") == 2)
        #expect(server.requestCount(pathContains: "/threads/spam") == 0)
        #expect(try cache.historyID(for: "personal") == "1010")
    }

    @Test func anUpdatedDraftNeverLeavesTheCacheWithoutADraft() async throws {
        server.seed([message("d1", labels: ["DRAFT"], minutesAgo: 5)], to: email)
        server.registerDraft(messageID: "d1", in: email)
        let engine = engine()
        try await engine.sync()
        _ = try await client.updateDraft(id: "d-d1", raw: Data("Subject: Edited\r\n\r\nHi".utf8), threadID: nil)

        let draftCounts = Mutex<[Int]>([])
        let observer = DatabaseRegionObservation(tracking: CachedMessage.all()).start(in: cache.writer, onError: { _ in }) { db in
            let count = (try? CachedMessage.fetchAll(db).filter { $0.has("DRAFT") }.count) ?? 0
            draftCounts.withLock { $0.append(count) }
        }
        try await engine.sync()
        observer.cancel()

        #expect(!draftCounts.withLock { $0 }.isEmpty)
        #expect(draftCounts.withLock { $0 }.allSatisfy { $0 == 1 })
        #expect(try cache.messages().filter { $0.has("DRAFT") }.map(\.subject) == ["Edited"])
    }

    @Test func historyLabelAddedToUncachedMessageFetchesItsThread() async throws {
        server.seed([message("m1", minutesAgo: 30), message("old", labels: ["CATEGORY_PROMOTIONS"], minutesAgo: 5000)], to: email)
        let engine = engine()
        try await engine.sync()
        server.changeLabels("old", in: email, adding: ["STARRED"])
        try await engine.sync()
        #expect(try cache.message("old", accountID: "personal")?.has("STARRED") == true)
    }

    @Test func historyPagesAreFollowed() async throws {
        server.seed([message("m1", minutesAgo: 30)], to: email)
        server.historyPageSize = 2
        let engine = engine()
        try await engine.sync()
        for index in 0 ..< 5 { server.add(message("n\(index)", minutesAgo: Double(index)), to: email) }
        try await engine.sync()
        #expect(try cache.messages().count == 6)
        #expect(server.requestCount(pathContains: "/history") == 3)
    }

    @Test func expiredHistoryRefreshesTheWindowWithoutWiping() async throws {
        server.seed((0 ..< 6).map { message("m\($0)", minutesAgo: Double($0 * 10)) }, to: email)
        let engine = engine()
        try await engine.sync()

        server.changeLabels("m0", in: email, adding: ["UNREAD"])
        server.changeLabels("m5", in: email, removing: ["INBOX"])
        server.expireHistory(for: email)
        server.resetRequests()

        let outcome = try await engine.sync()
        #expect(outcome == .refreshed(threads: 5))
        #expect(server.requestCount(pathContains: "/history") == 1)
        #expect(server.requestCount(pathContains: "/threads/") == 1)
        let cached = Dictionary(uniqueKeysWithValues: try cache.messages().map { ($0.messageID, $0) })
        #expect(Set(cached.keys) == ["m0", "m1", "m2", "m3", "m4"])
        #expect(cached["m0"]?.isUnread == true)
    }

    @Test func expiredHistoryRefetchesKeptThreadsOutsideTheWindow() async throws {
        server.seed([message("m0", minutesAgo: 10), message("filed", minutesAgo: 20), message("gone", minutesAgo: 30)], to: email)
        let engine = engine()
        try await engine.sync()
        try cache.markOpened(threadID: "filed", accountID: "personal")
        try cache.markOpened(threadID: "gone", accountID: "personal")

        server.changeLabels("filed", in: email, adding: ["Label_1"], removing: ["INBOX"])
        server.delete("gone", in: email)
        server.expireHistory(for: email)
        server.resetRequests()

        #expect(try await engine.sync() == .refreshed(threads: 1))
        #expect(server.requestCount(pathContains: "/threads/") == 2)
        let cached = Dictionary(uniqueKeysWithValues: try cache.messages().map { ($0.messageID, $0) })
        #expect(Set(cached.keys) == ["m0", "filed"])
        #expect(cached["filed"]?.labelIDs == ["Label_1"])
        #expect(MailSnapshot(messages: try cache.messages()).conversations(.inbox, accountID: nil).map(\.threadID) == ["m0"])
    }

    @Test func pruneKeepsNewestThreadsWithinTheLimit() throws {
        let threads = (0 ..< 5).map { index in
            GmailThread(id: "t\(index)", historyId: "1", snippet: nil, messages: [
                GmailMessage(id: "m\(index)", threadId: "t\(index)", labelIds: ["INBOX"], internalDate: String(1000 * index)),
            ])
        }
        try cache.replaceThreads(threads + [GmailThread(id: "x", historyId: "1", snippet: nil, messages: [GmailMessage(id: "x", threadId: "x", labelIds: ["TRASH"], internalDate: "9999")])], for: "personal")
        try cache.prune(accountID: "personal", limit: 3)
        #expect(Set(try cache.messages().map(\.messageID)) == ["m4", "m3", "m2"])
    }
}

struct SchedulerTests {
    actor Gate {
        var runs = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
        func enter() async {
            runs += 1
            await withCheckedContinuation { waiters.append($0) }
        }
        func releaseAll() {
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
        var waiting: Int { waiters.count }
    }

    @Test func burstsCoalesceIntoOneFollowUpRun() async throws {
        let gate = Gate()
        let scheduler = SyncScheduler { await gate.enter() }
        await scheduler.request()
        while await gate.waiting == 0 { await Task.yield() }
        for _ in 0 ..< 10 { await scheduler.request() }
        await gate.releaseAll()
        while await gate.runs < 2 { await Task.yield() }
        while await gate.waiting == 0 { await Task.yield() }
        await gate.releaseAll()
        await scheduler.waitUntilIdle()
        #expect(await gate.runs == 2)

        await scheduler.request()
        while await gate.waiting == 0 { await Task.yield() }
        await gate.releaseAll()
        await scheduler.waitUntilIdle()
        #expect(await gate.runs == 3)
    }
}

struct BodyCacheTests {
    @Test func evictsLeastRecentlyOpenedBodiesBeyondTheLimit() throws {
        let cache = try MailCache.inMemory()
        let start = Date.at("2026-12-14T00:00:00Z")
        func body(_ id: String, minutes: Double) -> CachedBody {
            CachedBody(accountID: "a", messageID: id, html: String(repeating: "x", count: 400), text: nil, attachments: [], inlineImages: [:], lastAccess: start.addingTimeInterval(minutes * 60))
        }
        try cache.storeBody(body("one", minutes: 0), limitBytes: 1000)
        try cache.storeBody(body("two", minutes: 1), limitBytes: 1000)
        _ = try cache.body(messageID: "one", accountID: "a", touching: start.addingTimeInterval(120))
        try cache.storeBody(body("three", minutes: 3), limitBytes: 1000)
        #expect(try cache.body(messageID: "two", accountID: "a") == nil)
        #expect(try cache.body(messageID: "one", accountID: "a") != nil)
        #expect(try cache.body(messageID: "three", accountID: "a") != nil)
        #expect(try cache.bodyCacheSize() == 800)

        try cache.storeBody(CachedBody(accountID: "a", messageID: "huge", html: String(repeating: "y", count: 5000), text: nil, attachments: [], inlineImages: [:], lastAccess: start.addingTimeInterval(600)), limitBytes: 1000)
        #expect(try cache.body(messageID: "huge", accountID: "a") != nil)
        #expect(try cache.bodyCacheSize() == 5000)
    }

    @Test func imageAllowancesPersist() throws {
        let cache = try MailCache.inMemory()
        #expect(try cache.isImageAllowed("sender:a@example.com") == false)
        try cache.allowImages("sender:a@example.com")
        try cache.allowImages("sender:a@example.com")
        #expect(try cache.isImageAllowed("sender:a@example.com"))
    }
}

@Test func aCacheMigratedByANewerBuildStartsAgain() throws {
    let queue = try DatabaseQueue()
    _ = try MailCache(writer: queue)
    try queue.write { db in
        try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES ('v99-from-a-newer-build')")
        try db.execute(sql: "CREATE TABLE extra(id INTEGER)")
    }
    _ = try MailCache(writer: queue)
    let extra = try queue.read { try $0.tableExists("extra") }
    let applied = try queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations") }
    #expect(!extra)
    #expect(!applied.contains("v99-from-a-newer-build"))
}
