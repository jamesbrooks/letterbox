import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct SignInCodeTests {
    static func gmail(_ id: String, thread: String = "t", labels: [String] = ["INBOX", "UNREAD"], subject: String, snippet: String = "", minutesAgo: Double = 0) -> GmailMessage {
        let date = String(Int64(Date.now.addingTimeInterval(-minutesAgo * 60).timeIntervalSince1970 * 1000))
        let headers = [GmailHeader(name: "From", value: "Fernhill Hosting <no-reply@fernhill.example>"), GmailHeader(name: "Subject", value: subject)]
        return GmailMessage(id: id, threadId: thread, labelIds: labels, snippet: snippet, internalDate: date, payload: GmailPart(mimeType: "text/plain", headers: headers))
    }

    @Test func upgradingAMainCacheKeepsRowsAndFindsCodes() throws {
        let queue = try DatabaseQueue()
        try MailCache.migrator.migrate(queue, upTo: "v9-label-total")
        try queue.write { db in
            let sql = "INSERT INTO message(accountID, messageID, threadID, labelIDs, date, \"from\", \"to\", cc, subject, snippet, fromName, fromAddress) VALUES (?, ?, ?, ?, ?, NULL, '[]', '[]', ?, ?, '', '')"
            try db.execute(sql: sql, arguments: ["personal", "a", "ta", #"["INBOX"]"#, Date.now, "Your sign-in code", "482913 is your code to sign in."])
            try db.execute(sql: sql, arguments: ["personal", "b", "tb", #"["INBOX"]"#, Date.now, "Lunch", "See you at 12"])
            try db.execute(sql: sql, arguments: ["personal", "c", "tc", #"["SENT"]"#, Date.now, "Re: your code is 731206", ""])
        }
        let cache = try MailCache(writer: queue)
        let messages = try cache.messages().sorted { $0.messageID < $1.messageID }
        #expect(messages.map(\.messageID) == ["a", "b", "c"])
        #expect(messages.map(\.code) == ["482913", nil, nil])
        #expect(try queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations") }.contains("v10-sign-in-codes"))
    }

    @Test func aThreadRewriteKeepsACodeFoundInTheBody() throws {
        let cache = try MailCache.inMemory()
        try cache.replaceThread(GmailThread(id: "t", historyId: "1", messages: [Self.gmail("m", subject: "Your sign-in code")]), for: "personal")
        #expect(try cache.message("m", accountID: "personal")?.code == nil)
        try cache.setSignIn(code: "482913", link: nil, messageID: "m", accountID: "personal")
        try cache.replaceThread(GmailThread(id: "t", historyId: "2", messages: [Self.gmail("m", labels: ["INBOX"], subject: "Your sign-in code")]), for: "personal")
        let message = try #require(try cache.message("m", accountID: "personal"))
        #expect(message.code == "482913")
        #expect(!message.isUnread)
    }

    @Test func setSignInKeepsAnEarlierCode() throws {
        let cache = try MailCache.inMemory()
        try cache.replaceThread(GmailThread(id: "t", historyId: "1", messages: [Self.gmail("m", subject: "482913 is your code")]), for: "personal")
        let kept = try cache.setSignIn(code: "111111", link: nil, messageID: "m", accountID: "personal")
        #expect(kept?.code == "482913")
        let link = try cache.setSignIn(code: nil, link: "https://fernhill.example/in", messageID: "m", accountID: "personal")
        #expect(link?.signIn == .code("482913"))
    }

    @Test func rowsOfferTheCodeForADayOnly() {
        let fresh = CachedMessage(accountID: "personal", message: Self.gmail("new", thread: "a", subject: "482913 is your code", minutesAgo: 5))
        let stale = CachedMessage(accountID: "personal", message: Self.gmail("old", thread: "b", subject: "731206 is your code", minutesAgo: 25 * 60))
        let conversations = Conversation.build(from: [fresh, stale], labelID: "INBOX")
        let rows = conversations.map { ListRow(conversation: $0, time: "", group: .today, now: .now) }
        #expect(rows.first { $0.id == "personal/a" }?.signIn == .code("482913"))
        #expect(rows.first { $0.id == "personal/b" }?.signIn == nil)
        #expect(conversations.first { $0.id == "personal/b" }?.signInMessage?.code == "731206")
    }

    @Test func theNewestCodedMessageInAThreadWins() {
        let older = CachedMessage(accountID: "p", message: Self.gmail("1", subject: "Your code is 111111", minutesAgo: 10))
        let newer = CachedMessage(accountID: "p", message: Self.gmail("2", subject: "Your code is 222222", minutesAgo: 2))
        let plain = CachedMessage(accountID: "p", message: Self.gmail("3", subject: "Re: thanks", minutesAgo: 1))
        #expect(Conversation.build(from: [older, newer, plain], labelID: "INBOX").first?.signInMessage?.code == "222222")
    }

    @Test func signInTitlesAndCopyText() {
        #expect(SignIn.code("482913").chipTitle == "Copy 482 913")
        #expect(SignIn.code("482913").copyText == "482913")
        #expect(SignIn.code("AB12-CD34").chipTitle == "Copy AB12-CD34")
        let link = SignIn(code: nil, link: "https://fernhill.example/in?t=1")
        #expect(link?.chipTitle == "Copy Link")
        #expect(link?.copyText == "https://fernhill.example/in?t=1")
        #expect(SignIn(code: nil, link: nil) == nil)
    }

    @Test func notificationsShowTheCodeWhenTheSnippetDoesNot() {
        var message = CachedMessage(accountID: "p", message: Self.gmail("m", subject: "Your sign-in code", snippet: "Hi Sam, use the code below to finish signing in."))
        message.code = "482913"
        let plan = NewMailNotifications.plan([message])
        #expect(plan[0].body == "Code 482 913\nHi Sam, use the code below to finish signing in.")
        #expect(plan[0].signIn == .code("482913"))
        let shown = CachedMessage(accountID: "p", message: Self.gmail("n", subject: "Sign in", snippet: "482 913 is your code to sign in."))
        #expect(NewMailNotifications.plan([shown])[0].body == "482 913 is your code to sign in.")
        #expect(NewMailNotifications.plan([shown])[0].signIn == .code("482913"))
    }

    @Test func codesKeepTheirOwnAlertInABurst() {
        var messages = (0 ..< 6).map { CachedMessage(accountID: "p", message: Self.gmail("m\($0)", thread: "t\($0)", subject: "Hello \($0)", minutesAgo: Double($0))) }
        messages.append(CachedMessage(accountID: "p", message: Self.gmail("code", thread: "tc", subject: "Your code is 482913")))
        let plan = NewMailNotifications.plan(messages)
        #expect(plan.count == 2)
        #expect(plan[0].signIn == .code("482913"))
        #expect(plan[1].title == "6 new messages")
    }
}

@MainActor
struct SignInCopiesTests {
    @Test func copiedShowsForAMomentAndTheOfferStays() {
        var now = Date(timeIntervalSince1970: 1000)
        let copies = SignInCopies(now: { now })
        let message = CachedMessage(accountID: "p", message: SignInCodeTests.gmail("m", subject: "482913 is your code"))
        #expect(!copies.showsCopied(message) && !copies.wasCopied(message))
        copies.didCopy(message)
        #expect(copies.showsCopied(message) && copies.wasCopied(message))
        now += 2
        #expect(!copies.showsCopied(message))
        #expect(copies.wasCopied(message))
    }
}

@MainActor
final class SignInArrivalTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices
    var posted: [MailNotification] = []

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        server.seed([FakeGmailServer.Message(id: "old", labelIDs: ["INBOX", "UNREAD"], subject: "Old")], to: "me@example.com")
    }

    func makeStore(notifications: Bool = true) async -> MailStore {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com", notifications: notifications)]
        let store = MailStore(services: services)
        store.notifier = { [weak self] in self?.posted += $0 }
        store.apply(config)
        _ = await waitUntil { store.accounts.allSatisfy { $0.status == .ready } && store.inboxUnreadTotal == 1 }
        return store
    }

    static let filler = String(repeating: "Thanks for using Fernhill Hosting. ", count: 6)
    static func codeMail() -> FakeGmailServer.Message {
        FakeGmailServer.Message(id: "otp", labelIDs: ["INBOX", "UNREAD"], from: "Fernhill Hosting <no-reply@fernhill.example>", subject: "Your sign-in code", html: "<p>\(filler)</p><p>Your verification code is</p><h1>482 913</h1>", text: nil)
    }

    @Test func aCodeInTheBodyReachesTheRowTheNotificationAndTheArrivalSignal() async throws {
        let store = await makeStore()
        #expect(store.arrivedSignIn == nil)
        server.add(Self.codeMail(), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "lunch", labelIDs: ["INBOX", "UNREAD"], subject: "Lunch", text: "Free at 12?"), to: "me@example.com")
        await store.syncAllAndWait()
        #expect(await waitUntil { self.posted.count == 2 })
        let alert = try #require(posted.first { $0.subtitle == "Your sign-in code" })
        #expect(alert.signIn == .code("482913"))
        #expect(alert.body.hasPrefix("Code 482 913\n"))
        #expect(posted.first { $0.subtitle == "Lunch" }?.signIn == nil)
        #expect(store.arrivedSignIn?.signIn == .code("482913"))
        #expect(store.arrivedSignIn?.message.messageID == "otp")
        #expect(await waitUntil { store.sections.flatMap(\.rows).first { $0.id == "personal/otp" }?.signIn == .code("482913") })
        #expect(try services.cache.message("otp", accountID: "personal")?.isUnread == true)
        #expect(try services.cache.message("otp", accountID: "personal")?.has("INBOX") == true)
    }

    @Test func codesArriveEvenWithNotificationsOff() async throws {
        let store = await makeStore(notifications: false)
        server.add(Self.codeMail(), to: "me@example.com")
        await store.syncAllAndWait()
        #expect(store.arrivedSignIn?.signIn == .code("482913"))
        #expect(posted.isEmpty)
    }

    @Test func openingABodyFindsACodeTheSnippetMissed() async throws {
        _ = await makeStore(notifications: false)
        server.add(Self.codeMail(), to: "me@example.com")
        let loader = services.bodyLoader
        try services.cache.replaceThread(GmailThread(id: "otp", historyId: "1", messages: [SignInCodeTests.gmail("otp", thread: "otp", subject: "Your sign-in code", snippet: Self.filler)]), for: "personal")
        let row = try #require(try services.cache.message("otp", accountID: "personal"))
        #expect(row.signIn == nil)
        let loaded = try await loader.load(row, palette: .light)
        #expect(loaded.signIn == .code("482913"))
        #expect(try services.cache.message("otp", accountID: "personal")?.code == "482913")
    }

    @Test func ordinaryMailIsNeverFetchedForCodes() async throws {
        let store = await makeStore(notifications: false)
        server.resetRequests()
        server.add(FakeGmailServer.Message(id: "bill", labelIDs: ["INBOX", "UNREAD"], subject: "Your electricity bill is ready", text: "Amount due: $284.17 by 29 December."), to: "me@example.com")
        await store.syncAllAndWait()
        #expect(store.arrivedSignIn == nil)
        #expect(server.requestCount(pathContains: "format=full") == 0)
    }
}

@Test func buttonInkReadsOnEveryAccent() throws {
    for name in ConfigFolder.themeNames {
        let url = try #require(ConfigFolder.starterURL(for: name, theme: true))
        let theme = try Theme.parse(try String(contentsOf: url, encoding: .utf8), name: name, file: "\(name).toml")
        let accent = theme[.accent]
        #expect(accent.contrast(with: accent.legibleInk) >= 3, "\(name)")
    }
}
