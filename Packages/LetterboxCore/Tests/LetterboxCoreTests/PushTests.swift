import Foundation
import Testing
@testable import LetterboxCore

final class Triggers: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    private var statuses: [PushStatus] = []
    var triggered: [String] { lock.withLock { ids } }
    var reported: [PushStatus] { lock.withLock { statuses } }
    func trigger(_ id: String) { lock.withLock { ids.append(id) } }
    func report(_ status: PushStatus) { lock.withLock { statuses.append(status) } }
}

struct PubSubClientTests {
    let pubsub = FakePubSubServer()
    var client: PubSubClient { PubSubClient(transport: pubsub, tokens: StaticToken(token: "access-me@example.com")) }
    let resources = PushResources(project: "letterbox-personal")

    @Test func requestsHaveTheRightMethodsPathsAndBodies() async throws {
        pubsub.addTopic(resources.topic)
        pubsub.addSubscription(resources.subscription, topic: resources.topic)
        try await client.getTopic(resources.topic)
        _ = try await client.pull(resources.subscription, maxMessages: 7)
        try await client.acknowledge(resources.subscription, ackIDs: ["a", "b"])
        _ = try await client.getIAMPolicy(resources.topic)

        let requests = pubsub.requests
        #expect(requests.map { $0.httpMethod ?? "" } == ["GET", "POST", "POST", "GET"])
        #expect(requests[0].url?.absoluteString == "https://pubsub.googleapis.com/v1/projects/letterbox-personal/topics/letterbox-gmail")
        #expect(requests[1].url?.absoluteString == "https://pubsub.googleapis.com/v1/projects/letterbox-personal/subscriptions/letterbox-mac:pull")
        #expect(String(data: requests[1].httpBody ?? Data(), encoding: .utf8) == #"{"maxMessages":7}"#)
        #expect(requests[1].timeoutInterval >= 90)
        #expect(requests[2].url?.path.hasSuffix("letterbox-mac:acknowledge") == true)
        #expect(String(data: requests[2].httpBody ?? Data(), encoding: .utf8) == #"{"ackIds":["a","b"]}"#)
        #expect(requests[3].url?.path.hasSuffix("letterbox-gmail:getIamPolicy") == true)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer access-me@example.com" })
    }

    @Test func createsMissingTopicSubscriptionAndPublisherGrant() async throws {
        try await PushSetup(client: client, resources: resources).ensure()
        #expect(pubsub.topicNames == [resources.topic])
        let subscription = try #require(pubsub.subscription(resources.subscription))
        #expect(subscription == FakePubSubServer.Subscription(topic: resources.topic, ackDeadlineSeconds: 60, retention: "86400s"))
        let bindings = pubsub.policy(resources.topic)?["bindings"]?.array ?? []
        #expect(bindings == [.object(["role": .string("roles/pubsub.publisher"), "members": .array([.string("serviceAccount:gmail-api-push@system.gserviceaccount.com")])])])
    }

    @Test func setupLeavesExistingResourcesAlone() async throws {
        let policy: JSONValue = .object(["etag": .string("e1"), "bindings": .array([
            .object(["role": .string("roles/pubsub.publisher"), "members": .array([.string("serviceAccount:gmail-api-push@system.gserviceaccount.com")])]),
        ])])
        pubsub.addTopic(resources.topic, policy: policy)
        pubsub.addSubscription(resources.subscription, topic: resources.topic)
        try await PushSetup(client: client, resources: resources).ensure()
        #expect(pubsub.requests.map { "\($0.httpMethod!) \($0.url!.lastPathComponent)" } == [
            "GET letterbox-gmail", "GET letterbox-gmail:getIamPolicy", "GET letterbox-mac",
        ])
    }

    @Test func alreadyExistsRepliesCountAsSuccess() async throws {
        pubsub.failNext(pathContains: "topics/letterbox-gmail", status: 404)
        pubsub.addTopic(resources.topic)
        pubsub.failNext(pathContains: "subscriptions/letterbox-mac", status: 404)
        pubsub.addSubscription(resources.subscription, topic: resources.topic)
        try await PushSetup(client: client, resources: resources).ensure()
        #expect(pubsub.requests.filter { $0.httpMethod == "PUT" }.count == 2)
    }

    @Test func publisherGrantKeepsOtherBindingsAndTheEtag() throws {
        let condition: JSONValue = .object(["title": .string("weekdays"), "expression": .string("true")])
        let policy: JSONValue = .object([
            "version": .number(3),
            "etag": .string("BwXyz"),
            "bindings": .array([
                .object(["role": .string("roles/pubsub.viewer"), "members": .array([.string("user:someone@example.com")])]),
                .object(["role": .string("roles/pubsub.publisher"), "members": .array([.string("user:me@example.com")]), "condition": condition]),
                .object(["role": .string("roles/pubsub.publisher"), "members": .array([.string("serviceAccount:other@example.iam.gserviceaccount.com")])]),
            ]),
        ])
        let updated = try #require(PushSetup.grantingPublisher(policy))
        #expect(updated["etag"] == .string("BwXyz"))
        #expect(updated["version"] == .number(3))
        let bindings = updated["bindings"]?.array ?? []
        #expect(bindings.count == 3)
        #expect(bindings[0] == policy["bindings"]?.array?[0])
        #expect(bindings[1] == policy["bindings"]?.array?[1])
        #expect(bindings[2]["members"] == .array([.string("serviceAccount:other@example.iam.gserviceaccount.com"), .string(PushResources.gmailPublisher)]))
        #expect(PushSetup.grantingPublisher(updated) == nil)
        let encoded = String(data: try JSONEncoder().encode(updated), encoding: .utf8) ?? ""
        #expect(encoded.contains(#""version":3"#))
    }

    @Test func permissionDeniedIsReported() async throws {
        pubsub.failNext(status: 403, message: "User not authorized to perform this action.")
        await #expect(throws: PubSubError.permissionDenied("User not authorized to perform this action.")) {
            try await PushSetup(client: client, resources: resources).ensure()
        }
    }
}

