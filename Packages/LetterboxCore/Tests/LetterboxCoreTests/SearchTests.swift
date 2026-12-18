import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct SearchQueryTests {
    let now = Date.at("2026-12-14T12:00:00Z")
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    @Test func wordsBecomePrefixTermsAndQuotesStayExact() {
        let query = SearchQuery(#"kitch reno "bin hire""#)
        #expect(query.ftsMatch == #""kitch" * AND "reno" * AND "bin hire""#)
        #expect(query.isLocallySupported)
    }

    @Test func addressesSplitLikeTheTokenizer() {
        let query = SearchQuery("from:sam@example.net")
        #expect(query.terms == [SearchQuery.Term(field: .sender, tokens: ["sam", "example", "net"], prefix: true)])
        #expect(query.ftsMatch == #"sender : "sam example net" *"#)
    }

    @Test func operatorsBecomeFilters() {
        let query = SearchQuery(#"from:"Sam Lee" to:tom subject:tiles is:unread is:starred in:sent -is:important label:Receipts has:attachment"#, now: now, calendar: calendar)
        #expect(query.terms.map(\.field) == [.sender, .recipients, .subject])
        #expect(query.terms[0].prefix == false)
        #expect(query.requiredLabels == ["UNREAD", "STARRED", "SENT"])
        #expect(query.excludedLabels == ["IMPORTANT"])
        #expect(query.labelNames == ["receipts"])
        #expect(query.hasAttachment)
        #expect(!query.includesBinAndSpam)
        #expect(query.highlightTerms.contains("tiles"))
    }

    @Test func orAndNegationFollowGmail() {
        #expect(SearchQuery("tiles grey OR blue -oven").ftsMatch == #""tiles" * AND ("grey" * OR "blue" *) NOT "oven" *"#)
        #expect(!SearchQuery("-oven").isLocallySupported)
    }

    @Test func datesAndRelativeAges() {
        let query = SearchQuery("after:2026/12/01 before:12/10/2026 older_than:2d", now: now, calendar: calendar)
        #expect(query.after == Date.at("2026-12-01T00:00:00Z"))
        #expect(query.before == Date.at("2026-12-10T00:00:00Z"))
        #expect(SearchQuery("newer_than:1m", now: now, calendar: calendar).after == Date.at("2026-11-14T12:00:00Z"))
    }

    @Test func operatorsTheCacheCantAnswerLeaveItToGmail() {
        #expect(!SearchQuery("larger:5M").isLocallySupported)
        #expect(!SearchQuery("filename:pdf").isLocallySupported)
        #expect(SearchQuery("in:trash oven").includesBinAndSpam)
        #expect(SearchQuery("http://example.com 10:30").isLocallySupported)
        #expect(SearchQuery("  ").isEmpty)
    }

    @Test func highlightsMarkWordStartsOnly() {
        let text = "Tile quote: retiled Café tiles"
        let marked = SearchHighlight.ranges(of: ["tile", "cafe"], in: text).map { String(text[$0]) }
        #expect(marked == ["Tile", "tile", "Café"])
    }
}

struct LocalSearchTests {
    let cache: MailCache
    let now = Date.at("2026-12-14T12:00:00Z")

    init() throws {
        cache = try MailCache.inMemory()
    }

    func gmail(_ id: String, thread: String? = nil, labels: [String] = ["INBOX"], from: String = "Sam Lee <sam@example.net>", to: String = "James <james@example.com>", cc: String? = nil, subject: String = "Hello", snippet: String = "", daysAgo: Double = 1, mimeType: String = "text/plain") -> GmailMessage {
        var headers = [GmailHeader(name: "From", value: from), GmailHeader(name: "To", value: to), GmailHeader(name: "Subject", value: subject)]
        if let cc { headers.append(GmailHeader(name: "Cc", value: cc)) }
        let date = now.addingTimeInterval(-daysAgo * 86400)
        return GmailMessage(id: id, threadId: thread ?? id, labelIds: labels, snippet: snippet, internalDate: String(Int(date.timeIntervalSince1970 * 1000)), payload: GmailPart(mimeType: mimeType, headers: headers))
    }

    func store(_ messages: [GmailMessage], account: String = "personal") throws {
        let threads = Dictionary(grouping: messages, by: \.threadId).map { GmailThread(id: $0.key, historyId: "1", snippet: nil, messages: $0.value) }
        try cache.replaceThreads(threads, for: account)
    }

    func ids(_ text: String, scope: MailboxSelection? = nil, accounts: [String] = ["personal", "work"]) throws -> [String] {
        try cache.search(SearchQuery(text, now: now), scope: scope, accountIDs: accounts, now: now).map(\.message.messageID)
    }

    @Test func indexesSubjectSenderRecipientsAndSnippetWithPrefixes() throws {
        try store([
            gmail("a", subject: "Kitchen renovation"),
            gmail("b", from: "Priya Shah <priya@studio.example>", subject: "Standup"),
            gmail("c", from: "X <x@example.com>", to: "Tom Reid <tom@studio.example>", subject: "Plans"),
            gmail("d", from: "X <x@example.com>", cc: "Dana <dana@client.example>", subject: "Plans"),
            gmail("e", from: "X <x@example.com>", subject: "Other", snippet: "the pavlova is sorted"),
        ])
        #expect(try ids("kitch") == ["a"])
        #expect(try ids("ren") == ["a"])
        #expect(try ids("pri") == ["b"])
        #expect(try ids("studio.example") == ["b", "c"])
        #expect(try ids("tom") == ["c"])
        #expect(try ids("dana") == ["d"])
        #expect(try ids("pavl") == ["e"])
        #expect(try ids("from:priya") == ["b"])
        #expect(try ids("to:tom") == ["c"])
        #expect(try ids("from:tom").isEmpty)
        #expect(try ids("zzz").isEmpty)
    }

    @Test func bodiesAreIndexedWhenCachedAndDroppedOnEviction() throws {
        try store([gmail("a", subject: "One"), gmail("b", subject: "Two")])
        #expect(try ids("tiles").isEmpty)
        let html = "<html><head><style>.tiles{color:red}</style></head><body><p>The <b>tiles</b> arrived</p></body></html>"
        try cache.storeBody(CachedBody(accountID: "personal", messageID: "a", html: html, text: nil, attachments: [], inlineImages: [:], lastAccess: now), limitBytes: 1_000_000)
        #expect(try ids("tiles") == ["a"])
        #expect(try ids("color").isEmpty)
        #expect(try ids("one tiles") == ["a"])

        try cache.storeBody(CachedBody(accountID: "personal", messageID: "b", html: nil, text: String(repeating: "grout ", count: 400), attachments: [], inlineImages: [:], lastAccess: now.addingTimeInterval(1)), limitBytes: 2500)
        #expect(try ids("grout") == ["b"])
        #expect(try ids("tiles").isEmpty)
        #expect(try ids("one") == ["a"])
    }

    @Test func deletingAMessageRemovesItsRowAndBody() throws {
        try store([gmail("a", subject: "Tiles")])
        try cache.storeBody(CachedBody(accountID: "personal", messageID: "a", html: nil, text: "grout", attachments: [], inlineImages: [:], lastAccess: now), limitBytes: 1_000_000)
        try cache.deleteMessage("a", for: "personal")
        #expect(try ids("tiles").isEmpty)
        #expect(try cache.bodyCacheSize() == 0)
        try store([gmail("a", subject: "Tiles again")])
        #expect(try ids("tiles") == ["a"])
        #expect(try ids("grout").isEmpty)
    }

    @Test func changedHeadersAreReindexedButLabelChangesLeaveTheIndexAlone() throws {
        try store([gmail("a", subject: "Draft subject")])
        try store([gmail("a", subject: "Final subject")])
        #expect(try ids("draft").isEmpty)
        #expect(try ids("final") == ["a"])
        try cache.updateLabels(messageID: "a", accountID: "personal", adding: ["STARRED"], removing: [])
        #expect(try ids("final is:starred") == ["a"])
    }

    @Test func filtersByLabelsDatesAttachmentsAndScope() throws {
        try cache.replaceLabels([GmailLabel(id: "Label_1", name: "Receipts"), GmailLabel(id: "INBOX", name: "INBOX", type: "system")], for: "personal")
        try store([
            gmail("unread", labels: ["INBOX", "UNREAD"], subject: "Order", daysAgo: 1),
            gmail("sent", labels: ["SENT"], subject: "Order", daysAgo: 2),
            gmail("receipt", labels: ["Label_1"], subject: "Order", daysAgo: 3, mimeType: "multipart/mixed"),
            gmail("binned", labels: ["TRASH"], subject: "Order", daysAgo: 4),
            gmail("starred", labels: ["INBOX", "STARRED"], subject: "Order", daysAgo: 40),
        ])
        try store([gmail("work", labels: ["INBOX"], subject: "Order", daysAgo: 5)], account: "work")
        #expect(try ids("order") == ["unread", "sent", "receipt", "work", "starred"])
        #expect(try ids("order is:unread") == ["unread"])
        #expect(try ids("order is:read in:inbox") == ["work", "starred"])
        #expect(try ids("in:sent") == ["sent"])
        #expect(try ids("label:receipts") == ["receipt"])
        #expect(try ids("label:nothing").isEmpty)
        #expect(try ids("has:attachment") == ["receipt"])
        #expect(try ids("order in:trash") == ["binned"])
        #expect(try ids("in:anywhere order").contains("binned"))
        #expect(try ids("order is:starred") == ["starred"])
        #expect(try ids("order older_than:30d") == ["starred"])
        #expect(try ids("order after:2026/12/12") == ["unread", "sent"])
        #expect(try ids("order", scope: .unified(.inbox)) == ["unread", "work", "starred"])
        #expect(try ids("order", scope: .account("work", .inbox)) == ["work"])
        #expect(try ids("order", accounts: ["personal"]).contains("work") == false)
        #expect(try ids("order larger:1M").isEmpty)
    }

    @Test func resultsAreConversationsShowingTheNewestMatch() throws {
        try store([
            gmail("t1", thread: "t", labels: ["INBOX"], subject: "Tiles", daysAgo: 3),
            gmail("t2", thread: "t", labels: ["SENT"], from: "James <james@example.com>", to: "Sam Lee <sam@example.net>", subject: "Re: Tiles", daysAgo: 2),
            gmail("t3", thread: "t", labels: ["INBOX", "UNREAD"], subject: "Re: Tiles", snippet: "something else entirely", daysAgo: 1),
        ])
        let results = try cache.search(SearchQuery("james"), scope: nil, accountIDs: ["personal"], now: now)
        #expect(results.count == 1)
        #expect(results[0].message.messageID == "t3")
        #expect(results[0].count == 3)
        #expect(results[0].isUnread)
        let sent = try cache.search(SearchQuery("from:james"), scope: nil, accountIDs: ["personal"], now: now)
        #expect(sent[0].message.messageID == "t2")
        #expect(sent[0].sender == "To: Sam")
    }

    @Test func rankingPrefersSubjectHitsAndRecentMailWhenCut() throws {
        try store([
            gmail("snippetOld", subject: "Weekly news", snippet: "mentions the pavlova", daysAgo: 300),
            gmail("subjectOld", subject: "Pavlova recipe", daysAgo: 300),
            gmail("subjectNew", subject: "Pavlova again", daysAgo: 1),
        ])
        let top = try cache.search(SearchQuery("pavlova"), scope: nil, accountIDs: ["personal"], limit: 2, now: now).map(\.message.messageID)
        #expect(Set(top) == ["subjectNew", "subjectOld"])
        #expect(top == ["subjectNew", "subjectOld"])
        let best = try cache.search(SearchQuery("pavlova"), scope: nil, accountIDs: ["personal"], limit: 1, now: now).map(\.message.messageID)
        #expect(best == ["subjectNew"])
    }

    @Test func includedAndExcludedThreadsFromGmail() throws {
        try store([gmail("a", subject: "Alpha"), gmail("b", subject: "Beta")])
        let results = try cache.search(SearchQuery("alpha"), scope: nil, accountIDs: ["personal"],
                                       including: [ThreadRef(accountID: "personal", threadID: "b"), ThreadRef(accountID: "personal", threadID: "missing")],
                                       excluding: ["personal/a"], now: now)
        #expect(results.map(\.message.messageID) == ["b"])
    }

    @Test func openedThreadsOutsideTheWindowAreKeptForAWeek() throws {
        try store([gmail("inbox", labels: ["INBOX"], daysAgo: 1), gmail("archived", labels: [], daysAgo: 2), gmail("opened", labels: [], daysAgo: 3)])
        try cache.markOpened(threadID: "opened", accountID: "personal", at: now)
        try store([gmail("opened", labels: [], subject: "Refetched", daysAgo: 3)])
        try cache.prune(accountID: "personal", limit: 100, now: now.addingTimeInterval(86400))
        #expect(try cache.messages().map(\.messageID).sorted() == ["inbox", "opened"])
        try cache.prune(accountID: "personal", limit: 100, now: now.addingTimeInterval(8 * 86400))
        #expect(try cache.messages().map(\.messageID) == ["inbox"])
    }

    @Test func existingBodiesAreIndexedInTheBackground() throws {
        try store([gmail("a", subject: "One")])
        try cache.storeBody(CachedBody(accountID: "personal", messageID: "a", html: nil, text: "grout", attachments: [], inlineImages: [:], lastAccess: now), limitBytes: 1_000_000)
        try cache.writer.write { db in try db.execute(sql: "UPDATE body SET plainText = NULL") }
        #expect(try ids("grout").isEmpty)
        #expect(try cache.indexBodiesWithoutText() == 1)
        #expect(try cache.indexBodiesWithoutText() == 0)
        #expect(try ids("grout") == ["a"])
    }

    @Test func searchingThreeThousandMessagesIsQuick() throws {
        let words = ["kitchen", "invoice", "standup", "release", "photos", "dinner", "renewal", "weekend", "deploy", "booking"]
        var messages: [GmailMessage] = []
        for index in 0 ..< 3000 {
            messages.append(gmail("m\(index)", thread: "t\(index / 2)", from: "Person \(index % 40) <p\(index % 40)@example.com>", subject: "\(words[index % 10]) \(index)", snippet: "Some text about \(words[(index * 7) % 10]) and more", daysAgo: Double(index) / 10))
        }
        try store(messages)
        _ = try ids("kitchen")
        let clock = ContinuousClock()
        for text in ["k", "ki", "kitchen", "from:person", "is:unread", "kitchen invoice"] {
            let elapsed = try clock.measure { _ = try cache.search(SearchQuery(text, now: now), scope: nil, accountIDs: ["personal"], now: now) }
            print("Search for \(text): \(elapsed)")
            #expect(elapsed < .milliseconds(250))
        }
    }
}

@MainActor
struct SearchStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices
    let base = Date.now

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com")
        server.seed([
            FakeGmailServer.Message(id: "recent", labelIDs: ["INBOX"], subject: "Kitchen tiles", date: base.addingTimeInterval(-3600), text: "The grey ones"),
            FakeGmailServer.Message(id: "other", labelIDs: ["INBOX", "UNREAD"], subject: "Lunch", date: base.addingTimeInterval(-7200), text: "Kitchen is closed"),
            FakeGmailServer.Message(id: "old1", labelIDs: [], subject: "Kitchen quote 2019", date: base.addingTimeInterval(-86400 * 2000), text: "Old quote"),
            FakeGmailServer.Message(id: "old2", labelIDs: ["UNREAD"], subject: "Kitchen plans 2018", date: base.addingTimeInterval(-86400 * 2400), text: "Older plans"),
        ], to: "me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
    }

    var config: AppConfig {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        return config
    }

    func ready() async -> MailStore {
        let store = MailStore(services: services)
        store.gmailSearchDelay = .milliseconds(30)
        store.apply(config)
        _ = await waitUntil { store.listCount == 2 && store.accounts.first?.status == .ready }
        return store
    }


    var searchQueries: [String] {
        server.requests.filter { $0.url!.path.hasSuffix("/threads") }.compactMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value }
            .filter { $0 != SyncEngine.windowQuery }
    }

    func rows(_ store: MailStore) -> [(DayGroup, String)] {
        store.sections.flatMap { section in section.rows.map { (section.group, $0.conversation.message.messageID) } }
    }

    @Test func typingShowsLocalResultsAtOnceThenGmailsOlderOnes() async throws {
        let store = await ready()
        store.searchText = "kit"
        #expect(await waitUntil { store.listCount == 2 })
        #expect(store.title == "Searching All Mailboxes")
        store.searchText = "kitc"
        store.searchText = "kitchen"
        #expect(await waitUntil { store.sections.contains { $0.group == .gmailResults } })
        #expect(searchQueries == ["kitchen"])
        let older = store.sections.first { $0.group == .gmailResults }!.rows.map(\.conversation.message.messageID)
        #expect(older == ["old1", "old2"])
        #expect(rows(store).filter { $0.0 != .gmailResults }.map(\.1).sorted() == ["other", "recent"])
        #expect(store.gmailSearch == .done(more: false))
        #expect(store.highlightTerms == ["kitchen"])
        #expect(try services.cache.message("old1", accountID: "personal") == nil)
    }

    @Test func gmailRequestsCarryTheRawQueryScopeAndPages() async throws {
        let client = fakeAccount(server, email: "two@example.com")
        server.seed((0 ..< 25).map { FakeGmailServer.Message(id: "x\($0)", labelIDs: ["INBOX"], subject: "Report \($0)", date: base.addingTimeInterval(Double(-$0) * 60)) }, to: "two@example.com")
        let first = try await GmailSearch.page("from:sender report", scope: .unified(.inbox), accountID: "two", client: client)
        let request = try #require(server.requests.last?.url)
        let items = URLComponents(url: request, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(items.contains(URLQueryItem(name: "q", value: "from:sender report")))
        #expect(items.contains(URLQueryItem(name: "labelIds", value: "INBOX")))
        #expect(items.contains(URLQueryItem(name: "maxResults", value: "20")))
        #expect(first.threadIDs.count == 20)
        let second = try await GmailSearch.page("from:sender report", scope: nil, accountID: "two", client: client, pageToken: first.nextPageToken)
        #expect(second.threadIDs.count == 5)
        #expect(second.nextPageToken == nil)
        #expect(URLComponents(url: server.requests.last!.url!, resolvingAgainstBaseURL: false)!.queryItems!.contains { $0.name == "pageToken" })
    }

    @Test func gmailHitsAlreadyCachedJoinTheLocalResults() async throws {
        let store = await ready()
        store.searchText = "closed"
        #expect(await waitUntil { store.gmailSearch == .done(more: false) })
        #expect(await waitUntil { rows(store).map(\.1) == ["other"] })
        #expect(!store.sections.contains { $0.group == .gmailResults })
    }

    @Test func changingTheQueryCancelsTheGmailSearch() async throws {
        let store = await ready()
        store.gmailSearchDelay = .milliseconds(50)
        store.searchText = "kitchen"
        await Task.yield()
        store.searchText = "lunch"
        #expect(await waitUntil { store.gmailSearch == .done(more: false) })
        #expect(searchQueries == ["lunch"])
        store.searchText = ""
        #expect(!store.isSearching)
        #expect(store.listCount == 2)
        #expect(store.title == "Inbox")
    }

    @Test func openingAnOlderResultCachesItAndActionsWork() async throws {
        let store = await ready()
        let reader = ReaderStore(loader: services.bodyLoader)
        store.searchText = "kitchen"
        #expect(await waitUntil { store.sections.contains { $0.group == .gmailResults } })
        let old = try #require(store.conversation(id: "personal/old2"))
        store.listSelection.select(old.id)
        reader.show(store.focusedConversation)
        #expect(await waitUntil { reader.messages.count == 1 && !reader.isLoading })
        #expect(try services.cache.message("old2", accountID: "personal") != nil)
        #expect(await waitUntil { server.message("old2", in: "me@example.com")?.labelIDs.contains("UNREAD") == false })
        #expect(await waitUntil { store.sections.first { $0.group == .gmailResults }?.rows.map(\.id).contains("personal/old2") == true })

        store.listSelection.select("personal/old1")
        let receipt = await store.perform(.delete)
        #expect(receipt != nil)
        #expect(await waitUntil { store.conversation(id: "personal/old1") == nil })
        #expect(await waitUntil { server.message("old1", in: "me@example.com")?.labelIDs.contains("TRASH") == true })

        store.listSelection.select("personal/recent")
        reader.show(store.focusedConversation)
        #expect(await waitUntil { reader.conversation?.id == "personal/recent" && !reader.isLoading })
        await store.perform(.archive)
        #expect(await waitUntil { server.message("recent", in: "me@example.com")?.labelIDs.contains("INBOX") == false })
        #expect(store.conversation(id: "personal/recent") != nil)
        #expect(store.isSearching)
    }

    @Test func resultsStayPutWhileYouWorkThroughThem() async throws {
        let store = await ready()
        store.searchText = "is:unread"
        #expect(await waitUntil { store.conversation(id: "personal/other") != nil })
        store.listSelection.select("personal/other")
        #expect(await waitUntil { server.message("other", in: "me@example.com")?.labelIDs.contains("UNREAD") == false })
        try await Task.sleep(for: .milliseconds(30))
        #expect(store.conversation(id: "personal/other")?.isUnread == false)
        #expect(store.listSelection.focus == "personal/other")

        await store.perform(.delete)
        #expect(await waitUntil { store.conversation(id: "personal/other") == nil })
    }

    @Test func currentMailboxScopeNarrowsBothSearches() async throws {
        let store = await ready()
        store.searchAllMailboxes = false
        store.searchText = "kitchen"
        #expect(await waitUntil { store.gmailSearch == .done(more: false) })
        #expect(await waitUntil { rows(store).map(\.1).sorted() == ["other", "recent"] })
        #expect(store.title == "Searching Inbox")
        let request = server.requests.last { $0.url!.query?.contains("q=kitchen") == true }
        #expect(request?.url?.query?.contains("labelIds=INBOX") == true)
    }

    @Test func choosingAnotherMailboxEndsTheSearch() async throws {
        let store = await ready()
        store.searchText = "kitchen"
        #expect(await waitUntil { store.listCount >= 2 })
        store.selection = .unified(.sent)
        #expect(!store.isSearching)
        #expect(store.searchText.isEmpty)
    }
}
