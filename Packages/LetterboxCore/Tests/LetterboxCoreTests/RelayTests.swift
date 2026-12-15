import Foundation
import Testing
@testable import LetterboxCore

/// Plays the relay's `/register`: answers from a script, then the fallback; records every request.
final class FakeRelay: HTTPTransport, @unchecked Sendable {
    enum Answer {
        case status(Int, String)
        case offline
    }

    private let lock = NSLock()
    private var script: [Answer] = []
    private var fallback: Answer
    private var recorded: [URLRequest] = []

    init(_ fallback: Answer = .status(200, #"{"badge":7}"#)) {
        self.fallback = fallback
    }

    var requests: [URLRequest] { lock.withLock { recorded } }

    func then(_ answers: Answer...) { lock.withLock { script += answers } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let answer = lock.withLock {
            recorded.append(request)
            return script.isEmpty ? fallback : script.removeFirst()
        }
        switch answer {
        case .offline:
            throw URLError(.notConnectedToInternet)
        case .status(let code, let body):
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
    }
}

final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [RelayRegistrar.State] = []
    var all: [RelayRegistrar.State] { lock.withLock { values } }
    func add(_ state: RelayRegistrar.State) { lock.withLock { values.append(state) } }
}

struct RelayTests {
    let relay = FakeRelay()
    let sleeps = RecordedSleeps()
    let reports = Reports()
    let secrets = MemoryRelaySecretStore("s3cret")
    let token = "0A1B2C" + String(repeating: "f", count: 58)

    func registrar(_ environment: APNsEnvironment = .sandbox, sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil) -> RelayRegistrar {
        let client = RelayClient(baseURL: URL(string: "https://relay.example.com")!, transport: relay)
        let sleeps = sleeps
        return RelayRegistrar(
            client: client,
            environment: environment,
            secret: { [secrets] in try? secrets.secret() },
            sleep: sleep ?? { sleeps.record($0) },
            report: { [reports] in reports.add($0) }
        )
    }

    @Test func registersTheTokenWithTheSecretAndAppliesTheBadge() async throws {
        let state = await registrar().register(token: token)
        #expect(state == .registered(badge: 7))
        #expect(reports.all == [.registering, .registered(badge: 7)])
        let request = try #require(relay.requests.first)
        #expect(relay.requests.count == 1)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://relay.example.com/register")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer s3cret")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String]
        #expect(body == ["token": token.lowercased(), "environment": "sandbox"])
    }

    @Test func releaseBuildsRegisterForProduction() async throws {
        await registrar(.production).register(token: token)
        let body = try JSONSerialization.jsonObject(with: try #require(relay.requests.first?.httpBody)) as? [String: String]
        #expect(body?["environment"] == "production")
    }

    @Test func deviceTokensBecomeLowercaseHex() {
        #expect(Data([0x00, 0xAB, 0x7F]).hexString == "00ab7f")
    }

    @Test func offlineRetriesQuietlyWithBackoff() async throws {
        relay.then(.offline, .offline, .offline)
        let state = await registrar().register(token: token)
        #expect(state == .registered(badge: 7))
        #expect(sleeps.delays == [2, 4, 8])
        #expect(relay.requests.count == 4)
        #expect(reports.all.allSatisfy { $0.problem == nil })
    }

    @Test func persistentServerErrorsShowAProblemUntilItWorks() async throws {
        relay.then(.status(503, ""), .status(503, ""), .status(500, ""), .status(429, ""), .status(503, ""), .status(200, "not json"))
        let state = await registrar().register(token: token)
        #expect(state == .registered(badge: 7))
        let problems = reports.all.map(\.problem)
        #expect(problems[0 ..< 5].allSatisfy { $0 == nil })
        #expect(problems[5]?.contains("HTTP 503") == true)
        #expect(problems[6]?.contains("unexpected answer") == true)
        #expect(sleeps.delays == [2, 4, 8, 16, 32, 64])
        #expect(await registrar().backoff(20) == 300)
    }

    @Test func aWrongSecretStopsAtOnce() async throws {
        relay.then(.status(401, "Unauthorized"))
        let state = await registrar().register(token: token)
        #expect(state == .wrongSecret)
        #expect(state.problem?.contains("Settings") == true)
        #expect(relay.requests.count == 1)
        #expect(sleeps.delays.isEmpty)
    }

    @Test func aRefusedRegistrationStops() async throws {
        relay.then(.status(400, "Bad request"))
        let state = await registrar().register(token: token)
        #expect(state.problem?.contains("HTTP 400") == true)
        #expect(relay.requests.count == 1)
    }

    @Test func noSecretMeansNoRequest() async throws {
        try secrets.removeSecret()
        #expect(await registrar().register(token: token) == .needsSecret)
        #expect(relay.requests.isEmpty)
    }

    @Test func aNewTokenSupersedesARetryingOne() async throws {
        relay.then(.offline)
        let gate = AsyncStream<Void>.makeStream()
        let first = registrar(sleep: { _ in for await _ in gate.stream { return } })
        let old = Task { await first.register(token: "aa" + String(repeating: "0", count: 62)) }
        _ = await waitUntil { relay.requests.count == 1 }
        #expect(await first.register(token: token) == .registered(badge: 7))
        gate.continuation.yield()
        #expect(await old.value == .registered(badge: 7))
        #expect(relay.requests.count == 2)
    }

    @Test func memorySecretRoundTrip() throws {
        let store = MemoryRelaySecretStore()
        #expect(try store.secret() == nil)
        try store.setSecret("abc")
        #expect(try store.secret() == "abc")
        try store.removeSecret()
        #expect(try store.secret() == nil)
    }
}

/// The phone keeps Gmail watches alive on its own and never touches Pub/Sub.
@MainActor
struct PhoneWatchTests {
    let gmail = FakeGmailServer()
    let pubsub: FakePubSubServer
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        pubsub = FakePubSubServer(fallback: gmail)
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: pubsub, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        for (id, email) in [("personal", "me@example.com"), ("work", "work@example.com")] {
            gmail.addAccount(email)
            try tokens.setRefreshToken(gmail.issueRefreshToken(for: email), for: id)
        }
    }

    func config(push: Bool = true) -> AppConfig {
        var config = AppConfig()
        config.push = AppConfig.Push(enabled: push, gcpProject: "letterbox-personal", relayURL: URL(string: "https://relay.example.com"))
        config.accounts = [
            AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com"),
            AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com"),
        ]
        return config
    }

    @Test func thePhoneRenewsWatchesWithoutPullingPubSub() async throws {
        let store = MailStore(services: services, pullsPubSub: false)
        store.apply(config())
        let topic = PushResources(project: "letterbox-personal").topic
        #expect(await waitUntil { gmail.watchedTopic(for: "me@example.com") == topic && gmail.watchedTopic(for: "work@example.com") == topic })
        await store.syncAllAndWait()
        #expect(gmail.requestCount(pathContains: "/watch") == 2)
        #expect(pubsub.requests.isEmpty)
        #expect(store.pushStatus == .disabled)
    }

    @Test func noWatchesWithPushOff() async throws {
        let store = MailStore(services: services, pullsPubSub: false)
        store.apply(config(push: false))
        await store.syncAllAndWait()
        #expect(gmail.requestCount(pathContains: "/watch") == 0)
    }
}
