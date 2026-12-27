import Foundation
import Testing
@testable import LetterboxCore

struct QuotedHistoryTests {
    @Test(arguments: [
        #"<div>New</div><div><br><blockquote type="cite"><div>On 23 Dec 2026, Ana wrote:</div><div>Old</div></blockquote></div>"#,
        #"<div dir="ltr">New</div><br><div class="gmail_quote gmail_quote_container"><div class="gmail_attr">On Wed, Ana wrote:<br></div><blockquote class="gmail_quote">Old</blockquote></div>"#,
        #"<div>New</div><p>&nbsp;</p><div><div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3pt 0 0 0"><p><b>From:</b> Ana</p></div></div><p>Old</p><p>Old again</p>"#,
        #"<div>New</div><div id="appendonsend"></div><hr><div id="divRplyFwdMsg"><b>From:</b> Ana</div><div>Old</div>"#,
        #"<p>New</p><div class="moz-cite-prefix">On 23/12/2026 10:00, Ana wrote:<br></div><blockquote type="cite">Old</blockquote>"#,
        #"<div>New</div><div>On 23 Dec 2026, at 10:12, Ana &lt;ana@example.com&gt; wrote:</div><br><blockquote type="cite">Old</blockquote>"#,
        #"<div>New</div><div>-----Original Message-----<br>From: Ana</div><div>Old</div>"#,
    ])
    func trailingHistoryIsHidden(html: String) throws {
        let body = BodyRenderer.render(html: html, text: nil, allowRemote: false)
        let own = body.shown(withHistory: false)
        #expect(FindText.searchableText(own).trimmingCharacters(in: .whitespacesAndNewlines) == "New")
        #expect(FindText.searchableText(body.shown(withHistory: true)).contains("Old"))
    }

    @Test(arguments: [
        #"<div>Answers below.</div><blockquote type="cite">One?</blockquote><div>Yes.</div><blockquote type="cite">Two?</blockquote>"#,
        #"<div>Hi</div><div class="gmail_quote"><div class="gmail_attr">Ana wrote:</div><blockquote class="gmail_quote">One?</blockquote><div>Yes.</div></div>"#,
        #"<blockquote type="cite">Only a quote</blockquote>"#,
        #"<div>FYI</div><div class="gmail_quote"><div class="gmail_attr">---------- Forwarded message ---------<br>From: Ana</div>News</div>"#,
        #"<div>FYI</div><blockquote type="cite"><div>Begin forwarded message:</div>News</blockquote>"#,
        #"<div>See below</div><blockquote type="cite">Old</blockquote><img src="cid:photo">"#,
        #"<p>Pushed a commit.</p><blockquote>Fixes the basket</blockquote>"#,
    ])
    func doubtfulMailShowsInFull(html: String) {
        #expect(BodyRenderer.render(html: html, text: nil, allowRemote: false).trimmed == nil)
    }

    @Test func forwardsAreKnownByTheirSubject() {
        #expect(QuotedHistory.isForward(subject: "Fwd: Plans"))
        #expect(QuotedHistory.isForward(subject: "FW: Plans"))
        #expect(!QuotedHistory.isForward(subject: "RE: FW: Plans"))
    }

    @Test func aBackgroundInTheHistoryDoesNotStyleTheReply() {
        let html = #"<div>New</div><blockquote type="cite"><table bgcolor="silver"><tr><td>Old</td></tr></table></blockquote>"#
        let body = BodyRenderer.render(html: html, text: nil, allowRemote: false)
        #expect(body.isStyled)
        #expect(body.trimmed?.isStyled == false)
    }

    @Test func plainTextHistory() {
        #expect(QuotedHistory.ownLineCount(in: ["New", "", "On 1 Dec 2026, Ana wrote:", "> Old", ">", "> Older", ""]) == 1)
        #expect(QuotedHistory.ownLineCount(in: ["New", "On 1 Dec 2026, Ana", "<ana@example.com> wrote:", "", "> Old"]) == 1)
        #expect(QuotedHistory.ownLineCount(in: ["New", "-----Original Message-----", "Old"]) == 1)
        #expect(QuotedHistory.ownLineCount(in: ["> One?", "Yes", "> Two?"]) == nil)
        #expect(QuotedHistory.ownLineCount(in: ["> Only a quote"]) == nil)
        #expect(QuotedHistory.ownLineCount(in: ["No quote"]) == nil)
    }
}

