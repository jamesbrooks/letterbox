import Foundation
import GRDB
import Testing
@testable import LetterboxCore

private let pipelines = "notifications-noreply@bitbucket.org"
private let github = "notifications@github.com"
private let jiraSite = "harbourline-example.atlassian.net"
private let jiraSender = "jira@\(jiraSite)"

private func gmail(_ id: String, thread: String, labels: [String], subject: String, snippet: String, from: String, minutesAgo: Double, now: Date) -> GmailMessage {
    var message = GmailMessage(id: id, threadId: thread, labelIds: labels, snippet: snippet, internalDate: String(Int(now.addingTimeInterval(-minutesAgo * 60).timeIntervalSince1970 * 1000)))
    message.payload = GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: from), GmailHeader(name: "To", value: "me@example.com"), GmailHeader(name: "Subject", value: subject)])
    return message
}

private func cached(_ id: String, thread: String? = nil, labels: [String] = ["Label_9"], subject: String, snippet: String = "", from: String, minutesAgo: Double = 0, now: Date = .now) -> CachedMessage {
    CachedMessage(accountID: "work", message: gmail(id, thread: thread ?? id, labels: labels, subject: subject, snippet: snippet, from: from, minutesAgo: minutesAgo, now: now))
}

private func pipeline(_ id: String, _ result: String, branch: String = "main", sha: String = "4f2c9a1", labels: [String] = ["Label_9"], minutesAgo: Double, now: Date = .now) -> CachedMessage {
    cached(id, labels: labels, subject: "[Bitbucket] Pipeline for \(branch) \(result) on \(sha) (harbourline/booking-api)", snippet: "harbourline/booking-api \(result.capitalized) 3 min \(branch)",
           from: "Bitbucket <\(pipelines)>", minutesAgo: minutesAgo, now: now)
}

private func jira(_ id: String, _ snippet: String, issue: String = "HB-42", title: String = "Show fares in the basket", site: String = jiraSite, actor: String = "Mia Torres", labels: [String] = ["Label_9"], minutesAgo: Double = 0, now: Date = .now) -> CachedMessage {
    cached(id, thread: "j-\(issue)", labels: labels, subject: "[JIRA] (\(issue)) \(title)", snippet: snippet, from: "\(actor) (Jira) <jira@\(site)>", minutesAgo: minutesAgo, now: now)
}

private func jiraEvent(_ subject: String, _ snippet: String, from: String = jiraSender) -> LensEvent? {
    JiraLens().event(subject: subject, snippet: snippet, fromAddress: from)
}

struct BuildLensTests {
    let now = Date.at("2026-12-19T00:00:00Z")

    @Test func readsBitbucketPipelines() throws {
        let failed = try #require(Lenses.event(subject: "[Bitbucket] Pipeline for fix/HB-7-basket failed on 4f2c9a1 (harbourline/booking-api)", snippet: "", fromAddress: pipelines, labelIDs: []))
        #expect(failed.lens == .builds)
        #expect(failed.kind == .buildFailed)
        #expect(failed.branch == "fix/HB-7-basket")
        #expect(failed.commit == "4f2c9a1")
        #expect(failed.key == "build:bitbucket:harbourline/booking-api@fix/HB-7-basket")
        for (word, kind) in [("fixed", LensEvent.Kind.buildPassed), ("succeeded", .buildPassed), ("stopped", .buildStopped), ("error", .buildFailed)] {
            #expect(BuildLens().event(subject: "[Bitbucket] Pipeline for main \(word) on 4f2c9a1 (harbourline/booking-api)", snippet: "", fromAddress: pipelines)?.kind == kind)
        }
        #expect(BuildLens().event(subject: "[Bitbucket] Pipeline for main exploded on 4f2c9a1 (harbourline/booking-api)", snippet: "", fromAddress: pipelines) == nil)
        #expect(BuildLens().event(subject: "[Bitbucket] SSH key added to Robin Ash", snippet: "", fromAddress: pipelines) == nil)
        #expect(BuildLens().event(subject: "[Bitbucket] Pipeline for main failed on 4f2c9a1 (harbourline/booking-api)", snippet: "", fromAddress: "ci@example.com") == nil)
    }

