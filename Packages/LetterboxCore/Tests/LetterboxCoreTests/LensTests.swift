import Foundation
import GRDB
import Testing
@testable import LetterboxCore

private let bitbucket = "pullrequests-reply@bitbucket.org"
private let github = "notifications@github.com"

private func event(_ subject: String, _ snippet: String, from: String = bitbucket) -> LensEvent? {
    PullRequestLens().event(subject: subject, snippet: snippet, fromAddress: from)
}

private func gmail(_ id: String, thread: String, labels: [String], subject: String, snippet: String, from: String, minutesAgo: Double, now: Date = .now) -> GmailMessage {
    var message = GmailMessage(id: id, threadId: thread, labelIds: labels, snippet: snippet, internalDate: String(Int(now.addingTimeInterval(-minutesAgo * 60).timeIntervalSince1970 * 1000)))
    message.payload = GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: from), GmailHeader(name: "To", value: "me@example.com"), GmailHeader(name: "Subject", value: subject)])
    return message
}

private func cached(_ id: String, thread: String = "t", account: String = "work", labels: [String] = ["Label_9"], subject: String, snippet: String, from: String, minutesAgo: Double = 0, now: Date = .now) -> CachedMessage {
    CachedMessage(accountID: account, message: gmail(id, thread: thread, labels: labels, subject: subject, snippet: snippet, from: from, minutesAgo: minutesAgo, now: now))
}

private func bb(_ number: Int, _ actor: String, _ verb: String, id: String, thread: String? = nil, labels: [String] = ["Label_9"], minutesAgo: Double, title: String = "Keep the basket", reply: Bool = true, now: Date = .now) -> CachedMessage {
    cached(id, thread: thread ?? "bb\(number)", labels: labels, subject: "\(reply ? "Re: " : "")[Bitbucket] Pull request #\(number): \(title) (harbourline/booking-api)",
           snippet: "\(actor) \(verb) pull request #\(number): \(title) View pull request", from: "\(actor) <\(bitbucket)>", minutesAgo: minutesAgo, now: now)
}

struct PullRequestParserTests {
    @Test func readsBitbucketVerbs() {
        let subject = "Re: [Bitbucket] Pull request #482: Keep the basket (harbourline/booking-api)"
        let cases: [(String, LensEvent.Kind)] = [
            ("Mia Torres added you as a reviewer on pull request #482: Keep the basket What's changed", .reviewRequested),
            ("Tom Reid commented on pull request #482: Keep the basket Tom Reid commented", .commented),
            ("Priya Shah approved pull request #482: Keep the basket View pull request", .approved),
            ("Priya Shah requested changes on pull request #482: Keep the basket", .changesRequested),
            ("Mia Torres updated pull request #482: Keep the basket Author Commit Message", .updated),
            ("Jan Ito merged pull request #482: Keep the basket Approved by", .merged),
            ("Pat Ng declined pull request #482: Keep the basket", .declined),
            ("Something else entirely", .other),
        ]
        for (snippet, kind) in cases {
            let found = event(subject, snippet)
            #expect(found?.kind == kind, "\(snippet)")
            #expect(found?.repo == "harbourline/booking-api")
            #expect(found?.number == 482)
            #expect(found?.title == "Keep the basket")
            #expect(found?.key == "bitbucket:harbourline/booking-api#482")
        }
        #expect(event("[Bitbucket] Pull request #7: Fix (a) bug (team/repo)", "x")?.title == "Fix (a) bug")
    }

    @Test func readsGitHubMail() {
        let reply = "Re: [pippin-labs/garden-planner] Add frost dates (PR #31)"
        let cases: [(String, String, LensEvent.Kind)] = [
            ("[pippin-labs/garden-planner] Add frost dates (PR #31)", "Adds frost dates for 40 towns.", .opened),
            (reply, "@alexm requested your review on: pippin-labs/garden-planner#31 Add frost dates.", .reviewRequested),
            (reply, "@samlee approved this pull request. — Reply to this email directly", .approved),
            (reply, "@samlee requested changes on this pull request. In plan.swift:", .changesRequested),
            (reply, "samlee left a comment (pippin-labs/garden-planner#31) Looks early.", .commented),
            (reply, "@samlee commented on this pull request. In README.md:", .commented),
            (reply, "@alexm pushed 2 commits. 1a2b3c4 Fix towns", .updated),
            (reply, "Merged #31 into main. — Reply to this email directly", .merged),
            (reply, "Closed #31. — Reply to this email directly", .declined),
            (reply, "Reopened #31. — Reply", .reopened),
        ]
        for (subject, snippet, kind) in cases {
            let found = event(subject, snippet, from: github)
            #expect(found?.kind == kind, "\(snippet)")
            #expect(found?.key == "github:pippin-labs/garden-planner#31")
        }
        #expect(event(reply, "Merged #31 into main. You are receiving this email because you authored the thread.", from: github)?.mine == true)
    }

