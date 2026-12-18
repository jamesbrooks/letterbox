import Foundation
import GRDB
import Testing
@testable import LetterboxCore

private let asana = "no-reply@asana.com"
private let taskURL = "https://app.asana.com/1/1000001/project/2000001/task/3000101"

private func gmail(_ id: String, thread: String? = nil, labels: [String] = ["Label_10"], subject: String, snippet: String = "", from: String = "Robin Ash via Asana <\(asana)>", minutesAgo: Double = 0, now: Date = .now) -> GmailMessage {
    var message = GmailMessage(id: id, threadId: thread ?? id, labelIds: labels, snippet: snippet, internalDate: String(Int(now.addingTimeInterval(-minutesAgo * 60).timeIntervalSince1970 * 1000)))
    message.payload = GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: from), GmailHeader(name: "To", value: "me@example.com"), GmailHeader(name: "Subject", value: subject)])
    return message
}

private func cached(_ id: String, subject: String, snippet: String = "", from: String = "Robin Ash via Asana <\(asana)>", labels: [String] = ["Label_10"], minutesAgo: Double = 0, now: Date = .now) -> CachedMessage {
    CachedMessage(accountID: "work", message: gmail(id, labels: labels, subject: subject, snippet: snippet, from: from, minutesAgo: minutesAgo, now: now))
}

private func event(_ subject: String, _ snippet: String = "", from: String = asana) -> LensEvent? {
    Lenses.event(subject: subject, snippet: snippet, fromAddress: from, labelIDs: [])
}

private func body(_ task: Int, _ name: String, opening: String = "Robin Ash added a comment") -> String {
    "Avatar of Robin Ash\n\n\(opening)\n\nSeaside Studio (https://app.asana.com/1/1000001/home)\n\nTask: \(name): https://app.asana.com/1/1000001/project/2000001/task/\(task)\n\n1 Example St"
}

struct AsanaLensTests {
    @Test func readsEachSubjectShape() throws {
        let assigned = try #require(event("📥 Robin Ash assigned you a task: Write the winter menu copy [Seaside Café Website]", "Robin Ash assigned a task to you Logo of Asana Robin Ash assigned a task to you Seaside Studio View task Write the winter menu copy Assigned to Sam Lee Due date Dec 22 Project Seaside Café Website"))
        #expect(assigned.lens == .tasks)
        #expect(assigned.provider == .asana)
        #expect(assigned.kind == .assigned)
        #expect(assigned.mine)
        #expect(assigned.title == "Write the winter menu copy")
        #expect(assigned.task?.project == "Seaside Café Website")
        #expect(assigned.task?.due == "Dec 22")
        #expect(assigned.assignee == "Sam Lee")
        #expect(assigned.key == "asana:~write the winter menu copy")

        let comment = try #require(event("💬 New comment on: Pick photos for the bo…", "Kai Moreno added a comment Logo of Asana Kai Moreno added a comment Seaside Studio Reply in Asana I think it's done."))
        #expect(comment.kind == .commented)
        #expect(comment.title == "Pick photos for the bo")
        #expect(comment.task?.project == nil)

        let onYours = try #require(event("💬 New comment added on a task assigned to you: Write the winter menu…"))
        #expect(onYours.kind == .commented)
        #expect(onYours.mine)

        let cases: [(String, LensEvent.Kind, String)] = [
            ("👋 Kai Moreno mentioned you: Pick photos for the booking page [Seaside Café Website]", .mentioned, "Pick photos for the booking page"),
            ("Kai Moreno mentioned you in the description: Fix the ::: footer [Web …]", .mentioned, "Fix the ::: footer"),
            ("👋 New shared task from Kai Moreno: Order new menus", .shared, "Order new menus"),
            ("Reminder: Kai Moreno mentioned you Tuesday", .mentioned, "Reminder: Kai Moreno mentioned you Tuesday"),
            ("✅ Kai Moreno completed a task: Order new menus", .resolved, "Order new menus"),
            ("Kai Moreno marked a task incomplete: Order new menus", .reopened, "Order new menus"),
            ("📥 Robin Ash assigned you a task: (unnamed task) [Café]", .assigned, "(unnamed task)"),
            ("Re: 💬 New comment on: Order new menus", .commented, "Order new menus"),
        ]
        for (subject, kind, title) in cases {
            let parsed = try #require(event(subject), "\(subject)")
            #expect(parsed.kind == kind, "\(subject)")
            #expect(parsed.title == title, "\(subject)")
        }
    }

