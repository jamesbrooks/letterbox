import Foundation

public protocol WebAuthenticator: Sendable {
    @MainActor func authenticate(url: URL, callbackScheme: String) async throws -> URL
}

/// One account's token provider, Gmail client, sync engine and coalescing scheduler.
public final class AccountService: Sendable {
    public let accountID: String
    public let tokens: AccessTokenProvider
    public let client: GmailClient
    public let engine: SyncEngine

    init(accountID: String, oauth: OAuthClient, tokenStore: any TokenStore, transport: any HTTPTransport, cache: MailCache, limit: Int, pacing: RequestPacer.Settings) {
        self.accountID = accountID
        tokens = AccessTokenProvider(accountID: accountID, oauth: oauth, store: tokenStore)
        client = GmailClient(transport: transport, tokens: tokens, pacer: RequestPacer(settings: pacing))
        engine = SyncEngine(accountID: accountID, client: client, cache: cache, limit: limit)
    }
}

/// Everything the stores need to talk to Google and the cache, injectable for tests and demo mode.
public final class MailServices: Sendable {
    public let cache: MailCache
    public let transport: any HTTPTransport
    public let tokenStore: any TokenStore
    public let oauth: OAuthClient
    public let isDemo: Bool
    public let actions: ActionQueue
    /// Demo mode only: makes the fake server receive a new message.
    public let simulateNewMail: (@Sendable () -> Void)?
    private let state: Locked<[String: AccountService]>
    private let bodyLimit = Locked(200 * 1_048_576)

    public init(cache: MailCache, transport: any HTTPTransport, tokenStore: any TokenStore, oauth: OAuthConfiguration, isDemo: Bool = false, simulateNewMail: (@Sendable () -> Void)? = nil) {
        self.simulateNewMail = simulateNewMail
        self.cache = cache
        self.transport = transport
        self.tokenStore = tokenStore
        self.oauth = OAuthClient(configuration: oauth, transport: transport)
        self.isDemo = isDemo
        let state = Locked<[String: AccountService]>([:])
        self.state = state
        actions = ActionQueue(cache: cache, clients: { id in state.withLock { $0[id]?.client } })
    }

    public static func live(clientID: String?) -> MailServices? {
        guard let configuration = OAuthConfiguration(clientID: clientID) else { return nil }
        do {
            let cache = try MailCache.onDisk(at: MailCache.defaultURL)
            return MailServices(cache: cache, transport: URLSessionTransport(), tokenStore: KeychainTokenStore(), oauth: configuration)
        } catch {
            Log.sync.error("Couldn't open the cache: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func service(for accountID: String, limit: Int) -> AccountService {
        state.withLock { services in
            if let existing = services[accountID] { return existing }
            let pacing = isDemo ? RequestPacer.Settings(unitsPerSecond: 1_000_000, burst: 1_000_000, maxInFlight: 16) : RequestPacer.Settings()
            let service = AccountService(accountID: accountID, oauth: oauth, tokenStore: tokenStore, transport: transport, cache: cache, limit: limit, pacing: pacing)
            services[accountID] = service
            return service
        }
    }

    func existingService(for accountID: String) -> AccountService? {
        state.withLock { $0[accountID] }
    }

    func setBodyLimit(megabytes: Int) {
        bodyLimit.withLock { $0 = max(megabytes, 1) * 1_048_576 }
    }

    public var bodyLoader: BodyLoader {
        BodyLoader(cache: cache, clients: { [weak self] in self?.existingService(for: $0)?.client }, limitBytes: { [bodyLimit] in bodyLimit.withLock { $0 } })
    }

    func hasRefreshToken(_ accountID: String) -> Bool {
        ((try? tokenStore.refreshToken(for: accountID)) ?? nil) != nil
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
