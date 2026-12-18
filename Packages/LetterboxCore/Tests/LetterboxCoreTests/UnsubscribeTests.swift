import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct ListUnsubscribeTests {
    @Test func oneClickNeedsHTTPSAndTheExactPostValue() {
        let header = "<mailto:leave-123@lists.example.com?subject=unsubscribe>, <https://lists.example.com/u/123>"
        #expect(ListUnsubscribe(header: header, post: "List-Unsubscribe=One-Click")?.method == .oneClick(URL(string: "https://lists.example.com/u/123")!))
        #expect(ListUnsubscribe(header: header, post: " list-unsubscribe=one-click ")?.method == .oneClick(URL(string: "https://lists.example.com/u/123")!))
        #expect(ListUnsubscribe(header: "<http://lists.example.com/u/1>", post: "List-Unsubscribe=One-Click")?.method == .web(URL(string: "http://lists.example.com/u/1")!))
        if case .mail(let mail) = ListUnsubscribe(header: header, post: nil)?.method {
            #expect(mail.to == ["leave-123@lists.example.com"])
            #expect(mail.subject == "unsubscribe")
        } else {
            Issue.record("expected mailto")
        }
    }

    @Test func foldedHeadersAndMailtoFields() {
        let header = "<mailto:off@news.example.org?subject=Remove%20me&body=Please%20remove\r\n me>,\r\n <HTTPS://news.example.org/\r\n leave?id=9>"
        let parsed = ListUnsubscribe(header: header, post: nil)
        #expect(parsed?.links.count == 2)
        #expect(parsed?.links.last?.absoluteString == "HTTPS://news.example.org/leave?id=9")
        guard case .mail(let mail) = parsed?.method else {
            Issue.record("expected mailto")
            return
        }
        #expect(mail.subject == "Remove me")
        #expect(mail.body == "Please removeme")
    }

    @Test func unbracketedAndWebOnlyAndJunk() {
        #expect(ListUnsubscribe(header: "https://shop.example.com/optout", post: nil)?.method == .web(URL(string: "https://shop.example.com/optout")!))
        #expect(ListUnsubscribe(header: "https://shop.example.com/optout", post: nil)?.needsConfirmation == false)
        #expect(ListUnsubscribe(header: "<mailto:x@shop.example.com>", post: nil)?.needsConfirmation == true)
        #expect(ListUnsubscribe(header: "<javascript:alert(1)>, <ftp://x.example>", post: nil) == nil)
        #expect(ListUnsubscribe(header: nil, post: "List-Unsubscribe=One-Click") == nil)
        #expect(ListUnsubscribe(header: "<mailto:?subject=x>", post: nil) == nil)
    }

    @Test func listKeysAndNames() {
        #expect(ListUnsubscribe.key(listID: "Example News <News.Example.com>", fromAddress: "a@b.example") == "list:news.example.com")
        #expect(ListUnsubscribe.key(listID: "news.example.com", fromAddress: "a@b.example") == "list:news.example.com")
        #expect(ListUnsubscribe.key(listID: nil, fromAddress: "Deals@Shop.example") == "sender:deals@shop.example")
        #expect(ListUnsubscribe.key(listID: "  ", fromAddress: "deals@shop.example") == "sender:deals@shop.example")
        #expect(ListUnsubscribe.name(listID: "\"Example News\" <news.example.com>", from: nil) == "Example News")
        #expect(ListUnsubscribe.name(listID: "<news.example.com>", from: EmailAddress(name: "Ridgeline", address: "hi@ridgeline.example")) == "Ridgeline")
    }
}

final class RecordingHTTP: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    let status: Int
    var requests: [URLRequest] { lock.withLock { recorded } }

    init(status: Int = 200) { self.status = status }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recorded.append(request) }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!)
    }
}

