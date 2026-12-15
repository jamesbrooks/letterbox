import Foundation
import Testing
@testable import LetterboxCore

/// The list and conversation flows the iPhone builds on: next conversation, toggles over a set, undo.
@MainActor
struct PhoneActionTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        server.seed([
            FakeGmailServer.Message(id: "a", labelIDs: ["INBOX", "UNREAD"], subject: "A", date: .now.addingTimeInterval(-60)),
            FakeGmailServer.Message(id: "b", labelIDs: ["INBOX", "UNREAD", "STARRED"], subject: "B", date: .now.addingTimeInterval(-120)),
            FakeGmailServer.Message(id: "c", labelIDs: ["INBOX", "STARRED"], subject: "C", date: .now.addingTimeInterval(-180)),
        ], to: "me@example.com")
    }

    func ready() async -> MailStore {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        let store = MailStore(services: services)
        store.apply(config)
        _ = await waitUntil { store.rowIDs == ["personal/a", "personal/b", "personal/c"] }
        return store
    }

    @Test func theNextConversationIsBelowElseAbove() async throws {
        let store = await ready()
        #expect(store.nextConversation(after: "personal/a")?.id == "personal/b")
        #expect(store.nextConversation(after: "personal/b")?.id == "personal/c")
        #expect(store.nextConversation(after: "personal/c")?.id == "personal/b")
        #expect(store.nextConversation(after: "personal/missing") == nil)

        await store.perform(.archive, on: ["personal/a", "personal/c"])
        #expect(await waitUntil { store.rowIDs == ["personal/b"] })
        #expect(store.nextConversation(after: "personal/b") == nil)
    }

    @Test func archivingTheOpenConversationOpensTheNextAndMarksItRead() async throws {
        let store = await ready()
        store.listSelection.select("personal/a")
        #expect(await waitUntil { store.conversation(id: "personal/a")?.isUnread == false })
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(store.conversation(id: "personal/a"))
        #expect(await waitUntil { !reader.isLoading })
        let next = try #require(store.nextConversation(after: "personal/a"))
        await store.perform(.archive, on: ["personal/a"])
        store.listSelection.select(next.id)
        reader.show(next)
        #expect(await waitUntil { reader.conversation?.id == "personal/b" && !reader.isLoading && reader.messages.map(\.messageID) == ["b"] })
        #expect(await waitUntil { store.rowIDs == ["personal/b", "personal/c"] })
        #expect(await waitUntil { store.conversation(id: "personal/b")?.isUnread == false })
        #expect(await waitUntil { server.message("a", in: "me@example.com")?.labelIDs.contains("INBOX") == false })
        #expect(await waitUntil { server.message("b", in: "me@example.com")?.labelIDs.contains("UNREAD") == false })
    }

    @Test func flagAndReadTogglesFollowTheWholeSet() async throws {
        let store = await ready()
        #expect(store.flagAction(for: ["personal/b", "personal/c"]) == .unflag)
        #expect(store.flagAction(for: ["personal/a", "personal/b"]) == .flag)
        #expect(store.flagAction(for: []) == .flag)
        #expect(store.readAction(for: ["personal/a", "personal/c"]) == .markRead)
        #expect(store.readAction(for: ["personal/c"]) == .markUnread)
        store.listSelection.select("personal/c")
        #expect(store.selectionIsFlagged && !store.selectionIsUnread)
    }

    @Test func undoAndRedoThroughAnUndoManager() async throws {
        let store = await ready()
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        store.registerUndo(Task { await store.perform(.archive, on: ["personal/a", "personal/b"]) }, name: "Archive", with: undoManager)
        undoManager.endUndoGrouping()
        #expect(undoManager.undoActionName == "Archive")
        #expect(await waitUntil { store.rowIDs == ["personal/c"] })

        undoManager.undo()
        #expect(await waitUntil { store.rowIDs == ["personal/a", "personal/b", "personal/c"] })
        #expect(undoManager.redoActionName == "Archive")

        undoManager.redo()
        #expect(await waitUntil { store.rowIDs == ["personal/c"] })
        #expect(await waitUntil { server.message("b", in: "me@example.com")?.labelIDs.contains("INBOX") == false })
    }
}
