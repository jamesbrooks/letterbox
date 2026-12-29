import Foundation
import Testing
@testable import LetterboxCore

@MainActor
struct ComposeTests {
    let personalGmail = testPersonal.gmail
    let workGmail = testWork.gmail
    let server = FakeGmailServer()
    let smtp = RecordingSMTPTransport()
    let passwords = MemorySMTPPasswordStore()
    let services: MailServices
    var config = AppConfig()

    init() throws {
        let tokens = MemoryTokenStore()
        for (id, gmail) in [("personal", testPersonal.gmail), ("work", testWork.gmail)] {
            server.addAccount(gmail)
            try tokens.setRefreshToken(server.issueRefreshToken(for: gmail), for: id)
        }
        var alias = FakeGmailServer.Message(id: "m1", threadID: "t1", labelIDs: ["INBOX"], from: "Parcel Shop <orders@parcels.example>", to: "Undisclosed recipients:;", cc: "Tom <tom@example.com>", subject: "Your parcel", text: "On its way.\nSecond line.")
        alias.deliveredTo = [testPersonal.gmail, "parcels@home.example"]
        alias.references = "<earlier@parcels.example>"
        server.seed([
            alias,
            FakeGmailServer.Message(id: "m2", threadID: "t2", labelIDs: ["INBOX"], from: "Priya <priya@example.com>", to: "me@home.example, ana@example.com", subject: "Files", html: "<p>See <b>attached</b></p>", attachments: [FakeGmailServer.Attachment(filename: "plan.pdf", mimeType: "application/pdf", data: Data("%PDF".utf8))]),
        ], to: testPersonal.gmail)
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, smtp: smtp, passwords: passwords, isDemo: true, now: pacing.now, sleep: pacing.sleep)
        config.accounts = [testPersonal, testWork]
        config.smtp["purelymail"] = AppConfig.SMTPServer(host: "smtp.example", username: "login@mailhost.example")
        config.compose.undoSendSeconds = 0
        services.setConfig(config)
        for id in ["personal", "work"] { _ = services.service(for: id, limit: 100) }
    }

    func cached(_ id: String) async throws -> CachedMessage {
        let message = try await services.service(for: "personal", limit: 100).client.message(id: id, format: .metadata)
        return CachedMessage(accountID: "personal", message: message)
    }

    var factory: ComposeFactory { services.composeFactory(accounts: config.accounts) }

    @Test func rawSourceIsTheMessagesRFC822Text() async throws {
        let source = try await services.rawSource(of: try await cached("m1"))
        #expect(source.contains("Subject: Your parcel"))
        #expect(source.contains("Message-ID: <m1@fake.example>"))
    }

    @Test func replyToACatchAllAliasComesFromTheAliasWithThreading() async throws {
        let draft = try await factory.respond(.reply, to: try await cached("m1"))
        #expect(draft.from == EmailAddress(name: "Sam Writer", address: "parcels@home.example"))
        #expect(draft.sendVia == "purelymail")
        #expect(draft.to.map(\.address) == ["orders@parcels.example"])
        #expect(draft.cc.isEmpty)
        #expect(draft.subject == "Re: Your parcel")
        #expect(draft.threadID == "t1")
        #expect(draft.inReplyTo == "<m1@fake.example>")
        #expect(draft.references == ["<earlier@parcels.example>", "<m1@fake.example>"])
        #expect(draft.html.hasPrefix("<div><br></div><div><br></div><div>On "))
        #expect(draft.html.contains("<blockquote type=\"cite\"><div>On its way.<br>Second line.</div></blockquote>"))
    }

    @Test func replyAllAndForward() async throws {
        let all = try await factory.respond(.replyAll, to: try await cached("m2"))
        #expect(all.from.address == "me@home.example")
        #expect(all.to.map(\.address) == ["priya@example.com", "ana@example.com"])
        let forward = try await factory.respond(.forward, to: try await cached("m2"))
        #expect(forward.subject == "Fwd: Files")
        #expect(forward.to.isEmpty)
        #expect(forward.inReplyTo == nil)
        #expect(forward.attachments.map(\.filename) == ["plan.pdf"])
        #expect(forward.attachments.first?.data == Data("%PDF".utf8))
        #expect(forward.html.contains("Begin forwarded message:"))
        #expect(forward.html.contains("<p>See <b>attached</b></p>"))
    }

    @Test func newMessageStartsFromTheAccountsDefaultIdentity() throws {
        let draft = try #require(factory.new(accountID: "work"))
        #expect(draft.from.address == "me@work.example")
        #expect(draft.sendVia == "gmail")
        #expect(factory.new(accountID: nil)?.accountID == "personal")
    }

    @Test func fromMenuListsEveryIdentityAndTheAlias() async throws {
        let draft = try await factory.respond(.reply, to: try await cached("m1"))
        let choices = factory.fromChoices(including: draft)
        #expect(choices.map(\.from.address) == ["me@home.example", "parcels@home.example", "me@work.example"])
    }

    @Test func changingFromToAnotherAccountDropsTheThread() async throws {
        let store = ComposeStore(draft: try await factory.respond(.reply, to: try await cached("m1")), services: services, config: config)
        let work = try #require(store.fromChoices.first { $0.accountID == "work" })
        store.setFrom(work)
        #expect(store.draft.threadID == nil)
        #expect(store.draft.accountID == "work")
        #expect(store.draft.sendVia == "gmail")
        #expect(store.selectedFrom == work)
    }

    @Test func sendWithoutASubjectAsksFirst() async throws {
        var draft = try #require(factory.new(accountID: "work"))
        draft.to = [EmailAddress(name: nil, address: "ann@friends.example")]
        draft.subject = " "
        let store = ComposeStore(draft: draft, services: services, config: config)
        #expect(await store.send() == .needsSubject)
        guard case .queued = await store.send(allowingNoSubject: true) else { Issue.record("not queued"); return }
    }

    @Test func purelymailSendAsksForThePasswordFirst() async throws {
        let store = ComposeStore(draft: try await factory.respond(.reply, to: try await cached("m1")), services: services, config: config)
        #expect(await store.send() == .needsPassword(server: "purelymail", username: "login@mailhost.example"))
        try store.setPassword("secret", server: "purelymail")
        guard case .queued = await store.send() else { Issue.record("not queued"); return }
        await services.outbox.drain()
        #expect(smtp.transactions.first?.mailFrom == "parcels@home.example")
        #expect(server.uploaded("messages").first?.labelIDs == ["SENT"])
    }

    @Test func sendNeedsAValidRecipient() async throws {
        let store = ComposeStore(draft: try #require(factory.new(accountID: "work")), services: services, config: config)
        #expect(await store.send() == .invalid(ComposeError.noRecipients.localizedDescription))
        store.draft.to = [EmailAddress(name: nil, address: "not an address")]
        guard case .invalid = await store.send() else { Issue.record("accepted a bad address"); return }
    }

    @Test func autosaveCreatesThenUpdatesOneDraftAndSendingDeletesIt() async throws {
        let store = ComposeStore(draft: try #require(factory.new(accountID: "work")), services: services, config: config, autosaveDelay: .milliseconds(10))
        store.draft.to = [EmailAddress(name: "Ana", address: "ana@example.com")]
        store.draft.subject = "Plans"
        await store.saveDraft()
        #expect(server.drafts(in: workGmail).isEmpty)
        store.edited()
        #expect(await waitUntil { store.draft.gmailDraftID != nil })
        #expect(server.drafts(in: workGmail).count == 1)
        let first = store.draft.gmailDraftID
        store.draft.subject = "Plans for Friday"
        store.edited()
        await store.saveDraft()
        #expect(store.draft.gmailDraftID == first)
        #expect(server.drafts(in: workGmail).count == 1)
        #expect(server.uploaded("drafts").count == 2)
        await store.saveDraft()
        #expect(server.uploaded("drafts").count == 2)
        guard case .queued = await store.send() else { Issue.record("not queued"); return }
        await services.outbox.drain()
        #expect(server.drafts(in: workGmail).isEmpty)
        #expect(server.uploaded("messages/send").count == 1)
    }

    @Test func discardDeletesTheDraft() async throws {
        let store = ComposeStore(draft: try #require(factory.new(accountID: "work")), services: services, config: config)
        store.draft.subject = "Never mind"
        store.edited()
        await store.saveDraft()
        #expect(server.drafts(in: workGmail).count == 1)
        await store.discard()
        #expect(server.drafts(in: workGmail).isEmpty)
    }

    @Test func savedDraftReopensWithTheSameFields() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        var draft = try await factory.respond(.reply, to: try await cached("m1"))
        draft.bcc = [EmailAddress(name: "Hidden", address: "hidden@example.com")]
        draft.html = "<div>Hello <img src=\"data:image/png;base64,\(png.base64EncodedString())\"></div>" + draft.html
        draft.attachments = [OutgoingAttachment(filename: "notes.txt", mimeType: "text/plain", data: Data("notes".utf8))]
        let saved = try await services.drafts.save(draft, savedIn: nil)
        let savedID = try #require(saved.gmailDraftID)
        let messageID = try #require(server.drafts(in: personalGmail)[savedID])
        var stored = try await cached(messageID)
        stored.threadID = "t1"
        let reopened = try await factory.reopen(stored)
        #expect(reopened.kind == .draft)
        #expect(reopened.gmailDraftID == saved.gmailDraftID)
        #expect(reopened.messageID == saved.messageID)
        #expect(reopened.from == saved.from)
        #expect(reopened.sendVia == "purelymail")
        #expect(reopened.to == saved.to)
        #expect(reopened.bcc.map(\.address) == ["hidden@example.com"])
        #expect(reopened.subject == "Re: Your parcel")
        #expect(reopened.inReplyTo == saved.inReplyTo)
        #expect(reopened.references == saved.references)
        #expect(reopened.attachments.map(\.filename) == ["notes.txt"])
        #expect(reopened.html.contains("data:image/png;base64,\(png.base64EncodedString())"))
        #expect(reopened.html.contains("Second line."))
    }
}
