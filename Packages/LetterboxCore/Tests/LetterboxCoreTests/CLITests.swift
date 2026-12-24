import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct CLITests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "cli-\(UUID().uuidString)", directoryHint: .isDirectory)
    var url: URL { folder.appending(path: "cache.sqlite") }

    static func gmail(_ id: String, thread: String, subject: String) -> GmailMessage {
        let headers = [GmailHeader(name: "From", value: "Sam Lee <sam@example.net>"), GmailHeader(name: "To", value: "me@example.com"), GmailHeader(name: "Subject", value: subject)]
        return GmailMessage(id: id, threadId: thread, labelIds: ["INBOX"], snippet: "", internalDate: "1765701234567", payload: GmailPart(mimeType: "text/plain", headers: headers))
    }

    func filled() throws -> MailCache {
        let cache = try MailCache.onDisk(at: url)
        try cache.replaceThread(GmailThread(id: "t1", historyId: "1", messages: [Self.gmail("m1", thread: "t1", subject: "Kitchen tiles")]), for: "personal")
        return cache
    }

    @Test func searchesWhileTheAppHasItOpen() throws {
        let writer = try filled()
        let reader = try MailCache.readOnly(at: url)
        let found = try reader.search(SearchQuery("kitchen"), scope: nil, accountIDs: ["personal"])
        #expect(found.map(\.message.messageID) == ["m1"])
        _ = writer
    }

    @Test func opensWithTheAppClosed() throws {
        try filled().writer.close()
        let reader = try MailCache.readOnly(at: url)
        #expect(try reader.messages().count == 1)
    }

    @Test func refusesToWrite() throws {
        _ = try filled()
        let reader = try MailCache.readOnly(at: url)
        #expect(throws: (any Error).self) { try reader.setHistoryID("9", for: "personal") }
    }

    @Test func aNewerCacheIsLeftAlone() throws {
        let writer = try filled()
        try writer.writer.write { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('v999')") }
        #expect(throws: CacheAccessError.differentVersion) { try MailCache.readOnly(at: url) }
        let count = try writer.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message") }
        #expect(count == 1)
    }

    @Test func aMissingCacheIsNotCreated() throws {
        #expect(throws: CacheAccessError.missing) { try MailCache.readOnly(at: url) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}

struct CLITestsReader {
    let server = FakeGmailServer()
    let cache: MailCache
    let folder = FileManager.default.temporaryDirectory.appending(path: "cli-\(UUID().uuidString)", directoryHint: .isDirectory)
    let reader: MailReader

    static let accounts = [
        AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com"),
        AppConfig.Account(id: "work", name: "Work", gmail: "me@work.example"),
    ]
    static let bytes = Data([0xFF, 0xFE, 0x00, 0x80, 0xC3, 0x28] + Array(0 ... 255))

    init() throws {
        cache = try MailCache.inMemory()
        let personal = fakeAccount(server, email: "me@example.com")
        let work = virtualClient(server, email: "me@work.example", clock: VirtualClock(), maxRetries: 0)
        server.addAccount("me@work.example")
        server.issueRefreshToken(for: "me@work.example")
        reader = MailReader(cache: cache, accounts: Self.accounts) { ["personal": personal, "work": work][$0] }
    }

    func seedCache() throws {
        try cache.replaceThread(GmailThread(id: "t1", historyId: "1", messages: [CLITests.gmail("m1", thread: "t1", subject: "Kitchen tiles")]), for: "personal")
        try cache.replaceThread(GmailThread(id: "t2", historyId: "1", messages: [CLITests.gmail("m2", thread: "t2", subject: "Kitchen budget")]), for: "work")
    }

    func addFiles(_ attachments: [FakeGmailServer.Attachment], id: String = "files") {
        server.add(FakeGmailServer.Message(id: id, subject: "Files", date: .at("2026-01-02T00:00:00Z"), html: "<p>See attached</p>", text: "See attached", attachments: attachments), to: "me@example.com")
    }

    func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    @Test func fetchContentReturnsTextAndAttachments() async throws {
        addFiles([.init(filename: "plan.pdf", mimeType: "application/pdf", data: Self.bytes)])
        let fetched = try await BodyLoader.fetchContent(messageID: "files", client: virtualClient(server, email: "me@example.com", clock: VirtualClock()))
        #expect(fetched.message.id == "files")
        #expect(fetched.content.text == "See attached")
        #expect(fetched.content.attachments.map(\.filename) == ["plan.pdf"])
    }

    @Test func accountsShowWhatIsCached() throws {
        try seedCache()
        let accounts = try reader.accounts()
        #expect(accounts.map(\.id) == ["personal", "work"])
        #expect(accounts[0].address == "me@example.com")
        #expect(accounts[0].cachedMessages == 1)
        #expect(abs(try #require(accounts[0].oldestCached).timeIntervalSince1970 - 1_765_701_234.567) < 0.01)
    }

    @Test func cacheSearchSaysItIsPartial() async throws {
        try seedCache()
        let output = try await reader.search("tiles", account: nil, limit: 20, remote: false)
        #expect(output.source == .cache)
        #expect(output.note?.contains("--remote") == true)
        #expect(output.results.map(\.message) == ["personal/m1"])
        #expect(output.results.first?.thread == "personal/t1")
        #expect(output.results.first?.from == "Sam Lee <sam@example.net>")
        #expect(server.requests.isEmpty)
    }

    @Test func anAccountNarrowsTheSearch() async throws {
        try seedCache()
        #expect(try await reader.search("kitchen", account: nil, limit: 20, remote: false).results.count == 2)
        #expect(try await reader.search("kitchen", account: "work", limit: 20, remote: false).results.map(\.account) == ["work"])
        let error = await #expect(throws: MailReaderError.self) { try await reader.search("kitchen", account: "home", limit: 20, remote: false) }
        #expect(error?.localizedDescription.contains("personal, work") == true)
    }

    @Test func queriesTheCacheCannotAnswerGoToGmail() async throws {
        let output = try await reader.search("larger:5M", account: nil, limit: 20, remote: false)
        #expect(output.source == .gmail)
        #expect(output.note == nil)
        #expect(server.requestCount(pathContains: "/threads") == 2)
    }

    @Test func remoteSearchFindsUncachedMailNewestFirst() async throws {
        for (id, email, date) in [("a", "me@example.com", "2020-01-01T00:00:00Z"), ("b", "me@work.example", "2021-01-01T00:00:00Z"), ("c", "me@example.com", "2022-01-01T00:00:00Z")] {
            server.add(FakeGmailServer.Message(id: id, subject: "Boiler", date: .at(date)), to: email)
        }
        let output = try await reader.search("boiler", account: nil, limit: 2, remote: true)
        #expect(output.source == .gmail)
        #expect(output.errors == nil)
        #expect(output.results.map(\.message) == ["personal/c", "work/b", "personal/a"])
        #expect(output.more == false)
        #expect(output.moreIn == nil)
    }

    @Test func remoteSearchNamesTheMessageThatMatched() async throws {
        server.add(FakeGmailServer.Message(id: "asked", threadID: "t", from: "James <me@example.com>", to: "henry@example.net", subject: "Time off", date: .at("2026-12-01T00:00:00Z"), text: "Can I take leave in January?"), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "reply", threadID: "t", from: "Henry <henry@example.net>", subject: "Re: Time off", date: .at("2026-12-02T00:00:00Z"), text: "Sure"), to: "me@example.com")
        let result = try #require(try await reader.search("from:james leave", account: "personal", limit: 20, remote: true).results.first)
        #expect(result.message == "personal/reply")
        #expect(result.thread == "personal/t")
        let matched = try #require(result.matchedMessage)
        #expect(matched.message == "personal/asked")
        #expect(matched.from == "James <me@example.com>")
        #expect(matched.date == .at("2026-12-01T00:00:00Z"))
        #expect(matched.snippet == "Can I take leave in January?")
    }

    @Test func cacheSearchNamesTheMessageThatMatched() async throws {
        try seedCache()
        let result = try #require(try await reader.search("tiles", account: nil, limit: 20, remote: false).results.first)
        #expect(result.matchedMessage?.message == "personal/m1")
    }

    @Test(arguments: [true, false])
    func oneAccountCannotCrowdOutTheOther(remote: Bool) async throws {
        for (id, email, account, date) in [("p1", "me@example.com", "personal", "2026-12-03T00:00:00Z"), ("p2", "me@example.com", "personal", "2026-12-02T00:00:00Z"), ("w1", "me@work.example", "work", "2020-01-01T00:00:00Z")] {
            server.add(FakeGmailServer.Message(id: id, subject: "Overtime", date: .at(date)), to: email)
            try cache.replaceThread(GmailThread(id: id, historyId: "0", messages: [CLITests.gmail(id, thread: id, subject: "Overtime")]), for: account)
        }
        let cut = try await reader.search("overtime", account: nil, limit: 1, remote: remote)
        #expect(cut.results.map(\.account).sorted() == ["personal", "work"])
        #expect(cut.more)
        #expect(cut.moreIn == ["personal"])
        let whole = try await reader.search("overtime", account: nil, limit: 2, remote: remote)
        #expect(whole.results.count == 3)
        #expect(!whole.more)
        #expect(whole.moreIn == nil)
    }

    @Test func snippetsCentreOnAMatchDeepInTheBody() async throws {
        let body = String(repeating: "filler words ", count: 60) + "the overtime rate is double " + String(repeating: "closing words ", count: 60)
        server.add(FakeGmailServer.Message(id: "a", subject: "Roster", text: body), to: "me@example.com")
        let matched = try #require(try await reader.search("overtime", account: "personal", limit: 20, remote: true).results.first?.matchedMessage)
        #expect(matched.snippet.contains("overtime rate is double"))
        #expect(matched.snippet.count <= MatchSnippet.length + 2)
        #expect(server.requestCount(pathContains: "/messages/a") == 1)
        _ = try await reader.search("roster", account: "personal", limit: 20, remote: true)
        #expect(server.requestCount(pathContains: "/messages/a") == 1)
    }

    @Test func cachedBodiesCentreSnippetsWithoutTheNetwork() async throws {
        try seedCache()
        try cache.storeBody(CachedBody(accountID: "personal", messageID: "m1", html: nil, text: String(repeating: "filler ", count: 80) + "grout colour", attachments: [], inlineImages: [:], lastAccess: .now), limitBytes: 1_000_000)
        let result = try #require(try await reader.search("grout", account: nil, limit: 20, remote: false).results.first)
        #expect(result.matchedMessage?.snippet.hasSuffix("grout colour") == true)
        #expect(server.requests.isEmpty)
    }

    @Test func unchangedCachedThreadsAreNotFetched() async throws {
        server.add(FakeGmailServer.Message(id: "a", subject: "Boiler"), to: "me@example.com")
        let client = virtualClient(server, email: "me@example.com", clock: VirtualClock())
        let thread = try await client.thread(id: "a", format: .metadata)
        try cache.replaceThread(thread, for: "personal")
        let before = server.requestCount(pathContains: "/threads/a")
        #expect(try await reader.search("boiler", account: "personal", limit: 20, remote: true).results.map(\.message) == ["personal/a"])
        #expect(server.requestCount(pathContains: "/threads/a") == before)

        server.add(FakeGmailServer.Message(id: "b", threadID: "a", subject: "Re: Boiler"), to: "me@example.com")
        #expect(try await reader.search("boiler", account: "personal", limit: 20, remote: true).results.first?.messagesInThread == 2)
        #expect(server.requestCount(pathContains: "/threads/a") == before + 1)
    }

    @Test func invisiblePaddingIsStripped() async throws {
        let padding = String(repeating: "\u{034F} \u{200C} \u{00AD}\u{2007}\u{FEFF}", count: 40)
        #expect(MatchSnippet.clean("Big sale\(padding)Shop now") == "Big sale Shop now")
        #expect(MatchSnippet.clean("Sale\u{200C}\u{200C}\u{200C}") == "Sale")
        #expect(MatchSnippet.clean("Hi \u{2764}\u{FE0F} \u{1F468}\u{200D}\u{1F469}") == "Hi \u{2764}\u{FE0F} \u{1F468}\u{200D}\u{1F469}")
        #expect(MatchSnippet.clean("می\u{200C}خواهم") == "می\u{200C}خواهم")
        server.add(FakeGmailServer.Message(id: "a", subject: "Sale", text: "Big sale\(padding)Shop now"), to: "me@example.com")
        let result = try #require(try await reader.search("sale", account: "personal", limit: 20, remote: true).results.first)
        #expect(result.snippet.unicodeScalars.allSatisfy { !$0.properties.isDefaultIgnorableCodePoint })
        #expect(result.matchedMessage?.snippet == result.snippet)
    }

    @Test func oneFailingAccountKeepsTheOthersResults() async throws {
        server.add(FakeGmailServer.Message(id: "a", subject: "Boiler"), to: "me@example.com")
        server.revokeRefreshTokens(for: "me@work.example")
        let output = try await reader.search("boiler", account: nil, limit: 20, remote: true)
        #expect(output.results.map(\.message) == ["personal/a"])
        #expect(output.errors.map { Array($0.keys) } == ["work"])
        await #expect(throws: (any Error).self) { try await reader.search("boiler", account: "work", limit: 20, remote: true) }
    }

    @Test func showsAnUncachedMessage() async throws {
        addFiles([.init(filename: "plan.pdf", mimeType: "application/pdf", data: Self.bytes)])
        let shown = try await reader.show("personal/files", html: false)
        #expect(shown.message == "personal/files")
        #expect(shown.text == "See attached")
        #expect(shown.html == nil)
        #expect(shown.attachments == [AttachmentOutput(part: "1", filename: "plan.pdf", mimeType: "application/pdf", size: Self.bytes.count, inline: false)])
        #expect(try await reader.show("personal/files", html: true).html == "<p>See attached</p>")
    }

    @Test func badReferencesAreClear() async throws {
        for reference in ["files", "home/files", "personal/", "personal/nope", "personal/a/b", "personal/..", "personal/a?b"] {
            await #expect(throws: MailReaderError.self, "\(reference)") { try await reader.show(reference, html: false) }
        }
    }

    @Test func threadsReadOldestFirst() async throws {
        for (id, date) in [("late", "2026-01-03T00:00:00Z"), ("early", "2026-01-01T00:00:00Z"), ("middle", "2026-01-02T00:00:00Z")] {
            server.add(FakeGmailServer.Message(id: id, threadID: "t", date: .at(date), text: id), to: "me@example.com")
        }
        #expect(try await reader.thread("personal/t").map(\.text) == ["early", "middle", "late"])
    }

    @Test func attachmentsKeepTheirBytesAndSkipInlineImages() async throws {
        addFiles([.init(filename: "logo.png", mimeType: "image/png", data: Data("logo".utf8), contentID: "logo@x"), .init(filename: "data.bin", mimeType: "application/octet-stream", data: Self.bytes)])
        let saved = try await reader.attachments("personal/files", part: nil, into: folder)
        #expect(saved.map(\.part) == ["2"])
        #expect(try Data(contentsOf: URL(filePath: saved[0].path)) == Self.bytes)
        #expect(saved[0].size == Self.bytes.count)
        #expect(try await reader.attachments("personal/files", part: "1", into: folder).map(\.filename) == ["logo.png"])
        await #expect(throws: MailReaderError.self) { try await reader.attachments("personal/files", part: "9", into: folder) }
    }

    @Test func smallFilesCanArriveInsideTheMessage() {
        let small = GmailPart(partId: "1", mimeType: "text/plain", filename: "a.txt", body: GmailBody(size: 2, data: Data("hi".utf8).base64URLEncoded))
        let payload = GmailPart(partId: "", mimeType: "multipart/mixed", parts: [GmailPart(partId: "0", mimeType: "multipart/related", parts: [small])])
        #expect(MailReader.embeddedData(part: "1", in: payload) == Data("hi".utf8))
        #expect(MailReader.embeddedData(part: "2", in: payload) == nil)
    }

    @Test func hostileNamesStayInTheFolder() async throws {
        let hostile = ["../../evil.sh", ".zshrc", "..", "a\\..\\b.txt", "bad\u{0}\n\u{202E}name.txt", String(repeating: "long", count: 100) + ".pdf"]
        addFiles(hostile.map { .init(filename: $0, mimeType: "application/x-unknown", data: Data("x".utf8)) })
        let saved = try await reader.attachments("personal/files", part: nil, into: folder)
        #expect(saved.count == hostile.count)
        #expect(try names().count == hostile.count)
        for file in saved {
            let url = URL(filePath: file.path).standardizedFileURL
            #expect(url.deletingLastPathComponent().path == folder.standardizedFileURL.path)
            #expect(!url.lastPathComponent.hasPrefix("."))
            #expect(!url.lastPathComponent.unicodeScalars.contains { $0.value < 32 || $0 == "\\" || $0 == "\u{202E}" })
        }
        #expect(saved.last?.path.hasSuffix(".pdf") == true)
    }

    @Test func aSecondDownloadIsNumbered() async throws {
        addFiles([.init(filename: "file.pdf", mimeType: "application/pdf", data: Data("new".utf8))])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: folder.appending(path: "file.pdf"))
        _ = try await reader.attachments("personal/files", part: nil, into: folder)
        #expect(try names() == ["file 2.pdf", "file.pdf"])
        #expect(try Data(contentsOf: folder.appending(path: "file.pdf")) == Data("mine".utf8))
    }

    @Test func aDanglingLinkIsNotFollowed() async throws {
        addFiles([.init(filename: "file.pdf", mimeType: "application/pdf", data: Data("new".utf8))])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outside = folder.path + "-outside"
        try FileManager.default.createSymbolicLink(atPath: folder.appending(path: "file.pdf").path, withDestinationPath: outside)
        _ = try await reader.attachments("personal/files", part: nil, into: folder)
        #expect(!FileManager.default.fileExists(atPath: outside))
        #expect(try names() == ["file 2.pdf", "file.pdf"])
    }

    @Test func nothingIsWritten() async throws {
        addFiles([.init(filename: "file.pdf", mimeType: "application/pdf", data: Data("new".utf8))])
        _ = try await reader.show("personal/files", html: true)
        _ = try await reader.thread("personal/files")
        _ = try await reader.attachments("personal/files", part: nil, into: folder)
        #expect(server.requests.allSatisfy { $0.httpMethod ?? "GET" == "GET" })
        #expect(try cache.bodyCacheSize() == 0)
        #expect(try cache.messages().isEmpty)
    }
}

