import Foundation
import Testing
@testable import LetterboxCore

struct NotificationSelectionTests {
    func message(_ id: String, labels: [String] = ["INBOX", "UNREAD"], from: String = "Sam Lee <sam@example.net>", subject: String = "Hi", minutesAgo: Double = 0, account: String = "personal") -> CachedMessage {
        let date = String(Int64(Date.now.addingTimeInterval(-minutesAgo * 60).timeIntervalSince1970 * 1000))
        let headers = [GmailHeader(name: "From", value: from), GmailHeader(name: "Subject", value: subject)]
        let gmail = GmailMessage(id: id, threadId: "t-\(id)", labelIds: labels, snippet: "Snippet \(id)", internalDate: date, payload: GmailPart(mimeType: "text/plain", headers: headers))
        return CachedMessage(accountID: account, message: gmail)
    }

    @Test func onlyUnreadInboxMailFromOtherPeople() {
        let messages = [
            message("new"),
            message("read", labels: ["INBOX"]),
            message("archived", labels: ["UNREAD"]),
            message("sent", labels: ["INBOX", "UNREAD", "SENT"]),
            message("mine", from: "James Brooks <James@Home.example>"),
            message("binned", labels: ["INBOX", "UNREAD", "TRASH"]),
            message("spam", labels: ["INBOX", "UNREAD", "SPAM"]),
            message("draft", labels: ["INBOX", "UNREAD", "DRAFT"]),
        ]
        let selected = NewMailNotifications.select(messages, myAddresses: ["james@home.example"])
        #expect(selected.map(\.messageID) == ["new"])
    }

    @Test func smallBatchesGetOneAlertEach() {
        let plan = NewMailNotifications.plan([message("a", subject: "Lunch", minutesAgo: 1), message("b", from: "billing@example.com", subject: "")])
        #expect(plan.count == 2)
        #expect(plan[0] == MailNotification(id: "personal/a", title: "Sam Lee", subtitle: "Lunch", body: "Snippet a", accountID: "personal", threadID: "t-a"))
        #expect(plan[0].conversationID == "personal/t-a")
        #expect(plan[1].title == "billing@example.com")
        #expect(plan[1].subtitle == "(No Subject)")
    }

    @Test func burstsBecomeOneSummary() {
        let senders = ["A One <a@x.com>", "B Two <b@x.com>", "C Three <c@x.com>", "D Four <d@x.com>", "A One <a@x.com>", "E Five <e@x.com>"]
        let messages = senders.enumerated().map { message("m\($0.offset)", from: $0.element, minutesAgo: Double($0.offset)) }
        let plan = NewMailNotifications.plan(messages, accountNames: ["personal": "Personal"])
        #expect(plan.count == 1)
        #expect(plan[0].title == "6 new messages")
        #expect(plan[0].subtitle == "Personal")
        #expect(plan[0].body == "From A One, B Two, C Three and 2 more")
        #expect(plan[0].conversationID == nil)
        #expect(NewMailNotifications.plan(Array(messages.prefix(5))).count == 5)
    }
}

@MainActor
final class NotificationStoreTests {
    let server = FakeGmailServer()
    let pubsub: FakePubSubServer
    let tokens = MemoryTokenStore()
    let services: MailServices
    var posted: [MailNotification] = []

    init() throws {
        pubsub = FakePubSubServer(fallback: server, pullWait: 3)
        server.setPublisher { [pubsub] topic, data in pubsub.publish(topic: topic, data: data) }
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: pubsub, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        for email in ["me@example.com", "work@example.com"] {
            server.addAccount(email)
            try tokens.setRefreshToken(server.issueRefreshToken(for: email), for: email == "me@example.com" ? "personal" : "work")
        }
        server.seed([
            FakeGmailServer.Message(id: "old1", labelIDs: ["INBOX", "UNREAD"], subject: "Old unread"),
            FakeGmailServer.Message(id: "old2", labelIDs: ["INBOX"], subject: "Old read"),
        ], to: "me@example.com")
        server.seed([FakeGmailServer.Message(id: "w1", labelIDs: ["INBOX", "UNREAD"], subject: "Work")], to: "work@example.com")
    }

    func config(push: Bool = false, workNotifications: Bool = true) -> AppConfig {
        var config = AppConfig()
        config.push.gcpProject = push ? "letterbox-personal" : nil
        config.accounts = [
            AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com", identities: [AppConfig.Identity(address: "james@home.example", name: "James", sendVia: "purelymail")]),
            AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com", notifications: workNotifications),
        ]
        return config
    }

    func makeStore(_ config: AppConfig) async -> MailStore {
        let store = MailStore(services: services)
        store.notifier = { [weak self] in self?.posted += $0 }
        store.apply(config)
        _ = await waitUntil { store.accounts.allSatisfy { $0.status == .ready } && store.inboxUnreadTotal == 2 }
        return store
    }


