import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct UnreadCountTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let cache: MailCache
    let client: GmailClient

    init() throws {
        cache = try MailCache.inMemory()
        client = fakeAccount(server, email: email)
        server.seed([
            FakeGmailServer.Message(id: "a1", threadID: "ta", labelIDs: ["INBOX", "UNREAD"]),
            FakeGmailServer.Message(id: "a2", threadID: "ta", labelIDs: ["INBOX", "UNREAD"]),
            FakeGmailServer.Message(id: "b1", threadID: "tb", labelIDs: ["INBOX", "UNREAD"]),
            FakeGmailServer.Message(id: "c1", threadID: "tc", labelIDs: ["INBOX"]),
            FakeGmailServer.Message(id: "d1", threadID: "td", labelIDs: ["CATEGORY_PROMOTIONS", "UNREAD"]),
            FakeGmailServer.Message(id: "e1", threadID: "te", labelIDs: ["INBOX", "UNREAD", "TRASH"]),
        ], to: email)
    }

    func engine() -> SyncEngine {
        SyncEngine(accountID: "personal", client: client, cache: cache, limit: 1500)
    }

    func count() throws -> Int {
        try cache.writer.read { db in try MailCache.inboxUnread(db, accountID: "personal") }
    }

    func target(_ thread: String, _ newest: String) -> ActionTarget {
        ActionTarget(accountID: "personal", threadID: thread, newestMessageID: newest)
    }

    func pausedQueue() -> ActionQueue {
        ActionQueue(cache: cache, clients: { _ in nil })
    }

    @Test func syncTakesGmailsConversationCount() async throws {
        try await engine().sync()
        #expect(try count() == 2)
        server.add(FakeGmailServer.Message(id: "f1", threadID: "tf", labelIDs: ["INBOX", "UNREAD"]), to: email)
        try await engine().sync()
        #expect(try count() == 3)
    }

    @Test func everyActionTypeAdjustsTheCountAtOnce() async throws {
        try await engine().sync()
        let queue = pausedQueue()
        let read = try #require(try await queue.enqueue(.markRead, targets: [target("ta", "a2")]))
        #expect(try count() == 1)
        try await queue.enqueue(.markUnread, targets: [target("tc", "c1")])
        #expect(try count() == 2)
        try await queue.enqueue(.archive, targets: [target("tc", "c1")])
        #expect(try count() == 1)
        try await queue.enqueue(.delete, targets: [target("tb", "b1")])
        #expect(try count() == 0)
        _ = try await queue.undo(read)
        #expect(try count() == 1)
        try await queue.enqueue(.move(to: "Label_1", from: "INBOX"), targets: [target("ta", "a2")])
        #expect(try count() == 0)
        try await queue.enqueue(.move(to: "INBOX", from: nil), targets: [target("tc", "c1")])
        #expect(try count() == 1)
    }

    @Test func gmailsCountOverridesADriftedLocalCount() async throws {
        try await engine().sync()
        try await cache.writer.write { db in
            try db.execute(sql: "UPDATE message SET labelIDs = '[\"INBOX\",\"UNREAD\"]' WHERE messageID = 'c1'")
        }
        server.add(FakeGmailServer.Message(id: "old", threadID: "old", labelIDs: ["INBOX", "UNREAD"], date: .at("2020-01-01T00:00:00Z")), to: email)
        try await engine().refreshUnreadCount()
        #expect(try count() == 3)
    }

    @Test func pendingThenSentActionsAreNotCountedTwice() async throws {
        let engine = engine()
        try await engine.sync()
        let client = client
        let queue = ActionQueue(cache: cache, clients: { _ in client })
        try await queue.enqueue(.markRead, targets: [target("tb", "b1")])
        #expect(try count() == 1)
        await queue.drain()
        #expect(try cache.pendingActions().isEmpty)
        #expect(try count() == 1)
        try await engine.sync()
        #expect(try count() == 1)
        #expect(try await cache.writer.read { db in try PendingAction.fetchCount(db) } == 0)
    }

    @Test func pendingActionSurvivesASyncWithoutDoubleCounting() async throws {
        let engine = engine()
        try await engine.sync()
        try await pausedQueue().enqueue(.archive, targets: [target("ta", "a2")])
        server.changeLabels("c1", in: email, adding: ["UNREAD"])
        try await engine.sync()
        #expect(try count() == 2)
    }

    @MainActor
    @Test func twoAccountsAreSummedForTheUnifiedInbox() async throws {
        server.addAccount("work@example.com")
        server.seed([FakeGmailServer.Message(id: "w1", labelIDs: ["INBOX", "UNREAD"])], to: "work@example.com")
        let tokens = MemoryTokenStore()
        try tokens.setRefreshToken(server.issueRefreshToken(for: email), for: "personal")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
        let pacing = VirtualClock()
        let services = MailServices(cache: cache, transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        var config = AppConfig()
        config.accounts = [
            AppConfig.Account(id: "personal", name: "Personal", gmail: email),
            AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com"),
        ]
        let store = MailStore(services: services)
        store.apply(config)
        for _ in 0 ..< 300 where store.inboxUnread != ["personal": 2, "work": 1] {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.inboxUnreadTotal == 3)
        #expect(store.unreadCount(.inbox) == 3)
        #expect(store.unreadCount(.inbox, accountID: "work") == 1)
        #expect(store.listUnread == 3)
    }
}
