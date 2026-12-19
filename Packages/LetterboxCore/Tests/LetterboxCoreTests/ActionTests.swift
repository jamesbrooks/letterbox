import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct ActionTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let cache: MailCache
    let client: GmailClient
    let clock = MutableClock(.at("2026-12-14T00:00:00Z"))

    init() throws {
        cache = try MailCache.inMemory()
        client = fakeAccount(server, email: email)
        server.seed([
            FakeGmailServer.Message(id: "a1", threadID: "ta", labelIDs: ["INBOX"], date: .at("2026-12-13T10:00:00Z")),
            FakeGmailServer.Message(id: "a2", threadID: "ta", labelIDs: ["INBOX", "UNREAD"], date: .at("2026-12-13T11:00:00Z")),
            FakeGmailServer.Message(id: "b1", threadID: "tb", labelIDs: ["INBOX", "UNREAD"], date: .at("2026-12-13T09:00:00Z")),
            FakeGmailServer.Message(id: "c1", threadID: "tc", labelIDs: ["INBOX", "STARRED"], date: .at("2026-12-13T08:00:00Z")),
        ], to: email)
    }

    func queue(cache: MailCache? = nil) -> ActionQueue {
        let client = client
        return ActionQueue(cache: cache ?? self.cache, clients: { _ in client }, now: clock.now)
    }

    func pausableQueue(_ paused: Locked<Bool>) -> ActionQueue {
        let client = client
        return ActionQueue(cache: cache, clients: { _ in paused.withLock { $0 } ? nil : client }, now: clock.now)
    }

    func engine() -> SyncEngine {
        SyncEngine(accountID: "personal", client: client, cache: cache, limit: 1500)
    }

    func target(_ thread: String, newest: String) -> ActionTarget {
        ActionTarget(accountID: "personal", threadID: thread, newestMessageID: newest)
    }

    func labels(_ id: String, in cache: MailCache? = nil) throws -> [String] {
        try #require(try (cache ?? self.cache).message(id, accountID: "personal")).labelIDs
    }

    func inbox() throws -> [String] {
        Conversation.build(from: try cache.messages(), labelID: "INBOX").map(\.threadID)
    }

    @Test func gmailWriteRequestsMatchTheAPI() async throws {
        try await client.modifyThread(id: "ta", adding: ["Label_1"], removing: ["INBOX"])
        try await client.trashThread(id: "tb")
        try await client.untrashThread(id: "tb")
        try await client.batchModify(messageIDs: ["a1", "b1"], adding: [], removing: ["UNREAD"])
        let posts = server.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.map { $0.url!.path } == [
            "/gmail/v1/users/me/threads/ta/modify",
            "/gmail/v1/users/me/threads/tb/trash",
            "/gmail/v1/users/me/threads/tb/untrash",
            "/gmail/v1/users/me/messages/batchModify",
        ])
        let body = try JSONSerialization.jsonObject(with: posts[3].httpBody!) as! [String: Any]
        #expect(body["ids"] as? [String] == ["a1", "b1"])
        #expect(body["removeLabelIds"] as? [String] == ["UNREAD"])
        #expect(server.message("a1", in: email)?.labelIDs == ["Label_1"])
        #expect(server.message("b1", in: email)?.labelIDs == ["INBOX"])
    }

    @Test func archiveChangesTheCacheAtOnceThenGmail() async throws {
        try await engine().sync()
        let queue = queue()
        server.isOffline = true
        let receipt = try #require(try await queue.enqueue(.archive, targets: [target("ta", newest: "a2")]))
        #expect(try inbox() == ["tb", "tc"])
        #expect(try labels("a2") == ["UNREAD"])
        #expect(try cache.pendingActions().count == 1)
        #expect(receipt.effects["personal"]?.count == 2)

        server.isOffline = false
        await queue.drain()
        #expect(try cache.pendingActions().isEmpty)
        #expect(server.message("a1", in: email)?.labelIDs == [])
        #expect(server.requestCount(pathContains: "threads/ta/modify") == 1)
    }

    @Test func batchReadAndFlagUseOneRequestAndActOnTheNewestMessage() async throws {
        try await engine().sync()
        let queue = queue()
        try await queue.enqueue(.markRead, targets: [target("ta", newest: "a2"), target("tb", newest: "b1")])
        try await queue.enqueue(.flag, targets: [target("ta", newest: "a2"), target("tb", newest: "b1")])
        await queue.drain()
        #expect(server.requestCount(pathContains: "batchModify") == 2)
        #expect(server.message("a2", in: email)?.labelIDs == ["INBOX", "STARRED"])
        #expect(server.message("a1", in: email)?.labelIDs == ["INBOX"])
        #expect(try labels("b1") == ["INBOX", "STARRED"])

        try await queue.enqueue(.markUnread, targets: [target("ta", newest: "a2")])
        try await queue.enqueue(.unflag, targets: [target("ta", newest: "a2"), target("tc", newest: "c1")])
        await queue.drain()
        #expect(server.message("a2", in: email)?.labelIDs == ["INBOX", "UNREAD"])
        #expect(server.message("c1", in: email)?.labelIDs == ["INBOX"])
    }

    @Test func deleteMovesToBinAndHidesTheConversation() async throws {
        try await engine().sync()
        let queue = queue()
        try await queue.enqueue(.delete, targets: [target("tb", newest: "b1")])
        #expect(try inbox() == ["ta", "tc"])
        await queue.drain()
        #expect(server.message("b1", in: email)?.labelIDs.contains("TRASH") == true)
        try await engine().sync()
        #expect(try inbox() == ["ta", "tc"])
    }

    @Test func moveAddsTheLabelAndLeavesTheInbox() async throws {
        try await engine().sync()
        let queue = queue()
        try await queue.enqueue(.move(to: "Label_1", from: "INBOX"), targets: [target("tc", newest: "c1")])
        #expect(try labels("c1") == ["STARRED", "Label_1"])
        await queue.drain()
        #expect(server.message("c1", in: email)?.labelIDs == ["STARRED", "Label_1"])
    }

    @Test func transientFailureIsRetriedWithBackoff() async throws {
        try await engine().sync()
        let queue = queue()
        server.failNext(6, pathContains: "/modify", status: 503)
        try await queue.enqueue(.archive, targets: [target("tb", newest: "b1")])
        await queue.drain()
        var pending = try cache.pendingActions()
        #expect(pending.first?.attempts == 1)
        #expect(pending.first?.notBefore == clock.now().addingTimeInterval(30))
        #expect(try inbox() == ["ta", "tc"])

        await queue.drain()
        #expect(try cache.pendingActions().first?.attempts == 1)
        clock.advance(31)
        await queue.drain()
        pending = try cache.pendingActions()
        #expect(pending.isEmpty)
        #expect(server.message("b1", in: email)?.labelIDs == ["UNREAD"])
    }

    @Test func permanentFailureRevertsAndNotifies() async throws {
        try await engine().sync()
        let queue = queue()
        let events = EventLog()
        await queue.setHandler { events.append($0) }
        server.failNext(pathContains: "/modify", status: 400, reason: "invalidArgument")
        try await queue.enqueue(.archive, targets: [target("tb", newest: "b1")])
        #expect(try inbox() == ["ta", "tc"])
        await queue.drain()
        #expect(try inbox() == ["ta", "tb", "tc"])
        #expect(try labels("b1") == ["UNREAD", "INBOX"] || labels("b1") == ["INBOX", "UNREAD"])
        #expect(try cache.pendingActions().isEmpty)
        guard case .failed(let name, _, let accountID, let reverted) = events.values.first else {
            Issue.record("expected a failure event")
            return
        }
        #expect(name == "Archive" && accountID == "personal")
        #expect(reverted == [MessageChange(messageID: "b1", added: ["INBOX"], removed: [])])
    }

    @Test func offlineQueueSurvivesARestartAndDrainsOnReconnect() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "letterbox-test-\(UUID().uuidString)/cache.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let events = EventLog()
        do {
            let disk = try MailCache.onDisk(at: url)
            try await SyncEngine(accountID: "personal", client: client, cache: disk, limit: 1500).sync()
            server.isOffline = true
            let queue = queue(cache: disk)
            await queue.setHandler { events.append($0) }
            try await queue.enqueue(.archive, targets: [target("ta", newest: "a2")])
            try await queue.enqueue(.markRead, targets: [target("tb", newest: "b1")])
            await queue.drain()
            #expect(events.values.contains(.offline))
            #expect(try disk.pendingActions().count == 2)
        }
        let reopened = try MailCache.onDisk(at: url)
        #expect(try reopened.pendingActions().map(\.name) == ["Archive", "Mark as Read"])
        #expect(try labels("a1", in: reopened) == [])
        server.isOffline = false
        await queue(cache: reopened).drain()
        #expect(try reopened.pendingActions().isEmpty)
        #expect(server.message("a1", in: email)?.labelIDs == [])
        #expect(server.message("b1", in: email)?.labelIDs == ["INBOX"])
    }

    @Test func syncWhileAnActionIsPendingKeepsTheOptimisticState() async throws {
        let engine = engine()
        try await engine.sync()
        let paused = Locked(true)
        let queue = pausableQueue(paused)
        try await queue.enqueue(.archive, targets: [target("ta", newest: "a2")])
        try await queue.enqueue(.markRead, targets: [target("tb", newest: "b1")])

        server.add(FakeGmailServer.Message(id: "b2", threadID: "tb", labelIDs: ["SENT"], date: .at("2026-12-13T12:00:00Z")), to: email)
        server.changeLabels("a1", in: email, adding: ["IMPORTANT"])
        server.changeLabels("a2", in: email, adding: ["IMPORTANT"])
        try await engine.sync()
        #expect(try labels("a1") == ["IMPORTANT"])
        #expect(try labels("b1") == ["INBOX"])
        #expect(try inbox() == ["tb", "tc"])

        server.expireHistory(for: email)
        try await engine.sync()
        #expect(try labels("b1") == ["INBOX"])
        #expect(try inbox() == ["tb", "tc"])

        paused.withLock { $0 = false }
        await queue.drain()
        #expect(try cache.pendingActions().isEmpty)
        try await engine.sync()
        #expect(try inbox() == ["tb", "tc"])
        #expect(try labels("b1") == ["INBOX"])
    }

    @Test func aFetchReadBeforeAnActionCantUndoItAfterHistorySync() async throws {
        let engine = engine()
        try await engine.sync()
        let stale = try await client.thread(id: "tc", format: .metadata)
        let queue = queue()
        try await queue.enqueue(.archive, targets: [target("tc", newest: "c1")])
        await queue.drain()
        try await engine.sync()
        #expect(try labels("c1") == ["STARRED"])

        try cache.replaceThreads([stale], for: "personal")
        #expect(try labels("c1") == ["STARRED"])
        #expect(try inbox() == ["ta", "tb"])
    }

    @Test func undoBeforeSendingDropsTheActionWithoutCallingGmail() async throws {
        try await engine().sync()
        let queue = queue()
        server.isOffline = true
        let receipt = try #require(try await queue.enqueue(.archive, targets: [target("ta", newest: "a2"), target("tb", newest: "b1")]))
        let redo = try await queue.undo(receipt)
        #expect(try inbox() == ["ta", "tb", "tc"])
        #expect(try cache.pendingActions().isEmpty)

        _ = try await queue.undo(redo)
        #expect(try inbox() == ["tc"])
        server.isOffline = false
        await queue.drain()
        #expect(server.message("b1", in: email)?.labelIDs == ["UNREAD"])
    }

    @Test func undoAfterSendingQueuesTheInverse() async throws {
        try await engine().sync()
        let queue = queue()
        let archived = try #require(try await queue.enqueue(.archive, targets: [target("ta", newest: "a2")]))
        let deleted = try #require(try await queue.enqueue(.delete, targets: [target("tb", newest: "b1")]))
        await queue.drain()
        #expect(try inbox() == ["tc"])

        _ = try await queue.undo(deleted)
        _ = try await queue.undo(archived)
        #expect(try inbox() == ["ta", "tb", "tc"])
        await queue.drain()
        #expect(server.message("a1", in: email)?.labelIDs == ["INBOX"])
        #expect(server.message("a2", in: email)?.labelIDs.sorted() == ["INBOX", "UNREAD"])
        #expect(server.message("b1", in: email)?.labelIDs.contains("TRASH") == false)
        #expect(server.message("b1", in: email)?.labelIDs.contains("INBOX") == true)
    }

    @Test func backoffDoublesUpToFifteenMinutes() {
        #expect(ActionQueue.backoff(attempt: 1) == 30)
        #expect(ActionQueue.backoff(attempt: 3) == 120)
        #expect(ActionQueue.backoff(attempt: 7) == 900)
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ActionEvent] = []
    var values: [ActionEvent] { lock.withLock { events } }
    func append(_ event: ActionEvent) { lock.withLock { events.append(event) } }
}
