import Foundation
import Testing
@testable import LetterboxCore

/// Transport that waits a little on each request, so tests can watch state while a sync runs.
struct SlowTransport: HTTPTransport {
    let base: FakeGmailServer
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await Task.sleep(for: .milliseconds(4))
        return try await base.send(request)
    }
}

@MainActor
struct AccountStateTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()

    var config: AppConfig {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        return config
    }

    init() throws {
        server.addAccount("me@example.com")
        server.seed((0 ..< 30).map { FakeGmailServer.Message(id: "m\($0)", date: .now.addingTimeInterval(Double(-$0 * 60))) }, to: "me@example.com")
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
    }

    @Test func foldersComeFromTheCacheBeforeAnyNetwork() async throws {
        let cache = try MailCache.inMemory()
        try cache.replaceLabels(FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_1", name: "Receipts")], for: "personal")
        server.isOffline = true
        let pacing = VirtualClock()
        let store = MailStore(services: MailServices(cache: cache, transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep))
        store.apply(config)
        var labels: [GmailLabel] = []
        for _ in 0 ..< 200 {
            labels = store.accounts.first?.labels ?? []
            if !labels.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(labels.contains { $0.name == "Receipts" })
    }

    @Test func spinnerShowsOnlyForAnActiveSyncNotTheFirstFill() async throws {
        let cache = try MailCache.inMemory()
        let pacing = VirtualClock()
        let services = MailServices(cache: cache, transport: SlowTransport(base: server), tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        let store = MailStore(services: services)
        store.apply(config)
        var seen: [AccountStatus] = []
        func watch(until done: (AccountStatus) -> Bool) async throws {
            for _ in 0 ..< 2000 {
                let status = store.accounts[0].status
                if seen.last != status { seen.append(status) }
                if done(status) { return }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        try await watch { $0 == .ready && seen.count > 1 }
        #expect(seen.contains { if case .filling = $0 { true } else { false } })
        #expect(!seen.contains(.syncing))
        #expect(store.accounts[0].status == .ready)

        seen = []
        store.syncAll()
        try await watch { $0 == .ready && seen.count > 1 }
        #expect(seen.contains(.syncing))
        #expect(!seen.contains { if case .filling = $0 { true } else { false } })
    }
}
