import Foundation
import Testing
@testable import LetterboxCore

private let adelaide: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Australia/Adelaide")!
    return calendar
}()
private let english = Locale(identifier: "en_AU")
private let shop = "Northwind Supplies <orders@northwind.example>"

private func cached(_ id: String, thread: String, labels: [String], subject: String, snippet: String = "", from: String = shop, date: Date) -> CachedMessage {
    var message = GmailMessage(id: id, threadId: thread, labelIds: labels, snippet: snippet, internalDate: String(Int(date.timeIntervalSince1970 * 1000)))
    message.payload = GmailPart(mimeType: "text/html", headers: [GmailHeader(name: "From", value: from), GmailHeader(name: "To", value: "me@example.com"), GmailHeader(name: "Subject", value: subject)])
    return CachedMessage(accountID: "personal", message: message)
}

struct InlineLensConfigTests {
    let accounts = """
    [[accounts]]
    id = "personal"
    name = "Personal"
    gmail = "me@example.com"

    """

    @Test func ordersAreInlineUnlessTheConfigSaysOtherwise() throws {
        #expect(try ConfigParser.parse(accounts, platform: .macos).lenses.inline == [.orders])
        #expect(try ConfigParser.parse(accounts + "[lenses]\ninline = [\"pull-requests\", \"Builds\", \"builds\"]\n", platform: .macos).lenses.inline == [.pullRequests, .builds])
        #expect(try ConfigParser.parse(accounts + "[lenses]\ninline = []\n", platform: .macos).lenses.inline.isEmpty)
    }

    @Test func anUnknownLensIsAnErrorOnItsLine() {
        do {
            _ = try ConfigParser.parse(accounts + "[lenses]\ninline = [\"orders\", \"parcels\"]\n", platform: .macos)
            Issue.record("parcels isn't a lens")
        } catch {
            #expect(error.line == 6)
            #expect(error.problem.contains("parcels"))
        }
    }
}

struct InlineLensRowTests {
    let now = Date.at("2026-12-20T01:00:00Z")

    var messages: [CachedMessage] {
        [
            cached("a", thread: "t1", labels: ["INBOX"], subject: "Your Northwind order confirmation (#1001)", date: now.addingTimeInterval(-86400)),
            cached("b", thread: "t2", labels: ["CATEGORY_UPDATES"], subject: "Your order #1001 has shipped", date: now.addingTimeInterval(-3600)),
            cached("c", thread: "t3", labels: ["INBOX"], subject: "[Bitbucket] Pull request #3: Log slow queries (harbourline/booking-api)",
                   snippet: "Ravi Kim added you as a reviewer on pull request #3: Log slow queries", from: "Ravi Kim <pullrequests-reply@bitbucket.org>", date: now.addingTimeInterval(-600)),
            cached("d", thread: "t4", labels: ["INBOX"], subject: "Lunch on Friday?", from: "Sam Lee <sam@example.com>", date: now.addingTimeInterval(-60)),
        ]
    }

    func inbox(kinds: Set<LensKind>, messages: [CachedMessage]? = nil) -> [Conversation] {
        let messages = messages ?? self.messages
        let rows = Conversation.build(from: messages, labelID: "INBOX")
        return Conversation.withInlineLenses(rows, kinds: kinds, index: LensIndex(messages: messages), records: [:], me: LensIdentity(names: []), now: now)
    }

    @Test func aThreadShowsItsItemsLatestStateFromEveryThread() throws {
        let rows = inbox(kinds: [.orders])
        #expect(rows.map(\.id) == ["personal/t4", "personal/t3", "personal/t1"])
        let order = try #require(rows.first { $0.threadID == "t1" }?.inlineLens)
        #expect(order.key == "order:northwind.example/1001")
        #expect(order.state == .shipped)
        #expect(order.emailCount == 2)
        #expect(rows.first { $0.threadID == "t1" }?.lens == nil)
        #expect(rows.first { $0.threadID == "t3" }?.inlineLens == nil)
        #expect(rows.first { $0.threadID == "t4" }?.inlineLens == nil)
    }

    @Test func onlyTheInlineKindsShow() {
        #expect(inbox(kinds: []).allSatisfy { $0.inlineLens == nil })
        let rows = inbox(kinds: [.pullRequests])
        #expect(rows.first { $0.threadID == "t3" }?.inlineLens?.lens == .pullRequests)
        #expect(rows.first { $0.threadID == "t1" }?.inlineLens == nil)
    }

    @Test func fetchedPagesJoinTheCachedItem() throws {
        let cachedOnly = messages.filter { $0.messageID != "b" }
        let rows = Conversation.build(from: cachedOnly, labelID: "INBOX")
        let decorated = Conversation.withInlineLenses(rows, kinds: [.orders], index: LensIndex(messages: cachedOnly), extra: LensIndex(messages: messages.filter { $0.messageID == "b" }),
                                                      records: [:], me: LensIdentity(names: []), now: now)
        #expect(decorated.first { $0.threadID == "t1" }?.inlineLens?.state == .shipped)
    }