struct UnsubscriberTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let cache: MailCache
    let client: GmailClient
    let clock = MutableClock(.at("2026-12-19T00:00:00Z"))
    let accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com", identities: [
        AppConfig.Identity(address: "sam@home.example", name: "Sam Writer", sendVia: "gmail"),
        AppConfig.Identity(address: "deals@home.example", name: "Sam Writer", sendVia: "gmail"),
    ])]

    init() throws {
        cache = try MailCache.inMemory()
        client = fakeAccount(server, email: email)
    }

    func message(unsubscribe: String, post: String? = nil, listID: String? = "Example News <news.example.com>", to: String = "deals@home.example") -> CachedMessage {
        var headers = [GmailHeader(name: "From", value: "Example News <news@example.com>"), GmailHeader(name: "To", value: to), GmailHeader(name: "Subject", value: "This week"), GmailHeader(name: "List-Unsubscribe", value: unsubscribe)]
        if let post { headers.append(GmailHeader(name: "List-Unsubscribe-Post", value: post)) }
        if let listID { headers.append(GmailHeader(name: "List-Id", value: listID)) }
        return CachedMessage(accountID: "personal", message: GmailMessage(id: "n1", threadId: "n1", labelIds: ["INBOX"], internalDate: "0", payload: GmailPart(mimeType: "text/html", headers: headers)))
    }

    func unsubscriber(_ http: RecordingHTTP) -> (Unsubscriber, Outbox) {
        let client = client
        let outbox = Outbox(cache: cache, clients: { _ in client }, smtp: RecordingSMTPTransport(), passwords: MemorySMTPPasswordStore([:]), servers: { _ in nil }, now: clock.now)
        return (Unsubscriber(cache: cache, transport: http, outbox: outbox, now: clock.now), outbox)
    }

    @Test func oneClickPostsTheFormAndRemembersTheList() async throws {
        let http = RecordingHTTP()
        let (unsubscriber, _) = unsubscriber(http)
        let outcome = try await unsubscriber.unsubscribe(message(unsubscribe: "<https://news.example.com/u?id=7>", post: "List-Unsubscribe=One-Click"), accounts: accounts)
        let request = try #require(http.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://news.example.com/u?id=7")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(String(data: request.httpBody ?? Data(), encoding: .utf8) == "List-Unsubscribe=One-Click")
        #expect(request.httpShouldHandleCookies == false)
        #expect(outcome == .done(UnsubscribeRecord(listKey: "list:news.example.com", date: .at("2026-12-19T00:00:00Z"), method: .oneClick)))
        #expect(try cache.unsubscribe(listKey: "list:news.example.com")?.method == .oneClick)
    }

    @Test func aRefusedPostIsNotRemembered() async throws {
        let (unsubscriber, _) = unsubscriber(RecordingHTTP(status: 500))
        await #expect(throws: UnsubscribeError.refused(500)) {
            try await unsubscriber.unsubscribe(message(unsubscribe: "<https://news.example.com/u>", post: "List-Unsubscribe=One-Click"), accounts: accounts)
        }
        #expect(try cache.unsubscribe(listKey: "list:news.example.com") == nil)
    }

    @Test func mailtoGoesOutFromTheAddressTheMailCameTo() async throws {
        let http = RecordingHTTP()
        let (unsubscriber, outbox) = unsubscriber(http)
        _ = try await unsubscriber.unsubscribe(message(unsubscribe: "<mailto:leave@news.example.com?subject=unsubscribe%20me>, <https://news.example.com/web>", listID: nil), accounts: accounts)
        #expect(http.requests.isEmpty)
        await outbox.drain()
        let sent = try #require(server.uploaded("messages/send").first)
        let parsed = MIMEParser.parse(sent.raw)
        #expect(parsed.header("From")?.contains("deals@home.example") == true)
        #expect(parsed.header("To") == "leave@news.example.com")
        #expect(parsed.header("Subject") == "unsubscribe me")
        #expect(try cache.unsubscribe(listKey: "sender:news@example.com")?.method == .mail)
    }

    @Test func webOnlyListsComeBackAsAPage() async throws {
        let http = RecordingHTTP()
        let (unsubscriber, _) = unsubscriber(http)
        let outcome = try await unsubscriber.unsubscribe(message(unsubscribe: "<https://news.example.com/prefs>"), accounts: accounts)
        #expect(http.requests.isEmpty)
        guard case .openPage(let url, _) = outcome else {
            Issue.record("expected a page")
            return
        }
        #expect(url.absoluteString == "https://news.example.com/prefs")
    }
}