    @Test func readsGitHubActions() throws {
        let failed = try #require(Lenses.event(subject: "[pippin-labs/garden-planner] Run failed: CI - Lint - main (9b1e3d7)", snippet: "", fromAddress: github, labelIDs: []))
        #expect(failed.lens == .builds)
        #expect(failed.workflow == "CI - Lint")
        #expect(failed.branch == "main")
        #expect(failed.key == "build:github:pippin-labs/garden-planner@main")
        #expect(BuildLens().event(subject: "[pippin-labs/garden-planner] PR run failed: CI - frost-dates (9b1e3d7)", snippet: "", fromAddress: github)?.branch == "frost-dates")
        #expect(BuildLens().event(subject: "[pippin-labs/garden-planner] Run succeeded: CI - main (9b1e3d7)", snippet: "", fromAddress: github)?.kind == .buildPassed)
        #expect(BuildLens().event(subject: "[pippin-labs/garden-planner] Run cancelled: CI - main (9b1e3d7)", snippet: "", fromAddress: github)?.kind == .buildStopped)
        #expect(Lenses.event(subject: "[pippin-labs/garden-planner] Add frost dates (PR #31)", snippet: "x", fromAddress: github, labelIDs: [])?.lens == .pullRequests)
    }

    @Test func aBranchShowsItsStreakAndLastPass() throws {
        let me = LensIdentity(names: ["Robin Ash"])
        var messages = [
            pipeline("a", "fixed", minutesAgo: 180, now: now),
            pipeline("b", "failed", sha: "1111111", minutesAgo: 120, now: now),
            pipeline("c", "stopped", sha: "2222222", minutesAgo: 100, now: now),
            pipeline("d", "failed", sha: "3333333", minutesAgo: 60, now: now),
            pipeline("e", "failed", sha: "4444444", minutesAgo: 30, now: now),
        ]
        let item = try #require(LensItem.build(from: messages, me: me, now: now).first)
        #expect(item.state == .failing)
        #expect(item.group == .failing)
        #expect(item.heading == "harbourline/booking-api · main")
        #expect(item.stateTitle == "Failed")
        #expect(item.detail(now: now) == "Failed ×3, last pass 3 h ago")
        #expect(item.latest.line == "Pipeline failed on 4444444")
        #expect(item.url?.absoluteString == "https://bitbucket.org/harbourline/booking-api/pipelines")
        messages.append(pipeline("f", "fixed", sha: "5555555", minutesAgo: 5, now: now))
        let fixed = try #require(LensItem.build(from: messages, me: me, now: now).first)
        #expect(fixed.state == .passing)
        #expect(fixed.group == .passing)
        #expect(fixed.detail(now: now) == "Passed")
        #expect(fixed.streak?.lastOther != nil)
        #expect(LensItem.build(from: [pipeline("x", "failed", minutesAgo: 1, now: now)], me: me, now: now).first?.detail(now: now) == "Failed")
    }

    @Test func gitHubBuildsLinkToTheBranchsRuns() {
        let message = cached("g", subject: "[pippin-labs/garden-planner] Run failed: CI - frost/dates (9b1e3d7)", from: "Robin Ash <\(github)>", now: now)
        let item = LensItem.build(from: [message], me: LensIdentity(names: []), now: now).first
        #expect(item?.url?.absoluteString == "https://github.com/pippin-labs/garden-planner/actions?query=branch%3Afrost%2Fdates")
        #expect(item?.latest.line == "CI failed on 9b1e3d7")
    }

    @Test func aPullRequestsFolderListsBuildsInTheirOwnGroup() {
        let me = LensIdentity(names: ["Robin Ash"])
        let messages = [pipeline("a", "failed", minutesAgo: 10, now: now)]
        let rows = Conversation.buildLens(from: messages, labels: ["work": ["Label_9"]], records: [:], me: me, lens: .pullRequests, now: now)
        #expect(rows.items.map(\.id) == ["lens/build:bitbucket:harbourline/booking-api@main"])
        let folder = AppConfig.Folder(name: "Pull Requests", labels: [], lens: .pullRequests)
        #expect(MailStore.lensGroup(rows.items[0], folder: folder) == .builds)
        let builds = AppConfig.Folder(name: "Builds", labels: [], lens: .builds)
        #expect(MailStore.lensGroup(rows.items[0], folder: builds) == .failing)
        #expect(Conversation.buildLens(from: messages, labels: ["work": ["Label_9"]], records: [:], me: me, lens: .tasks, now: now).others.count == 1)
    }

    @Test func liveRefreshNeverTargetsBuildsOrIssues() {
        #expect(LiveTarget(key: "build:bitbucket:harbourline/booking-api@main") == nil)
        #expect(LiveTarget(key: "jira:\(jiraSite)/HB-42") == nil)
        #expect(LiveTarget(key: "jira:team/repo#4") == nil)
        #expect(LiveTarget(key: "github:pippin-labs/garden-planner#31") != nil)
    }
}