    @Test func theStoredRecordWins() {
        let record = LensItemRecord(key: "order:northwind.example/1001", lens: .orders, state: .delivered, title: "", updated: now)
        let rows = Conversation.build(from: messages, labelID: "INBOX")
        let decorated = Conversation.withInlineLenses(rows, kinds: [.orders], index: LensIndex(messages: messages), records: [record.key: record], me: LensIdentity(names: []), now: now)
        #expect(decorated.first { $0.threadID == "t1" }?.inlineLens?.stateTitle == "Delivered")
    }

    @Test func thePillSaysWhenItArrives() throws {
        var shipped = messages
        shipped[1].lensEvent?.order?.arrives = adelaide.date(from: DateComponents(year: 2026, month: 12, day: 24))
        let item = try #require(inbox(kinds: [.orders], messages: shipped).first { $0.threadID == "t1" }?.inlineLens)
        #expect(item.inlineDetail(now: now, calendar: adelaide, locale: english) == "Arrives Thu")
        #expect(OrderDates.arrivalLine(adelaide.date(from: DateComponents(year: 2026, month: 12, day: 24))!, now: now, calendar: adelaide, locale: english) == "Arrives Thursday")
        var delivered = shipped
        delivered.append(cached("e", thread: "t2", labels: [], subject: "Your order #1001 has been delivered", date: now.addingTimeInterval(-60)))
        let done = try #require(inbox(kinds: [.orders], messages: delivered).first { $0.threadID == "t1" }?.inlineLens)
        #expect(done.inlineDetail(now: now) == nil)
        #expect(done.inlinePill(now: now) == "Delivered")
    }
}

@MainActor
struct InlineLensStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_11", name: "Orders")])
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        server.add(FakeGmailServer.Message(id: "o1", labelIDs: ["INBOX", "Label_11"], from: shop, subject: "Your order #NW-1 is confirmed", date: .now.addingTimeInterval(-7200)), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "o2", labelIDs: ["Label_11", "STARRED"], from: shop, subject: "Your order #NW-1 has shipped", date: .now.addingTimeInterval(-3600)), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "m1", labelIDs: ["INBOX"], from: "Sam Lee <sam@example.com>", subject: "Lunch on Friday?", date: .now.addingTimeInterval(-60)), to: "me@example.com")
    }

    func config(inline: [LensKind] = [.orders], folder: Bool = false) -> AppConfig {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        config.lenses.inline = inline
        if folder {
            config.sidebar.favourites.append(.folder(AppConfig.Folder(name: "Orders", labels: [AppConfig.LabelReference(accountID: "personal", name: "Orders")], lens: .orders)))
        }
        return config
    }

    func orderRow(_ store: MailStore) -> Conversation? {
        store.sections.flatMap(\.rows).first { $0.conversation.threadID == "o1" }?.conversation
    }

    @Test func inboxRowsKeepTheirLayoutAndGainThePill() async throws {
        let store = MailStore(services: services)
        store.apply(config())
        #expect(await waitUntil { store.listCount == 2 && orderRow(store)?.inlineLens?.state == .shipped })
        let rows = store.sections.flatMap(\.rows).map(\.conversation)
        #expect(rows.map(\.id) == ["personal/m1", "personal/o1"])
        #expect(rows[1].inlineLens?.state == .shipped)
        #expect(rows[0].inlineLens == nil)
        #expect(!store.sections.contains { DayGrouping.lensGroups.contains($0.group) })
    }

    @Test func turnedOffRowsStayPlain() async throws {
        let store = MailStore(services: services)
        store.apply(config(inline: []))
        #expect(await waitUntil { store.listCount == 2 && (try? services.cache.lensRecords()["order:northwind.example/nw-1"]?.state) == .shipped })
        #expect(store.sections.flatMap(\.rows).allSatisfy { $0.conversation.inlineLens == nil })
    }

    @Test func aLensFolderIsUnchanged() async throws {
        let store = MailStore(services: services)
        let config = config(folder: true)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_11" } == true })
        store.selection = try #require(config.sidebar.folders.first?.selection(in: store.accounts))
        #expect(await waitUntil { store.listCount == 1 && store.sections.first?.rows.first?.conversation.lens?.state == .shipped })
        let row = try #require(store.sections.first?.rows.first?.conversation)
        #expect(row.lens?.state == .shipped)
        #expect(row.inlineLens == nil)
    }

    @Test func theReaderShowsTheCardOverTheThreadAlone() async throws {
        let store = MailStore(services: services)
        store.apply(config())
        #expect(await waitUntil { orderRow(store)?.inlineLens?.state == .shipped })
        let row = try #require(orderRow(store))
        let loader = BodyLoader(cache: services.cache, clients: { _ in nil }, limitBytes: { 10_000_000 })
        let reader = ReaderStore(loader: loader)
        reader.lensIdentity = store.lensIdentity
        reader.lensKinds = store.lensKinds
        reader.show(row)
        #expect(reader.presentation.lensItem?.key == "order:northwind.example/nw-1")
        #expect(await waitUntil { !reader.isLoading })
        #expect(reader.messages.map(\.messageID) == ["o1"])
        #expect(reader.presentation.lensItem?.state == .shipped)
    }
}
