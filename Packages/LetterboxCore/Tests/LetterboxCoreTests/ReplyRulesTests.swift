import Foundation
import Testing
@testable import LetterboxCore

let testPersonal = AppConfig.Account(id: "personal", name: "Personal", gmail: "me.personal@gmail.example", identities: [
    AppConfig.Identity(address: "me@home.example", name: "Sam Writer", isDefault: true, catchAllDomain: "home.example", sendVia: "purelymail", saveToSent: true),
])
let testWork = AppConfig.Account(id: "work", name: "Work", gmail: "me@office.example", identities: [
    AppConfig.Identity(address: "me@work.example", name: "Sam Writer", isDefault: true, sendVia: "gmail"),
])

struct ReplyRulesTests {
    let accounts = [testPersonal, testWork]

    func original(account: String = "personal", from: String = "Priya <priya@example.com>", replyTo: String? = nil, to: String, cc: String = "", deliveredTo: [String] = [], subject: String = "Lunch") -> OriginalMessage {
        OriginalMessage(
            accountID: account, messageID: "m1", threadID: "t1",
            from: EmailAddress.parse(from), replyTo: EmailAddress.parseList(replyTo), to: EmailAddress.parseList(to), cc: EmailAddress.parseList(cc),
            deliveredTo: deliveredTo, subject: subject, date: .at("2026-12-10T01:00:00Z"), rfcMessageID: "<orig@example.com>", references: ["<first@example.com>"]
        )
    }

    @Test func fromIsTheFirstOfMyAddressesInToThenCcThenDeliveredTo() throws {
        let inTo = try #require(ReplyRules.sender(for: original(to: "Tom <tom@example.com>, me@home.example", cc: "shop@home.example"), accounts: accounts))
        #expect(inTo.from.address == "me@home.example")
        let inCc = try #require(ReplyRules.sender(for: original(to: "tom@example.com", cc: "news@home.example"), accounts: accounts))
        #expect(inCc.from.address == "news@home.example")
        let delivered = try #require(ReplyRules.sender(for: original(to: "list@lists.example.org", deliveredTo: ["me.personal@gmail.example", "shop@home.example"]), accounts: accounts))
        #expect(delivered.from.address == "shop@home.example")
    }

    @Test func catchAllAliasRepliesFromThatAliasThroughTheIdentitysRoute() throws {
        let choice = try #require(ReplyRules.sender(for: original(to: "Shop@Home.example"), accounts: accounts))
        #expect(choice.from == EmailAddress(name: "Sam Writer", address: "shop@home.example"))
        #expect(choice.accountID == "personal")
        #expect(choice.route == .smtp("purelymail"))
        #expect(choice.identity.address == "me@home.example")
    }

    @Test func noMatchFallsBackToTheAccountsDefaultIdentity() throws {
        let personal = try #require(ReplyRules.sender(for: original(to: "me.personal@gmail.example"), accounts: accounts))
        #expect(personal.from.address == "me@home.example")
        let work = try #require(ReplyRules.sender(for: original(account: "work", to: "team@work.example"), accounts: accounts))
        #expect(work.from == EmailAddress(name: "Sam Writer", address: "me@work.example"))
        #expect(work.route == .gmail)
    }

    @Test func theReceivingAccountDecidesEvenIfAnotherAccountsAddressIsPresent() throws {
        let choice = try #require(ReplyRules.sender(for: original(account: "work", to: "me@home.example, me@work.example"), accounts: accounts))
        #expect(choice.accountID == "work")
        #expect(choice.from.address == "me@work.example")
    }

    @Test func replyGoesToReplyToThenFrom() {
        #expect(ReplyRules.recipients(.reply, original: original(to: "me@home.example"), accounts: accounts).to.map(\.address) == ["priya@example.com"])
        let withReplyTo = ReplyRules.recipients(.reply, original: original(replyTo: "list@example.org", to: "me@home.example"), accounts: accounts)
        #expect(withReplyTo.to.map(\.address) == ["list@example.org"])
        #expect(withReplyTo.cc.isEmpty)
    }

    @Test func replyAllLeavesOutEveryOneOfMyAddresses() {
        let message = original(to: "me@home.example, Tom <tom@example.com>, priya@example.com", cc: "shop@home.example, me@work.example, me.personal@gmail.example, Ana <ana@example.com>")
        let (to, cc) = ReplyRules.recipients(.replyAll, original: message, accounts: accounts)
        #expect(to.map(\.address) == ["priya@example.com", "tom@example.com"])
        #expect(cc.map(\.address) == ["ana@example.com"])
    }

    @Test func replyingToMyOwnMessageGoesToItsRecipients() {
        let mine = original(from: "Sam Writer <me@home.example>", to: "tom@example.com", cc: "ana@example.com")
        #expect(ReplyRules.recipients(.reply, original: mine, accounts: accounts).to.map(\.address) == ["tom@example.com"])
        let all = ReplyRules.recipients(.replyAll, original: mine, accounts: accounts)
        #expect(all.to.map(\.address) == ["tom@example.com"])
        #expect(all.cc.map(\.address) == ["ana@example.com"])
    }

    @Test func subjectsGetOnePrefix() {
        #expect(ReplyRules.subject(.reply, original: "Lunch") == "Re: Lunch")
        #expect(ReplyRules.subject(.replyAll, original: "RE: Lunch") == "RE: Lunch")
        #expect(ReplyRules.subject(.reply, original: "Aw: Mittag") == "Aw: Mittag")
        #expect(ReplyRules.subject(.forward, original: "Lunch") == "Fwd: Lunch")
        #expect(ReplyRules.subject(.forward, original: "Fw: Lunch") == "Fw: Lunch")
        #expect(ReplyRules.subject(.forward, original: "Re: Lunch") == "Fwd: Re: Lunch")
        #expect(ReplyRules.subject(.reply, original: "") == "Re: ")
    }

    @Test func referencesChainTheOriginal() {
        #expect(ReplyRules.references(for: original(to: "x@example.com")) == ["<first@example.com>", "<orig@example.com>"])
    }

    @Test func originalReadsGmailHeadersIncludingEveryDeliveredTo() {
        let message = GmailMessage(id: "m1", threadId: "t1", payload: GmailPart(mimeType: "text/plain", headers: [
            GmailHeader(name: "From", value: "Priya <priya@example.com>"),
            GmailHeader(name: "To", value: "list@example.org"),
            GmailHeader(name: "Delivered-To", value: "me.personal@gmail.example"),
            GmailHeader(name: "Delivered-To", value: "shop@home.example"),
            GmailHeader(name: "Subject", value: "=?UTF-8?B?Q2Fmw6k=?= plans"),
            GmailHeader(name: "Message-ID", value: "<abc@example.com>"),
            GmailHeader(name: "References", value: "<a@x> <b@y>"),
        ]))
        let original = OriginalMessage(accountID: "personal", message: message)
        #expect(original.deliveredTo == ["me.personal@gmail.example", "shop@home.example"])
        #expect(original.subject == "Café plans")
        #expect(original.references == ["<a@x>", "<b@y>"])
        #expect(ReplyRules.sender(for: original, accounts: accounts)?.from.address == "shop@home.example")
    }
}