struct WatchTests {
    let topic = "projects/letterbox-personal/topics/letterbox-gmail"
    let now = Date.at("2026-12-14T09:00:00Z")

    @Test func renewalSchedule() {
        let fresh = WatchState(topic: topic, renewedAt: now.addingTimeInterval(-3600), expiration: now.addingTimeInterval(6 * 86400))
        #expect(!WatchSchedule.needsRenewal(fresh, topic: topic, now: now))
        #expect(WatchSchedule.needsRenewal(nil, topic: topic, now: now))
        let dayOld = WatchState(topic: topic, renewedAt: now.addingTimeInterval(-86400 - 60), expiration: now.addingTimeInterval(6 * 86400))
        #expect(WatchSchedule.needsRenewal(dayOld, topic: topic, now: now))
        let nearExpiry = WatchState(topic: topic, renewedAt: now.addingTimeInterval(-3600), expiration: now.addingTimeInterval(3600))
        #expect(WatchSchedule.needsRenewal(nearExpiry, topic: topic, now: now))
        let expired = WatchState(topic: topic, renewedAt: now.addingTimeInterval(-3600), expiration: now.addingTimeInterval(-60))
        #expect(WatchSchedule.needsRenewal(expired, topic: topic, now: now))
        #expect(WatchSchedule.needsRenewal(fresh, topic: "projects/other/topics/letterbox-gmail", now: now))
    }

    @Test func watchRequestGoesThroughThePacer() async throws {
        let server = FakeGmailServer()
        let client = fakeAccount(server)
        let response = try await client.watch(topic: topic)
        let request = try #require(server.requests.last)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://gmail.googleapis.com/gmail/v1/users/me/watch")
        #expect(String(data: request.httpBody ?? Data(), encoding: .utf8) == #"{"topicName":"projects\/letterbox-personal\/topics\/letterbox-gmail"}"#)
        #expect(response.expirationDate.map { $0 > .now.addingTimeInterval(6 * 86400) } == true)
        #expect(GmailQuota.cost(method: "POST", path: "/gmail/v1/users/me/watch") == 100)
        #expect(server.watchedTopic(for: "me@example.com") == topic)
    }

