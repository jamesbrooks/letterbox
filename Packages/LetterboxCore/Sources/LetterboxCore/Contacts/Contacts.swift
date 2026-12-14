import Foundation
import GRDB

public struct StoredContact: Codable, Sendable, Equatable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "contact"

    public var accountID: String
    public var source: ContactSource
    public var resourceName: String
    public var name: String?
    public var address: String

    public init(accountID: String, source: ContactSource, resourceName: String, name: String?, address: String) {
        self.accountID = accountID
        self.source = source
        self.resourceName = resourceName
        self.name = name
        self.address = address
    }
}

struct ContactSyncRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "contactSync"
    var accountID: String
    var source: ContactSource
    var syncToken: String?
    var refreshedAt: Date?
}

extension MailCache {
    static func createContacts(_ db: Database) throws {
        try db.create(table: "contact") { t in
            t.column("accountID", .text).notNull()
            t.column("source", .text).notNull()
            t.column("resourceName", .text).notNull()
            t.column("name", .text)
            t.column("address", .text).notNull()
            t.primaryKey(["accountID", "source", "resourceName", "address"])
        }
        try db.create(table: "contactSync") { t in
            t.column("accountID", .text).notNull()
            t.column("source", .text).notNull()
            t.column("syncToken", .text)
            t.column("refreshedAt", .datetime)
            t.primaryKey(["accountID", "source"])
        }
    }

    public func contacts() throws -> [StoredContact] {
        try writer.read { db in try StoredContact.fetchAll(db) }
    }

    func contactSyncToken(accountID: String, source: ContactSource) throws -> String? {
        try writer.read { db in try ContactSyncRecord.fetchOne(db, key: ["accountID": accountID, "source": source.rawValue])?.syncToken }
    }

    func contactRefreshedAt(accountID: String, source: ContactSource) throws -> Date? {
        try writer.read { db in try ContactSyncRecord.fetchOne(db, key: ["accountID": accountID, "source": source.rawValue])?.refreshedAt }
    }

    /// Stores one sync's people: a full sync replaces the source, an incremental one updates or removes each person.
    func storePeople(_ people: [Person], accountID: String, source: ContactSource, full: Bool, syncToken: String?, at date: Date) throws {
        try writer.write { db in
            let scope = StoredContact.filter(Column("accountID") == accountID && Column("source") == source.rawValue)
            if full { try scope.deleteAll(db) }
            for person in people {
                if !full { try scope.filter(Column("resourceName") == person.resourceName).deleteAll(db) }
                guard !person.isDeleted else { continue }
                let name = person.names?.compactMap(\.displayName).first { !$0.isEmpty }
                for address in Set((person.emailAddresses ?? []).compactMap { $0.value?.trimmingCharacters(in: .whitespaces).lowercased() }) where address.contains("@") {
                    try StoredContact(accountID: accountID, source: source, resourceName: person.resourceName, name: name, address: address).save(db)
                }
            }
            try ContactSyncRecord(accountID: accountID, source: source, syncToken: syncToken, refreshedAt: date).save(db)
        }
    }

    func replaceAppleContacts(_ contacts: [StoredContact]) throws {
        try writer.write { db in
            try StoredContact.filter(Column("source") == ContactSource.apple.rawValue).deleteAll(db)
            for contact in contacts { try contact.save(db) }
        }
    }

    /// People James wrote to and people who wrote to him, from cached mail, with counts and latest dates.
    public func correspondents() throws -> (sentTo: [Correspondent], received: [Correspondent]) {
        try writer.read { db in
            var sent: [String: Correspondent] = [:]
            var received: [String: Correspondent] = [:]
            let rows = try Row.fetchCursor(db, sql: "SELECT labelIDs, \"to\", cc, fromName, fromAddress, date FROM message")
            let decoder = JSONDecoder()
            while let row = try rows.next() {
                let labels = (try? decoder.decode([String].self, from: Data((row["labelIDs"] as String).utf8))) ?? []
                if labels.contains("SPAM") || labels.contains("TRASH") || labels.contains("DRAFT") { continue }
                let date: Date = row["date"]
                if labels.contains("SENT") {
                    for column in ["to", "cc"] {
                        let list = (try? decoder.decode([EmailAddress].self, from: Data((row[column] as String).utf8))) ?? []
                        for address in list { Correspondent.add(address, date: date, to: &sent) }
                    }
                } else {
                    let address: String = row["fromAddress"]
                    guard !address.isEmpty else { continue }
                    let name: String = row["fromName"]
                    Correspondent.add(EmailAddress(name: name == address ? nil : name, address: address), date: date, to: &received)
                }
            }
            return (Array(sent.values), Array(received.values))
        }
    }
}

public struct Correspondent: Sendable, Equatable {
    public var address: EmailAddress
    public var count: Int
    public var latest: Date

    public init(address: EmailAddress, count: Int, latest: Date) {
        self.address = address
        self.count = count
        self.latest = latest
    }

    static func add(_ address: EmailAddress, date: Date, to map: inout [String: Correspondent]) {
        let key = address.address.lowercased()
        guard key.contains("@") else { return }
        if var existing = map[key] {
            existing.count += 1
            if date > existing.latest {
                existing.latest = date
                if let name = address.name, !name.isEmpty { existing.address.name = name }
            }
            map[key] = existing
        } else {
            map[key] = Correspondent(address: EmailAddress(name: address.name, address: key), count: 1, latest: date)
        }
    }
}

