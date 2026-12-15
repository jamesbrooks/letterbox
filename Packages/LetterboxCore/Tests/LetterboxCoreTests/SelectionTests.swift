import Foundation
import Testing
@testable import LetterboxCore

struct SelectionTests {
    let rows = ["a", "b", "c", "d", "e", "f"]

    func selection(_ start: String) -> ListSelection {
        var selection = ListSelection()
        selection.select(start)
        return selection
    }

    @Test func shiftDownExtendsAndTheFocusFollows() {
        var selection = selection("b")
        selection.extend(by: 1, in: rows)
        #expect(selection.ids == ["b", "c"] && selection.focus == "c")
        selection.extend(by: 1, in: rows)
        #expect(selection.ids == ["b", "c", "d"] && selection.focus == "d")
        selection.extend(by: -1, in: rows)
        #expect(selection.ids == ["b", "c"] && selection.focus == "c")
        selection.extend(by: -1, in: rows)
        selection.extend(by: -1, in: rows)
        #expect(selection.ids == ["a", "b"] && selection.focus == "a" && selection.anchor == "b")
        selection.extend(by: -1, in: rows)
        #expect(selection.ids == ["a", "b"])
    }

    @Test func shiftDownStopsAtTheEnd() {
        var selection = selection("e")
        selection.extend(by: 1, in: rows)
        selection.extend(by: 1, in: rows)
        #expect(selection.ids == ["e", "f"] && selection.focus == "f")
    }

    @Test func plainArrowsCollapseToOneRowFromTheFocus() {
        var selection = selection("b")
        selection.extend(by: 2, in: rows)
        selection.move(by: 1, in: rows)
        #expect(selection.ids == ["e"] && selection.focus == "e")
        var empty = ListSelection()
        empty.move(by: 1, in: rows)
        #expect(empty.focus == "a")
    }

    @Test func commandClickTogglesAndShiftClickSelectsARange() {
        var selection = selection("b")
        selection.toggle("e", in: rows)
        #expect(selection.ids == ["b", "e"] && selection.focus == "e")
        selection.extend(to: "f", in: rows)
        #expect(selection.ids == ["b", "e", "f"] && selection.focus == "f")
        selection.toggle("f", in: rows)
        #expect(selection.ids == ["b", "e"] && selection.focus == "e")
        selection.toggle("b", in: rows)
        #expect(selection.ids == ["e"] && selection.focus == "e")

        var range = self.selection("d")
        range.extend(to: "a", in: rows)
        #expect(range.ordered(in: rows) == ["a", "b", "c", "d"] && range.focus == "a")
        range.extend(to: "e", in: rows)
        #expect(range.ordered(in: rows) == ["d", "e"])
    }

    @Test func selectAllKeepsTheFocus() {
        var selection = selection("c")
        selection.selectAll(rows)
        #expect(selection.count == 6 && selection.focus == "c")
    }

    @Test func theNextRowAfterRemovingIsBelowTheBlockElseAbove() {
        #expect(ListSelection.next(afterRemoving: ["a"], in: rows) == "b")
        #expect(ListSelection.next(afterRemoving: ["c"], in: rows) == "d")
        #expect(ListSelection.next(afterRemoving: ["b", "c", "d"], in: rows) == "e")
        #expect(ListSelection.next(afterRemoving: ["f"], in: rows) == "e")
        #expect(ListSelection.next(afterRemoving: ["e", "f"], in: rows) == "d")
        #expect(ListSelection.next(afterRemoving: Set(rows), in: rows) == nil)
        #expect(ListSelection.next(afterRemoving: ["x"], in: rows) == nil)
    }

