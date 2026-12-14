#if DEBUG
import Foundation

/// In-memory stand-in for the People API with sync tokens; other hosts go to `fallback`.
public final class FakePeopleServer: HTTPTransport, @unchecked Sendable {
    private struct Change {
        var version: Int
        var person: Person
    }

    private let lock = NSLock()
    private let fallback: (any HTTPTransport)?
    private var changes: [String: [ContactSource: [Change]]] = [:]
    private var version = 0
    private var expired: Set<String> = []
    private var forbidden: Set<String> = []
    private var log: [URLRequest] = []
    public var pageSize = 1000

    public init(fallback: (any HTTPTransport)? = nil) {
        self.fallback = fallback
    }

    public var requests: [URLRequest] { lock.withLock { log } }

    /// Adds, changes or (with `deleted`) removes a person for an account's source.
    public func put(_ person: Person, source: ContactSource, for email: String) {
        lock.withLock {
            version += 1
            changes[email, default: [:]][source, default: []].append(Change(version: version, person: person))
        }
    }

    public func expireSyncTokens() {
        lock.withLock { expired = Set((0 ... version).map { "v\($0)" }) }
    }

    public func forbidDirectory(for email: String) {
        lock.withLock { _ = forbidden.insert(email) }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.host == "people.googleapis.com" else {
            guard let fallback else { throw URLError(.cannotFindHost) }
            return try await fallback.send(request)
        }
        return lock.withLock { handle(request) }
    }

    private func handle(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        log.append(request)
        let url = request.url!
        guard let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer access-") else { return respond(url, 401, ["error": ["code": 401, "message": "No token"]]) }
        let email = String(header.dropFirst("Bearer access-".count))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value }
        let source: ContactSource
        let key: String
        switch url.path {
        case "/v1/people/me/connections": (source, key) = (.saved, "connections")
        case "/v1/otherContacts": (source, key) = (.other, "otherContacts")
        case "/v1/people:listDirectoryPeople":
            if forbidden.contains(email) { return respond(url, 403, ["error": ["code": 403, "message": "Directory sharing is off"]]) }
            (source, key) = (.directory, "people")
        default: return respond(url, 404, ["error": ["code": 404, "message": "Not found"]])
        }
        let log = changes[email]?[source] ?? []
        var people: [Person]
        if let token = value("syncToken") {
            if expired.contains(token) { return respond(url, 410, ["error": ["code": 410, "message": "Sync token is expired"]]) }
            let since = Int(token.dropFirst()) ?? 0
            var latest: [String: Person] = [:]
            for change in log where change.version > since { latest[change.person.resourceName] = change.person }
            people = latest.values.sorted { $0.resourceName < $1.resourceName }
        } else {
            var latest: [String: Person] = [:]
            for change in log { latest[change.person.resourceName] = change.person }
            people = latest.values.filter { !$0.isDeleted }.sorted { $0.resourceName < $1.resourceName }
        }
        let start = Int(value("pageToken") ?? "0") ?? 0
        let end = min(start + pageSize, people.count)
        let page = start < end ? Array(people[start ..< end]) : []
        var body: [String: Any] = [key: page.map { person -> [String: Any] in
            var json: [String: Any] = ["resourceName": person.resourceName]
            if person.isDeleted { json["metadata"] = ["deleted": true] }
            if let names = person.names { json["names"] = names.map { ["displayName": $0.displayName ?? ""] } }
            if let emails = person.emailAddresses { json["emailAddresses"] = emails.map { ["value": $0.value ?? ""] } }
            return json
        }]
        if end < people.count { body["nextPageToken"] = String(end) } else { body["nextSyncToken"] = "v\(version)" }
        return respond(url, 200, body)
    }

    private func respond(_ url: URL, _ status: Int, _ body: [String: Any]) -> (Data, HTTPURLResponse) {
        ((try? JSONSerialization.data(withJSONObject: body)) ?? Data(), HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!)
    }
}
#endif
