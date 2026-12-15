import Contacts
import Foundation

/// Apple Contacts as suggestion entries; nil when access isn't granted.
public protocol AppleContactsSource: Sendable {
    func contacts() async throws -> [StoredContact]?
}

/// The Contacts framework, asking for access the first time.
public struct SystemContactsSource: AppleContactsSource {
    public init() {}

    public func contacts() async throws -> [StoredContact]? {
        let store = CNContactStore()
        guard try await store.requestAccess(for: .contacts) else { return nil }
        let request = CNContactFetchRequest(keysToFetch: [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey, CNContactEmailAddressesKey, CNContactIdentifierKey] as [CNKeyDescriptor])
        var contacts: [StoredContact] = []
        try store.enumerateContacts(with: request) { contact, _ in
            let name = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            for email in contact.emailAddresses {
                contacts.append(StoredContact(accountID: "apple", source: .apple, resourceName: contact.identifier, name: name.isEmpty ? contact.organizationName : name, address: (email.value as String).lowercased()))
            }
        }
        return contacts
    }
}

/// Keeps the suggestion index: Google contacts refreshed in the background, correspondents from the cache, Apple Contacts if allowed.
public final class ContactsService: Sendable {
    static let refreshInterval: TimeInterval = 6 * 3600

    private let cache: MailCache
    private let transport: any HTTPTransport
    private let appleContacts: any AppleContactsSource
    private let index = Locked(ContactIndex.empty)
    private let refreshing = Locked<Task<Void, Never>?>(nil)
    /// The index is built the first time a compose window needs it, not at launch.
    private let wanted = Locked(false)

    init(cache: MailCache, transport: any HTTPTransport, appleContacts: any AppleContactsSource) {
        self.cache = cache
        self.transport = transport
        self.appleContacts = appleContacts
    }

    public func suggestions(for query: String, excluding: Set<String> = [], limit: Int = 12) -> [EmailAddress] {
        index.withLock { $0 }.suggestions(for: query, excluding: excluding, limit: limit)
    }

    /// Rebuilds the index from what's stored; cheap enough to run each time a compose window opens.
    @concurrent public func rebuild(accounts: [AppConfig.Account]) async {
        wanted.withLock { $0 = true }
        await build(accounts: accounts)
    }

    @concurrent private func build(accounts: [AppConfig.Account]) async {
        do {
            let contacts = try cache.contacts()
            let (sent, received) = try cache.correspondents()
            let built = ContactIndex.build(contacts: contacts, sentTo: sent, received: received, isMine: { ReplyRules.isMine($0, accounts: accounts) })
            index.withLock { $0 = built }
        } catch {
            Log.contacts.error("Couldn't build suggestions: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Refreshes Google (and Apple) contacts that are older than six hours, one request at a time, then rebuilds.
    func refresh(accounts: [(AppConfig.Account, any AccessTokenSource)], config: AppConfig.Contacts, all: [AppConfig.Account], force: Bool = false) {
        let cache = cache
        let transport = transport
        let appleContacts = appleContacts
        let task = Task.detached(priority: .background) { [weak self] in
            let sync = ContactSync(cache: cache)
            for (account, tokens) in accounts {
                let stale = force || ((try? cache.contactRefreshedAt(accountID: account.id, source: .saved)) ?? nil).map { Date.now.timeIntervalSince($0) > Self.refreshInterval } ?? true
                guard stale, !Task.isCancelled else { continue }
                let domain = account.gmail.split(separator: "@").last.map { $0.lowercased() } ?? ""
                let directory = config.workDirectory && domain != "gmail.com" && domain != "googlemail.com"
                do {
                    try await sync.refresh(accountID: account.id, client: PeopleClient(transport: transport, tokens: tokens), includeDirectory: directory)
                } catch {
                    Log.contacts.error("Contacts refresh for \(account.id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
            }
            if config.appleContacts { await Self.loadAppleContacts(from: appleContacts, cache: cache) }
            if self?.wanted.withLock({ $0 }) == true { await self?.build(accounts: all) }
        }
        refreshing.withLock { previous in
            previous?.cancel()
            previous = task
        }
    }

    private static func loadAppleContacts(from source: any AppleContactsSource, cache: MailCache) async {
        do {
            guard let contacts = try await source.contacts() else { return }
            try cache.replaceAppleContacts(contacts)
        } catch {
            Log.contacts.info("Apple Contacts unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }
}