struct JiraLensTests {
    let me = LensIdentity(names: ["Robin Ash"])
    let now = Date.at("2026-12-19T00:00:00Z")

    @Test func readsAStatusChange() throws {
        let event = try #require(Lenses.event(subject: "[JIRA] (HB-42) Show fares in the basket",
                                              snippet: "Mia Torres 1 made an update Harbourline / HB-42 Show fares in the basket Mia Torres 04:45 PM Local Time Status : Selected for Development In Progress View work item Tip: Update",
                                              fromAddress: jiraSender, labelIDs: []))
        #expect(event.lens == .tasks)
        #expect(event.kind == .statusChanged)
        #expect(event.fromStatus == "Selected for Development")
        #expect(event.toStatus == "In Progress")
        #expect(event.title == "Show fares in the basket")
        #expect(event.key == "jira:\(jiraSite)/HB-42")
        #expect(jiraEvent("[JIRA] (HB-42) X", "x", from: "jira@other-example.atlassian.net")?.key == "jira:other-example.atlassian.net/HB-42")
    }

    @Test func readsEachKindOfEmail() {
        let subject = "[JIRA] (HB-42) Show fares in the basket"
        let body = "Harbourline / HB-42 Show fares in the basket Mia Torres 09:01 AM Local Time"
        let cases: [(String, LensEvent.Kind)] = [
            ("Mia Torres added a new comment. \(body) @Robin Ash can you look", .commented),
            ("Mia Torres and Tom Reid added 2 new comments. \(body) Hi all", .commented),
            ("Mia Torres updated a comment. \(body) Edited", .commented),
            ("Mia Torres 1 made an update, added a new comment. \(body) Attachment : plan.pdf View work item", .updated),
            ("Mia Torres made 2 updates \(body) Description : New text View work item", .updated),
            ("Mia Torres 1 made an update \(body) Assignee : Tom Reid Robin Ash View work item Tip:", .assigned),
            ("Mia Torres 1 made an update \(body) Resolution : Done Status : Selected for", .resolved),
            ("Mia Torres 1 made an update \(body) Resolution : Done Status : Done In", .reopened),
            ("Mia Torres created a work item \(body)", .created),
            ("Mia Torres assigned a work item to you \(body)", .assigned),
            ("Sounds good to me, thanks all", .other),
        ]
        for (snippet, kind) in cases {
            #expect(jiraEvent(subject, snippet)?.kind == kind, "\(snippet)")
        }
        #expect(jiraEvent(subject, "Mia Torres 1 made an update \(body) Assignee : Tom Reid Robin Ash View work item")?.assignee == "Robin Ash")
        #expect(jiraEvent(subject, "Mia Torres 1 made an update \(body) Assignee : Tom Reid Robin")?.assignee == nil)
        #expect(jiraEvent(subject, "Mia Torres assigned a work item to you \(body)")?.mine == true)
        let reopened = jiraEvent(subject, "Mia Torres 1 made an update \(body) Resolution : Done Status : Done In Progress View work item")
        #expect(reopened?.kind == .statusChanged)
        #expect(reopened?.toStatus == "In Progress")
    }

    @Test func readsMentionsWithTheTitleFromTheSnippet() throws {
        let event = try #require(jiraEvent("[JIRA] Tom Reid mentioned you on HB-7", "Tom Reid mentioned you on a work item Harbourline / HB-7 Fix the fare rounding Tom Reid 03:03 PM Local Time @Robin Ash this is on staging"))
        #expect(event.kind == .mentioned)
        #expect(event.issue == "HB-7")
        #expect(event.title == "Fix the fare rounding")
    }

    @Test func ignoresOtherAtlassianMail() {
        #expect(jiraEvent("Robin Ash, here is your weekly update", "Your weekly update") == nil)
        #expect(jiraEvent("[JIRA] (HB-42) X", "x", from: "info@harbourline-example.atlassian.net") == nil)
        #expect(jiraEvent("[JIRA] (HB-42) X", "x", from: "jira@example.com") == nil)
    }

    @Test func splitsStatusesAndAssignees() {
        #expect(JiraLens.splitStatus("Backlog Selected for Development")! == ("Backlog", "Selected for Development"))
        #expect(JiraLens.splitStatus("Done Finalize")! == ("Done", "Finalize"))
        #expect(JiraLens.splitStatus("In Review Done")! == ("In Review", "Done"))
        #expect(JiraLens.splitStatus("Shaping Polishing")! == ("Shaping", "Polishing"))
        #expect(JiraLens.splitStatus("Done")! == (nil, "Done"))
        #expect(JiraLens.newAssignee("Tom Reid Robin Ash") == "Robin Ash")
        #expect(JiraLens.newAssignee("Unassigned Robin Ash") == "Robin Ash")
        #expect(JiraLens.newAssignee("Robin Ash Unassigned") == "Unassigned")
        #expect(JiraLens.newAssignee("Mary Jo Ng Robin Ash") == "Robin Ash")
        #expect(JiraLens.field("Status", in: "x Status : Backlog In Progress Story Points : 2 View work item")?.text == "Backlog In Progress")
    }

    @Test func anIssueShowsStatusAssigneeAndFoldedComments() throws {
        let messages = [
            jira("a", "Tom Reid created a work item Harbourline / HB-42", actor: "Tom Reid", minutesAgo: 300, now: now),
            jira("b", "Tom Reid 1 made an update Harbourline / HB-42 Show fares in the basket Tom Reid 9:00 AM Local Time Assignee : Unassigned Robin Ash View work item", actor: "Tom Reid", minutesAgo: 250, now: now),
            jira("c", "Robin Ash 1 made an update Harbourline / HB-42 x Status : In Progress In Review View work item", actor: "Robin Ash", minutesAgo: 200, now: now),
            jira("d", "Mia Torres added a new comment. Harbourline / HB-42", minutesAgo: 100, now: now),
            jira("e", "Tom Reid added a new comment. Harbourline / HB-42", actor: "Tom Reid", labels: ["Label_9", "UNREAD"], minutesAgo: 90, now: now),
            jira("f", "Sam Lee added a new comment. Harbourline / HB-42", actor: "Sam Lee", minutesAgo: 80, now: now),
        ]
        let item = try #require(LensItem.build(from: messages, me: me, now: now).first)
        #expect(item.lens == .tasks)
        #expect(item.heading == "HB-42 Show fares in the basket")
        #expect(item.stateTitle == "In Review")
        #expect(item.role == .assignee)
        #expect(item.group == .assignedToYou)
        #expect(item.detail(now: now) == "Jira · Assigned to you · 6 emails")
        #expect(item.snippetLine == "In Progress → In Review · Sam Lee commented")
        #expect(item.url?.absoluteString == "https://\(jiraSite)/browse/HB-42")
        #expect(item.timeline.map(\.text) == ["Sam Lee and 2 others commented (3)", "You moved it In Progress → In Review", "Tom Reid assigned it to you", "Tom Reid created it"])
        #expect(item.timeline.first?.isUnread == true)

        let done = messages + [jira("g", "Tom Reid 1 made an update Harbourline / HB-42 x Status : In Review Done View work item", actor: "Tom Reid", minutesAgo: 10, now: now)]
        let closed = try #require(LensItem.build(from: done, me: me, now: now).first)
        #expect(closed.state == .done)
        #expect(closed.group == .doneThisWeek)
        #expect(closed.stateTitle == "Done")
        #expect(closed.snippetLine == "In Review → Done")
    }

    @Test func otherPeoplesIssuesAreOtherOpen() {
        let messages = [jira("a", "Tom Reid 1 made an update Harbourline / HB-9 x Assignee : Mia Torres Tom Reid View work item", issue: "HB-9", actor: "Tom Reid", now: now)]
        let item = LensItem.build(from: messages, me: me, now: now).first
        #expect(item?.group == .otherOpen)
        #expect(item?.detail(now: now) == "Jira · Assigned to Tom Reid · 1 email")
        #expect(item?.stateTitle == "Open")
    }
}

