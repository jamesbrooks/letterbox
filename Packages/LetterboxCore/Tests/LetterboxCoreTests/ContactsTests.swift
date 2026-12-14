import Foundation
import Testing
@testable import LetterboxCore

struct ContactsTests {
    let email = "me@office.example"
    let people = FakePeopleServer()
    let cache: MailCache
    let client: PeopleClient

    init() throws {
        cache = try MailCache.inMemory()
        client = PeopleClient(transport: people, tokens: StaticToken(token: "access-\(email)"), sleep: { _ in })
    }

    func sync() -> ContactSync {
        ContactSync(cache: cache, pause: {})
    }

    func stored(_ source: ContactSource) throws -> [String] {
        try cache.contacts().filter { $0.source == source }.map(\.address).sorted()
    }

    @Test func firstSyncStoresEveryContactAndKeepsTheToken() async throws {
        people.pageSize = 2
        people.put(Person(resourceName: "people/1", name: "Priya Shah", emails: ["Priya@Example.com", "priya@work.example"]), source: .saved, for: email)
        people.put(Person(resourceName: "people/2", name: "Tom Reid", emails: ["tom@example.com"]), source: .saved, for: email)
        people.put(Person(resourceName: "people/3", name: nil, emails: ["ana@example.com"]), source: .saved, for: email)
        people.put(Person(resourceName: "otherContacts/9", name: "Shop", emails: ["orders@shop.example"]), source: .other, for: email)
        try await sync().refresh(accountID: "work", client: client, includeDirectory: false)
        #expect(try stored(.saved) == ["ana@example.com", "priya@example.com", "priya@work.example", "tom@example.com"])
        #expect(try stored(.other) == ["orders@shop.example"])
        #expect(try cache.contactSyncToken(accountID: "work", source: .saved) != nil)
        #expect(people.requests.filter { $0.url?.query?.contains("pageToken") == true }.count == 1)
    }

    @Test func incrementalSyncAppliesChangesAndDeletions() async throws {
        people.put(Person(resourceName: "people/1", name: "Priya Shah", emails: ["priya@example.com"]), source: .saved, for: email)
        people.put(Person(resourceName: "people/2", name: "Tom Reid", emails: ["tom@example.com"]), source: .saved, for: email)
        try await sync().refresh(accountID: "work", client: client, includeDirectory: false)
        people.put(Person(resourceName: "people/2", name: nil, emails: [], deleted: true), source: .saved, for: email)
        people.put(Person(resourceName: "people/1", name: "Priya S", emails: ["priya@new.example"]), source: .saved, for: email)
        people.put(Person(resourceName: "people/4", name: "Ana", emails: ["ana@example.com"]), source: .saved, for: email)
        try await sync().refresh(accountID: "work", client: client, includeDirectory: false)
        #expect(try stored(.saved) == ["ana@example.com", "priya@new.example"])
        let last = try #require(people.requests.last { $0.url?.path == "/v1/people/me/connections" })
        #expect(last.url?.query?.contains("syncToken=") == true)
    }

    @Test func expiredSyncTokenFallsBackToAFullSync() async throws {
        people.put(Person(resourceName: "people/1", name: "Priya", emails: ["priya@example.com"]), source: .saved, for: email)
        try await sync().refresh(accountID: "work", client: client, includeDirectory: false)
        people.put(Person(resourceName: "people/5", name: "Lee", emails: ["lee@example.com"]), source: .saved, for: email)
        people.expireSyncTokens()
        try await sync().refresh(accountID: "work", client: client, includeDirectory: false)
        #expect(try stored(.saved) == ["lee@example.com", "priya@example.com"])
    }

    @Test func directoryFailureIsIgnoredQuietly() async throws {
        people.put(Person(resourceName: "people/1", name: "Priya", emails: ["priya@example.com"]), source: .saved, for: email)
        people.put(Person(resourceName: "people/d1", name: "Dana", emails: ["dana@work.example"]), source: .directory, for: email)
        try await sync().refresh(accountID: "work", client: client, includeDirectory: true)
        #expect(try stored(.directory) == ["dana@work.example"])
        people.forbidDirectory(for: email)
        try await sync().refresh(accountID: "work", client: client, includeDirectory: true)
        #expect(try stored(.saved) == ["priya@example.com"])
    }

