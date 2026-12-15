import Foundation
import Testing
@testable import LetterboxCore

struct GmailClientTests {
    @Test func buildsListAndMetadataRequests() async throws {
        let server = FakeGmailServer()
        let client = fakeAccount(server)
        _ = try await client.threads(labelIDs: ["INBOX"], query: "in:inbox OR is:starred", pageToken: "50", maxResults: 25)
        let list = try #require(server.requests.last?.url)
        #expect(list.absoluteString.hasPrefix("https://gmail.googleapis.com/gmail/v1/users/me/threads?"))
        let items = URLComponents(url: list, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(items.contains(URLQueryItem(name: "labelIds", value: "INBOX")))
        #expect(items.contains(URLQueryItem(name: "q", value: "in:inbox OR is:starred")))
        #expect(items.contains(URLQueryItem(name: "pageToken", value: "50")))
        #expect(items.contains(URLQueryItem(name: "maxResults", value: "25")))
        #expect(server.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer access-me@example.com")

        _ = try? await client.message(id: "m1", format: .metadata)
        let metadata = URLComponents(url: server.requests.last!.url!, resolvingAgainstBaseURL: false)!
        #expect(metadata.path == "/gmail/v1/users/me/messages/m1")
        #expect(metadata.queryItems!.contains(URLQueryItem(name: "format", value: "metadata")))
        #expect(metadata.queryItems!.filter { $0.name == "metadataHeaders" }.compactMap(\.value) == GmailClient.metadataHeaders)

        _ = try? await client.history(startHistoryID: "99")
        #expect(server.requests.last!.url!.query!.contains("startHistoryId=99"))
    }

    @Test func decodesRecordedMessageAndHistoryJSON() throws {
        let message = try JSONDecoder().decode(GmailMessage.self, from: Data(Fixtures.metadataMessage.utf8))
        #expect(message.id == "18c5a7e2b1f0d3a4")
        #expect(message.labelIds == ["UNREAD", "IMPORTANT", "CATEGORY_PERSONAL", "INBOX"])
        #expect(message.date == Date(timeIntervalSince1970: 1_765_701_234.567))
        let cached = CachedMessage(accountID: "personal", message: message)
        #expect(cached.fromName == "Priya Shah")
        #expect(cached.fromAddress == "priya@example.com")
        #expect(cached.to.map(\.address) == ["james@home.example", "tom@example.com"])
        #expect(cached.subject == "Christmas lunch plans")
        #expect(cached.snippet == "Are you bringing the pavlova? It's \"tradition\" & all")
        #expect(cached.isUnread)

        let history = try JSONDecoder().decode(HistoryList.self, from: Data(Fixtures.history.utf8))
        #expect(history.historyId == "1205")
        #expect(history.history?.count == 3)
        #expect(history.history?[0].messagesAdded?.first?.message.threadId == "t9")
        #expect(history.history?[1].labelsRemoved?.first?.labelIds == ["UNREAD"])
        #expect(history.history?[2].messagesDeleted?.first?.message.id == "m3")
    }

    @Test func retriesRateLimitsWithBackoffAndRetryAfter() async throws {
        let server = FakeGmailServer()
        server.addAccount("me@example.com")
        server.issueRefreshToken(for: "me@example.com")
        let sleeps = RecordedSleeps()
        let client = GmailClient(transport: server, tokens: StaticToken(token: "access-me@example.com"), retry: RetryPolicy(baseDelay: 1, sleep: { sleeps.record($0) }))
        server.failNext(status: 429, reason: "rateLimitExceeded", retryAfter: "7")
        server.failNext(status: 403, reason: "userRateLimitExceeded")
        server.failNext(status: 403, reason: "rateLimitExceeded")
        let profile = try await client.profile()
        #expect(profile.emailAddress == "me@example.com")
        #expect(server.requestCount(pathContains: "/profile") == 4)
        #expect(sleeps.delays.count == 3)
        #expect(abs(sleeps.delays[0] - 7) < 0.05)
        #expect(abs(sleeps.delays[1] - 2) < 0.05)
        #expect(abs(sleeps.delays[2] - 4) < 0.05)
    }

    @Test func givesUpAfterMaxRetriesAndDoesNotRetryOtherErrors() async throws {
        let server = FakeGmailServer()
        server.addAccount("me@example.com")
        server.issueRefreshToken(for: "me@example.com")
        let client = GmailClient(transport: server, tokens: StaticToken(token: "access-me@example.com"), retry: RetryPolicy(maxRetries: 2, sleep: { _ in }))
        server.failNext(3, status: 429)
        await #expect(throws: GmailError.rateLimited) { try await client.labels() }
        #expect(server.requestCount(pathContains: "/labels") == 3)

        server.resetRequests()
        server.failNext(status: 403, reason: "insufficientPermissions")
        await #expect(throws: GmailError.http(status: 403, message: "Injected failure")) { try await client.labels() }
        #expect(server.requestCount(pathContains: "/labels") == 1)
    }

    @Test func refreshesTokenOnceOn401() async throws {
        let server = FakeGmailServer()
        server.addAccount("me@example.com")
        let refresh = server.issueRefreshToken(for: "me@example.com")
        let provider = AccessTokenProvider(
            accountID: "personal",
            oauth: OAuthClient(configuration: OAuthConfiguration(clientID: testClientID)!, transport: server),
            store: MemoryTokenStore(["personal": refresh])
        )
        let client = GmailClient(transport: server, tokens: provider, retry: RetryPolicy(sleep: { _ in }))
        server.failNext(pathContains: "/labels", status: 401)
        _ = try await client.labels()
        #expect(server.requestCount(pathContains: "/token") == 2)
        #expect(server.requestCount(pathContains: "/labels") == 2)

        server.failNext(2, pathContains: "/labels", status: 401)
        await #expect(throws: AuthError.signInRequired) { try await client.labels() }
    }

    @Test func notFoundMapsToGmailError() async {
        let client = fakeAccount(FakeGmailServer())
        await #expect(throws: GmailError.notFound) { try await client.message(id: "missing", format: .full) }
    }
}

struct MessagePartsTests {
    @Test func parsesAddressLists() {
        let list = EmailAddress.parseList(#""Shah, Priya" <priya@example.com>, tom@example.com; Jan <jan@example.com>,"#)
        #expect(list == [
            EmailAddress(name: "Shah, Priya", address: "priya@example.com"),
            EmailAddress(name: nil, address: "tom@example.com"),
            EmailAddress(name: "Jan", address: "jan@example.com"),
        ])
        #expect(EmailAddress.parseList(nil).isEmpty)
        #expect(list[1].displayName == "tom@example.com")
    }

    @Test func walksFullPayloadForBodiesAndAttachments() throws {
        let message = try JSONDecoder().decode(GmailMessage.self, from: Data(Fixtures.fullMessage.utf8))
        let content = MessageContent(payload: message.payload)
        #expect(content.text == "Hi James,\nSee attached.")
        #expect(content.html == "<p>Hi James,</p><p>See <img src=\"cid:logo@x\"> attached.</p>")
        #expect(content.attachments.count == 2)
        #expect(content.attachments[0] == AttachmentInfo(partID: "1", filename: "logo.png", mimeType: "image/png", size: 120, attachmentID: "ANGjdJ_logo", contentID: "logo@x", isInline: true))
        #expect(content.attachments[1].filename == "minutes.pdf")
        #expect(content.attachments[1].isInline == false)
    }

    @Test func decodesDeclaredCharsets() {
        let latin1 = Data([0x63, 0x61, 0x66, 0xE9])
        #expect(MessageContent.decode(latin1, charset: "ISO-8859-1") == "café")
        #expect(MessageContent.charset(#"text/plain; format=flowed; charset="windows-1252""#) == "windows-1252")
        #expect(MessageContent.decode(Data("ok ✓".utf8), charset: nil) == "ok ✓")
    }
}