    @Test func oldActivityMailReadsItsSnippet() throws {
        let subject = "New activity: Restrict bucket access [Ops]"
        #expect(event(subject, "Kai Moreno completed this task. You're receiving this email because you are a collaborator on this task.")?.kind == .resolved)
        #expect(event(subject, "Kai Moreno mentioned you. I like it.")?.kind == .mentioned)
        #expect(event(subject, "Kai Moreno liked your comment. You're receiving this email")?.kind == .other)
        #expect(event(subject, "Kai Moreno assigned a task. Issue from the client.")?.kind == .assigned)
        #expect(event(subject, "Kai Moreno assigned a task. Issue from the client.")?.mine == false)
        #expect(event("💬 New comment on: Order new menus", "Kai Moreno added a comment Logo of Asana I completed this task yesterday")?.kind == .commented)
    }

    @Test func digestsShareOneItem() throws {
        for subject in ["Thursday - tasks due soon: 4, tasks assigned: 5 - Seaside Studio", "👉 You have unread notifications", "Your weekly summary from Asana"] {
            let digest = try #require(event(subject), "\(subject)")
            #expect(digest.kind == .digest)
            #expect(digest.key == AsanaLens.digestKey)
        }
    }

    @Test func leavesOtherMailAlone() {
        #expect(event("💬 New comment on: Order new menus", from: "robin@example.com") == nil)
        #expect(AsanaLens().event(subject: "Order new menus", snippet: "", fromAddress: "jira@seaside-example.atlassian.net") == nil)
    }

    @Test func titlesNormalizeForKeys() {
        #expect(AsanaLens.normalized("Write  the Winter…") == "write the winter")
        #expect(AsanaLens.split("Write the menu… [Seaside Café Web…]") == ("Write the menu", "Seaside Café Web…"))
        #expect(AsanaLens.split("[Urgent] Write the menu") == ("[Urgent] Write the menu", nil))
    }
}

struct AsanaReaderTests {
    @Test func readsTheTaskLine() {
        let reading = AsanaReader.read(html: nil, text: body(3000101, "Write the winter menu copy"))
        #expect(reading.id == "3000101")
        #expect(reading.title == "Write the winter menu copy")
        #expect(reading.url == taskURL)
        #expect(reading.kind == nil)
    }

    @Test func readsAnUnnamedTaskAndCompletion() {
        let reading = AsanaReader.read(html: nil, text: body(3000102, "", opening: "Kai Moreno completed this task"))
        #expect(reading.id == "3000102")
        #expect(reading.title == nil)
        #expect(reading.kind == .resolved)
    }

    @Test func fallsBackToJSONLDAndLinks() {
        let html = """
        <html><head><style>.a { color: red }</style><script type="application/ld+json">{"@context":"http:\\u002F\\u002Fschema.org","@type":"EmailMessage","metadata_version":1,"task_ids":[3000103]}</script></head>
        <body><td>Assigned to</td> <td>Sam Lee</td> <td><img src="calendar.png"></td><td>Due date: Jan 8, 2027</td></body></html>
        """
        let reading = AsanaReader.read(html: html, text: nil)
        #expect(reading.id == "3000103")
        #expect(reading.url == "https://app.asana.com/0/0/3000103")
        #expect(reading.due == "Jan 8, 2027")
        #expect(reading.assignee == "Sam Lee")
        #expect(AsanaReader.read(html: "<p>View task: <a href=\"https://app.asana.com/1/1/task/3000104/comment/9\">x</a></p><p>No due date</p>", text: nil).id == "3000104")
        #expect(AsanaReader.read(html: "<p>No due date</p>", text: nil).noDue)
        #expect(AsanaReader.read(html: "<p>hello</p>", text: "hello").id == nil)
    }

    @Test func enrichKeysByTheTaskID() throws {
        let subjectEvent = try #require(event("💬 New comment on: Write the winter…"))
        let enriched = try #require(AsanaReader.enrich(subjectEvent, with: AsanaReader.read(html: nil, text: body(3000101, "Write the winter menu copy"))))
        #expect(enriched.key == "asana:3000101")
        #expect(enriched.title == "Write the winter menu copy")
        #expect(enriched.task?.fromBody == true)
        #expect(AsanaReader.enrich(event("👉 You have unread notifications"), with: AsanaReading(id: "1")) == nil)
    }
}

struct TaskItemTests {
    let now = Date.at("2026-12-19T00:00:00Z")
    let me = LensIdentity(names: ["Robin Ash"])

