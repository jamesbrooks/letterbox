import Foundation
import Testing
@testable import LetterboxCore

@MainActor
final class FakeAuthenticator: WebAuthenticator {
    var email: String
    var requested: URL?

    init(email: String) {
        self.email = email
    }

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        requested = url
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
        return URL(string: "\(callbackScheme):/oauth2redirect?state=\(state)&code=code-\(email)")!
    }
}

@MainActor
struct StoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com")
        server.seed([
            FakeGmailServer.Message(id: "m1", labelIDs: ["INBOX", "UNREAD"], subject: "Hello", text: "Body one"),
            FakeGmailServer.Message(id: "m2", labelIDs: ["SENT"], subject: "Sent one"),
        ], to: "me@example.com")
    }

    var config: AppConfig {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        return config
    }


    @Test func signInStoresTheTokenAndSyncsTheAccount() async throws {
        let store = MailStore(services: services)
        store.apply(config)
        #expect(store.accounts.first?.status == .signedOut)

        let authenticator = FakeAuthenticator(email: "me@example.com")
        await store.signIn("personal", using: authenticator)
        #expect(try tokens.refreshToken(for: "personal") != nil)
        #expect(authenticator.requested?.absoluteString.contains("pubsub") == true)
        #expect(await waitUntil { store.listCount == 1 && store.accounts.first?.status == .ready })
        #expect(store.sections.first?.group == .today)
        #expect(store.unreadCount(.inbox) == 1)

        store.selection = .unified(.sent)
        #expect(await waitUntil { store.listCount == 1 })
        #expect(store.sections.first?.rows.first?.conversation.sender == "To: me@example.com")
    }

    @Test func signingInWithTheWrongGoogleAccountIsRejected() async throws {
        server.addAccount("other@example.com")
        let store = MailStore(services: services)
        store.apply(config)
        await store.signIn("personal", using: FakeAuthenticator(email: "other@example.com"))
        #expect(try tokens.refreshToken(for: "personal") == nil)
        guard case .failed(let message) = store.accounts.first?.status else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("other@example.com"))
    }

    @Test func revokedSignInAsksForSignInAgainWithoutTouchingOtherAccounts() async throws {
        server.addAccount("work@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
        server.revokeRefreshTokens(for: "me@example.com")
        var config = config
        config.accounts.append(AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com"))
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.status == .needsSignIn && store.accounts.last?.status == .ready })
    }

    @Test func bodiesLoadOnceWithInlineImagesThenComeFromTheCache() async throws {
        server.add(FakeGmailServer.Message(id: "m3", subject: "Logo", html: #"<p>Hi <img src="cid:logo@x"></p>"#, text: nil, attachments: [
            FakeGmailServer.Attachment(filename: "logo.png", mimeType: "image/png", data: Data([1, 2, 3]), contentID: "logo@x"),
            FakeGmailServer.Attachment(filename: "a.pdf", mimeType: "application/pdf", data: Data([4])),
        ]), to: "me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        let service = services.service(for: "personal", limit: 100)
        try await service.engine.sync()
        let message = try #require(try services.cache.message("m3", accountID: "personal"))

        let loaded = try await services.bodyLoader.load(message, palette: .light)
        #expect(loaded.rendered.html.contains("data:image/png;base64,AQID"))
        #expect(loaded.attachments.map(\.filename) == ["a.pdf"])
        server.resetRequests()
        _ = try await services.bodyLoader.load(message, palette: .light)
        #expect(server.requests.isEmpty)

        let file = try await services.bodyLoader.download(loaded.attachments[0], of: message)
        #expect(try Data(contentsOf: file) == Data([4]))

        #expect(loaded.rendered.html.contains(#"data-letterbox-cid="logo@x""#))
        server.resetRequests()
        let image = try await services.bodyLoader.imageFile(source: "data:image/png;base64,AQID", contentID: "logo@x", of: message)
        #expect(image.lastPathComponent == "logo.png")
        #expect(try Data(contentsOf: image) == Data([1, 2, 3]))
        #expect(server.requests.isEmpty)
        let unnamed = try await services.bodyLoader.imageFile(source: "data:image/png;base64,AQID", contentID: nil, of: message)
        #expect(unnamed.lastPathComponent == "Image.png")

        let downloads = FileManager.default.temporaryDirectory.appending(path: "LetterboxDownloads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        #expect(try BodyLoader.copy(image, into: downloads).lastPathComponent == "logo.png")
        #expect(try BodyLoader.copy(image, into: downloads).lastPathComponent == "logo 2.png")
        try? FileManager.default.removeItem(at: downloads)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    @Test func aFolderMergesLabelsFromBothAccounts() async throws {
        server.addAccount("work@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_9", name: "PRs")])
        server.add(FakeGmailServer.Message(id: "w1", labelIDs: ["Label_9", "UNREAD"], subject: "Review #2", date: .now), to: "work@example.com")
        server.add(FakeGmailServer.Message(id: "w2", labelIDs: ["INBOX"], subject: "Not in the folder"), to: "work@example.com")
        server.addAccount("me@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_4", name: "Pull Requests"), GmailLabel(id: "Label_5", name: "Reviews")])
        server.add(FakeGmailServer.Message(id: "p1", labelIDs: ["Label_4", "Label_5", "UNREAD"], subject: "Review #1", date: .now.addingTimeInterval(-60)), to: "me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
        var config = config
        config.accounts.append(AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com"))
        let folder = AppConfig.Folder(name: "Pull Requests", labels: [
            AppConfig.LabelReference(accountID: "personal", name: "pull requests"),
            AppConfig.LabelReference(accountID: "personal", name: "Reviews"),
            AppConfig.LabelReference(accountID: "work", name: "PRs"),
            AppConfig.LabelReference(accountID: "work", name: "Missing"),
        ])
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.allSatisfy { $0.labels.contains { $0.type == "user" } } })

        let selection = try #require(folder.selection(in: store.accounts))
        guard case .folder(let name, let labels) = selection else { Issue.record("expected a combined folder"); return }
        #expect(name == "Pull Requests")
        #expect(labels.map(\.label.id) == ["Label_4", "Label_5", "Label_9"])
        store.selection = selection
        #expect(await waitUntil { store.listCount == 2 })
        #expect(store.sections.flatMap(\.rows).map(\.conversation.subject) == ["Review #2", "Review #1"])
        #expect(store.sections.flatMap(\.rows).map(\.conversation.count) == [1, 1])
        #expect(store.mailboxTitle == "Pull Requests")
        #expect(await waitUntil { store.unreadCount(labelID: "Label_9", accountID: "work") == 1 && store.unreadCount(labelID: "Label_4", accountID: "personal") == 1 })
        #expect(await waitUntil { store.unreadCount(folder) == 3 }, "each label counts its own unread conversations, as Gmail does")
        #expect(store.unreadCount(labelID: "INBOX", accountID: "work") == nil)
        #expect(store.unreadCount(.inbox) == 0, "label counts never reach the Inbox badge")
        try services.cache.replaceLabels(FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_9", name: "PRs")], for: "work")
        let kept = try await services.cache.writer.read { try MailCache.labelCounts($0, accountIDs: ["work"]) }
        #expect(kept == ["work": ["Label_9": LabelCount(unread: 1, total: 1)]])

        let single = AppConfig.Folder(name: "Mine", labels: [AppConfig.LabelReference(accountID: "work", name: "PRs")])
        #expect(single.selection(in: store.accounts) == .label("work", GmailLabel(id: "Label_9", name: "PRs")))
        #expect(AppConfig.Folder(name: "None", labels: [AppConfig.LabelReference(accountID: "work", name: "Nope")]).selection(in: store.accounts) == nil)
    }

    @Test func aFolderPagesInDateOrderShowsGmailsTotalsAndMarksAllRead() async throws {
        server.addAccount("me@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_1", name: "Busy")])
        server.addAccount("work@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_2", name: "Quiet")])
        for index in 0 ..< 60 {
            server.add(FakeGmailServer.Message(id: "b\(index)", labelIDs: ["Label_1"] + (index < 10 ? ["UNREAD"] : []), subject: "Busy \(index)", date: .now.addingTimeInterval(-Double(index) * 3600)), to: "me@example.com")
            server.add(FakeGmailServer.Message(id: "q\(index)", labelIDs: ["Label_2"] + (index < 5 ? ["UNREAD"] : []), subject: "Quiet \(index)", date: .now.addingTimeInterval(-Double(index) * 86400 - 60)), to: "work@example.com")
        }
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
        var config = config
        config.accounts.append(AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com"))
        let store = MailStore(services: services)
        store.apply(config)
        let folder = AppConfig.Folder(name: "Both", labels: [AppConfig.LabelReference(accountID: "personal", name: "Busy"), AppConfig.LabelReference(accountID: "work", name: "Quiet")])
        #expect(await waitUntil { store.unreadCount(labelID: "Label_1", accountID: "personal") == 10 && store.unreadCount(labelID: "Label_2", accountID: "work") == 5 })

        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { store.listCount == 53 }, "Quiet's mail older than Busy's first page waits until Busy catches up")
        #expect(store.listTotal == 120)
        #expect(store.listUnread == 15)
        #expect(store.canLoadMore)
        store.loadMore()
        #expect(await waitUntil { store.listCount == 110 })
        store.loadMore()
        #expect(await waitUntil { store.listCount == 120 })
        #expect(!store.canLoadMore)
        let dates = store.sections.flatMap(\.rows).map(\.conversation.date)
        #expect(dates == dates.sorted(by: >))

        let mailbox = store.selection
        #expect(store.markAllReadPrompt(for: mailbox) == "Mark 15 conversations in Both as read?")
        await store.markAllRead(mailbox)
        #expect(store.sections.flatMap(\.rows).allSatisfy { !$0.conversation.isUnread })
        #expect(server.message("b0", in: "me@example.com")?.labelIDs.contains("UNREAD") == false)
        #expect(server.message("q4", in: "work@example.com")?.labelIDs.contains("UNREAD") == false)
        #expect(await waitUntil { store.listUnread == 0 })
        #expect(store.notice == nil)
    }

    @Test func aFavouriteFolderIsCachedShowsAtOnceAndRefreshesWithoutRefetching() async throws {
        server.addAccount("me@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_4", name: "PRs")])
        server.addAccount("work@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_9", name: "PRs")])
        server.add(FakeGmailServer.Message(id: "p1", labelIDs: ["Label_4"], subject: "Review #1", date: .now.addingTimeInterval(-60)), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "w1", labelIDs: ["Label_9", "UNREAD"], subject: "Review #2", date: .now), to: "work@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
        let folder = AppConfig.Folder(name: "Pull Requests", labels: [AppConfig.LabelReference(accountID: "personal", name: "PRs"), AppConfig.LabelReference(accountID: "work", name: "PRs")])
        var config = config
        config.accounts.append(AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com"))
        config.sidebar.favourites = [.mailbox(.inbox), .folder(folder)]
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { Set(store.snapshot.messages.map(\.messageID)).isSuperset(of: ["p1", "w1"]) })
        try services.cache.prune(accountID: "work", limit: 0, pinned: ["Label_9"])
        #expect(try services.cache.message("w1", accountID: "work") != nil, "pruning keeps a pinned label's newest threads")

        server.resetRequests()
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(store.listCount == 2, "cached rows show before any network")
        #expect(store.listProgress != nil)
        #expect(await waitUntil { !store.isLoadingList })
        #expect(store.listProgress == nil)
        #expect(store.listCount == 2)
        #expect(!server.requests.contains { $0.url?.path.contains("/threads/") == true }, "unchanged threads aren't fetched again")
    }

    @Test func aLiveLabelReportsProgressAndShowsItsRowsTogether() async throws {
        server.addAccount("me@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_1", name: "Busy")])
        for index in 0 ..< 8 {
            server.add(FakeGmailServer.Message(id: "b\(index)", labelIDs: ["Label_1"], subject: "Busy \(index)", date: .now.addingTimeInterval(-Double(index) * 60)), to: "me@example.com")
        }
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_1" } == true && store.accounts.first?.status == .ready })

        store.selection = .label("personal", GmailLabel(id: "Label_1", name: "Busy"))
        #expect(store.listProgress == 0)
        #expect(store.sections.isEmpty)
        var counts: [Int] = []
        while store.isLoadingList {
            counts.append(store.listCount)
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(counts.allSatisfy { $0 == 0 }, "no rows until the whole page is in")
        #expect(store.listCount == 8)
        #expect(store.listProgress == nil)
    }

    @Test func deleteAllBinsALabelsMailAndPutsItBackWhenGmailRefuses() async throws {
        server.addAccount("me@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_1", name: "PRs")])
        for index in 0 ..< 3 {
            server.add(FakeGmailServer.Message(id: "p\(index)", labelIDs: ["Label_1"] + (index == 0 ? ["INBOX", "UNREAD"] : []), subject: "PR \(index)", date: .now.addingTimeInterval(-Double(index) * 60)), to: "me@example.com")
        }
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        let store = MailStore(services: services)
        store.apply(config)
        let label = GmailLabel(id: "Label_1", name: "PRs")
        #expect(await waitUntil { store.unreadCount(labelID: "Label_1", accountID: "personal") == 1 })
        #expect(store.labelsToDelete(.unified(.inbox)) == nil)
        #expect(store.labelsToDelete(.folder("Mixed", [AccountLabel(accountID: "personal", label: GmailLabel(id: "INBOX", name: "INBOX", type: "system")), AccountLabel(accountID: "personal", label: label)])) == nil)

        store.selection = .label("personal", label)
        #expect(await waitUntil { store.listCount == 3 && store.listTotal == 3 })
        #expect(store.deleteAllPrompt(for: store.selection) == "Move 3 conversations in PRs to the Bin?")

        server.failNext(pathContains: "batchModify", status: 400)
        await store.deleteAll(store.selection)
        #expect(store.notice?.hasPrefix("Couldn't delete all") == true)
        #expect(store.listCount == 3)
        #expect(try services.cache.message("p0", accountID: "personal")?.has("TRASH") == false)

        await store.deleteAll(store.selection)
        #expect(store.listCount == 0)
        #expect((0 ..< 3).allSatisfy { server.message("p\($0)", in: "me@example.com")?.labelIDs.contains("TRASH") == true })
        #expect(try services.cache.message("p0", accountID: "personal")?.has("TRASH") == true)
        #expect(await waitUntil { store.unreadCount(.inbox) == 0 })
    }

    @Test func markAllReadPutsBackWhatItPredictedWhenGmailRefuses() async throws {
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.unreadCount(.inbox) == 1 && store.listCount == 1 })

        let change = try services.cache.markReadLocally(labelID: "INBOX", accountID: "personal")
        #expect(try services.cache.message("m1", accountID: "personal")?.isUnread == false)
        #expect(await waitUntil { store.unreadCount(.inbox) == 0 })
        try services.cache.undoMarkRead(change, labelID: "INBOX", accountID: "personal")
        #expect(try services.cache.message("m1", accountID: "personal")?.isUnread == true)
        #expect(await waitUntil { store.unreadCount(.inbox) == 1 })

        server.failNext(pathContains: "batchModify", status: 400)
        await store.markAllRead(.unified(.inbox))
        #expect(store.notice?.hasPrefix("Couldn't mark all as read") == true)
        #expect(await waitUntil { store.unreadCount(.inbox) == 1 && store.listUnread == 1 })
        #expect(try services.cache.message("m1", accountID: "personal")?.isUnread == true)

        let marking = Task { await store.markAllRead(.unified(.inbox)) }
        #expect(await waitUntil { store.unreadCount(.inbox) == 0 }, "the count drops before Gmail answers")
        await marking.value
        #expect(server.message("m1", in: "me@example.com")?.labelIDs.contains("UNREAD") == false)
        #expect(await waitUntil { store.unreadCount(.inbox) == 0 && store.listUnread == 0 })
    }

    @Test func remoteImagesLoadUnlessTheConfigBlocksThem() async throws {
        server.add(FakeGmailServer.Message(id: "m4", subject: "Pixel", html: #"<p>Hi <img src="https://example.com/a.png"></p>"#, text: nil), to: "me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        try await services.service(for: "personal", limit: 100).engine.sync()
        let message = try #require(try services.cache.message("m4", accountID: "personal"))

        #expect(try await services.bodyLoader.load(message, palette: .light).remoteAllowed)
        services.setLoadsRemoteImages(false)
        let blocked = try await services.bodyLoader.load(message, palette: .light)
        #expect(!blocked.remoteAllowed)
        #expect(blocked.rendered.blockedRemoteContent)
    }

    @Test func readerShowsEveryMessageOfTheThread() async throws {
        server.add(FakeGmailServer.Message(id: "r1", threadID: "rt", labelIDs: ["INBOX"], subject: "Thread", date: .now.addingTimeInterval(-60)), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "r2", threadID: "rt", labelIDs: ["INBOX"], subject: "Re: Thread", date: .now), to: "me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
        try await services.service(for: "personal", limit: 100).engine.sync()
        let conversation = try #require(Conversation.build(from: try services.cache.messages(), labelID: "INBOX").first { $0.threadID == "rt" })
        let reader = ReaderStore(loader: services.bodyLoader)
        reader.show(conversation)
        #expect(await waitUntil { reader.messages.count == 2 })
        #expect(reader.messages.map(\.messageID) == ["r1", "r2"])
        #expect(reader.focused?.messageID == "r2")
        reader.requestBody(reader.messages[0])
        #expect(await waitUntil { reader.bodies["r1"]?.loaded != nil })
    }
}
