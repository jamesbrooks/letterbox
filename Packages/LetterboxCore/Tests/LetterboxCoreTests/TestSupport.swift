import Foundation
@testable import LetterboxCore

let testClientID = "1234-abc.apps.googleusercontent.com"

struct StaticToken: AccessTokenSource {
    var token: String
    func accessToken() async throws -> String { token }
    func invalidate() async {}
}

final class RecordedSleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []
    var delays: [TimeInterval] { lock.withLock { values } }
    func record(_ delay: TimeInterval) { lock.withLock { values.append(delay) } }
}

struct MutableClock: Sendable {
    final class Box: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
    }
    let box: Box
    init(_ date: Date) { box = Box(date) }
    var now: @Sendable () -> Date { { [box] in box.date } }
    func advance(_ seconds: TimeInterval) { box.date += seconds }
}

func fakeAccount(_ server: FakeGmailServer, email: String = "me@example.com", clock: VirtualClock = VirtualClock()) -> GmailClient {
    server.addAccount(email)
    server.issueRefreshToken(for: email)
    return virtualClient(server, email: email, clock: clock)
}

/// A client whose retries and pacing run on `clock`, so waits cost no real time.
func virtualClient(_ transport: any HTTPTransport, email: String, clock: VirtualClock, pacing: RequestPacer.Settings = RequestPacer.Settings(), maxRetries: Int = 5) -> GmailClient {
    GmailClient(transport: transport, tokens: StaticToken(token: "access-\(email)"), retry: RetryPolicy(maxRetries: maxRetries, sleep: clock.sleep), pacer: RequestPacer(settings: pacing, now: clock.now, sleep: clock.sleep))
}

extension Date {
    static func at(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
}

/// Polls every millisecond for up to fifteen seconds, which a loaded simulator needs; a passing check returns at once.
func waitUntil(isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}
