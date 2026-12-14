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

func fakeAccount(_ server: FakeGmailServer, email: String = "me@example.com") -> GmailClient {
    server.addAccount(email)
    server.issueRefreshToken(for: email)
    return GmailClient(transport: server, tokens: StaticToken(token: "access-\(email)"), retry: RetryPolicy(sleep: { _ in }))
}

extension Date {
    static func at(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
}