    @Test func ignoresBuildsIssuesAndOtherSenders() {
        #expect(event("[Bitbucket] Pipeline for main failed on 4f2c9a1 (harbourline/booking-api)", "Failed") == nil)
        #expect(event("[pippin-labs/garden-planner] Run failed: CI - main (9b1e3d7)", "CI workflow run", from: github) == nil)
        #expect(event("[pippin-labs/garden-planner] Frost dates wrong (Issue #12)", "x", from: github) == nil)
        #expect(event("[Bitbucket] Pull request #1: Fake (a/b)", "x", from: "someone@example.com") == nil)
        #expect(event("[pippin-labs/garden-planner] Title (PR #3)", "x", from: "someone@example.com") == nil)
    }

    @Test func sentMailCarriesNoEvent() {
        let sent = cached("s", labels: ["SENT"], subject: "Re: [Bitbucket] Pull request #1: X (a/b)", snippet: "Robin Ash commented on pull request #1: X", from: "Robin Ash <\(bitbucket)>")
        #expect(sent.lensKey == nil)
    }
}

struct LensItemTests {
    let me = LensIdentity(names: ["Robin Ash"])
    let now = Date.at("2026-12-19T00:00:00Z")

    func groupOf(_ messages: [CachedMessage]) -> LensItem? {
        LensItem.build(from: messages, me: me, now: now).first
    }

    @Test func aReviewAskedOfYouNeedsYouUntilYouAnswer() {
        var messages = [bb(1, "Mia Torres", "added you as a reviewer on", id: "a", minutesAgo: 300, reply: false, now: now), bb(1, "Tom Reid", "commented on", id: "b", minutesAgo: 200, now: now)]
        let item = groupOf(messages)
        #expect(item?.group == .needsYou)
        #expect(item?.role == .reviewer)
        #expect(item?.latest.line == "Tom Reid commented")
        #expect(item?.detailLine == "harbourline/booking-api · 2 emails")
        #expect(item?.url?.absoluteString == "https://bitbucket.org/harbourline/booking-api/pull-requests/1")
        messages.append(bb(1, "Robin Ash", "approved", id: "c", minutesAgo: 100, now: now))
        #expect(groupOf(messages)?.group == .waitingOnOthers)
        #expect(groupOf(messages)?.latest.line == "You approved")
    }

    @Test func changesRequestedOnYourPRNeedYouUntilYouPush() {
        var messages = [bb(2, "Robin Ash", "updated", id: "a", minutesAgo: 300, now: now), bb(2, "Priya Shah", "requested changes on", id: "b", minutesAgo: 200, now: now)]
        #expect(groupOf(messages)?.role == .author)
        #expect(groupOf(messages)?.group == .needsYou)
        messages.append(bb(2, "Robin Ash", "updated", id: "c", minutesAgo: 100, now: now))
        #expect(groupOf(messages)?.group == .waitingOnOthers)
    }

    @Test func doneItemsSplitByWeek() {
        let recent = [bb(3, "Jan Ito", "merged", id: "a", minutesAgo: 2 * 1440, now: now)]
        #expect(groupOf(recent)?.group == .doneThisWeek)
        #expect(groupOf(recent)?.state == .merged)
        #expect(groupOf(recent)?.stateTitle == "Merged")
        let old = [bb(4, "Pat Ng", "declined", id: "a", minutesAgo: 12 * 1440, now: now)]
        #expect(groupOf(old)?.group == .doneEarlier)
        #expect(groupOf(old)?.stateTitle == "Declined")
    }