struct CLITestsArguments {
    func parse(_ line: String...) throws -> CLIArguments.Command { try CLIArguments.parse(line) }

    @Test func parsesEveryCommand() throws {
        #expect(try parse("accounts") == .accounts)
        #expect(try parse("search", "blue", "tiles") == .search(query: "blue tiles", account: nil, limit: 20, remote: false))
        #expect(try parse("search", "--account", "work", "tiles", "--limit", "5", "--remote") == .search(query: "tiles", account: "work", limit: 5, remote: true))
        #expect(try parse("show", "personal/m1", "--html") == .show("personal/m1", html: true))
        #expect(try parse("thread", "personal/t1") == .thread("personal/t1"))
        #expect(try parse("attachment", "personal/m1", "--part", "2", "--out", "files") == .attachment("personal/m1", part: "2", out: "files"))
        #expect(try parse("attachment", "personal/m1") == .attachment("personal/m1", part: nil, out: "."))
        #expect(try parse("help") == .help)
        #expect(try parse("show", "--help") == .help)
    }

    @Test func limitsAreCappedAndDashesEndTheFlags() throws {
        #expect(try parse("search", "x", "--limit", "500") == .search(query: "x", account: nil, limit: 100, remote: false))
        #expect(try parse("search", "--remote", "--", "-oven", "--help") == .search(query: "-oven --help", account: nil, limit: 20, remote: true))
    }

    @Test(arguments: [
        [], ["send"], ["search"], ["search", " "], ["search", "x", "--limit"], ["search", "x", "--limit", "0"], ["search", "x", "--limit", "abc"],
        ["search", "x", "--account", "--remote"], ["search", "x", "--html"], ["search", "-oven"], ["show"], ["show", "a/b", "c/d"], ["accounts", "x"], ["thread", "a/b", "--html"],
    ])
    func refusesBadUsage(_ arguments: [String]) {
        #expect(throws: CLIUsageError.self) { try CLIArguments.parse(arguments) }
    }

    @Test func failuresReadPlainly() {
        #expect(CLIFailure.text(AuthError.signInRequired).contains("sign in"))
        #expect(CLIFailure.text(AuthError.notConfigured).contains("/Applications"))
        #expect(CLIFailure.text(CacheAccessError.differentVersion).contains("scripts/release.sh"))
        #expect(CLIFailure.text(KeychainError(status: -128)).contains("Keychain"))
        #expect(CLIFailure.text(URLError(.notConnectedToInternet)).contains("offline"))
    }
}