    @Test func noticesDecodeFromBase64() {
        let data = Data(#"{"emailAddress":"Me@Example.com","historyId":9876543210}"#.utf8).base64EncodedString()
        #expect(GmailPushNotice(base64: data) == GmailPushNotice(emailAddress: "Me@Example.com", historyId: "9876543210"))
        let stringID = Data(#"{"emailAddress":"a@b.c","historyId":"12"}"#.utf8).base64EncodedString()
        #expect(GmailPushNotice(base64: stringID)?.historyId == "12")
        #expect(GmailPushNotice(base64: "bm90IGpzb24=") == nil)
        #expect(GmailPushNotice(base64: nil) == nil)
    }
}

struct PushCoordinatorTests {
    let gmail = FakeGmailServer()
    let pubsub: FakePubSubServer
    let cache: MailCache
    let triggers = Triggers()
    let resources = PushResources(project: "letterbox-personal")
    let clock = MutableClock(.at("2026-12-14T09:00:00Z"))
    let sleeps = RecordedSleeps()

    init() throws {
        pubsub = FakePubSubServer(fallback: gmail)
        cache = try MailCache.inMemory()
        gmail.setPublisher { [pubsub] topic, data in pubsub.publish(topic: topic, data: data) }
    }

    func account(_ id: String, _ email: String) -> PushAccount {
        gmail.addAccount(email)
        gmail.issueRefreshToken(for: email)
        let client = GmailClient(transport: pubsub, tokens: StaticToken(token: "access-\(email)"), retry: RetryPolicy(sleep: { _ in }))
        return PushAccount(id: id, name: id.capitalized, gmail: email, client: client)
    }

    func coordinator(timing: PushCoordinator.Timing = PushCoordinator.Timing(), sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil) -> PushCoordinator {
        let client = PubSubClient(transport: pubsub, tokens: StaticToken(token: "access-me@example.com"))
        let sleeps = sleeps
        return PushCoordinator(
            setup: PushSetup(client: client, resources: resources),
            cache: cache,
            timing: timing,
            now: clock.now,
            sleep: sleep ?? { sleeps.record($0) },
            trigger: { [triggers] in triggers.trigger($0) },
            report: { [triggers] in triggers.report($0) }
        )
    }

    func notice(_ email: String, _ history: Int = 5) -> Data {
        Data(#"{"emailAddress":"\#(email)","historyId":\#(history)}"#.utf8)
    }

    @Test func firstCycleSetsUpWatchesEveryAccountAndGoesHealthy() async throws {
        let push = coordinator()
        await push.setAccounts([account("personal", "me@example.com"), account("work", "work@example.com")])
        await push.cycle()
        #expect(pubsub.subscription(resources.subscription) != nil)
        #expect(gmail.watchedTopic(for: "me@example.com") == resources.topic)
        #expect(gmail.watchedTopic(for: "work@example.com") == resources.topic)
        #expect(try cache.watchState(for: "work")?.renewedAt == clock.now())
        #expect(await push.status.state == .healthy)

        gmail.resetRequests()
        clock.advance(3600)
        await push.cycle()
        #expect(gmail.requestCount(pathContains: "/watch") == 0)
        clock.advance(86400)
        await push.cycle()
        #expect(gmail.requestCount(pathContains: "/watch") == 2)
    }

    @Test func noticesMapToAccountsTriggerOnceAndAreAcknowledgedAfterwards() async throws {
        let push = coordinator()
        await push.setAccounts([account("personal", "me@example.com"), account("work", "work@example.com")])
        await push.cycle()
        for history in 1 ... 10 { pubsub.publish(topic: resources.topic, data: notice("ME@example.com", history)) }
        pubsub.publish(topic: resources.topic, data: notice("stranger@example.com"))
        pubsub.publish(topic: resources.topic, data: Data("garbage".utf8))
        pubsub.publish(topic: resources.topic, data: notice("work@example.com"))
        await push.cycle()
        #expect(triggers.triggered == ["personal", "work"])
        #expect(pubsub.acknowledged.count == 13)
        #expect(pubsub.pending(resources.subscription) == 0)
        let methods = pubsub.requests.suffix(2).map { $0.url!.lastPathComponent }
        #expect(methods == ["letterbox-mac:pull", "letterbox-mac:acknowledge"])
    }

    @Test func gmailChangesArriveAsNotices() async throws {
        let push = coordinator()
        await push.setAccounts([account("work", "work@example.com")])
        await push.cycle()
        gmail.add(FakeGmailServer.Message(id: "n1", labelIDs: ["INBOX", "UNREAD"]), to: "work@example.com")
        await push.cycle()
        #expect(triggers.triggered == ["work"])
    }

    @Test func pullFailuresBackOffAndRecover() async throws {
        let push = coordinator()
        await push.setAccounts([account("personal", "me@example.com")])
        await push.cycle()
        pubsub.failNext(3, pathContains: ":pull", status: 503)
        let delays = [await push.cycle(), await push.cycle(), await push.cycle()]
        #expect(delays == [2, 4, 8])
        #expect(await push.status.state == .degraded)
        #expect(await push.backoff(20) == 300)
        await push.cycle()
        #expect(await push.failures == 0)
        #expect(await push.status.state == .healthy)
    }

    @Test func permissionProblemsDegradeButPullingContinues() async throws {
        pubsub.addTopic(resources.topic)
        pubsub.addSubscription(resources.subscription, topic: resources.topic)
        pubsub.failNext(pathContains: "getIamPolicy", status: 403, message: "Permission denied")
        let push = coordinator()
        await push.setAccounts([account("personal", "me@example.com")])
        await push.cycle()
        let status = await push.status
        #expect(status.state == .degraded)
        #expect(status.detail.contains("Permission denied"))
        #expect(pubsub.requests.contains { $0.url!.path.hasSuffix(":pull") })
        #expect(triggers.reported.last?.state == .degraded)
    }

    @Test func missingSubscriptionIsRecreated() async throws {
        let push = coordinator()
        await push.setAccounts([account("personal", "me@example.com")])
        await push.cycle()
        pubsub.failNext(pathContains: ":pull", status: 404)
        #expect(await push.cycle() == 2)
        pubsub.resetRequests()
        await push.cycle()
        #expect(pubsub.requests.first?.url?.lastPathComponent == "letterbox-gmail")
    }

    @Test func failedWatchIsRetriedLaterNotEveryPull() async throws {
        let push = coordinator()
        await push.setAccounts([account("work", "work@example.com")])
        gmail.failNext(pathContains: "/watch", status: 400, reason: "failedPrecondition")
        await push.cycle()
        #expect(await push.status.detail.contains("Couldn't watch Work"))
        gmail.resetRequests()
        await push.cycle()
        #expect(gmail.requestCount(pathContains: "/watch") == 0)
        clock.advance(601)
        await push.cycle()
        #expect(gmail.requestCount(pathContains: "/watch") == 1)
        #expect(await push.status.state == .healthy)
    }

    @Test func runLoopStopsOnSleepAndRestartsWithBackoffCleared() async throws {
        pubsub.pullWait = 0.02
        let push = coordinator(sleep: { try await Task.sleep(for: .seconds(min($0, 0.005))) })
        await push.setAccounts([account("personal", "me@example.com")])
        pubsub.isOffline = true
        await push.start()
        try await waitFor { await push.failures >= 2 }
        await push.stop()
        #expect(await !push.isRunning)
        pubsub.isOffline = false
        await push.networkChanged(available: true)
        #expect(await push.failures == 0)
        try await waitFor { await push.status.state == .healthy }
        pubsub.publish(topic: resources.topic, data: notice("me@example.com"))
        try await waitFor { triggers.triggered == ["personal"] }
        await push.networkChanged(available: false)
        #expect(await !push.isRunning)
        #expect(await push.status.detail.contains("Offline"))
    }

    func waitFor(_ condition: () async -> Bool) async throws {
        for _ in 0 ..< 3000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Timed out")
    }
}

struct WatchKeeperTests {
    let gmail = FakeGmailServer()
    let clock = MutableClock(.at("2026-12-14T09:00:00Z"))
    let topic = PushResources(project: "letterbox-personal").topic

    func keeperAndAccount() throws -> (WatchKeeper, [PushAccount]) {
        gmail.addAccount("work@example.com")
        gmail.issueRefreshToken(for: "work@example.com")
        let client = virtualClient(gmail, email: "work@example.com", clock: VirtualClock(), maxRetries: 0)
        let keeper = WatchKeeper(cache: try MailCache.inMemory(), now: clock.now)
        return (keeper, [PushAccount(id: "work", name: "Work", gmail: "work@example.com", client: client)])
    }

    func renewLater(_ keeper: WatchKeeper, _ accounts: [PushAccount]) async {
        clock.advance(601)
        await keeper.renew(accounts, topic: topic)
    }

    @Test func refusalsShowAtOnceAndClearOnSuccess() async throws {
        let (keeper, accounts) = try keeperAndAccount()
        gmail.failNext(pathContains: "/watch", status: 403, reason: "forbidden")
        await keeper.renew(accounts, topic: topic)
        #expect(await keeper.lastingProblems(for: accounts) == ["Google won't send new-mail updates for Work: permission denied on the push topic."])
        await renewLater(keeper, accounts)
        #expect(await keeper.lastingProblems(for: accounts).isEmpty)
    }

    @Test func transientFailuresStayQuietUntilTheThirdInARow() async throws {
        let (keeper, accounts) = try keeperAndAccount()
        gmail.failNext(3, pathContains: "/watch", status: 503)
        await keeper.renew(accounts, topic: topic)
        await renewLater(keeper, accounts)
        #expect(await keeper.lastingProblems(for: accounts).isEmpty)
        await renewLater(keeper, accounts)
        let problem = try #require(await keeper.lastingProblems(for: accounts).first)
        #expect(problem.hasPrefix("Google hasn't renewed new-mail updates for Work:"))
        #expect(await keeper.problem(for: accounts) != nil)
    }

    @Test func offlineNeverShows() async throws {
        let (keeper, accounts) = try keeperAndAccount()
        gmail.isOffline = true
        for _ in 0..<4 { await renewLater(keeper, accounts) }
        #expect(await keeper.lastingProblems(for: accounts).isEmpty)
    }
}
