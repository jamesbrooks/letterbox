import Foundation
import GRDB
import Synchronization
import Testing
@testable import LetterboxCore

struct SyncWritesTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let cache: MailCache
    let client: GmailClient
    let base = Date.at("2026-12-14T00:00:00Z")

    init() throws {
        cache = try MailCache.inMemory()
        client = fakeAccount(server, email: email)
    }

    func engine() -> SyncEngine {
        SyncEngine(accountID: "personal", client: client, cache: cache, limit: 1500, concurrency: 3)
    }

    func message(_ id: String, labels: [String] = ["INBOX"], minutesAgo: Double) -> FakeGmailServer.Message {
        FakeGmailServer.Message(id: id, threadID: nil, labelIDs: labels, from: "Sender \(id) <\(id)@example.com>", subject: "Subject \(id)", date: base.addingTimeInterval(-minutesAgo * 60))
    }

    func countingMessageWrites(during body: () async throws -> Void) async throws -> Int {
        let commits = Mutex(0)
        let observer = DatabaseRegionObservation(tracking: CachedMessage.all()).start(in: cache.writer, onError: { _ in }) { _ in
            commits.withLock { $0 += 1 }
        }
        try await body()
        observer.cancel()
        return commits.withLock { $0 }
    }

    @Test func historyLabelChangesLandInOneWrite() async throws {
        server.seed([message("m1", labels: ["INBOX", "UNREAD"], minutesAgo: 30), message("m2", labels: ["INBOX", "UNREAD"], minutesAgo: 20), message("m3", minutesAgo: 10)], to: email)
        let engine = engine()
        try await engine.sync()

        server.changeLabels("m1", in: email, removing: ["UNREAD"])
        server.changeLabels("m2", in: email, removing: ["UNREAD"])
        server.changeLabels("m3", in: email, adding: ["STARRED"])
        server.changeLabels("m3", in: email, removing: ["STARRED"])
        server.changeLabels("m1", in: email, adding: ["Label_1"])

        let writes = try await countingMessageWrites { try await engine.sync() }
        #expect(writes == 1)
        let cached = Dictionary(uniqueKeysWithValues: try cache.messages().map { ($0.messageID, $0.labelIDs) })
        #expect(cached["m1"] == ["INBOX", "Label_1"])
        #expect(cached["m2"] == ["INBOX"])
        #expect(cached["m3"] == ["INBOX"])
    }

    @Test func historyAlreadyInTheCacheWritesNothing() async throws {
        server.seed([message("m1", labels: ["INBOX", "UNREAD"], minutesAgo: 30), message("m2", labels: ["INBOX", "UNREAD"], minutesAgo: 20)], to: email)
        let engine = engine()
        try await engine.sync()

        for id in ["m1", "m2"] {
            server.changeLabels(id, in: email, removing: ["UNREAD"])
            try cache.updateLabels(messageID: id, accountID: "personal", adding: [], removing: ["UNREAD"])
        }

        let writes = try await countingMessageWrites { try await engine.sync() }
        #expect(writes == 0)
        #expect(try cache.messages().allSatisfy { !$0.isUnread })
    }
}