    @Test func aRenamedPRAcrossThreadsIsOneUnreadItem() {
        let messages = [
            bb(5, "Mia Torres", "added you as a reviewer on", id: "a", thread: "old", minutesAgo: 300, title: "Old name", reply: false, now: now),
            bb(5, "Mia Torres", "updated", id: "b", thread: "new", labels: ["Label_9", "UNREAD"], minutesAgo: 100, title: "New name", now: now),
        ]
        let items = LensItem.build(from: messages, me: me, now: now)
        #expect(items.count == 1)
        #expect(items[0].title == "New name")
        #expect(items[0].isUnread)
        #expect(items[0].threads.map(\.threadID) == ["new", "old"])
        #expect(items[0].threads.map(\.newestMessageID) == ["b", "a"])
    }

    @Test func aStoredStateWinsOverTheFold() {
        let messages = [bb(6, "Mia Torres", "updated", id: "a", minutesAgo: 10, now: now)]
        let record = LensItemRecord(key: "bitbucket:harbourline/booking-api#6", lens: .pullRequests, state: .merged, title: "Keep the basket", updated: now)
        #expect(LensItem.build(from: messages, records: [record.key: record], me: me, now: now).first?.state == .merged)
    }

    @Test func aLensFolderListsItemsThenOtherMail() {
        let messages = [
            bb(7, "Mia Torres", "added you as a reviewer on", id: "a", minutesAgo: 30, now: now),
            bb(7, "Tom Reid", "commented on", id: "b", minutesAgo: 20, now: now),
            cached("p", thread: "pipe", subject: "[JIRA] (ABC-1) Tidy the footer", snippet: "Sam Lee added a new comment. Acme / ABC-1 Tidy the footer", from: "Sam Lee (Jira) <jira@acme-example.atlassian.net>", minutesAgo: 10, now: now),
            bb(8, "Pat Ng", "merged", id: "c", labels: ["Label_9", "TRASH"], minutesAgo: 5, now: now),
            bb(9, "Pat Ng", "merged", id: "d", labels: ["INBOX"], minutesAgo: 5, now: now),
        ]
        let rows = Conversation.buildLens(from: messages, labels: ["work": ["Label_9"]], records: [:], me: me, lens: .pullRequests, now: now)
        #expect(rows.items.map(\.id) == ["lens/bitbucket:harbourline/booking-api#7"])
        #expect(rows.items[0].count == 2)
        #expect(rows.items[0].message.messageID == "b")
        #expect(rows.others.map(\.threadID) == ["pipe"])
    }
}

struct LensConfigTests {
    func parse(_ folder: String) throws(ConfigError) -> AppConfig {
        try ConfigParser.parse("""
        [[accounts]]
        id = "work"
        name = "Work"
        gmail = "work@example.com"

        [[sidebar.folders]]
        name = "Pull Requests"
        labels = ["work:Pull Requests"]
        \(folder)
        """, platform: .macos)
    }

    func problem(_ folder: String) -> ConfigError? {
        do { _ = try parse(folder); return nil } catch { return error }
    }

    @Test func readsLensAndAutoArchive() throws {
        let folder = try parse("lens = \"pull-requests\"\nauto_archive = [\"merged\", \"Closed\", \"declined\"]").sidebar.folders.first
        #expect(folder?.lens == .pullRequests)
        #expect(folder?.autoArchive == [.merged, .declined])
        #expect(try parse("").sidebar.folders.first?.lens == nil)
    }

    @Test func badLensValuesAreErrorsWithALine() {
        let unknown = problem("lens = \"tickets\"")
        #expect(unknown?.description.contains("tickets") == true)
        #expect(unknown?.line == 9)
        let state = problem("lens = \"pull-requests\"\nauto_archive = [\"approved\"]")
        #expect(state?.description.contains("approved") == true)
        #expect(state?.line == 10)
        #expect(problem("auto_archive = [\"merged\"]")?.description.contains("without a lens") == true)
    }

    @Test func readsOrder() throws {
        #expect(try parse("lens = \"pull-requests\"").sidebar.folders.first?.order == .state)
        #expect(try parse("lens = \"pull-requests\"\norder = \"Recent\"").sidebar.folders.first?.order == .recent)
        #expect(try parse("lens = \"tasks\"\norder = \"state\"").sidebar.folders.first?.order == .state)
    }

