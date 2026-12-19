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

    init(accountID: String, oauth: OAuthClient, tokenStore: any TokenStore, transport: any HTTPTransport, cache: MailCache, limit: Int, pacing: RequestPacer.Settings, now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.accountID = accountID
        tokens = AccessTokenProvider(accountID: accountID, oauth: oauth, store: tokenStore)
        client = GmailClient(transport: transport, tokens: tokens, retry: RetryPolicy(sleep: sleep), pacer: RequestPacer(settings: pacing, now: now, sleep: sleep))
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
    public let outbox: Outbox
    public let contacts: ContactsService
    public let passwords: any SMTPPasswordStore
    public let drafts: DraftSync
    public let unsubscriber: Unsubscriber
    /// Live pull request state; nil in tests and demo mode unless given.
    public let liveRefresher: LensLiveRefresher?
    public let bitbucketCredentials: (any BitbucketCredentialStore)?
    #if os(macOS)
    /// Quick Claude calls; nil in tests and demo mode unless given.
    public let claude: ClaudeRunner?
    #endif
    private let config = Locked(AppConfig())
    private let liveSources: LiveSources?
    private let liveClients = Locked(LiveClients(bitbucket: nil, github: nil))
    /// Demo mode only: makes the fake server receive a new message.
    public let simulateNewMail: (@Sendable () -> Void)?
    private let state: Locked<[String: AccountService]>
    private let bodyLimit = Locked(200 * 1_048_576)
    private let remoteImages = Locked(true)
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    /// `now` and `sleep` drive Gmail request pacing and retries; tests pass a virtual clock's.
    public init(cache: MailCache, transport: any HTTPTransport, tokenStore: any TokenStore, oauth: OAuthConfiguration, smtp: any SMTPTransport = NetworkSMTPTransport(), passwords: any SMTPPasswordStore = KeychainSMTPPasswordStore(), appleContacts: any AppleContactsSource = SystemContactsSource(), isDemo: Bool = false, simulateNewMail: (@Sendable () -> Void)? = nil, webTransport: (any HTTPTransport)? = nil, live: LiveSources? = nil, claudeCLI: (any ClaudeCLIProvider)? = nil, now: @escaping @Sendable () -> Date = { .now }, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.now = now
        self.sleep = sleep
        self.simulateNewMail = simulateNewMail
        self.cache = cache
        self.transport = transport
        self.tokenStore = tokenStore
        self.oauth = OAuthClient(configuration: oauth, transport: transport)
        self.isDemo = isDemo
        let state = Locked<[String: AccountService]>([:])
        self.state = state
        let clients: @Sendable (String) -> GmailClient? = { id in state.withLock { $0[id]?.client.with(priority: .interactive) } }
        actions = ActionQueue(cache: cache, clients: { id in state.withLock { $0[id]?.client } })
        let config = config
        self.passwords = passwords
        outbox = Outbox(cache: cache, clients: clients, smtp: smtp, passwords: passwords, servers: { name in config.withLock { $0.smtp[name] } })
        drafts = DraftSync(clients: clients)
        unsubscriber = Unsubscriber(cache: cache, transport: webTransport ?? URLSessionTransport(session: URLSession(configuration: .ephemeral)), outbox: outbox, now: now)
        contacts = ContactsService(cache: cache, transport: transport, appleContacts: appleContacts)
        bitbucketCredentials = live?.bitbucketCredentials
        #if os(macOS)
        claude = (claudeCLI as? any ClaudeCLI).map { cli in ClaudeRunner(cli: cli, cache: cache, settings: { config.withLock { $0.ai } }, now: now) }
        #endif
        liveSources = live
        let liveClients = liveClients
        if let live {
            liveClients.withLock { $0 = LiveClients(bitbucket: Self.bitbucketClient(live, AppConfig.Bitbucket()), github: Self.githubClient(live, AppConfig.GitHub())) }
        }
        liveRefresher = live.map { _ in LensLiveRefresher(cache: cache, clients: { liveClients.withLock { $0 } }, now: now) }
    }

    /// Config tokens first; the Mac falls back to the Keychain item.
    private static func bitbucketClient(_ live: LiveSources, _ config: AppConfig.Bitbucket) -> BitbucketClient? {
        if let login = config.credentials {
            return BitbucketClient(transport: live.transport, credentials: MemoryBitbucketCredentialStore(login), fromConfig: true)
        }
        return live.bitbucketCredentials.map { BitbucketClient(transport: live.transport, credentials: $0) }
    }

    /// The config token over HTTPS first; the Mac falls back to `gh`.
    private static func githubClient(_ live: LiveSources, _ config: AppConfig.GitHub) -> GitHubClient? {
        if let token = config.token {
            return GitHubClient(transport: live.transport, token: token.value)
        }
        return live.gh.map { GitHubClient(runner: $0) }
    }

    /// Gmail clients for sending and drafts, at interactive priority.
    public var sendClients: @Sendable (String) -> GmailClient? {
        let state = state
        return { id in state.withLock { $0[id]?.client.with(priority: .interactive) } }
    }

    public func composeFactory(accounts: [AppConfig.Account]) -> ComposeFactory {
        ComposeFactory(accounts: accounts, clients: sendClients, bodies: bodyLoader)
    }

    /// The message's RFC 822 source as text; bytes that aren't UTF-8 are read as Latin-1.
    @concurrent public func rawSource(of message: CachedMessage) async throws -> String {
        guard let client = sendClients(message.accountID) else { throw AuthError.signInRequired }
        let data = try await client.rawMessage(id: message.messageID)
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// Returns the providers whose live state tokens changed.
    @discardableResult
    func setConfig(_ config: AppConfig) -> Set<LensProvider> {
        let old = self.config.withLock { old in
            defer { old = config }
            return old
        }
        guard let live = liveSources else { return [] }
        var changed: Set<LensProvider> = []
        if old.bitbucket != config.bitbucket { changed.insert(.bitbucket) }
        if old.github != config.github { changed.insert(.github) }
        liveClients.withLock { clients in
            if changed.contains(.bitbucket) { clients.bitbucket = Self.bitbucketClient(live, config.bitbucket) }
            if changed.contains(.github) { clients.github = Self.githubClient(live, config.github) }
        }
        return changed
    }

    public var currentConfig: AppConfig { config.withLock { $0 } }

    /// Refreshes contacts for the signed-in accounts in the background.
    func refreshContacts(_ config: AppConfig) {
        let signedIn = config.accounts.compactMap { account -> (AppConfig.Account, any AccessTokenSource)? in
            guard hasRefreshToken(account.id) else { return nil }
            return (account, service(for: account.id, limit: config.sync.recentMessages).tokens)
        }
        contacts.refresh(accounts: signedIn, config: config.contacts, all: config.accounts)
    }

    public static func live(clientID: String?) -> MailServices? {
        guard let configuration = OAuthConfiguration(clientID: clientID) else { return nil }
        do {
            let cache = try MailCache.onDisk(at: MailCache.defaultURL)
            return MailServices(cache: cache, transport: URLSessionTransport(), tokenStore: KeychainTokenStore(), oauth: configuration, live: .system, claudeCLI: systemClaudeCLI)
        } catch {
            Log.sync.error("Couldn't open the cache: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func service(for accountID: String, limit: Int) -> AccountService {
        state.withLock { services in
            if let existing = services[accountID] { return existing }
            let pacing = isDemo ? RequestPacer.Settings(unitsPerSecond: 1_000_000, burst: 1_000_000, maxInFlight: 16) : RequestPacer.Settings()
            let service = AccountService(accountID: accountID, oauth: oauth, tokenStore: tokenStore, transport: transport, cache: cache, limit: limit, pacing: pacing, now: now, sleep: sleep)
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

    func setLoadsRemoteImages(_ loads: Bool) {
        remoteImages.withLock { $0 = loads }
    }

    public var bodyLoader: BodyLoader {
        BodyLoader(
            cache: cache,
            clients: { [weak self] in self?.existingService(for: $0)?.client },
            limitBytes: { [bodyLimit] in bodyLimit.withLock { $0 } },
            loadsRemoteImages: { [remoteImages] in remoteImages.withLock { $0 } }
        )
    }

    func hasRefreshToken(_ accountID: String) -> Bool {
        ((try? tokenStore.refreshToken(for: accountID)) ?? nil) != nil
    }
}

/// Stands in for `ClaudeCLI`, which only the Mac has, in the shared initialiser.
public protocol ClaudeCLIProvider: Sendable {}

/// The installed `claude` CLI on the Mac; none on the iPhone.
var systemClaudeCLI: (any ClaudeCLIProvider)? {
    #if os(macOS)
    ProcessClaudeCLI()
    #else
    nil
    #endif
}

/// Where live pull request state comes from when config.toml has no tokens; the transport serves the config tokens too.
public struct LiveSources: Sendable {
    public var transport: any HTTPTransport
    public var bitbucketCredentials: (any BitbucketCredentialStore)?
    public var gh: (any GHRunner)?

    public init(transport: any HTTPTransport, bitbucketCredentials: (any BitbucketCredentialStore)?, gh: (any GHRunner)?) {
        self.transport = transport
        self.bitbucketCredentials = bitbucketCredentials
        self.gh = gh
    }

    /// The Mac adds the Keychain token and the installed `gh`; the iPhone has only config tokens.
    public static var system: LiveSources {
        let transport = URLSessionTransport(session: URLSession(configuration: .ephemeral))
        #if os(macOS)
        return LiveSources(transport: transport, bitbucketCredentials: KeychainBitbucketCredentialStore(), gh: ProcessGHRunner())
        #else
        return LiveSources(transport: transport, bitbucketCredentials: nil, gh: nil)
        #endif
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