@MainActor
struct FoldedThreadTests {
    let email = "me@example.com"
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices
    let start = Date.at("2026-12-13T08:00:00Z")

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount(email)
    }

    func mail(_ number: Int, unread: Bool = false) -> FakeGmailServer.Message {
        FakeGmailServer.Message(id: "m\(number)", threadID: "t", labelIDs: unread ? ["INBOX", "UNREAD"] : ["INBOX"], from: "Ana <ana@example.com>", subject: "Plans", date: start.addingTimeInterval(Double(number) * 60), text: "Text \(number)")
    }

    func open(_ messages: [FakeGmailServer.Message]) async throws -> ReaderStore {
        server.seed(messages, to: email)
        try tokens.setRefreshToken(server.issueRefreshToken(for: email), for: "personal")
        try await services.service(for: "personal", limit: 100).engine.sync()
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == messages.count && !reader.isLoading })
        return reader
    }

    func conversation() throws -> Conversation {
        try #require(Conversation.build(from: try services.cache.messages(), labelID: "INBOX").first)
    }

    @Test func aReadThreadOpensItsNewestAndFoldsTheMiddle() async throws {
        let reader = try await open((0 ..< 10).map { mail($0) })
        #expect(reader.expandedIDs == ["m9"])
        #expect(reader.threadItems.map(\.id) == ["m0", "fold-m1", "m8", "m9"])
        #expect(reader.threadItems[1] == .fold(id: "m1", count: 7))

        reader.toggle(reader.messages[0])
        #expect(reader.threadItems.map(\.id) == ["m0", "fold-m1", "m8", "m9"])
        #expect(reader.focusedID == "m0")
        reader.toggle(reader.messages[0])
        #expect(reader.focusedID == "m9")

        reader.unfold()
        #expect(reader.threadItems.count == 10)
        #expect(reader.expandedIDs == ["m9"])
        reader.show(nil)
        reader.show(try conversation())
        #expect(await waitUntil { reader.threadItems.count == 4 })
    }

    @Test func unreadMessagesOpenAndEachRunFoldsAlone() async throws {
        let reader = try await open((0 ..< 14).map { mail($0, unread: [5, 13].contains($0)) })
        #expect(reader.expandedIDs == ["m5", "m13"])
        #expect(reader.threadItems.map(\.id) == ["m0", "fold-m1", "m4", "m5", "m6", "fold-m7", "m12", "m13"])
        reader.newestFirst = true
        #expect(reader.threadItems.map(\.id) == ["m13", "m12", "fold-m11", "m6", "m5", "m4", "fold-m3", "m0"])
    }

    @Test func shortThreadsDoNotFold() async throws {
        let reader = try await open((0 ..< 5).map { mail($0) })
        #expect(reader.threadItems.map(\.id) == ["m0", "m1", "m2", "m3", "m4"])
    }

    @Test func openingAFoldedMessageListsTheThread() async throws {
        let reader = try await open((0 ..< 10).map { mail($0) })
        reader.expand("m4")
        #expect(reader.threadItems.count == 10)
        #expect(reader.expandedIDs == ["m4", "m9"])
    }

    @Test func newMailOpensAtTheEndAndKeepsTheRest() async throws {
        let reader = try await open((0 ..< 10).map { mail($0) })
        server.seed([mail(10, unread: true)], to: email)
        try await services.service(for: "personal", limit: 100).engine.sync()
        reader.refresh()
        #expect(await waitUntil { reader.messages.count == 11 })
        #expect(reader.expandedIDs == ["m9", "m10"])
        #expect(reader.threadItems.map(\.id) == ["m0", "fold-m1", "m8", "m9", "m10"])
    }

    @Test func removingTheOnlyOpenMessageOpensAnother() async throws {
        let reader = try await open((0 ..< 3).map { mail($0) })
        reader.remove(messageID: "m2")
        #expect(reader.focusedID == "m1")
        #expect(reader.expandedIDs.contains("m1"))
    }

    @Test func hidingHistoryRestoresTheSizeItHadBefore() async throws {
        let reader = try await open((0 ..< 3).map { mail($0) })
        reader.setHeight(100, zoom: 1.2, for: "m2")
        reader.setHistory(true, for: "m2")
        #expect(reader.zoom(for: "m2") == nil)
        reader.setHeight(900, zoom: 0.5, for: "m2")
        reader.setHistory(false, for: "m2")
        #expect(reader.heights["m2"] == 100)
        #expect(reader.zoom(for: "m2") == 1.2)
    }

    @Test func aThreadStartsAtTheTopUntilSomethingAboveIsOpen() async throws {
        let reader = try await open((0 ..< 3).map { mail($0) })
        #expect(!reader.hasOpenMessage(before: "m2"))
        reader.toggle(reader.messages[0])
        #expect(reader.hasOpenMessage(before: "m2"))
    }

    @Test func aHeightWithHistoryShowingIsNotReused() async throws {
        let reader = try await open((0 ..< 3).map { mail($0) })
        reader.setHeight(100, for: "m2")
        reader.setHistory(true, for: "m2")
        reader.setHeight(900, for: "m2")
        reader.show(nil)
        reader.show(try conversation())
        #expect(await waitUntil { reader.messages.count == 3 })
        #expect(reader.heights["m2"] == 100)
        #expect(reader.historyShownIDs.isEmpty)
    }
}