    @Test func badOrderValuesAreErrorsWithALine() {
        let unknown = problem("lens = \"pull-requests\"\norder = \"newest\"")
        #expect(unknown?.description.contains("newest") == true)
        #expect(unknown?.line == 10)
        let lensless = problem("order = \"recent\"")
        #expect(lensless?.description.contains("without a lens") == true)
        #expect(lensless?.line == 9)
    }

    @Test func aLensFolderWithOneLabelStaysAFolder() {
        let accounts = [AccountState(id: "work", name: "Work", gmail: "work@example.com", status: .ready, labels: [GmailLabel(id: "Label_9", name: "Pull Requests")])]
        let folder = AppConfig.Folder(name: "Pull Requests", labels: [AppConfig.LabelReference(accountID: "work", name: "Pull Requests")], lens: .pullRequests)
        #expect(folder.selection(in: accounts) == .folder("Pull Requests", [AccountLabel(accountID: "work", label: GmailLabel(id: "Label_9", name: "Pull Requests"))]))
    }
}

struct LensCacheTests {
    func thread(_ id: String, _ messages: [GmailMessage]) -> GmailThread {
        GmailThread(id: id, historyId: "1", snippet: nil, messages: messages)
    }

    @Test func aSyncWriteStoresEventsAndRefoldsTheItem() throws {
        let cache = try MailCache.inMemory()
        let subject = "[Bitbucket] Pull request #3: Log slow queries (harbourline/booking-api)"
        try cache.replaceThread(thread("t", [gmail("a", thread: "t", labels: ["Label_9"], subject: subject, snippet: "Ravi Kim added you as a reviewer on pull request #3: Log slow queries", from: "Ravi Kim <\(bitbucket)>", minutesAgo: 60)]), for: "work")
        let key = "bitbucket:harbourline/booking-api#3"
        #expect(try cache.message("a", accountID: "work")?.lensEvent?.kind == .reviewRequested)
        #expect(try cache.lensRecords()[key]?.state == .open)
        try cache.replaceThread(thread("t", [
            gmail("a", thread: "t", labels: ["Label_9"], subject: subject, snippet: "Ravi Kim added you as a reviewer on pull request #3: Log slow queries", from: "Ravi Kim <\(bitbucket)>", minutesAgo: 60),
            gmail("b", thread: "t", labels: ["Label_9"], subject: "Re: " + subject, snippet: "Ravi Kim merged pull request #3: Log slow queries", from: "Ravi Kim <\(bitbucket)>", minutesAgo: 1),
        ]), for: "work")
        let record = try #require(try cache.lensRecords()[key])
        #expect(record.state == .merged)
        #expect(record.autoArchived == nil)
        #expect(try cache.messages(lensKey: key).map(\.messageID) == ["a", "b"])
    }

