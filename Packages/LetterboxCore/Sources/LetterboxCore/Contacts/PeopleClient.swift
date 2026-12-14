import Foundation

public enum ContactSource: String, Codable, Sendable, CaseIterable {
    /// Google contacts James saved.
    case saved
    /// Gmail's auto-saved "Other contacts".
    case other
    /// The Workspace directory.
    case directory
    case apple
}

public struct Person: Codable, Sendable, Equatable {
    public struct Metadata: Codable, Sendable, Equatable {
        public var deleted: Bool?
    }

    public struct Name: Codable, Sendable, Equatable {
        public var displayName: String?
    }

    public struct Email: Codable, Sendable, Equatable {
        public var value: String?
    }

    public var resourceName: String
    public var metadata: Metadata?
    public var names: [Name]?
    public var emailAddresses: [Email]?

    public init(resourceName: String, name: String?, emails: [String], deleted: Bool = false) {
        self.resourceName = resourceName
        metadata = deleted ? Metadata(deleted: true) : nil
        names = name.map { [Name(displayName: $0)] }
        emailAddresses = emails.map { Email(value: $0) }
    }

    public var isDeleted: Bool { metadata?.deleted ?? false }
}

/// One page of people plus the tokens for the next page or the next sync.
public struct PeoplePage: Sendable, Equatable {
    public var people: [Person]
    public var nextPageToken: String?
    public var nextSyncToken: String?
}

public enum PeopleError: Error, Equatable, Sendable {
    /// The sync token is too old; start again without one.
    case syncTokenExpired
    case forbidden(String)
    case http(status: Int, message: String)
}

/// A small People API client: saved contacts, other contacts and the directory, each with sync tokens.
public struct PeopleClient: Sendable {
    public static let baseURL = URL(string: "https://people.googleapis.com/v1/")!

    private let transport: any HTTPTransport
    private let tokens: any AccessTokenSource
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(transport: any HTTPTransport, tokens: any AccessTokenSource, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.transport = transport
        self.tokens = tokens
        self.sleep = sleep
    }

    public func page(_ source: ContactSource, syncToken: String?, pageToken: String?) async throws -> PeoplePage {
        var query = [URLQueryItem(name: "pageSize", value: "1000"), URLQueryItem(name: "requestSyncToken", value: "true")]
        if let syncToken { query.append(URLQueryItem(name: "syncToken", value: syncToken)) }
        if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        let path: String
        switch source {
        case .saved:
            path = "people/me/connections"
            query.append(URLQueryItem(name: "personFields", value: "names,emailAddresses,metadata"))
        case .other:
            path = "otherContacts"
            query.append(URLQueryItem(name: "readMask", value: "names,emailAddresses,metadata"))
        case .directory:
            path = "people:listDirectoryPeople"
            query.append(URLQueryItem(name: "readMask", value: "names,emailAddresses,metadata"))
            query.append(URLQueryItem(name: "sources", value: "DIRECTORY_SOURCE_TYPE_DOMAIN_PROFILE"))
        case .apple:
            return PeoplePage(people: [], nextPageToken: nil, nextSyncToken: nil)
        }
        let data = try await get(path, query)
        let response = try JSONDecoder().decode(PeopleResponse.self, from: data)
        return PeoplePage(people: response.connections ?? response.otherContacts ?? response.people ?? [], nextPageToken: response.nextPageToken, nextSyncToken: response.nextSyncToken)
    }

    private func get(_ path: String, _ query: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: Self.baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        components.queryItems = query
        var refreshed = false
        var attempt = 0
        while true {
            var request = URLRequest(url: components.url!)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(try await tokens.accessToken())", forHTTPHeaderField: "Authorization")
            let (data, response) = try await transport.send(request)
            let message = (try? JSONDecoder().decode(GmailErrorBody.self, from: data))?.error.message ?? ""
            switch response.statusCode {
            case 200 ..< 300:
                return data
            case 401 where !refreshed:
                refreshed = true
                await tokens.invalidate()
            case 401:
                throw AuthError.signInRequired
            case 410:
                throw PeopleError.syncTokenExpired
            case 400 where message.localizedCaseInsensitiveContains("sync token") || message.contains("EXPIRED_SYNC_TOKEN"):
                throw PeopleError.syncTokenExpired
            case 403:
                throw PeopleError.forbidden(message)
            case let status where [429, 500, 502, 503].contains(status) && attempt < 3:
                attempt += 1
                try await sleep(min(pow(2, Double(attempt)) * 5, 60))
            default:
                throw PeopleError.http(status: response.statusCode, message: message)
            }
        }
    }
}

struct PeopleResponse: Codable {
    var connections: [Person]?
    var otherContacts: [Person]?
    var people: [Person]?
    var nextPageToken: String?
    var nextSyncToken: String?
}