/// Syncs Google contacts for one account: saved, other and (optionally) the directory, each with its own sync token.
public struct ContactSync: Sendable {
    let cache: MailCache
    let now: @Sendable () -> Date
    let pause: @Sendable () async throws -> Void

    public init(cache: MailCache, now: @escaping @Sendable () -> Date = { .now }, pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }) {
        self.cache = cache
        self.now = now
        self.pause = pause
    }

    public func refresh(accountID: String, client: PeopleClient, includeDirectory: Bool) async throws {
        try await refresh(.saved, accountID: accountID, client: client)
        try await refresh(.other, accountID: accountID, client: client)
        guard includeDirectory else { return }
        do {
            try await refresh(.directory, accountID: accountID, client: client)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.contacts.info("Directory unavailable for \(accountID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    func refresh(_ source: ContactSource, accountID: String, client: PeopleClient) async throws {
        let token = try cache.contactSyncToken(accountID: accountID, source: source)
        do {
            try await fetch(source, accountID: accountID, client: client, syncToken: token)
        } catch PeopleError.syncTokenExpired where token != nil {
            Log.contacts.info("Sync token for \(source.rawValue, privacy: .public) expired; fetching everything")
            try await fetch(source, accountID: accountID, client: client, syncToken: nil)
        }
    }

    private func fetch(_ source: ContactSource, accountID: String, client: PeopleClient, syncToken: String?) async throws {
        var people: [Person] = []
        var pageToken: String?
        var nextSync: String?
        repeat {
            if pageToken != nil { try await pause() }
            let page = try await client.page(source, syncToken: syncToken, pageToken: pageToken)
            people += page.people
            pageToken = page.nextPageToken
            nextSync = page.nextSyncToken ?? nextSync
        } while pageToken != nil
        try cache.storePeople(people, accountID: accountID, source: source, full: syncToken == nil, syncToken: nextSync, at: now())
        Log.contacts.info("Stored \(people.count) \(source.rawValue, privacy: .public) contacts for \(accountID, privacy: .public)")
    }
}

/// Merged, deduplicated recipient suggestions, ranked: people James wrote to, then recent senders, then everyone else.
public struct ContactIndex: Sendable {
    public struct Entry: Sendable, Equatable {
        public var address: EmailAddress
        var tier: Int
        var score: Double
        var keys: [String]
    }

    public static let empty = ContactIndex(entries: [])
    public let entries: [Entry]

    init(entries: [Entry]) {
        self.entries = entries
    }

    public static func build(contacts: [StoredContact], sentTo: [Correspondent], received: [Correspondent], isMine: (String) -> Bool, now: Date = .now) -> ContactIndex {
        let sourceRank: [ContactSource: Int] = [.saved: 0, .apple: 1, .directory: 2, .other: 3]
        var names: [String: (String, Int)] = [:]
        var known = Set<String>()
        for contact in contacts {
            let key = contact.address.lowercased()
            known.insert(key)
            guard let name = contact.name, !name.isEmpty else { continue }
            let rank = sourceRank[contact.source] ?? 9
            if names[key].map({ rank < $0.1 }) ?? true { names[key] = (name, rank) }
        }
        let sent = Dictionary(sentTo.map { ($0.address.address.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let got = Dictionary(received.map { ($0.address.address.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let all = known.union(sent.keys).union(got.keys).filter { !isMine($0) }
        let recentCutoff = now.addingTimeInterval(-90 * 86400)
        let entries = all.map { key -> Entry in
            let name = names[key]?.0 ?? sent[key]?.address.name ?? got[key]?.address.name
            let tier: Int
            let score: Double
            if let wrote = sent[key] {
                tier = 0
                score = Double(wrote.count) / (1 + max(now.timeIntervalSince(wrote.latest), 0) / (30 * 86400))
            } else if let from = got[key], from.latest >= recentCutoff {
                tier = 1
                score = from.latest.timeIntervalSince1970
            } else {
                tier = 2
                score = (known.contains(key) ? 1 : 0) + Double(got[key]?.count ?? 0) / 1000
            }
            let address = EmailAddress(name: name, address: key)
            return Entry(address: address, tier: tier, score: score, keys: Self.keys(for: address))
        }
        return ContactIndex(entries: entries.sorted { ($0.tier, -$0.score, $0.address.address) < ($1.tier, -$1.score, $1.address.address) })
    }

    static func keys(for address: EmailAddress) -> [String] {
        var keys = [address.address]
        let parts = address.address.split(separator: "@")
        if parts.count == 2 { keys.append(String(parts[1])) }
        if let name = address.name?.lowercased(), !name.isEmpty {
            keys.append(name)
            keys += name.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "." }).map(String.init)
        }
        return keys.map { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }
    }

    /// Matches the start of the address, its domain, the name or any word of the name.
    public func suggestions(for query: String, excluding: Set<String> = [], limit: Int = 12) -> [EmailAddress] {
        let needle = query.trimmingCharacters(in: .whitespaces).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        guard !needle.isEmpty else { return [] }
        var result: [EmailAddress] = []
        for entry in entries where !excluding.contains(entry.address.address) {
            if entry.keys.contains(where: { $0.hasPrefix(needle) }) {
                result.append(entry.address)
                if result.count == limit { break }
            }
        }
        return result
    }
}