    func read(_ message: CachedMessage, _ task: Int, _ name: String, opening: String = "Robin Ash added a comment") -> CachedMessage {
        var message = message
        message.lensEvent = AsanaReader.enrich(message.lensEvent, with: AsanaReader.read(html: nil, text: body(task, name, opening: opening)))
        message.lensKey = message.lensEvent?.key
        return message
    }

    @Test func foldsAsanaMailIntoRolesAndGroups() throws {
        let messages = [
            read(cached("a", subject: "📥 Kai Moreno assigned you a task: Write the winter menu copy [Café]", snippet: "Kai Moreno assigned a task to you Assigned to Robin Ash Due date Dec 22", from: "Kai Moreno via Asana <\(asana)>", minutesAgo: 300, now: now), 3000101, "Write the winter menu copy"),
            read(cached("b", subject: "💬 New comment on: Write the winter…", snippet: "Kai Moreno added a comment", from: "Kai Moreno via Asana <\(asana)>", labels: ["Label_10", "UNREAD"], minutesAgo: 100, now: now), 3000101, "Write the winter menu copy"),
            read(cached("c", subject: "👋 Kai Moreno mentioned you: Pick photos [Café]", from: "Kai Moreno via Asana <\(asana)>", minutesAgo: 50, now: now), 3000102, "Pick photos"),
            read(cached("d", subject: "💬 New comment on: Order menus", from: "Sam Lee via Asana <\(asana)>", minutesAgo: 40, now: now), 3000103, "Order menus"),
            read(cached("e", subject: "New activity: Order menus [Café]", snippet: "Sam Lee completed this task.", from: "Sam Lee via Asana <\(asana)>", minutesAgo: 30, now: now), 3000103, "Order menus", opening: "Sam Lee completed this task"),
            cached("f", subject: "Thursday - tasks due soon: 1, tasks assigned: 2 - Café", from: "Asana <\(asana)>", minutesAgo: 20, now: now),
            cached("g", subject: "👉 You have unread notifications", from: "Asana <\(asana)>", labels: ["Label_10", "UNREAD"], minutesAgo: 10, now: now),
        ]
        let items = Dictionary(uniqueKeysWithValues: LensItem.build(from: messages, me: me, now: now).map { ($0.key, $0) })
        let menu = try #require(items["asana:3000101"])
        #expect(menu.role == .assignee)
        #expect(menu.group == .assignedToYou)
        #expect(menu.heading == "Write the winter menu copy")
        #expect(menu.stateTitle == "Open")
        #expect(menu.detail(now: now) == "Asana · Café · Due Dec 22 · Assigned to you · 2 emails")
        #expect(menu.snippet(now: now) == "Kai Moreno commented")
        #expect(menu.url?.absoluteString == taskURL)
        #expect(menu.noun == "task")
        #expect(menu.isUnread)
        #expect(items["asana:3000102"]?.group == .mentioned)
        let done = try #require(items["asana:3000103"])
        #expect(done.state == .done)
        #expect(done.stateTitle == "Completed")
        #expect(done.group == .doneThisWeek)
        #expect(done.latest.line == "Sam Lee completed it")
        let digest = try #require(items[AsanaLens.digestKey])
        #expect(digest.group == .digests)
        #expect(digest.heading == "Asana digests")
        #expect(digest.emailCount == 2)
        #expect(digest.snippet(now: now) == "You have unread notifications")
        #expect(digest.url == nil)
    }

    @Test func jiraMentionsJoinMentioned() throws {
        let site = "seaside-example.atlassian.net"
        let mention = CachedMessage(accountID: "work", message: gmail("j", subject: "[JIRA] Kai Moreno mentioned you on SC-7", snippet: "Kai Moreno mentioned you on a work item Seaside / SC-7 Fix the menu Kai Moreno 03:03 PM Local Time hi", from: "Kai Moreno (Jira) <jira@\(site)>", now: now))
        let item = try #require(LensItem.build(from: [mention], me: me, now: now).first)
        #expect(item.group == .mentioned)
        #expect(item.detail(now: now) == "Jira · 1 email")
    }

    @Test func configTakesTasksAndRefusesJira() throws {
        let config = { (lens: String) in
            """
            [[accounts]]
            id = "work"
            name = "Work"
            gmail = "work@example.com"

            [[sidebar.folders]]
            name = "Tasks"
            labels = ["work:Tickets"]
            lens = "\(lens)"
            auto_archive = ["done"]
            """
        }
        #expect(try ConfigParser.parse(config("tasks"), platform: .macos).sidebar.folders.first?.lens == .tasks)
        do {
            _ = try ConfigParser.parse(config("jira"), platform: .macos)
            Issue.record("jira is no longer a lens")
        } catch {
            #expect(error.line == 9)
        }
    }
}