    @Test func firstFillNeverNotifiesButNewMailDoes() async throws {
        let store = await makeStore(config())
        #expect(posted.isEmpty)

        server.add(FakeGmailServer.Message(id: "new1", labelIDs: ["INBOX", "UNREAD"], from: "Sam Lee <sam@example.net>", subject: "Coffee?", text: "Free at 10?"), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "readAlready", labelIDs: ["INBOX"], subject: "Read elsewhere"), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "fromMe", labelIDs: ["INBOX", "UNREAD"], from: "James <james@home.example>", subject: "Note to self"), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "sent", labelIDs: ["SENT"], subject: "Sent"), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "wNew", labelIDs: ["INBOX", "UNREAD"], subject: "Work news"), to: "work@example.com")
        store.syncAll()
        #expect(await waitUntil { posted.count == 2 })
        #expect(Set(posted.map(\.subtitle)) == ["Coffee?", "Work news"])
        #expect(posted.first { $0.subtitle == "Coffee?" }?.body == "Free at 10?")

        await store.syncAllAndWait()
        #expect(posted.count == 2)
    }

    @Test func accountSwitchOffSilencesThatAccount() async throws {
        let store = await makeStore(config(workNotifications: false))
        server.add(FakeGmailServer.Message(id: "wNew", labelIDs: ["INBOX", "UNREAD"]), to: "work@example.com")
        server.add(FakeGmailServer.Message(id: "pNew", labelIDs: ["INBOX", "UNREAD"]), to: "me@example.com")
        await store.syncAllAndWait()
        #expect(posted.map(\.accountID) == ["personal"])
    }

    @Test func aPushNoticeSyncsAndNotifiesWithoutPolling() async throws {
        let store = await makeStore(config(push: true))
        #expect(await waitUntil { store.pushStatus.state == .healthy })
        #expect(server.watchedTopic(for: "work@example.com") == "projects/letterbox-personal/topics/letterbox-gmail")
        server.add(FakeGmailServer.Message(id: "pushed", labelIDs: ["INBOX", "UNREAD"], subject: "Pushed"), to: "work@example.com")
        #expect(await waitUntil { posted.map(\.subtitle) == ["Pushed"] })
        #expect(await waitUntil { store.inboxUnreadTotal == 3 && store.dockBadgeLabel == "3" })
    }

    @Test func pushIsOffWhenDisabledOrUnconfigured() async throws {
        var config = config(push: true)
        config.push.enabled = false
        let store = await makeStore(config)
        #expect(store.pushStatus.state == .off)
        store.apply(self.config(push: false))
        #expect(store.pushStatus.state == .off)
        #expect(store.pushStatus.detail.contains("gcp_project"))
        #expect(pubsub.requests.isEmpty)
    }

    @Test func clickingANotificationSelectsThatConversation() async throws {
        let store = await makeStore(config())
        store.selection = .unified(.sent)
        store.open(conversationID: "work/w1")
        #expect(store.selection == .unified(.inbox))
        #expect(await waitUntil { store.listSelection.focus == "work/w1" })
    }

    @Test func dockBadgeMatchesSidebarAndHeaderThroughActionsAndSyncs() async throws {
        let store = await makeStore(config())
        func agree(_ expected: Int) -> Bool {
            store.dockBadgeLabel == (expected == 0 ? nil : String(expected))
                && store.unreadCount(.inbox) == expected && store.listUnread == expected
        }
        #expect(agree(2))
        server.add(FakeGmailServer.Message(id: "p2", labelIDs: ["INBOX", "UNREAD"]), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "p3", labelIDs: ["INBOX", "UNREAD"]), to: "me@example.com")
        store.syncAll()
        #expect(await waitUntil { agree(4) && store.conversation(id: "personal/p2") != nil && store.conversation(id: "personal/p3") != nil })
        await store.perform(.markRead, on: ["personal/p2"])
        #expect(await waitUntil { agree(3) })
        await store.perform(.archive, on: ["personal/p3"])
        #expect(await waitUntil { agree(2) })
        await store.perform(.delete, on: ["work/w1"])
        #expect(await waitUntil { agree(1) })
        await store.perform(.markUnread, on: ["personal/old2"])
        #expect(await waitUntil { agree(2) })
        await store.syncAllAndWait()
        #expect(agree(2))
        await store.perform(.markRead, on: ["personal/old1", "personal/old2"])
        #expect(await waitUntil { agree(0) })
        await store.perform(.markUnread, on: ["personal/old2"])
        #expect(await waitUntil { agree(1) })
        let moved = await store.perform(.move(to: "Label_1", from: "INBOX"), on: ["personal/old2"])
        #expect(await waitUntil { agree(0) })
        _ = await store.undo(try #require(moved))
        #expect(await waitUntil { agree(1) })
    }
}
