import Foundation
import Testing
@testable import LetterboxCore

@MainActor
struct ConversationViewTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices
    let start = Date.at("2026-12-13T08:00:00Z")

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount(email)
        var sent = FakeGmailServer.Message(id: "c2", threadID: "ct", labelIDs: ["SENT"], from: "Me <me@example.com>", to: "Ana <ana@example.com>", subject: "Re: Plans", date: start.addingTimeInterval(120), text: "Two")
        sent.bcc = "Boss <boss@example.com>"
        server.seed([
            FakeGmailServer.Message(id: "c1", threadID: "ct", labelIDs: ["INBOX"], from: "Ana <ana@example.com>", subject: "Plans", date: start, text: "One"),
            sent,
            FakeGmailServer.Message(id: "c3", threadID: "ct", labelIDs: ["INBOX", "UNREAD"], from: "Ana <ana@example.com>", subject: "Re: Plans", date: start.addingTimeInterval(240), text: "Three"),
            FakeGmailServer.Message(id: "c4", threadID: "ct", labelIDs: ["INBOX", "UNREAD"], from: "Ana <ana@example.com>", subject: "Re: Plans", date: start.addingTimeInterval(360), text: "Four"),
        ], to: email)
    }

    func synced() async throws {
        try tokens.setRefreshToken(server.issueRefreshToken(for: email), for: "personal")
        try await services.service(for: "personal", limit: 100).engine.sync()
    }

    func conversation() throws -> Conversation {
        try #require(Conversation.build(from: try services.cache.messages(), labelID: "INBOX").first { $0.threadID == "ct" })
    }


    func message(_ id: String, minutes: Double, labels: [String] = ["INBOX"]) -> CachedMessage {
        var message = CachedMessage(accountID: "personal", message: GmailMessage(id: id, threadId: "t", labelIds: labels))
        message.date = start.addingTimeInterval(minutes * 60)
        return message
    }

    @Test func cardsAreOldestFirstUnlessNewestFirstIsSet() {
        let messages = [message("b", minutes: 2), message("a", minutes: 1), message("c", minutes: 3)]
        #expect(ConversationLayout.ordered(messages, newestFirst: false).map(\.messageID) == ["a", "b", "c"])
        #expect(ConversationLayout.ordered(messages, newestFirst: true).map(\.messageID) == ["c", "b", "a"])
    }

    @Test func threadOpensAtTheFirstUnreadElseTheNewest() {
        let read = [message("a", minutes: 1), message("b", minutes: 2), message("c", minutes: 3)]
        #expect(ConversationLayout.initialTarget(read, opened: read[2], firstUnreadID: nil)?.messageID == "c")
        #expect(ConversationLayout.initialTarget(read, opened: read[2], firstUnreadID: "b")?.messageID == "b")
        let draft = message("d", minutes: 4, labels: ["DRAFT"])
        let visible = ConversationLayout.visible(read + [draft, message("x", minutes: 5, labels: ["DRAFT"])], opened: draft)
        #expect(visible.map(\.messageID) == ["a", "b", "c", "d"])
        #expect(ConversationLayout.initialTarget(visible, opened: draft, firstUnreadID: "b")?.messageID == "d")
        #expect(ConversationLayout.visible(read + [draft], opened: read[2]).map(\.messageID) == ["a", "b", "c"])
    }

    @Test func liveCardsAreTheVisibleOnesAndTheirNeighbours() {
        let ids = ["a", "b", "c", "d", "e"]
        #expect(ConversationLayout.live(ids: ids, visible: ["c"], target: "e") == ["b", "c", "d"])
        #expect(ConversationLayout.live(ids: ids, visible: [], target: "e") == ["e"])
        #expect(ConversationLayout.live(ids: ids, visible: ["other-thread"], target: "a") == ["a"])
        #expect(ConversationLayout.live(ids: ids, visible: [], target: "other-thread").isEmpty)
    }

    @Test func presentationDefaultsToTheMailStack() throws {
        let messages = [message("a", minutes: 1)]
        let conversation = try #require(Conversation.build(from: messages, labelID: "INBOX").first)
        #expect(ConversationPresentation.choose(for: conversation, messages: messages) == .mailStack)
        #expect(ReaderStore(loader: nil).presentation == .mailStack)
    }

    @Test func readerStacksTheThreadAndScrollsToTheFirstUnread() async throws {
        try await synced()
        let conversation = try conversation()
        #expect(conversation.firstUnreadMessageID == "c3")
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(conversation)
        #expect(await waitUntil { reader.messages.count == 4 })
        #expect(reader.messages.map(\.messageID) == ["c1", "c2", "c3", "c4"])
        #expect(reader.scrollRequest?.messageID == "c3")
        #expect(reader.focused?.messageID == "c3")

        reader.newestFirst = true
        #expect(reader.messages.map(\.messageID) == ["c4", "c3", "c2", "c1"])
    }

    @Test func readerOrderFollowsTheMacOverride() async throws {
        try await synced()
        let config = try ConfigParser.parse("[macos.reader]\nnewest_first = true", platform: .macos)
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.newestFirst = config.reader.newestFirst
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == 4 })
        #expect(reader.messages.first?.messageID == "c4")
    }

    @Test func bodiesLoadOnlyForCardsThatAskAndAreKept() async throws {
        try await synced()
        server.resetRequests()
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == 4 })
        #expect(server.requestCount(pathContains: "/messages/") == 0)

        reader.requestBody(reader.messages[1])
        #expect(await waitUntil { reader.bodies["c2"]?.loaded != nil })
        #expect(reader.bodies.keys.sorted() == ["c2"])
        #expect(server.requestCount(pathContains: "/messages/c2") == 1)
        #expect(server.requestCount(pathContains: "/messages/") == 1)

        reader.requestBody(reader.messages[1])
        reader.show(nil)
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == 4 })
        reader.requestBody(reader.messages[1])
        #expect(await waitUntil { reader.bodies["c2"]?.loaded != nil })
        #expect(server.requestCount(pathContains: "/messages/c2") == 1)
    }

    @Test func detailsFetchBccAndReplyTo() async throws {
        try await synced()
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == 4 })
        reader.loadDetails(for: reader.messages[1])
        #expect(await waitUntil { reader.details["c2"]?.bcc.isEmpty == false })
        #expect(reader.details["c2"]?.bcc.map(\.address) == ["boss@example.com"])
        #expect(reader.details["c2"]?.to.map(\.address) == ["ana@example.com"])
    }

    @Test func replyAndForwardAnswerTheCardTheyWereChosenOn() async throws {
        try await synced()
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: email, identities: [AppConfig.Identity(address: email, name: "Me", isDefault: true, sendVia: "gmail")])]
        services.setConfig(config)
        let factory = services.composeFactory(accounts: config.accounts)
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == 4 })

        let first = reader.messages[0]
        reader.focus(first)
        #expect(reader.focused == first)
        let reply = try await factory.respond(.reply, to: try #require(reader.focused))
        #expect(reply.inReplyTo == "<c1@fake.example>")
        #expect(reply.subject == "Re: Plans")
        #expect(reply.html.contains("One"))
        #expect(!reply.html.contains("Four"))

        let forward = try await factory.respond(.forward, to: reader.messages[2])
        #expect(forward.subject == "Fwd: Re: Plans")
        #expect(forward.html.contains("Three"))
    }

    @Test func deletingACardTrashesOnlyThatMessageAndUndoes() async throws {
        try await synced()
        let queue = services.actions
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == 4 })
        let third = reader.messages[2]

        let receipt = try #require(try await queue.enqueue(.deleteMessage(third.messageID), targets: [ActionTarget(accountID: "personal", threadID: "ct", newestMessageID: "c3", messages: [third])]))
        reader.remove(messageID: third.messageID)
        #expect(reader.messages.map(\.messageID) == ["c1", "c2", "c4"])
        #expect(try services.cache.message("c3", accountID: "personal")?.has("TRASH") == true)
        #expect(try services.cache.message("c4", accountID: "personal")?.has("TRASH") == false)
        #expect(Conversation.build(from: try services.cache.messages(), labelID: "INBOX").first { $0.threadID == "ct" }?.count == 3)

        await queue.drain()
        #expect(server.requestCount(pathContains: "messages/c3/trash") == 1)
        #expect(server.requestCount(pathContains: "threads/ct/trash") == 0)
        #expect(server.message("c3", in: email)?.labelIDs.contains("TRASH") == true)
        #expect(server.message("c1", in: email)?.labelIDs.contains("TRASH") == false)

        _ = try await queue.undo(receipt)
        reader.reload()
        #expect(await waitUntil { reader.messages.count == 4 })
        await queue.drain()
        #expect(server.requestCount(pathContains: "messages/c3/untrash") == 1)
        #expect(server.message("c3", in: email)?.labelIDs.contains("TRASH") == false)
        #expect(server.message("c3", in: email)?.labelIDs.contains("INBOX") == true)
    }

    @Test func undoingACardDeleteBeforeItSendsNeverCallsGmail() async throws {
        try await synced()
        server.resetRequests()
        let paused = ActionQueue(cache: services.cache, clients: { _ in nil })
        let message = try #require(try services.cache.message("c1", accountID: "personal"))
        let receipt = try #require(try await paused.enqueue(.deleteMessage("c1"), targets: [ActionTarget(accountID: "personal", threadID: "ct", newestMessageID: "c1", messages: [message])]))
        #expect(try services.cache.message("c1", accountID: "personal")?.has("TRASH") == true)
        _ = try await paused.undo(receipt)
        #expect(try services.cache.message("c1", accountID: "personal")?.has("TRASH") == false)
        #expect(try services.cache.pendingActions().isEmpty)
        #expect(server.requestCount(pathContains: "/trash") == 0)
    }
}