struct BuildAndTaskConfigTests {
    func problem(_ lens: String, _ states: String) -> ConfigError? {
        do {
            _ = try ConfigParser.parse("""
            [[accounts]]
            id = "work"
            name = "Work"
            gmail = "work@example.com"

            [[sidebar.folders]]
            name = "Mail"
            labels = ["work:Mail"]
            lens = "\(lens)"
            auto_archive = [\(states)]
            """, platform: .macos)
            return nil
        } catch {
            return error
        }
    }

    @Test func eachLensTakesItsOwnStates() throws {
        #expect(problem("builds", "\"passing\"") == nil)
        #expect(problem("tasks", "\"Done\"") == nil)
        #expect(problem("pull-requests", "\"merged\", \"passing\"") == nil)
        let wrong = problem("tasks", "\"passing\"")
        #expect(wrong?.line == 10)
        #expect(wrong?.description.contains("done") == true)
        #expect(problem("builds", "\"merged\"")?.line == 10)
    }
}

struct BuildAndTaskCacheTests {
    func thread(_ id: String, _ messages: [GmailMessage]) -> GmailThread {
        GmailThread(id: id, historyId: "1", snippet: nil, messages: messages)
    }

    @Test func theMigrationReadsBuildAndJiraMailAndMarksFinishedItemsHandled() throws {
        let queue = try DatabaseQueue()
        try MailCache.migrator.migrate(queue, upTo: "v14-lens-live")
        try queue.write { db in
            let rows: [(String, String, String, String)] = [
                ("a", "[Bitbucket] Pipeline for main failed on 1111111 (team/repo)", pipelines, "Bitbucket"),
                ("b", "[Bitbucket] Pipeline for main fixed on 2222222 (team/repo)", pipelines, "Bitbucket"),
                ("c", "[Bitbucket] Pipeline for dev failed on 3333333 (team/repo)", pipelines, "Bitbucket"),
                ("d", "[JIRA] (HB-1) Done thing", jiraSender, "Mia Torres (Jira)"),
                ("e", "[JIRA] (HB-2) Open thing", jiraSender, "Mia Torres (Jira)"),
            ]
            for (index, row) in rows.enumerated() {
                let snippet = row.0 == "d" ? "Mia Torres 1 made an update x Status : In Review Done View work item" : "Mia Torres added a new comment."
                try db.execute(sql: #"INSERT INTO message (accountID, messageID, threadID, labelIDs, date, "to", cc, subject, snippet, fromName, fromAddress) VALUES ('work', ?, ?, '["Label_9"]', ?, '[]', '[]', ?, ?, ?, ?)"#,
                               arguments: [row.0, row.0, index, row.1, snippet, row.3, row.2])
            }
        }
        let cache = try MailCache(writer: queue)
        let records = try cache.lensRecords()
        #expect(records["build:bitbucket:team/repo@main"]?.state == .passing)
        #expect(records["build:bitbucket:team/repo@main"]?.autoArchived == .passing)
        #expect(records["build:bitbucket:team/repo@dev"]?.autoArchived == nil)
        #expect(records["jira:\(jiraSite)/HB-1"]?.state == .done)
        #expect(records["jira:\(jiraSite)/HB-1"]?.autoArchived == .done)
        #expect(records["jira:\(jiraSite)/HB-2"]?.autoArchived == nil)
    }