struct TaskCacheTests {
    let now = Date.now

    func thread(_ id: String, _ messages: [GmailMessage]) -> GmailThread {
        GmailThread(id: id, historyId: "1", snippet: nil, messages: messages)
    }

    @Test func aBodyGathersProvisionalMailAndLaterMailJoins() throws {
        let cache = try MailCache.inMemory()
        try cache.replaceThread(thread("a", [gmail("a", subject: "💬 New comment on: Write the winter…", minutesAgo: 30, now: now)]), for: "work")
        try cache.replaceThread(thread("b", [gmail("b", subject: "📥 Kai Moreno assigned you a task: Write the winter menu copy [Café]", minutesAgo: 20, now: now)]), for: "work")
        #expect(try cache.message("a", accountID: "work")?.lensKey == "asana:~write the winter")
        #expect(try cache.lensRecords()["asana:~write the winter menu copy"] != nil)
        try cache.apply(FullMessageFindings(task: AsanaReader.read(html: nil, text: body(3000101, "Write the winter menu copy"))), messageID: "b", accountID: "work")
        let key = "asana:3000101"
        #expect(try cache.message("a", accountID: "work")?.lensKey == key)
        #expect(try cache.message("b", accountID: "work")?.lensKey == key)
        #expect(try cache.lensRecords()["asana:~write the winter"] == nil)
        #expect(try cache.lensRecords()[key]?.title == "Write the winter menu copy")
        try cache.replaceThread(thread("c", [gmail("c", subject: "💬 New comment on: Write the wint…", minutesAgo: 10, now: now)]), for: "work")
        #expect(try cache.message("c", accountID: "work")?.lensKey == key)
        try cache.replaceThread(thread("b", [gmail("b", subject: "📥 Kai Moreno assigned you a task: Write the winter menu copy [Café]", minutesAgo: 20, now: now)]), for: "work")
        let kept = try #require(try cache.message("b", accountID: "work"))
        #expect(kept.lensKey == key)
        #expect(kept.lensEvent?.task?.fromBody == true)
    }

    @Test func anAmbiguousCutTitleWaitsForItsBody() throws {
        let cache = try MailCache.inMemory()
        for (id, task, name) in [("a", 3000201, "Menu: winter soups"), ("b", 3000202, "Menu: winter salads")] {
            try cache.replaceThread(thread(id, [gmail(id, subject: "💬 New comment on: \(name)", now: now)]), for: "work")
            try cache.apply(FullMessageFindings(task: AsanaReader.read(html: nil, text: body(task, name))), messageID: id, accountID: "work")
        }
        try cache.replaceThread(thread("c", [gmail("c", subject: "💬 New comment on: Menu: winter…", now: now)]), for: "work")
        #expect(try cache.message("c", accountID: "work")?.lensKey == "asana:~menu: winter")
    }