struct ListCacheTests {
    func thread(_ id: String, subject: String, snippet: String = "", headers: [GmailHeader] = []) -> GmailThread {
        let all = [GmailHeader(name: "From", value: "Northwind <no-reply@northwind.example>"), GmailHeader(name: "Subject", value: subject)] + headers
        return GmailThread(id: id, historyId: "1", snippet: nil, messages: [GmailMessage(id: id, threadId: id, labelIds: ["INBOX"], snippet: snippet, internalDate: "0", payload: GmailPart(mimeType: "text/html", headers: all))])
    }

    @Test func listHeadersAreStoredAndRead() throws {
        let cache = try MailCache.inMemory()
        try cache.replaceThread(thread("a", subject: "News", headers: [GmailHeader(name: "List-Unsubscribe", value: "<https://n.example/u>"), GmailHeader(name: "List-Id", value: "<n.example>")]), for: "personal")
        let stored = try #require(try cache.message("a", accountID: "personal"))
        #expect(stored.listUnsubscribe == "<https://n.example/u>")
        #expect(stored.listKey == "list:n.example")
        #expect(stored.unsubscribe?.method == .web(URL(string: "https://n.example/u")!))
    }

    @Test func theMigrationFindsCodesInRowsCachedBeforeIt() throws {
        let queue = try DatabaseQueue()
        try MailCache.migrator.migrate(queue, upTo: "v9-label-total")
        try queue.write { db in
            for (id, subject, labels) in [("a", "482913 is your Northwind code", #"["INBOX"]"#), ("b", "Lunch", #"["INBOX"]"#), ("c", "Re: code 731206", #"["SENT"]"#)] {
                try db.execute(sql: #"INSERT INTO message (accountID, messageID, threadID, labelIDs, date, "to", cc, subject, snippet, fromName, fromAddress) VALUES ('personal', ?, ?, ?, 0, '[]', '[]', ?, '', '', '')"#, arguments: [id, id, labels, subject])
            }
        }
        let cache = try MailCache(writer: queue)
        #expect(try cache.message("a", accountID: "personal")?.code == "482913")
        #expect(try cache.message("b", accountID: "personal")?.code == nil)
        #expect(try cache.message("c", accountID: "personal")?.code == nil)
    }

    @Test func aThreadRewriteKeepsACodeFoundInTheBody() throws {
        let cache = try MailCache.inMemory()
        try cache.replaceThread(thread("a", subject: "Sign in to Northwind"), for: "personal")
        try cache.apply(FullMessageFindings(code: "731206"), messageID: "a", accountID: "personal")
        try cache.replaceThread(thread("a", subject: "Sign in to Northwind"), for: "personal")
        #expect(try cache.message("a", accountID: "personal")?.code == "731206")
    }

    @MainActor @Test func applyingUnchangedFindingsWritesNothing() async throws {
        let cache = try MailCache.inMemory()
        try cache.replaceThread(thread("a", subject: "Hello"), for: "personal")
        let changes = Locked(0)
        let observation = ValueObservation.tracking { db in try CachedMessage.fetchCount(db) }
        let cancellable = observation.start(in: cache.writer, scheduling: .immediate, onError: { _ in }, onChange: { _ in changes.withLock { $0 += 1 } })
        defer { cancellable.cancel() }
        try cache.apply(FullMessageFindings(), messageID: "a", accountID: "personal")
        try cache.apply(FullMessageFindings(listUnsubscribe: "<https://n.example/u>"), messageID: "a", accountID: "personal")
        #expect(await waitUntil { changes.withLock { $0 } >= 2 })
        await Task.yield()
        #expect(changes.withLock { $0 } == 2)
    }

    @Test func fetchingABodyFillsListHeadersAndFindsItsCode() async throws {
        let server = FakeGmailServer()
        let client = fakeAccount(server)
        var mail = FakeGmailServer.Message(id: "otp", subject: "Your Northwind sign-in", html: "<p>Your verification code is</p><p><b>482 913</b></p>", text: nil)
        mail.headers = [GmailHeader(name: "List-Unsubscribe", value: "<https://northwind.example/u>")]
        server.seed([mail], to: "me@example.com")
        let cache = try MailCache.inMemory()
        let old = CachedMessage(accountID: "personal", message: GmailMessage(id: "otp", threadId: "otp", labelIds: ["INBOX"], snippet: "", internalDate: "0", payload: GmailPart(mimeType: "text/html", headers: [GmailHeader(name: "Subject", value: "Your Northwind sign-in")])))
        try await cache.writer.write { db in try old.insert(db) }
        let loader = BodyLoader(cache: cache, clients: { _ in client }, limitBytes: { 10_000_000 })
        let loaded = try await loader.load(old, palette: .light)
        #expect(loaded.banners.code == "482913")
        #expect(loaded.banners.unsubscribe != nil)
        let stored = try #require(try cache.message("otp", accountID: "personal"))
        #expect(stored.code == "482913")
        #expect(stored.listUnsubscribe == "<https://northwind.example/u>")
    }
}

@MainActor
final class ListStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices
    var posted: [MailNotification] = []

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, webTransport: RecordingHTTP(), now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        func news(_ id: String, list: String?, from: String = "Example News <news@example.com>", labels: [String] = ["INBOX"]) -> FakeGmailServer.Message {
            var message = FakeGmailServer.Message(id: id, labelIDs: labels, from: from, subject: "News \(id)")
            message.headers = [GmailHeader(name: "List-Unsubscribe", value: "<https://news.example.com/u>")] + (list.map { [GmailHeader(name: "List-Id", value: $0)] } ?? [])
            return message
        }
        server.seed([
            news("n1", list: "<news.example.com>"),
            news("n2", list: "<news.example.com>", from: "Example Weekly <weekly@example.com>"),
            news("n3", list: "<news.example.com>", labels: ["Label_1"]),
            news("other", list: "<deals.example.com>"),
            FakeGmailServer.Message(id: "friend", labelIDs: ["INBOX"], from: "Priya <priya@example.com>", subject: "Lunch"),
        ], to: "me@example.com")
    }

