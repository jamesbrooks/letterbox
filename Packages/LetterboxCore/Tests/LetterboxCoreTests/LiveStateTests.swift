import Foundation
import Testing
@testable import LetterboxCore

private let me = LensIdentity(names: ["Robin Ash"])
private let now = Date.at("2026-12-10T12:00:00Z")

private func bitbucketPR(state: String = "OPEN", author: String = "Mia Torres", closedBy: String? = nil, participants: [(String, String, Bool, String?)] = []) -> Data {
    let people = participants.map { name, role, approved, verdict in
        #"{"user": {"display_name": "\#(name)"}, "role": "\#(role)", "approved": \#(approved), "state": \#(verdict.map { "\"\($0)\"" } ?? "null")}"#
    }
    let closer = closedBy.map { #"{"display_name": "\#($0)"}"# } ?? "null"
    return Data(#"""
    {"state": "\#(state)", "draft": false, "author": {"display_name": "\#(author)"},
     "source": {"branch": {"name": "feature/keep-basket"}}, "destination": {"branch": {"name": "main"}},
     "participants": [\#(people.joined(separator: ","))], "closed_by": \#(closer), "comment_count": 3, "task_count": 0}
    """#.utf8)
}

private func statuses(_ states: [String]) -> Data {
    Data(#"{"values": [\#(states.map { #"{"state": "\#($0)", "key": "build"}"# }.joined(separator: ","))], "size": \#(states.count)}"#.utf8)
}

/// Answers Bitbucket API paths from a table, recording each request; optionally holds requests until released.
final class FakeBitbucket: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: (Int, Data)] = [:]
    private var log: [URLRequest] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    var holding = false

    var requests: [URLRequest] { lock.withLock { log } }
    var waiting: Int { lock.withLock { held.count } }

    func answer(_ path: String, _ data: Data, status: Int = 200) {
        lock.withLock { answers["/2.0/repositories/" + path] = (status, data) }
    }

    func pr(_ repo: String, _ number: Int, _ data: Data, builds: [String] = ["SUCCESSFUL"]) {
        answer("\(repo)/pullrequests/\(number)", data)
        answer("\(repo)/pullrequests/\(number)/statuses", statuses(builds))
    }

    func release() {
        let waiters = lock.withLock {
            holding = false
            defer { held = [] }
            return held
        }
        for waiter in waiters { waiter.resume() }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let hold = lock.withLock { log.append(request); return holding }
        if hold { await withCheckedContinuation { continuation in lock.withLock { held.append(continuation) } } }
        let path = request.url!.path
        let (status, data) = lock.withLock { answers[path] } ?? (404, Data("{}".utf8))
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// A `gh` stand-in: answers `api -X GET` paths from a table and records every argument list.
final class FakeGH: GHRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: Data] = [:]
    private var log: [[String]] = []
    var failure: LiveStateError?

    var calls: [[String]] { lock.withLock { log } }

    func answer(_ path: String, _ json: String) {
        lock.withLock { answers[path] = Data(json.utf8) }
    }

    func run(_ arguments: [String]) async throws -> Data {
        try GHCommand.check(arguments)
        lock.withLock { log.append(arguments) }
        if let failure { throw failure }
        let path = String(arguments[3].split(separator: "?")[0])
        guard let data = lock.withLock({ answers[path] }) else { throw LiveStateError.failed("HTTP 404") }
        return data
    }
}

private func githubPR(state: String = "open", merged: Bool = false, mergedBy: String? = nil, mergeable: String = "clean", requested: [String] = [], author: String = "alexm") -> String {
    #"""
    {"state": "\#(state)", "draft": false, "merged": \#(merged), "merged_at": \#(merged ? "\"2026-12-10T11:00:00Z\"" : "null"),
     "mergeable": true, "mergeable_state": "\#(mergeable)", "user": {"login": "\#(author)"},
     "merged_by": \#(mergedBy.map { #"{"login": "\#($0)"}"# } ?? "null"),
     "head": {"ref": "frost-dates", "sha": "abc123"}, "base": {"ref": "main", "sha": "def456"},
     "requested_reviewers": [\#(requested.map { #"{"login": "\#($0)"}"# }.joined(separator: ","))]}
    """#
}

private func fakeGH(pr: String, reviews: String = "[]", status: String = #"{"state": "pending", "total_count": 0, "statuses": []}"#, checks: String = #"{"total_count": 0, "check_runs": []}"#, login: String = "robin-ash") -> FakeGH {
    let gh = FakeGH()
    gh.answer("user", #"{"login": "\#(login)"}"#)
    gh.answer("repos/pippin-labs/garden-planner/pulls/31", pr)
    gh.answer("repos/pippin-labs/garden-planner/pulls/31/reviews", reviews)
    gh.answer("repos/pippin-labs/garden-planner/commits/abc123/status", status)
    gh.answer("repos/pippin-labs/garden-planner/commits/abc123/check-runs", checks)
    return gh
}

private let bbTarget = LiveTarget(key: "bitbucket:harbourline/booking-api#482")!
private let ghTarget = LiveTarget(key: "github:pippin-labs/garden-planner#31")!

struct BitbucketLiveTests {
    @Test func readsReviewersBuildAndBranches() async throws {
        let http = FakeBitbucket()
        http.pr("harbourline/booking-api", 482, bitbucketPR(participants: [
            ("Priya Shah", "REVIEWER", true, "approved"),
            ("Tom Reid", "REVIEWER", false, "changes_requested"),
            ("Robin Ash", "REVIEWER", false, nil),
            ("Jan Ito", "PARTICIPANT", false, nil),
        ]), builds: ["SUCCESSFUL", "FAILED"])
        let client = BitbucketClient(transport: http, credentials: MemoryBitbucketCredentialStore(BitbucketCredentials(username: "robin", token: "secret")))
        let live = try await client.pullRequest(bbTarget, me: me, now: now)

        #expect(live.state == .open)
        #expect(live.source == "feature/keep-basket" && live.destination == "main")
        #expect(live.reviewers.map(\.name) == ["Priya Shah", "Tom Reid", "Robin Ash"])
        #expect(live.reviewers.map(\.verdict) == [.approved, .changesRequested, .none])
        #expect(live.reviewers[2].isMe && live.reviewers[2].requested)
        #expect(live.build == .failed)
        #expect(live.group() == .needsYou)
        #expect(live.summary == "1 approved · Changes requested · Build failed")
        #expect(live.fetched == now)
        for request in http.requests {
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("robin:secret".utf8).base64EncodedString())
        }
        #expect(http.requests.map { $0.url!.absoluteString } == [
            "https://api.bitbucket.org/2.0/repositories/harbourline/booking-api/pullrequests/482",
            "https://api.bitbucket.org/2.0/repositories/harbourline/booking-api/pullrequests/482/statuses?pagelen=50",
        ])
    }

    @Test func mergedSaysWhoMergedIt() async throws {
        let http = FakeBitbucket()
        http.pr("harbourline/booking-api", 482, bitbucketPR(state: "MERGED", author: "Robin Ash", closedBy: "Mia Torres"), builds: [])
        let client = BitbucketClient(transport: http, credentials: MemoryBitbucketCredentialStore(BitbucketCredentials(username: "robin", token: "secret")))
        let live = try await client.pullRequest(bbTarget, me: me, now: now)
        #expect(live.state == .merged)
        #expect(live.closedBy == "Mia Torres")
        #expect(live.authorIsMe)
        #expect(live.build == nil)
    }

    @Test func missingOrRejectedTokensAreUnavailable() async {
        let http = FakeBitbucket()
        let none = BitbucketClient(transport: http, credentials: MemoryBitbucketCredentialStore())
        await #expect(throws: LiveStateError.unavailable("No Bitbucket token. Add one in Settings to see live state")) { try await none.pullRequest(bbTarget, me: me, now: now) }
        #expect(http.requests.isEmpty)

        http.answer("harbourline/booking-api/pullrequests/482", Data(), status: 401)
        let rejected = BitbucketClient(transport: http, credentials: MemoryBitbucketCredentialStore(BitbucketCredentials(username: "robin", token: "old")))
        await #expect(throws: LiveStateError.unavailable("Bitbucket turned the token down. Check it in Settings")) { try await rejected.pullRequest(bbTarget, me: me, now: now) }
    }
}

struct GitHubLiveTests {
    @Test func onlyEverSendsGET() throws {
        #expect(try GHCommand.get("repos/a/b/pulls/1") == ["api", "-X", "GET", "repos/a/b/pulls/1"])
        let refused: [[String]] = [
            ["api", "-X", "POST", "repos/a/b/pulls/1"],
            ["api", "-X", "PATCH", "repos/a/b/pulls/1"],
            ["api", "--method", "DELETE", "repos/a/b"],
            ["api", "-X", "GET", "repos/a/b/pulls/1", "-f", "state=closed"],
            ["api", "-X", "GET", "repos/a/b/pulls/1", "-F", "x=@file"],
            ["api", "-X", "GET", "repos/a/b/pulls/1", "--input", "body.json"],
            ["api", "-X", "GET", "--input"],
            ["api", "-X", "GET", "-fstate=closed"],
            ["api", "-X", "GET", "repos/a/b pulls"],
            ["api", "-X", "GET", "../../etc"],
            ["pr", "merge", "1"],
            ["api", "repos/a/b/pulls/1"],
        ]
        for arguments in refused {
            #expect(throws: LiveStateError.self, "\(arguments)") { try GHCommand.check(arguments) }
        }
    }

    @Test func readsReviewsChecksAndMergeability() async throws {
        let gh = fakeGH(
            pr: githubPR(mergeable: "dirty", requested: ["robin-ash"]),
            reviews: #"[{"user": {"login": "samlee"}, "state": "CHANGES_REQUESTED"}, {"user": {"login": "samlee"}, "state": "APPROVED"}, {"user": {"login": "kit"}, "state": "COMMENTED"}, {"user": {"login": "alexm"}, "state": "COMMENTED"}]"#,
            status: #"{"state": "success", "total_count": 1, "statuses": [{"state": "success"}]}"#,
            checks: #"{"total_count": 2, "check_runs": [{"status": "completed", "conclusion": "skipped"}, {"status": "in_progress", "conclusion": null}]}"#
        )
        let live = try await GitHubClient(runner: gh).pullRequest(ghTarget, now: now)
        #expect(live.state == .open)
        #expect(live.reviewers.map(\.name) == ["robin-ash", "samlee", "kit"])
        #expect(live.reviewers.map(\.verdict) == [.none, .approved, .none])
        #expect(live.reviewers[0].isMe)
        #expect(live.group() == .needsYou)
        #expect(live.build == .running)
        #expect(live.mergeable == .conflict)
        #expect(live.source == "frost-dates" && live.destination == "main")
        #expect(gh.calls.allSatisfy { $0.count == 4 && $0[0] == "api" && $0[1] == "-X" && $0[2] == "GET" })
    }

    @Test func mergedSaysWhoMergedItAndYourPRWithChangesRequestedNeedsYou() async throws {
        let merged = try await GitHubClient(runner: fakeGH(pr: githubPR(state: "closed", merged: true, mergedBy: "samlee"))).pullRequest(ghTarget, now: now)
        #expect(merged.state == .merged)
        #expect(merged.closedBy == "samlee")
        #expect(merged.mergeable == nil)

        let closed = try await GitHubClient(runner: fakeGH(pr: githubPR(state: "closed"))).pullRequest(ghTarget, now: now)
        #expect(closed.state == .declined)

        let mine = try await GitHubClient(runner: fakeGH(pr: githubPR(author: "robin-ash"), reviews: #"[{"user": {"login": "samlee"}, "state": "CHANGES_REQUESTED"}]"#)).pullRequest(ghTarget, now: now)
        #expect(mine.authorIsMe)
        #expect(mine.group() == .needsYou)
    }

    @Test func aLoggedOutCLIIsUnavailable() async {
        let gh = fakeGH(pr: githubPR())
        gh.failure = .unavailable("GitHub CLI (gh) isn't logged in, so this shows what the emails say")
        await #expect(throws: LiveStateError.unavailable("GitHub CLI (gh) isn't logged in, so this shows what the emails say")) { try await GitHubClient(runner: gh).pullRequest(ghTarget, now: now) }
    }
}

struct LiveRecordTests {
    func record(updated: Date, live: LivePullRequest?) -> LensItemRecord {
        LensItemRecord(key: "bitbucket:harbourline/booking-api#482", lens: .pullRequests, state: .open, title: "Keep the basket", updated: updated, live: live)
    }

    func live(_ state: LensState, fetched: Date, authorIsMe: Bool = false, reviewers: [LivePullRequest.Reviewer] = []) -> LivePullRequest {
        LivePullRequest(state: state, author: "Mia Torres", authorIsMe: authorIsMe, source: "a", destination: "main", reviewers: reviewers, fetched: fetched)
    }

    @Test func liveStateWinsOnlyWhenNewerThanTheEmails() {
        #expect(record(updated: now, live: live(.merged, fetched: now.addingTimeInterval(5))).effectiveState == .merged)
        #expect(record(updated: now, live: live(.merged, fetched: now.addingTimeInterval(-5))).effectiveState == .open)
        #expect(record(updated: now, live: nil).effectiveState == .open)
    }

    @Test func keysParseAndRefuseOddRepos() {
        #expect(LiveTarget(key: "github:pippin-labs/garden-planner#31")?.repo == "pippin-labs/garden-planner")
        #expect(LiveTarget(key: "bitbucket:harbourline/booking-api#482")?.number == 482)
        #expect(LiveTarget(key: "bitbucket:harbourline#482") == nil)
        #expect(LiveTarget(key: "gitlab:a/b#1") == nil)
        #expect(LiveTarget(key: "github:a/b?x=1#1") == nil)
    }

    @Test func initialsComeFromNamesAndLogins() {
        let reviewer = { (name: String) in LivePullRequest.Reviewer(name: name, verdict: .none, requested: true, isMe: false).initials }
        #expect(reviewer("Mia Torres") == "MT")
        #expect(reviewer("sam-avery") == "SA")
        #expect(reviewer("kit") == "KI")
    }
}

struct LensLiveRefresherTests {
    func makeCache(keys: [Int]) throws -> MailCache {
        let cache = try MailCache.inMemory()
        for number in keys {
            var message = GmailMessage(id: "m\(number)", threadId: "t\(number)", labelIds: ["Label_9"], snippet: "Mia Torres updated pull request #\(number): Keep the basket", internalDate: String(Int(now.addingTimeInterval(-600).timeIntervalSince1970 * 1000)))
            message.payload = GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: "Mia Torres <pullrequests-reply@bitbucket.org>"), GmailHeader(name: "Subject", value: "[Bitbucket] Pull request #\(number): Keep the basket (harbourline/booking-api)")])
            try cache.replaceThread(GmailThread(id: "t\(number)", historyId: "1", snippet: nil, messages: [message]), for: "work")
        }
        return cache
    }

    @Test func throttlesByReasonAndStoresLiveState() async throws {
        let cache = try makeCache(keys: [482])
        let http = FakeBitbucket()
        http.pr("harbourline/booking-api", 482, bitbucketPR(state: "MERGED", closedBy: "Mia Torres"))
        let clock = Locked(now)
        let refresher = LensLiveRefresher(cache: cache, bitbucket: BitbucketClient(transport: http, credentials: MemoryBitbucketCredentialStore(BitbucketCredentials(username: "robin", token: "t"))), github: nil, now: { clock.withLock { $0 } })
        let key = "bitbucket:harbourline/booking-api#482"

        await refresher.refresh([key], reason: .folderShown, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.count == 2)
        let record = try #require(try cache.lensRecords()[key])
        #expect(record.live?.state == .merged)
        #expect(record.effectiveState == .merged)

        clock.withLock { $0 += 30 }
        await refresher.refresh([key], reason: .folderShown, me: me)
        await refresher.refresh([key], reason: .opened, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.count == 2)

        await refresher.refresh([key], reason: .newMail, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.count == 4)

        clock.withLock { $0 += 61 }
        await refresher.refresh([key], reason: .opened, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.count == 6)

        await refresher.refresh(["github:pippin-labs/garden-planner#31"], reason: .opened, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.count == 6)
    }

    @Test func runsAtMostFourAtOnce() async throws {
        let numbers = Array(1...6)
        let cache = try makeCache(keys: numbers)
        let http = FakeBitbucket()
        for number in numbers { http.pr("harbourline/booking-api", number, bitbucketPR()) }
        http.holding = true
        let refresher = LensLiveRefresher(cache: cache, bitbucket: BitbucketClient(transport: http, credentials: MemoryBitbucketCredentialStore(BitbucketCredentials(username: "robin", token: "t"))), github: nil, now: { now })
        await refresher.refresh(numbers.map { "bitbucket:harbourline/booking-api#\($0)" }, reason: .folderShown, me: me)
        #expect(await waitUntil { http.waiting == 4 })
        http.release()
        await refresher.waitUntilIdle()
        #expect(await refresher.peakRunning == 4)
        #expect(try cache.lensRecords().values.filter { $0.live != nil }.count == 6)
    }

    @Test func missingAccessBecomesANoticeAndKeepsEmailState() async throws {
        let cache = try makeCache(keys: [482])
        let credentials = MemoryBitbucketCredentialStore()
        let http = FakeBitbucket()
        http.pr("harbourline/booking-api", 482, bitbucketPR())
        let refresher = LensLiveRefresher(cache: cache, bitbucket: BitbucketClient(transport: http, credentials: credentials), github: nil, now: { now })
        let notices = Locked<[LensProvider: String]>([:])
        await refresher.setNoticeHandler { found in notices.withLock { $0 = found } }
        let key = "bitbucket:harbourline/booking-api#482"

        await refresher.refresh([key], reason: .folderShown, me: me)
        await refresher.waitUntilIdle()
        #expect(notices.withLock { $0[.bitbucket] } != nil)
        #expect(try cache.lensRecords()[key]?.live == nil)

        try credentials.save(BitbucketCredentials(username: "robin", token: "t"))
        await refresher.accessChanged(.bitbucket)
        #expect(notices.withLock { $0[.bitbucket] } == nil)
        await refresher.refresh([key], reason: .folderShown, me: me)
        await refresher.waitUntilIdle()
        #expect(try cache.lensRecords()[key]?.live?.state == .open)
    }
}

@MainActor
struct LiveLensStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let http = FakeBitbucket()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        let live = LiveSources(transport: http, bitbucketCredentials: MemoryBitbucketCredentialStore(BitbucketCredentials(username: "robin", token: "t")), gh: nil)
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, live: live, now: { .now }, sleep: pacing.sleep)
        server.addAccount("work@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_9", name: "Pull Requests")])
        try tokens.setRefreshToken(server.issueRefreshToken(for: "work@example.com"), for: "work")
    }

    func add(_ id: String, number: Int, actor: String, verb: String, minutesAgo: Double) {
        server.add(FakeGmailServer.Message(id: id, threadID: "t\(number)", labelIDs: ["Label_9"], from: "\(actor) <pullrequests-reply@bitbucket.org>", to: "work@example.com",
                                           subject: "Re: [Bitbucket] Pull request #\(number): Keep the basket (harbourline/booking-api)", date: .now.addingTimeInterval(-minutesAgo * 60),
                                           text: "\(actor) \(verb) pull request #\(number): Keep the basket"), to: "work@example.com")
    }

    func config(autoArchive: [LensState] = []) -> (AppConfig, AppConfig.Folder) {
        var config = AppConfig()
        var account = AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com")
        account.identities = [AppConfig.Identity(address: "work@example.com", name: "Robin Ash", sendVia: "gmail")]
        config.accounts = [account]
        let folder = AppConfig.Folder(name: "Pull Requests", labels: [AppConfig.LabelReference(accountID: "work", name: "Pull Requests")], lens: .pullRequests, autoArchive: autoArchive)
        config.sidebar.favourites.append(.folder(folder))
        return (config, folder)
    }

    @Test func showingTheFolderFetchesLiveStateAndRegroups() async throws {
        add("a", number: 5, actor: "Mia Torres", verb: "updated", minutesAgo: 30)
        http.pr("harbourline/booking-api", 5, bitbucketPR(participants: [("Robin Ash", "REVIEWER", false, nil)]), builds: ["FAILED"])
        let (config, folder) = config()
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_9" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        #expect(await waitUntil { store.sections.first?.group == .needsYou })
        let item = try #require(store.sections.first?.rows.first?.conversation.lens)
        #expect(item.live?.build == .failed)
        #expect(item.detailLine == "harbourline/booking-api · 1 email · Build failed")
    }

    @Test func liveMergedAutoArchivesOnce() async throws {
        add("a", number: 9, actor: "Mia Torres", verb: "added you as a reviewer on", minutesAgo: 60)
        http.pr("harbourline/booking-api", 9, bitbucketPR(state: "MERGED", closedBy: "Mia Torres"))
        let (config, folder) = config(autoArchive: [.merged])
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { store.accounts.first?.labels.contains { $0.id == "Label_9" } == true })
        store.selection = try #require(folder.selection(in: store.accounts))
        let key = "bitbucket:harbourline/booking-api#9"
        #expect(await waitUntil { (try? services.cache.lensRecords()[key]?.autoArchived) == .merged })
        #expect(try services.cache.lensRecords()[key]?.state == .open)
        #expect(await waitUntil { store.listCount == 0 })
        #expect(await waitUntil { server.message("a", in: "work@example.com")?.labelIDs.contains("Label_9") == false })
    }
}

/// Answers GitHub REST paths from a table and records every request.
final class FakeGitHubHTTP: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: (Int, Data)] = [:]
    private var log: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { log } }

    func answer(_ path: String, _ json: String, status: Int = 200) {
        lock.withLock { answers["/" + path] = (status, Data(json.utf8)) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { log.append(request) }
        let (status, data) = lock.withLock { answers[request.url!.path] } ?? (404, Data(#"{"message": "Not Found"}"#.utf8))
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private func fakeGitHubHTTP(pr: String, reviews: String = "[]", login: String = "robin-ash") -> FakeGitHubHTTP {
    let http = FakeGitHubHTTP()
    http.answer("user", #"{"login": "\#(login)"}"#)
    http.answer("repos/pippin-labs/garden-planner/pulls/31", pr)
    http.answer("repos/pippin-labs/garden-planner/pulls/31/reviews", reviews)
    http.answer("repos/pippin-labs/garden-planner/commits/abc123/status", #"{"state": "success", "total_count": 1, "statuses": [{"state": "success"}]}"#)
    http.answer("repos/pippin-labs/garden-planner/commits/abc123/check-runs", #"{"total_count": 1, "check_runs": [{"status": "completed", "conclusion": "failure"}]}"#)
    return http
}

struct GitHubRESTTests {
    @Test func readsTheSameJSONWithABearerTokenAndOnlyGETs() async throws {
        let http = fakeGitHubHTTP(pr: githubPR(requested: ["robin-ash"]), reviews: #"[{"user": {"login": "samlee"}, "state": "APPROVED"}]"#)
        let live = try await GitHubClient(transport: http, token: "ghp_fake").pullRequest(ghTarget, now: now)
        #expect(live.reviewers.map(\.name) == ["robin-ash", "samlee"])
        #expect(live.reviewers[0].isMe)
        #expect(live.group() == .needsYou)
        #expect(live.build == .failed)
        #expect(live.mergeable == .clean)
        #expect(http.requests.map { $0.url!.path } == ["/user", "/repos/pippin-labs/garden-planner/pulls/31", "/repos/pippin-labs/garden-planner/pulls/31/reviews", "/repos/pippin-labs/garden-planner/commits/abc123/status", "/repos/pippin-labs/garden-planner/commits/abc123/check-runs"])
        for request in http.requests {
            #expect(request.httpMethod == "GET")
            #expect(request.httpBody == nil)
            #expect(request.url?.host() == "api.github.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ghp_fake")
        }
    }

    @Test func aRejectedTokenIsUnavailableAndMissingCheckAccessKeepsTheRest() async throws {
        let rejected = fakeGitHubHTTP(pr: githubPR())
        rejected.answer("repos/pippin-labs/garden-planner/pulls/31", "{}", status: 401)
        await #expect(throws: LiveStateError.unavailable("GitHub turned the token down. Check github.token in config.toml")) {
            try await GitHubClient(transport: rejected, token: "ghp_fake").pullRequest(ghTarget, now: now)
        }

        let noChecks = fakeGitHubHTTP(pr: githubPR())
        noChecks.answer("repos/pippin-labs/garden-planner/commits/abc123/check-runs", #"{"message": "Resource not accessible"}"#, status: 403)
        let live = try await GitHubClient(transport: noChecks, token: "ghp_fake").pullRequest(ghTarget, now: now)
        #expect(live.build == .passed)
    }
}

struct LiveConfigTests {
    @Test func parsesTokensAndNeverPrintsThem() throws {
        let text = """
        [bitbucket]
        username = "robin"
        token = "bb-secret-1"

        [github]
        token = "gh-secret-2"
        """
        let config = try ConfigParser.parse(text, platform: .ios)
        #expect(config.bitbucket.credentials == BitbucketCredentials(username: "robin", token: "bb-secret-1"))
        #expect(config.github.token?.value == "gh-secret-2")
        for printed in [String(describing: config), String(reflecting: config), "\(config.bitbucket) \(config.github)", { var out = ""; dump(config, to: &out); return out }()] {
            #expect(!printed.contains("secret"))
        }
        #expect(try ConfigParser.parse("[github]\ntoken = \"  \"", platform: .macos).github.token == nil)
        #expect(try ConfigParser.parse("[ios.github]\ntoken = \"phone\"", platform: .ios).github.token?.value == "phone")
        #expect(try ConfigParser.parse("[ios.github]\ntoken = \"phone\"", platform: .macos).github.token == nil)
    }

    @Test func wrongTypesAndHalfABitbucketLoginAreLineNumberedErrors() {
        let cases: [(String, Int, String)] = [
            ("theme = \"baseline\"\n[github]\ntoken = 42", 3, "github.token"),
            ("[bitbucket]\nusername = \"robin\"\ntoken = true", 3, "bitbucket.token"),
            ("[bitbucket]\n\nusername = \"robin\"", 3, "bitbucket.token too"),
            ("[bitbucket]\ntoken = \"t\"", 2, "bitbucket.username too"),
        ]
        for (text, line, words) in cases {
            #expect(performing: { try ConfigParser.parse(text, platform: .macos) }, throws: { error in
                let error = error as? ConfigError
                return error?.line == line && error?.problem.contains(words) == true && error?.problem.contains("\"t\"") == false
            })
        }
    }

    @Test func configTokensSwitchSourcesWithoutARestart() async throws {
        let cache = try LensLiveRefresherTests().makeCache(keys: [482])
        let http = FakeBitbucket()
        http.pr("harbourline/booking-api", 482, bitbucketPR(state: "MERGED", closedBy: "Mia Torres"))
        let services = MailServices(cache: cache, transport: http, tokenStore: MemoryTokenStore(), oauth: OAuthConfiguration(clientID: testClientID)!, live: LiveSources(transport: http, bitbucketCredentials: nil, gh: nil), now: { now })
        let refresher = try #require(services.liveRefresher)
        let notices = Locked<[LensProvider: String]>([:])
        await refresher.setNoticeHandler { found in notices.withLock { $0 = found } }
        let key = "bitbucket:harbourline/booking-api#482"

        await refresher.refresh([key], reason: .newMail, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.isEmpty)
        #expect(notices.withLock { $0.isEmpty })

        var config = AppConfig()
        config.bitbucket = AppConfig.Bitbucket(username: "robin", token: APIToken("from-config"))
        #expect(services.setConfig(config) == [.bitbucket])
        #expect(services.setConfig(config) == [])
        await refresher.refresh([key], reason: .newMail, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.first?.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("robin:from-config".utf8).base64EncodedString())
        #expect(try cache.lensRecords()[key]?.live?.state == .merged)

        #expect(services.setConfig(AppConfig()) == [.bitbucket])
        let sent = http.requests.count
        await refresher.refresh([key], reason: .newMail, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.count == sent)
    }

    @Test func theMacFallsBackToTheKeychainItem() async throws {
        let cache = try LensLiveRefresherTests().makeCache(keys: [482])
        let http = FakeBitbucket()
        http.pr("harbourline/booking-api", 482, bitbucketPR())
        let keychain = MemoryBitbucketCredentialStore(BitbucketCredentials(username: "kit", token: "from-keychain"))
        let services = MailServices(cache: cache, transport: http, tokenStore: MemoryTokenStore(), oauth: OAuthConfiguration(clientID: testClientID)!, live: LiveSources(transport: http, bitbucketCredentials: keychain, gh: nil), now: { now })
        let refresher = try #require(services.liveRefresher)
        let key = "bitbucket:harbourline/booking-api#482"
        let basic = { (login: String) in "Basic " + Data(login.utf8).base64EncodedString() }

        var config = AppConfig()
        config.bitbucket = AppConfig.Bitbucket(username: "robin", token: APIToken("from-config"))
        services.setConfig(config)
        await refresher.refresh([key], reason: .newMail, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.last?.value(forHTTPHeaderField: "Authorization") == basic("robin:from-config"))

        services.setConfig(AppConfig())
        await refresher.refresh([key], reason: .newMail, me: me)
        await refresher.waitUntilIdle()
        #expect(http.requests.last?.value(forHTTPHeaderField: "Authorization") == basic("kit:from-keychain"))
        #expect(try services.bitbucketCredentials?.credentials()?.username == "kit")
    }
}