    @Test func aNewFailureReArmsThePassHandling() throws {
        let cache = try MailCache.inMemory()
        let now = Date.now
        let subject = { (result: String, sha: String) in "[Bitbucket] Pipeline for main \(result) on \(sha) (team/repo)" }
        try cache.replaceThread(thread("p", [gmail("p", thread: "p", labels: ["Label_9"], subject: subject("fixed", "1111111"), snippet: "", from: pipelines, minutesAgo: 10, now: now)]), for: "work")
        let key = "build:bitbucket:team/repo@main"
        try cache.markAutoArchived(key, state: .passing)
        try cache.replaceThread(thread("f", [gmail("f", thread: "f", labels: ["Label_9"], subject: subject("failed", "2222222"), snippet: "", from: pipelines, minutesAgo: 1, now: now)]), for: "work")
        #expect(try cache.lensRecords()[key]?.state == .failing)
        #expect(try cache.lensRecords()[key]?.autoArchived == nil)
    }
}

@MainActor
struct BuildAndTaskStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("work@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_9", name: "Pull Requests"), GmailLabel(id: "Label_10", name: "Tickets")])
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
    }

    func store(_ folder: AppConfig.Folder) -> MailStore {
        var config = AppConfig()
        var account = AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com")
        account.identities = [AppConfig.Identity(address: "work@example.com", name: "Robin Ash", sendVia: "gmail")]
        config.accounts = [account]
        config.sidebar.favourites.append(.folder(folder))
        let store = MailStore(services: services)
        store.apply(config)
        return store
    }

    func run(_ id: String, _ result: String, sha: String, minutesAgo: Double) {
        server.add(FakeGmailServer.Message(id: id, threadID: id, labelIDs: ["Label_9", "UNREAD"], from: "Bitbucket <\(pipelines)>", to: "work@example.com",
                                           subject: "[Bitbucket] Pipeline for main \(result) on \(sha) (harbourline/booking-api)", date: .now.addingTimeInterval(-minutesAgo * 60)), to: "work@example.com")
    }

    @Test func aPassAfterFailuresMarksReadAndArchivesTheOldRunsOnce() async throws {
        run("f1", "failed", sha: "1111111", minutesAgo: 60)
        run("f2", "failed", sha: "2222222", minutesAgo: 30)
        run("p1", "fixed", sha: "3333333", minutesAgo: 5)
        let folder = AppConfig.Folder(name: "Pull Requests", labels: [AppConfig.LabelReference(accountID: "work", name: "Pull Requests")], lens: .pullRequests, autoArchive: [.passing])
        let store = store(folder)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_9" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        let key = "build:bitbucket:harbourline/booking-api@main"
        #expect(await waitUntil { (try? services.cache.lensRecords()[key]?.autoArchived) == .passing })
        #expect(await waitUntil { store.sections.map(\.group) == [.builds] && store.listCount == 1 })
        #expect(await waitUntil { (try? services.cache.message("p1", accountID: "work"))??.isUnread == false })
        for id in ["f1", "f2"] {
            #expect(await waitUntil { (try? services.cache.message(id, accountID: "work"))??.has("Label_9") == false })
        }
        #expect(try services.cache.message("p1", accountID: "work")?.has("Label_9") == true)
        #expect(await waitUntil { server.message("f1", in: "work@example.com")?.labelIDs.contains("Label_9") == false })
    }

    @Test func aTasksFolderGroupsJiraByAssignee() async throws {
        let issues: [(String, String, String)] = [
            ("HB-1", "Tom Reid", "Tom Reid 1 made an update Harbourline / HB-1 x Assignee : Unassigned Robin Ash View work item"),
            ("HB-2", "Tom Reid", "Tom Reid 1 made an update Harbourline / HB-2 x Status : Backlog In Progress View work item"),
            ("HB-3", "Tom Reid", "Tom Reid 1 made an update Harbourline / HB-3 x Status : In Review Done View work item"),
        ]
        for (index, issue) in issues.enumerated() {
            server.add(FakeGmailServer.Message(id: "j\(index)", threadID: "j\(index)", labelIDs: ["Label_10"], from: "\(issue.1) (Jira) <\(jiraSender)>", to: "work@example.com",
                                               subject: "[JIRA] (\(issue.0)) Issue \(index)", date: .now.addingTimeInterval(Double(-index) * 600), text: issue.2), to: "work@example.com")
        }
        let folder = AppConfig.Folder(name: "Tasks", labels: [AppConfig.LabelReference(accountID: "work", name: "Tickets")], lens: .tasks)
        let store = store(folder)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_10" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { store.listCount == 3 })
        #expect(store.sections.map(\.group) == [.assignedToYou, .otherOpen, .doneThisWeek])
    }
}

