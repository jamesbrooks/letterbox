import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct SendTests {
    let email = "me.personal@gmail.example"
    let server = FakeGmailServer()
    let cache: MailCache
    let client: GmailClient
    let clock = MutableClock(.at("2026-12-14T00:00:00Z"))
    let smtpConfig = AppConfig.SMTPServer(host: "127.0.0.1", port: 0, security: "tls", username: "login@mailhost.example")

    init() throws {
        cache = try MailCache.inMemory()
        client = fakeAccount(server, email: email)
        server.seed([FakeGmailServer.Message(id: "orig", threadID: "t1", labelIDs: ["INBOX"], from: "Priya <priya@example.com>", to: "shop@home.example", subject: "Order")], to: email)
    }

    func outbox(smtp: any SMTPTransport, passwords: any SMTPPasswordStore = MemorySMTPPasswordStore(["login@mailhost.example": "secret"]), server config: AppConfig.SMTPServer? = nil, cache: MailCache? = nil, events: Locked<[OutboxEvent]>? = nil) async -> Outbox {
        let client = client
        let config = config ?? smtpConfig
        let outbox = Outbox(cache: cache ?? self.cache, clients: { _ in client }, smtp: smtp, passwords: passwords, servers: { $0 == "purelymail" ? config : nil }, now: clock.now)
        if let events { await outbox.setHandler { event in events.withLock { $0.append(event) } } }
        return outbox
    }

    func draft(via: String = "purelymail", from: String = "shop@home.example", thread: String? = "t1", draftID: String? = nil) -> ComposeDraft {
        ComposeDraft(
            kind: .reply, accountID: "personal", from: EmailAddress(name: "Sam Writer", address: from), sendVia: via,
            to: [EmailAddress(name: "Priya", address: "priya@example.com")], cc: [EmailAddress(name: nil, address: "tom@example.com")],
            bcc: [EmailAddress(name: "Hidden", address: "hidden@example.com")], subject: "Re: Order", html: "<div>Thanks!</div>",
            inReplyTo: "<orig@fake.example>", references: ["<orig@fake.example>"], threadID: thread, gmailDraftID: draftID
        )
    }

    func sentCopies() -> [FakeGmailServer.Message] {
        server.messages(in: email).filter { $0.labelIDs.contains("SENT") }
    }

    @Test func gmailRouteSendsWithTheThreadAndGmailKeepsSent() async throws {
        let outbox = await outbox(smtp: RecordingSMTPTransport())
        try await outbox.enqueue(draft(via: "gmail", from: "me@work.example"), delay: 0)
        await outbox.drain()
        let sends = server.uploaded("messages/send")
        #expect(sends.count == 1)
        #expect(sends.first?.threadID == "t1")
        let parsed = MIMEParser.parse(try #require(sends.first?.raw))
        #expect(parsed.header("Bcc") == "Hidden <hidden@example.com>")
        #expect(parsed.header("In-Reply-To") == "<orig@fake.example>")
        #expect(sentCopies().map(\.threadID) == ["t1"])
        #expect(server.uploaded("messages").isEmpty)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func purelymailRouteUsesTheFromAddressAsMailFromThenInsertsIntoSent() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        var config = smtpConfig
        config.port = Int(port)
        let outbox = await outbox(smtp: TestTLS.transport(), server: config)
        try await outbox.enqueue(draft(draftID: nil), delay: 0)
        await outbox.drain()

        let transaction = try #require(smtp.transactions.first)
        #expect(smtp.transactions.count == 1)
        #expect(transaction.username == "login@mailhost.example")
        #expect(transaction.mailFrom == "shop@home.example")
        #expect(transaction.recipients == ["priya@example.com", "tom@example.com", "hidden@example.com"])
        let delivered = MIMEParser.parse(transaction.data)
        #expect(delivered.header("Bcc") == nil)
        #expect(delivered.header("From") == "Sam Writer <shop@home.example>")

        let inserts = server.uploaded("messages")
        #expect(inserts.count == 1)
        #expect(inserts.first?.labelIDs == ["SENT"])
        #expect(inserts.first?.threadID == "t1")
        #expect(MIMEParser.parse(try #require(inserts.first?.raw)).header("Bcc") == "Hidden <hidden@example.com>")
        #expect(server.uploaded("messages/send").isEmpty)
        #expect(sentCopies().count == 1)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func serverRefusingTheSenderFailsWithoutAnySentCopy() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        var config = smtpConfig
        config.port = Int(port)
        let events = Locked<[OutboxEvent]>([])
        let outbox = await outbox(smtp: TestTLS.transport(), server: config, events: events)
        try await outbox.enqueue(draft(from: "me@elsewhere.example"), delay: 0)
        await outbox.drain()
        let item = try #require(try await outbox.items().first)
        #expect(item.state == .failed)
        #expect(item.lastError?.contains("553") == true)
        #expect(smtp.transactions.isEmpty)
        #expect(server.uploaded("messages").isEmpty)
        #expect(events.withLock { $0 }.contains { if case .failed = $0 { true } else { false } })
    }

    @Test func connectionDroppedAfterAcceptanceCountsAsSent() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        smtp.dropAfterNextData()
        var config = smtpConfig
        config.port = Int(port)
        let outbox = await outbox(smtp: TestTLS.transport(timeout: 5), server: config)
        try await outbox.enqueue(draft(), delay: 0)
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
        #expect(sentCopies().count == 1)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func wrongPasswordWaitsForANewOne() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        var config = smtpConfig
        config.port = Int(port)
        let passwords = MemorySMTPPasswordStore(["login@mailhost.example": "wrong"])
        let events = Locked<[OutboxEvent]>([])
        let outbox = await outbox(smtp: TestTLS.transport(), passwords: passwords, server: config, events: events)
        try await outbox.enqueue(draft(), delay: 0)
        await outbox.drain()
        #expect(events.withLock { $0 } == [.needsPassword(server: "purelymail", username: "login@mailhost.example")])
        #expect(try await outbox.items().first?.waitingForPassword == true)
        try passwords.setPassword("secret", for: "login@mailhost.example")
        await outbox.passwordChanged()
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func missingPasswordAsksForOneBeforeTouchingTheServer() async throws {
        let smtp = RecordingSMTPTransport()
        let events = Locked<[OutboxEvent]>([])
        let outbox = await outbox(smtp: smtp, passwords: MemorySMTPPasswordStore(), events: events)
        try await outbox.enqueue(draft(), delay: 0)
        await outbox.drain()
        #expect(smtp.transactions.isEmpty)
        #expect(events.withLock { $0 } == [.needsPassword(server: "purelymail", username: "login@mailhost.example")])
    }

    @Test func failedInsertIsRetriedAloneAfterCheckingSentAndNeverResent() async throws {
        let smtp = RecordingSMTPTransport()
        let outbox = await outbox(smtp: smtp)
        server.failNext(6, pathContains: "/upload/gmail/v1/users/me/messages", status: 500)
        try await outbox.enqueue(draft(), delay: 0)
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
        var item = try #require(try await outbox.items().first)
        #expect(item.state == .sent)
        #expect(item.accepted)
        #expect(item.attempts == 1)
        #expect(sentCopies().isEmpty)

        server.resetRequests()
        clock.advance(31)
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
        let searches = server.requests.filter { $0.url?.query?.contains("rfc822msgid") == true }
        #expect(searches.count == 1)
        #expect(server.uploaded("messages").count == 1)
        #expect(sentCopies().count == 1)
        item = try await outbox.items().first ?? item
        #expect(try await outbox.items().isEmpty)
    }

    @Test func insertIsSkippedWhenSentAlreadyHasTheMessage() async throws {
        let smtp = RecordingSMTPTransport()
        let outbox = await outbox(smtp: smtp)
        server.failNext(6, pathContains: "/upload/gmail/v1/users/me/messages", status: 503)
        let message = draft()
        try await outbox.enqueue(message, delay: 0)
        await outbox.drain()
        var copy = FakeGmailServer.Message(id: "already", threadID: "t1", labelIDs: ["SENT"], subject: "Re: Order")
        copy.rfcMessageID = message.messageID
        server.add(copy, to: email)
        clock.advance(31)
        await outbox.drain()
        #expect(server.uploaded("messages").isEmpty)
        #expect(smtp.transactions.count == 1)
        #expect(sentCopies().count == 1)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func undoCancelsBeforeSending() async throws {
        let smtp = RecordingSMTPTransport()
        let outbox = await outbox(smtp: smtp)
        let message = draft()
        let id = try await outbox.enqueue(message, delay: 5)
        await outbox.drain()
        #expect(smtp.transactions.isEmpty)
        #expect(try await outbox.undo(id) == message)
        clock.advance(10)
        await outbox.drain()
        #expect(smtp.transactions.isEmpty)
        #expect(try await outbox.items().isEmpty)
        #expect(try await outbox.undo(id) == nil)
    }

    @Test func sendsAfterTheUndoWindow() async throws {
        let smtp = RecordingSMTPTransport()
        let outbox = await outbox(smtp: smtp)
        let id = try await outbox.enqueue(draft(), delay: 5)
        clock.advance(6)
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
        #expect(try await outbox.undo(id) == nil)
    }

    @Test func finishPendingWaitsOutTheUndoWindowThenSends() async throws {
        let smtp = RecordingSMTPTransport()
        let outbox = await outbox(smtp: smtp)
        try await outbox.enqueue(draft(), delay: 5)
        let clock = clock
        let slept = Locked<[TimeInterval]>([])
        await outbox.finishPending(until: clock.now().addingTimeInterval(30)) { seconds in
            slept.withLock { $0.append(seconds) }
            clock.advance(seconds)
        }
        #expect(slept.withLock { $0 } == [5])
        #expect(smtp.transactions.count == 1)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func finishPendingStopsAtTheDeadlineAndSkipsPasswordWaits() async throws {
        let smtp = RecordingSMTPTransport()
        let outbox = await outbox(smtp: smtp, passwords: MemorySMTPPasswordStore())
        try await outbox.enqueue(draft(), delay: 0)
        try await outbox.enqueue(draft(), delay: 60)
        await outbox.finishPending(until: clock.now().addingTimeInterval(30)) { _ in Issue.record("Nothing is due before the deadline") }
        #expect(smtp.transactions.isEmpty)
        #expect(try await outbox.items().map(\.waitingForPassword) == [true, false])
    }

    @Test func offlineQueuePersistsAndDrainsLater() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "outbox-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let smtp = RecordingSMTPTransport()
        smtp.isOffline = true
        do {
            let diskCache = try MailCache(writer: DatabaseQueue(path: file.path))
            let events = Locked<[OutboxEvent]>([])
            let outbox = await outbox(smtp: smtp, cache: diskCache, events: events)
            try await outbox.enqueue(draft(), delay: 0)
            await outbox.drain()
            #expect(events.withLock { $0 } == [.offline])
            #expect(try await outbox.items().first?.state == .queued)
            #expect(try await outbox.items().first?.attempts == 0)
        }
        smtp.isOffline = false
        let reopened = try MailCache(writer: DatabaseQueue(path: file.path))
        let outbox = await outbox(smtp: smtp, cache: reopened)
        try await outbox.recover()
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
        #expect(sentCopies().count == 1)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func interruptedSMTPSendIsNeverRetriedOnItsOwn() async throws {
        let smtp = RecordingSMTPTransport()
        let outbox = await outbox(smtp: smtp)
        let id = try await outbox.enqueue(draft(), delay: 60)
        try await cache.writer.write { db in try db.execute(sql: "UPDATE outbox SET state = 'sending' WHERE id = ?", arguments: [id]) }
        try await outbox.recover()
        clock.advance(120)
        await outbox.drain()
        #expect(smtp.transactions.isEmpty)
        let item = try #require(try await outbox.items().first)
        #expect(item.state == .failed)
        try await outbox.retry(id)
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
    }

    @Test func interruptedGmailSendChecksSentFirst() async throws {
        let outbox = await outbox(smtp: RecordingSMTPTransport())
        let message = draft(via: "gmail", from: "me@work.example")
        let id = try await outbox.enqueue(message, delay: 60)
        try await cache.writer.write { db in try db.execute(sql: "UPDATE outbox SET state = 'sending' WHERE id = ?", arguments: [id]) }
        var copy = FakeGmailServer.Message(id: "went", threadID: "t1", labelIDs: ["SENT"], subject: "Re: Order")
        copy.rfcMessageID = message.messageID
        server.add(copy, to: email)
        try await outbox.recover()
        clock.advance(120)
        await outbox.drain()
        #expect(server.uploaded("messages/send").isEmpty)
        #expect(try await outbox.items().isEmpty)
    }

    @Test func temporarySMTPRefusalBacksOff() async throws {
        let smtp = RecordingSMTPTransport()
        smtp.failNext(.temporary("451 try later"))
        let outbox = await outbox(smtp: smtp)
        try await outbox.enqueue(draft(), delay: 0)
        await outbox.drain()
        let item = try #require(try await outbox.items().first)
        #expect(item.state == .queued)
        #expect(item.attempts == 1)
        clock.advance(31)
        await outbox.drain()
        #expect(smtp.transactions.count == 1)
    }

    @Test func sendingDeletesTheGmailDraft() async throws {
        let sync = DraftSync(clients: { [client] _ in client })
        let saved = try await sync.save(draft(via: "gmail", from: "me@work.example"), savedIn: nil)
        let draftID = try #require(saved.gmailDraftID)
        #expect(server.drafts(in: email).keys.contains(draftID))
        let outbox = await outbox(smtp: RecordingSMTPTransport())
        try await outbox.enqueue(saved, delay: 0)
        await outbox.drain()
        #expect(server.drafts(in: email).isEmpty)
        #expect(server.messages(in: email).filter { $0.labelIDs.contains("DRAFT") }.isEmpty)
    }

    @Test func draftsAreCreatedUpdatedAndDeleted() async throws {
        let sync = DraftSync(clients: { [client] _ in client })
        var message = draft()
        message = try await sync.save(message, savedIn: nil)
        let id = try #require(message.gmailDraftID)
        #expect(server.uploaded("drafts").count == 1)
        #expect(server.uploaded("drafts").first?.threadID == "t1")
        message.html = "<div>Thanks, changed</div>"
        message = try await sync.save(message, savedIn: "personal")
        #expect(message.gmailDraftID == id)
        #expect(server.drafts(in: email).count == 1)
        let storedID = try #require(server.drafts(in: email)[id])
        let stored = try #require(server.message(storedID, in: email))
        #expect(stored.html?.contains("changed") == true)
        #expect(stored.rfcMessageID == message.messageID)
        try await sync.delete(message)
        #expect(server.drafts(in: email).isEmpty)
        #expect(server.messages(in: email).filter { $0.labelIDs.contains("DRAFT") }.isEmpty)
    }

    @Test func draftThatVanishedIsRecreated() async throws {
        let sync = DraftSync(clients: { [client] _ in client })
        var message = try await sync.save(draft(), savedIn: nil)
        try await client.deleteDraft(id: try #require(message.gmailDraftID))
        message = try await sync.save(message, savedIn: "personal")
        #expect(server.drafts(in: email).count == 1)
        #expect(server.drafts(in: email).keys.first == message.gmailDraftID)
    }

    @Test func draftMovesWhenFromChangesAccount() async throws {
        let other = "me@office.example"
        server.addAccount(other)
        server.issueRefreshToken(for: other)
        let otherClient = GmailClient(transport: server, tokens: StaticToken(token: "access-\(other)"), retry: RetryPolicy(sleep: { _ in }))
        let clients: @Sendable (String) -> GmailClient? = { [client] in $0 == "work" ? otherClient : client }
        let sync = DraftSync(clients: clients)
        var message = try await sync.save(draft(), savedIn: nil)
        message.accountID = "work"
        message.threadID = nil
        message = try await sync.save(message, savedIn: "personal")
        #expect(server.drafts(in: email).isEmpty)
        #expect(server.drafts(in: other).count == 1)
    }

    @Test func draftFoundByItsMessage() async throws {
        let sync = DraftSync(clients: { [client] _ in client })
        let message = try await sync.save(draft(), savedIn: nil)
        let draftID = try #require(message.gmailDraftID)
        let messageID = try #require(server.drafts(in: email)[draftID])
        #expect(try await client.draftID(forMessage: messageID) == message.gmailDraftID)
        #expect(try await client.draftID(forMessage: "nope") == nil)
    }
}