    @Test func afterArchivingABlockTheNextRowIsSelected() {
        var middle = selection("b")
        middle.extend(by: 2, in: rows)
        middle.reconcile(old: rows, new: ["a", "e", "f"])
        #expect(middle.ids == ["e"] && middle.focus == "e")

        var end = selection("e")
        end.extend(by: 1, in: rows)
        end.reconcile(old: rows, new: ["a", "b", "c", "d"])
        #expect(end.ids == ["d"])

        var start = selection("a")
        start.extend(by: 1, in: rows)
        start.reconcile(old: rows, new: ["c", "d", "e", "f"])
        #expect(start.ids == ["c"])

        var scattered = selection("b")
        scattered.toggle("d", in: rows)
        scattered.reconcile(old: rows, new: ["a", "c", "e", "f"])
        #expect(scattered.ids == ["e"])

        var everything = selection("a")
        everything.selectAll(rows)
        everything.reconcile(old: rows, new: [])
        #expect(everything.isEmpty && everything.focus == nil)
    }

    @Test func rowsThatStayKeepTheSelection() {
        var selection = selection("b")
        selection.extend(by: 2, in: rows)
        selection.reconcile(old: rows, new: ["a", "b", "c", "e", "f", "g"])
        #expect(selection.ids == ["b", "c"] && selection.focus == "c")
    }
}

@MainActor
struct SelectionFlowTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com")
        let now = Date.now
        var messages: [FakeGmailServer.Message] = []
        for index in 0 ..< 4 {
            messages.append(FakeGmailServer.Message(id: "today\(index)", labelIDs: ["INBOX", "UNREAD"], subject: "Today \(index)", date: now.addingTimeInterval(Double(-index * 60))))
        }
        for index in 0 ..< 3 {
            messages.append(FakeGmailServer.Message(id: "old\(index)", labelIDs: ["INBOX"], subject: "Old \(index)", date: now.addingTimeInterval(Double(-(index + 3) * 86_400))))
        }
        server.seed(messages, to: "me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
    }

    func store() async throws -> MailStore {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        let store = MailStore(services: services)
        store.apply(config)
        try #require(await waitUntil { store.listCount == 7 })
        return store
    }


    @Test func shiftDownThenArchiveMovesToTheNextMessageAcrossDayGroups() async throws {
        let store = try await store()
        #expect(store.sections.count == 2)
        let ids = store.rowIDs
        store.listSelection.select(ids[2])
        store.listSelection.extend(by: 1, in: store.rowIDs)
        #expect(store.focusedConversation?.id == ids[3])
        #expect(await waitUntil { store.conversation(id: ids[3])?.isUnread == false })
        #expect(store.conversation(id: ids[2])?.isUnread == false)

        let receipt = await store.perform(.archive)
        #expect(receipt != nil)
        #expect(await waitUntil { store.listCount == 5 })
        #expect(store.listSelection.ids == [ids[4]])
        #expect(store.focusedConversation?.message.subject == "Old 0")

        let redo = await store.undo(try #require(receipt))
        #expect(redo != nil)
        #expect(await waitUntil { store.listCount == 7 })
    }

    @Test func unreadFilterKeepsMessagesReadInThisSession() async throws {
        let store = try await store()
        store.unreadOnly = true
        #expect(store.listCount == 4)
        store.listSelection.select(store.rowIDs[0])
        #expect(await waitUntil { store.conversation(id: store.rowIDs[0])?.isUnread == false })
        #expect(store.listCount == 4)
        store.unreadOnly = false
        store.unreadOnly = true
        #expect(store.listCount == 4)
        store.listSelection.clear()
        store.unreadOnly = false
        store.unreadOnly = true
        #expect(store.listCount == 3)
    }

    @Test func toggleFlagFlagsUnlessAllAreFlagged() async throws {
        let store = try await store()
        store.listSelection.select(store.rowIDs[4])
        store.listSelection.extend(by: 1, in: store.rowIDs)
        _ = await store.toggleFlag()
        #expect(await waitUntil { store.selectionIsFlagged })
        _ = await store.toggleFlag()
        #expect(await waitUntil { !store.selectionIsFlagged })
        #expect(await waitUntil { store.pendingActionCount == 0 })
        #expect(server.message("old1", in: "me@example.com")?.labelIDs == ["INBOX"])
    }
}