    @Test func theMigrationReadsOldRowsAndMarksDoneItemsHandled() throws {
        let queue = try DatabaseQueue()
        try MailCache.migrator.migrate(queue, upTo: "v11-recheck-codes")
        try queue.write { db in
            let rows: [(String, String, String)] = [
                ("a", "[Bitbucket] Pull request #1: One (team/repo)", "Mia Torres merged pull request #1: One"),
                ("b", "[Bitbucket] Pull request #2: Two (team/repo)", "Mia Torres added you as a reviewer on pull request #2: Two"),
                ("c", "Lunch", "Sandwiches?"),
            ]
            for (id, subject, snippet) in rows {
                try db.execute(sql: #"INSERT INTO message (accountID, messageID, threadID, labelIDs, date, "to", cc, subject, snippet, fromName, fromAddress) VALUES ('work', ?, ?, '["Label_9"]', 0, '[]', '[]', ?, ?, 'Mia Torres', ?)"#, arguments: [id, id, subject, snippet, id == "c" ? "mia@example.com" : bitbucket])
            }
        }
        let cache = try MailCache(writer: queue)
        #expect(try cache.message("a", accountID: "work")?.lensKey == "bitbucket:team/repo#1")
        #expect(try cache.message("c", accountID: "work")?.lensKey == nil)
        let records = try cache.lensRecords()
        #expect(records["bitbucket:team/repo#1"]?.autoArchived == .merged)
        #expect(records["bitbucket:team/repo#2"]?.state == .open)
        #expect(records["bitbucket:team/repo#2"]?.autoArchived == nil)
    }
}

@MainActor
struct LensStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("work@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_9", name: "Pull Requests")])
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
    }

    func add(_ id: String, thread: String, number: Int, actor: String, verb: String, labels: [String] = ["Label_9"], minutesAgo: Double, title: String = "Keep the basket") {
        server.add(FakeGmailServer.Message(id: id, threadID: thread, labelIDs: labels, from: "\(actor) <\(bitbucket)>", to: "work@example.com",
                                           subject: "Re: [Bitbucket] Pull request #\(number): \(title) (harbourline/booking-api)", date: .now.addingTimeInterval(-minutesAgo * 60),
                                           text: "\(actor) \(verb) pull request #\(number): \(title)"), to: "work@example.com")
    }

    func config(autoArchive: [LensState] = [], order: LensOrder = .state) -> (AppConfig, AppConfig.Folder) {
        var config = AppConfig()
        var account = AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com")
        account.identities = [AppConfig.Identity(address: "work@example.com", name: "Robin Ash", sendVia: "gmail")]
        config.accounts = [account]
        let folder = AppConfig.Folder(name: "Pull Requests", labels: [AppConfig.LabelReference(accountID: "work", name: "Pull Requests")], lens: .pullRequests, autoArchive: autoArchive, order: order)
        config.sidebar.favourites.append(.folder(folder))
        return (config, folder)
    }

    @Test func aLensFolderShowsOneRowPerPRAndArchivesEveryThreadOutOfIt() async throws {
        add("a", thread: "t1", number: 482, actor: "Mia Torres", verb: "added you as a reviewer on", labels: ["Label_9"], minutesAgo: 60, title: "Old name")
        add("b", thread: "t2", number: 482, actor: "Mia Torres", verb: "updated", labels: ["Label_9", "UNREAD"], minutesAgo: 30)
        add("c", thread: "t3", number: 470, actor: "Robin Ash", verb: "approved", minutesAgo: 20)
        server.add(FakeGmailServer.Message(id: "p", labelIDs: ["Label_9"], from: "Bitbucket <\(bitbucket)>", to: "work@example.com", subject: "[Bitbucket] Pipeline for main failed on 4f2c9a1 (harbourline/booking-api)", date: .now.addingTimeInterval(-600)), to: "work@example.com")
        let (config, folder) = config()
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_9" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { store.listCount == 3 })
        #expect(store.lensFolder?.name == "Pull Requests")
        #expect(store.sections.map(\.group) == [.needsYou, .waitingOnOthers, .builds])
        let item = try #require(store.sections.first?.rows.first?.conversation)
        #expect(item.id == "lens/bitbucket:harbourline/booking-api#482")
        #expect(item.count == 2)
        #expect(item.isUnread)
        #expect(item.lens?.threads.count == 2)

        let receipt = await store.perform(.archive, on: [item.id])
        #expect(receipt?.name == "Archive")
        #expect(await waitUntil { store.listCount == 2 })
        for id in ["a", "b"] {
            #expect(await waitUntil { (try? services.cache.message(id, accountID: "work")?.has("Label_9")) == false })
        }
        #expect(await waitUntil { server.message("b", in: "work@example.com")?.labelIDs.contains("Label_9") == false })
    }

    @Test func recentOrderListsItemsByLatestUpdateInDayGroups() async throws {
        add("a", thread: "t1", number: 482, actor: "Mia Torres", verb: "added you as a reviewer on", minutesAgo: 60)
        add("c", thread: "t3", number: 470, actor: "Robin Ash", verb: "approved", minutesAgo: 20)
        server.add(FakeGmailServer.Message(id: "p", labelIDs: ["Label_9"], from: "Bitbucket <\(bitbucket)>", to: "work@example.com", subject: "[Bitbucket] Pipeline for main failed on 4f2c9a1 (harbourline/booking-api)", date: .now.addingTimeInterval(-10 * 60)), to: "work@example.com")
        server.add(FakeGmailServer.Message(id: "m", labelIDs: ["Label_9"], from: "Ravi Kim <ravi@example.com>", to: "work@example.com", subject: "Standup notes", date: .now.addingTimeInterval(-3 * 86400)), to: "work@example.com")
        let (config, folder) = config(order: .recent)
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_9" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { store.listCount == 4 })
        #expect(store.sections.allSatisfy { $0.group.isDay })
        let rows = store.sections.flatMap(\.rows)
        #expect(rows.map(\.conversation.message.messageID) == ["p", "c", "a", "m"])
        #expect(rows.map(\.conversation.date) == rows.map(\.conversation.date).sorted(by: >))
        #expect(rows.map(\.needsYou) == [false, false, true, false])
        #expect(rows[2].conversation.lens?.group == .needsYou)
        #expect(rows[0].conversation.lens?.lens == .builds)
    }

    @Test func stateOrderRowsDontMarkNeedsYou() async throws {
        add("a", thread: "t1", number: 482, actor: "Mia Torres", verb: "added you as a reviewer on", minutesAgo: 60)
        let (config, folder) = config()
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_9" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { store.listCount == 1 })
        var row = try #require(store.sections.first?.rows.first)
        #expect(row.group == .needsYou && !row.needsYou)
        row.group = .today
        #expect(row.needsYou)
        for (group, needsYou) in [(DayGroup.assignedToYou, true), (.mentioned, true), (.waitingOnOthers, false), (.otherOpen, false)] {
            row.conversation.lens?.group = group
            #expect(row.needsYou == needsYou)
        }
    }

    @Test func autoArchiveTakesANewlyMergedItemOutOnce() async throws {
        add("a", thread: "t1", number: 9, actor: "Mia Torres", verb: "added you as a reviewer on", minutesAgo: 60)
        let (config, folder) = config(autoArchive: [.merged])
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_9" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { store.listCount == 1 })
        #expect(try services.cache.lensRecords()["bitbucket:harbourline/booking-api#9"]?.state == .open)

        add("b", thread: "t1", number: 9, actor: "Mia Torres", verb: "merged", minutesAgo: 1)
        await store.syncAllAndWait()
        #expect(await waitUntil { (try? services.cache.lensRecords()["bitbucket:harbourline/booking-api#9"]?.autoArchived) == .merged })
        #expect(await waitUntil { store.listCount == 0 })
        #expect(await waitUntil { server.message("b", in: "work@example.com")?.labelIDs.contains("Label_9") == false })
        await store.syncAllAndWait()
        #expect(await waitUntil { (try? services.cache.message("b", accountID: "work"))??.has("Label_9") != true })
    }
}