    func makeStore() async -> MailStore {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        let store = MailStore(services: services)
        store.notifier = { [weak self] in self?.posted += $0 }
        store.apply(config)
        _ = await waitUntil { store.accounts.allSatisfy { $0.status == .ready } && store.snapshot.messageCount == 4 }
        return store
    }

    @Test func archivingAListTakesOnlyItsInboxConversations() async throws {
        let store = await makeStore()
        #expect(Set(store.listConversations("list:news.example.com").map(\.threadID)) == ["n1", "n2"])
        let receipt = await store.archiveList("list:news.example.com")
        #expect(receipt != nil)
        #expect(await waitUntil { store.snapshot.conversations(.inbox, accountID: nil).map(\.threadID).sorted() == ["friend", "other"] })
    }

    @Test func newMailGetsItsBodyCheckedForACodeBeforeTheAlert() async throws {
        let store = await makeStore()
        server.add(FakeGmailServer.Message(id: "otp", labelIDs: ["INBOX", "UNREAD"], from: "Northwind <no-reply@northwind.example>", subject: "Your Northwind sign-in", html: "<p>Hi Sam,</p><p>Your verification code is</p><h1>731 206</h1>", text: nil), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "chat", labelIDs: ["INBOX", "UNREAD"], from: "Priya <priya@example.com>", subject: "Dinner", text: "See you at 7"), to: "me@example.com")
        store.syncAll()
        #expect(await waitUntil { posted.count == 2 })
        #expect(posted.first { $0.subtitle == "Your Northwind sign-in" }?.code == "731206")
        #expect(posted.first { $0.subtitle == "Dinner" }?.code == nil)
        #expect(server.requestCount(pathContains: "messages/chat") == 0)
        #expect(store.snapshot.conversations(.inbox, accountID: nil).first { $0.threadID == "otp" }?.code == "731206")
    }
}