struct DemoLensMailTests {
    @Test func demoBuildAndJiraMailReadAsItems() {
        var messages: [CachedMessage] = []
        let collect = { (id: String, thread: String?, labels: [String], from: String, subject: String, minutesAgo: Double, text: String) in
            messages.append(cached(id, thread: thread, labels: labels, subject: subject, snippet: text, from: from, minutesAgo: minutesAgo))
        }
        DemoMail.pullRequestMail(index: 1, add: collect)
        DemoMail.pullRequestMail(index: 0, add: collect)
        DemoMail.jiraMail(index: 1, add: collect)
        let items = LensItem.build(from: messages, me: LensIdentity(names: ["James Brooks"]))
        let builds = items.filter { $0.lens == .builds }
        #expect(Set(builds.map(\.heading)) == ["harbourline/booking-api · main", "harbourline/booking-api · fix/basket-timeout", "pippin-labs/garden-planner · main", "pippin-labs/garden-planner · frost-dates"])
        #expect(builds.first { $0.branch == "main" && $0.provider == .bitbucket }?.streak?.count == 3)
        let issues = items.filter { $0.lens == .tasks }
        #expect(issues.compactMap(\.issue).sorted() == ["HB-12", "HB-9", "PL-4"])
        #expect(issues.first { $0.issue == "HB-12" }?.group == .assignedToYou)
        #expect(issues.first { $0.issue == "HB-9" }?.state == .done)
        #expect(issues.first { $0.issue == "PL-4" }?.group == .otherOpen)
    }
}