@MainActor
struct LensReaderTests {
    @Test func aThreadOpenedFromSearchShowsItsItemWhenALensIsSetUp() async throws {
        let cache = try MailCache.inMemory()
        let subject = "[Bitbucket] Pull request #3: Log slow queries (harbourline/booking-api)"
        for (id, thread, snippet, minutes) in [("a", "t1", "Ravi Kim added you as a reviewer on pull request #3: Log slow queries", 60.0), ("b", "t2", "Ravi Kim updated pull request #3: Log slow queries", 10.0)] {
            try cache.replaceThread(GmailThread(id: thread, historyId: "1", snippet: nil, messages: [gmail(id, thread: thread, labels: ["Label_9"], subject: subject, snippet: snippet, from: "Ravi Kim <\(bitbucket)>", minutesAgo: minutes)]), for: "work")
        }
        let loader = BodyLoader(cache: cache, clients: { _ in nil }, limitBytes: { 10_000_000 })
        let opened = try #require(Conversation.build(from: try cache.messages(), labelID: "Label_9").first { $0.threadID == "t2" })

        let plain = ReaderStore(loader: loader)
        plain.show(opened)
        #expect(await waitUntil { plain.messages.count == 1 && !plain.isLoading })
        #expect(plain.presentation == .mailStack)

        let reader = ReaderStore(loader: loader)
        reader.lensIdentity = LensIdentity(names: ["Robin Ash"])
        reader.show(opened)
        #expect(await waitUntil { reader.messages.count == 2 })
        #expect(reader.presentation.lensItem?.key == "bitbucket:harbourline/booking-api#3")
        #expect(reader.presentation.lensItem?.group == .needsYou)
    }
}
