import Foundation

public enum PubSubError: Error, Equatable, Sendable {
    case notFound(String)
    case alreadyExists
    case permissionDenied(String)
    case http(status: Int, message: String)
    case decoding(String)
}

extension PubSubError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound(let message): "Pub/Sub couldn't find it (\(message))."
        case .alreadyExists: "It already exists in Pub/Sub."
        case .permissionDenied(let message): "Pub/Sub refused permission: \(message)"
        case .http(let status, let message): "Pub/Sub returned \(status): \(message)"
        case .decoding(let detail): "Pub/Sub sent a response Letterbox couldn't read (\(detail))."
        }
    }
}

/// Any JSON value, so an IAM policy round-trips without dropping fields Letterbox doesn't know about.
public enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            if value == value.rounded(), abs(value) < 1e15 { try container.encode(Int64(value)) } else { try container.encode(value) }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var array: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}

public struct PubSubMessage: Codable, Equatable, Sendable {
    public var data: String?
    public var messageId: String?
    public var publishTime: String?

    public init(data: String?, messageId: String? = nil, publishTime: String? = nil) {
        self.data = data
        self.messageId = messageId
        self.publishTime = publishTime
    }
}

public struct ReceivedMessage: Codable, Equatable, Sendable {
    public var ackId: String
    public var message: PubSubMessage

    public init(ackId: String, message: PubSubMessage) {
        self.ackId = ackId
        self.message = message
    }
}

struct PullResponse: Codable {
    var receivedMessages: [ReceivedMessage]?
}

struct GoogleErrorBody: Decodable {
    struct Inner: Decodable {
        var code: Int?
        var message: String?
        var status: String?
    }
    var error: Inner
}

/// Hand-written Cloud Pub/Sub REST client, used with the personal account's token.
public struct PubSubClient: Sendable {
    public static let baseURL = "https://pubsub.googleapis.com/v1/"

    private let transport: any HTTPTransport
    private let tokens: any AccessTokenSource
    public var pullTimeout: TimeInterval

    public init(transport: any HTTPTransport, tokens: any AccessTokenSource, pullTimeout: TimeInterval = 100) {
        self.transport = transport
        self.tokens = tokens
        self.pullTimeout = pullTimeout
    }

    public func getTopic(_ topic: String) async throws {
        _ = try await send("GET", topic)
    }

    public func createTopic(_ topic: String) async throws {
        _ = try await send("PUT", topic, body: [String: String]())
    }

    public func getSubscription(_ subscription: String) async throws {
        _ = try await send("GET", subscription)
    }

    public func createSubscription(_ subscription: String, topic: String, ackDeadlineSeconds: Int = 60, retention: String = "86400s") async throws {
        let body: [String: JSONValue] = [
            "topic": .string(topic),
            "ackDeadlineSeconds": .number(Double(ackDeadlineSeconds)),
            "messageRetentionDuration": .string(retention),
        ]
        _ = try await send("PUT", subscription, body: body)
    }

    public func getIAMPolicy(_ resource: String) async throws -> JSONValue {
        try decode(try await send("GET", "\(resource):getIamPolicy"))
    }

    public func setIAMPolicy(_ resource: String, policy: JSONValue) async throws {
        _ = try await send("POST", "\(resource):setIamPolicy", body: ["policy": policy])
    }

    /// Waits (Google holds the request open) until messages arrive or the server gives up and returns none.
    public func pull(_ subscription: String, maxMessages: Int = 100) async throws -> [ReceivedMessage] {
        let data = try await send("POST", "\(subscription):pull", body: ["maxMessages": maxMessages], timeout: pullTimeout)
        let response: PullResponse = try decode(data)
        return response.receivedMessages ?? []
    }

    public func acknowledge(_ subscription: String, ackIDs: [String]) async throws {
        guard !ackIDs.isEmpty else { return }
        _ = try await send("POST", "\(subscription):acknowledge", body: ["ackIds": ackIDs])
    }

    func request(_ method: String, _ path: String, body: (any Encodable)?, timeout: TimeInterval?) -> URLRequest {
        var request = URLRequest(url: URL(string: Self.baseURL + path)!)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let timeout { request.timeoutInterval = timeout }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(body)
        }
        return request
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw PubSubError.decoding("\(T.self): \(error)")
        }
    }

    private func send(_ method: String, _ path: String, body: (any Encodable)? = nil, timeout: TimeInterval? = nil) async throws -> Data {
        let base = request(method, path, body: body, timeout: timeout)
        var refreshed = false
        while true {
            var request = base
            request.setValue("Bearer \(try await tokens.accessToken())", forHTTPHeaderField: "Authorization")
            let (data, response) = try await transport.send(request)
            let error = try? JSONDecoder().decode(GoogleErrorBody.self, from: data)
            let message = error?.error.message ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            switch response.statusCode {
            case 200 ..< 300: return data
            case 401 where !refreshed:
                refreshed = true
                await tokens.invalidate()
            case 401: throw AuthError.signInRequired
            case 403: throw PubSubError.permissionDenied(message)
            case 404: throw PubSubError.notFound(message)
            case 409: throw PubSubError.alreadyExists
            default: throw PubSubError.http(status: response.statusCode, message: message)
            }
        }
    }
}