    @Test func correspondentsComeFromSentAndReceivedMail() throws {
        let server = FakeGmailServer()
        _ = fakeAccount(server, email: email)
        let messages = [
            GmailMessage(id: "s1", threadId: "s1", labelIds: ["SENT"], internalDate: "1765000000000", payload: GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: "me@work.example"), GmailHeader(name: "To", value: "Tom Reid <tom@example.com>"), GmailHeader(name: "Cc", value: "ana@example.com")])),
            GmailMessage(id: "s2", threadId: "s2", labelIds: ["SENT"], internalDate: "1765100000000", payload: GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "To", value: "Tom <TOM@example.com>")])),
            GmailMessage(id: "r1", threadId: "r1", labelIds: ["INBOX"], internalDate: "1765200000000", payload: GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: "Priya <priya@example.com>")])),
            GmailMessage(id: "x1", threadId: "x1", labelIds: ["SPAM"], internalDate: "1765200000000", payload: GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: "spam@bad.example")])),
        ]
        try cache.replaceThreads(messages.map { GmailThread(id: $0.threadId, historyId: "1", snippet: nil, messages: [$0]) }, for: "work")
        let (sent, received) = try cache.correspondents()
        let tom = try #require(sent.first { $0.address.address == "tom@example.com" })
        #expect(tom.count == 2)
        #expect(tom.address.name == "Tom")
        #expect(sent.map(\.address.address).sorted() == ["ana@example.com", "tom@example.com"])
        #expect(received.map(\.address.address) == ["priya@example.com"])
    }

    @Test func suggestionsMergeDedupeAndRank() {
        let now = Date.at("2026-12-14T00:00:00Z")
        let contacts = [
            StoredContact(accountID: "work", source: .other, resourceName: "o1", name: "P. Shah", address: "priya@example.com"),
            StoredContact(accountID: "personal", source: .saved, resourceName: "p1", name: "Priya Shah", address: "priya@example.com"),
            StoredContact(accountID: "work", source: .directory, resourceName: "d1", name: "Paul Directory", address: "paul@work.example"),
            StoredContact(accountID: "work", source: .saved, resourceName: "p2", name: "Pat Old", address: "pat@example.com"),
            StoredContact(accountID: "work", source: .saved, resourceName: "p3", name: "Me", address: "me@work.example"),
        ]
        let sentTo = [
            Correspondent(address: EmailAddress(name: "Penny", address: "penny@example.com"), count: 3, latest: now.addingTimeInterval(-86400)),
            Correspondent(address: EmailAddress(name: nil, address: "priya@example.com"), count: 1, latest: now.addingTimeInterval(-200 * 86400)),
        ]
        let received = [
            Correspondent(address: EmailAddress(name: "Pia Recent", address: "pia@example.com"), count: 1, latest: now.addingTimeInterval(-3600)),
            Correspondent(address: EmailAddress(name: "Pete Ancient", address: "pete@example.com"), count: 9, latest: now.addingTimeInterval(-400 * 86400)),
        ]
        let index = ContactIndex.build(contacts: contacts, sentTo: sentTo, received: received, isMine: { $0 == "me@work.example" }, now: now)
        let suggestions = index.suggestions(for: "p")
        #expect(suggestions.map(\.address) == ["penny@example.com", "priya@example.com", "pia@example.com", "pat@example.com", "paul@work.example", "pete@example.com"])
        #expect(suggestions.filter { $0.address == "priya@example.com" }.count == 1)
        #expect(suggestions.first { $0.address == "priya@example.com" }?.name == "Priya Shah")
        #expect(index.suggestions(for: "shah").map(\.address) == ["priya@example.com"])
        #expect(index.suggestions(for: "work.ex").map(\.address) == ["paul@work.example"])
        #expect(index.suggestions(for: "me").isEmpty)
        #expect(index.suggestions(for: "p", excluding: ["penny@example.com"]).first?.address == "priya@example.com")
        #expect(index.suggestions(for: "").isEmpty)
    }
}