    @Test func theMigrationRenamesJiraAndReadsAsanaMail() throws {
        let queue = try DatabaseQueue()
        try MailCache.migrator.migrate(queue, upTo: "v16-orders-and-invites")
        try queue.write { db in
            try db.execute(sql: #"INSERT INTO message (accountID, messageID, threadID, labelIDs, date, "to", cc, subject, snippet, fromName, fromAddress, lensKey, lensEvent) VALUES ('work', 'j', 'j', '["Label_10"]', 0, '[]', '[]', '[JIRA] (SC-1) Fix', 'x', 'Kai Moreno (Jira)', 'jira@seaside-example.atlassian.net', 'jira:seaside-example.atlassian.net/SC-1', ?)"#,
                           arguments: [#"{"lens":"jira","kind":"commented","provider":"jira","repo":"seaside-example.atlassian.net","number":1,"title":"Fix","mine":false,"issue":"SC-1"}"#])
            try db.execute(sql: "INSERT INTO lensItem (key, lens, state, title, updated) VALUES ('jira:seaside-example.atlassian.net/SC-1', 'jira', 'open', 'Fix', 0)")
            let rows = [("a", "💬 New comment on: Write the winter…", "Kai Moreno added a comment"), ("b", "New activity: Order menus [Café]", "Sam Lee completed this task."), ("c", "👉 You have unread notifications", "")]
            for (index, row) in rows.enumerated() {
                try db.execute(sql: #"INSERT INTO message (accountID, messageID, threadID, labelIDs, date, "to", cc, subject, snippet, fromName, fromAddress) VALUES ('work', ?, ?, '["Label_10"]', ?, '[]', '[]', ?, ?, 'Asana', 'no-reply@asana.com')"#,
                               arguments: [row.0, row.0, index + 1, row.1, row.2])
            }
            try db.execute(sql: "INSERT INTO body (accountID, messageID, text, attachments, inlineImages, size, lastAccess) VALUES ('work', 'a', ?, '[]', '{}', 9, 0)", arguments: [body(3000101, "Write the winter menu copy")])
        }
        let cache = try MailCache(writer: queue)
        let records = try cache.lensRecords()
        #expect(records["jira:seaside-example.atlassian.net/SC-1"]?.lens == .tasks)
        #expect(try cache.message("j", accountID: "work")?.lensEvent?.lens == .tasks)
        #expect(records["asana:3000101"]?.title == "Write the winter menu copy")
        #expect(records["asana:~order menus"]?.state == .done)
        #expect(records["asana:~order menus"]?.autoArchived == .done)
        #expect(records[AsanaLens.digestKey]?.state == .open)
    }
}

@MainActor
struct TaskStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("work@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_10", name: "Tickets")])
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
    }

    @Test func aTasksFolderReadsAsanaBodiesAndGroups() async throws {
        let mail: [(String, String, String, String)] = [
            ("a", "Kai Moreno via Asana", "📥 Kai Moreno assigned you a task: Write the winter menu copy [Café]", body(3000101, "Write the winter menu copy", opening: "Kai Moreno assigned a task to you")),
            ("b", "Kai Moreno via Asana", "👋 Kai Moreno mentioned you: Pick photos [Café]", body(3000102, "Pick photos")),
            ("c", "Asana", "👉 You have unread notifications", "Check out the latest from your team."),
        ]
        for (index, item) in mail.enumerated() {
            server.add(FakeGmailServer.Message(id: item.0, threadID: item.0, labelIDs: ["Label_10", "UNREAD"], from: "\(item.1) <\(asana)>", to: "work@example.com",
                                               subject: item.2, date: .now.addingTimeInterval(Double(-index) * 600), text: item.3), to: "work@example.com")
        }
        let folder = AppConfig.Folder(name: "Tasks", labels: [AppConfig.LabelReference(accountID: "work", name: "Tickets")], lens: .tasks, autoArchive: [.done])
        var config = AppConfig()
        var account = AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com")
        account.identities = [AppConfig.Identity(address: "work@example.com", name: "Robin Ash", sendVia: "gmail")]
        config.accounts = [account]
        config.sidebar.favourites.append(.folder(folder))
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_10" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { (try? services.cache.lensRecords())?["asana:3000101"] != nil && (try? services.cache.lensRecords())?["asana:3000102"] != nil })
        #expect(await waitUntil { store.sections.map(\.group) == [.assignedToYou, .mentioned, .digests] })
    }

    @Test func readAheadWantsAsanaBodiesOnce() throws {
        let message = cached("a", subject: "💬 New comment on: Write the winter…")
        #expect(BodyLoader.wantsBody(message))
        var read = message
        read.lensEvent = AsanaReader.enrich(message.lensEvent, with: AsanaReading())
        #expect(!BodyLoader.wantsBody(read))
        #expect(!BodyLoader.wantsBody(cached("d", subject: "👉 You have unread notifications")))
    }
}

struct DemoTaskMailTests {
    @Test func demoAsanaMailReadsAsTasks() throws {
        var messages: [CachedMessage] = []
        DemoMail.asanaMail(index: 1) { id, thread, labels, from, subject, minutesAgo, text in
            var message = cached(id, subject: subject, snippet: String(AsanaReader.collapsed(text).prefix(140)), from: from, labels: labels, minutesAgo: minutesAgo)
            message.lensEvent = AsanaReader.enrich(message.lensEvent, with: AsanaReader.read(html: nil, text: text)) ?? message.lensEvent
            message.lensKey = message.lensEvent?.key
            messages.append(message)
        }
        let items = LensItem.build(from: messages, me: LensIdentity(names: ["James Brooks"]))
        let groups = Dictionary(grouping: items, by: \.group).mapValues { $0.count }
        #expect(groups == [.assignedToYou: 1, .mentioned: 1, .doneThisWeek: 1, .digests: 1])
        #expect(items.first { $0.group == .assignedToYou }?.task?.due != nil)
    }
}
