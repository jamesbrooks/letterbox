#if DEBUG
import Foundation

/// In-memory stand-in for Cloud Pub/Sub's REST API, for tests and demo mode; other hosts go to `fallback`.
public final class FakePubSubServer: HTTPTransport, @unchecked Sendable {
    public struct Subscription: Equatable, Sendable {
        public var topic: String
        public var ackDeadlineSeconds: Int
        public var retention: String
    }

    private struct Failure {
        var pathContains: String
        var status: Int
        var message: String
    }

    private let lock = NSLock()
    private let fallback: (any HTTPTransport)?
    private var topics: Set<String> = []
    private var subscriptions: [String: Subscription] = [:]
    private var policies: [String: JSONValue] = [:]
    private var queues: [String: [ReceivedMessage]] = [:]
    private var acked: [String] = []
    private var failures: [Failure] = []
    private var log: [URLRequest] = []
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var nextID = 0
    private var offline = false
    /// How long an empty pull waits for a message before answering with none, like Google's long pull.
    public var pullWait: TimeInterval

    public init(fallback: (any HTTPTransport)? = nil, pullWait: TimeInterval = 0) {
        self.fallback = fallback
        self.pullWait = pullWait
    }

    public var requests: [URLRequest] { lock.withLock { log } }
    public var acknowledged: [String] { lock.withLock { acked } }
    public var topicNames: Set<String> { lock.withLock { topics } }
    public func subscription(_ name: String) -> Subscription? { lock.withLock { subscriptions[name] } }
    public func policy(_ resource: String) -> JSONValue? { lock.withLock { policies[resource] } }
    public func pending(_ subscription: String) -> Int { lock.withLock { queues[subscription]?.count ?? 0 } }

    public var isOffline: Bool {
        get { lock.withLock { offline } }
        set { lock.withLock { offline = newValue } }
    }

    public func addTopic(_ name: String, policy: JSONValue? = nil) {
        lock.withLock {
            topics.insert(name)
            if let policy { policies[name] = policy }
        }
    }

    public func addSubscription(_ name: String, topic: String) {
        lock.withLock { subscriptions[name] = Subscription(topic: topic, ackDeadlineSeconds: 60, retention: "86400s") }
    }

    public func failNext(_ count: Int = 1, pathContains: String = "/v1/", status: Int, message: String = "Injected failure") {
        lock.withLock { failures += Array(repeating: Failure(pathContains: pathContains, status: status, message: message), count: count) }
    }

    /// Delivers a message to every subscription on the topic.
    public func publish(topic: String, data: Data) {
        lock.withLock {
            for (name, subscription) in subscriptions where subscription.topic == topic {
                nextID += 1
                queues[name, default: []].append(ReceivedMessage(ackId: "ack-\(nextID)", message: PubSubMessage(data: data.base64EncodedString(), messageId: String(nextID))))
            }
            let waiting = waiters.values
            waiters.removeAll()
            waiting.forEach { $0.resume() }
        }
    }

    public func resetRequests() { lock.withLock { log.removeAll() } }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.host == "pubsub.googleapis.com" else {
            guard let fallback else { throw URLError(.unsupportedURL) }
            return try await fallback.send(request)
        }
        if isOffline { throw URLError(.notConnectedToInternet) }
        let path = request.url!.path
        if request.httpMethod == "POST", path.hasSuffix(":pull") {
            let name = String(path.dropFirst("/v1/".count).dropLast(":pull".count))
            if let early = lock.withLock({ prepare(request) }) { return early }
            if pullWait > 0, lock.withLock({ (queues[name] ?? []).isEmpty }) { await waitForMessages(on: name) }
            try Task.checkCancellation()
            return lock.withLock { pull(request, subscription: name) }
        }
        return lock.withLock { prepare(request) ?? handle(request) }
    }

    private func waitForMessages(on subscription: String) async {
        let id = UUID()
        let wait = pullWait
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    if !(queues[subscription] ?? []).isEmpty || Task.isCancelled {
                        continuation.resume()
                    } else {
                        waiters[id] = continuation
                    }
                }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(wait))
                    self?.wake(id)
                }
            }
        } onCancel: { [weak self] in
            self?.wake(id)
        }
    }

    private func wake(_ id: UUID) {
        lock.withLock { waiters.removeValue(forKey: id) }?.resume()
    }

    private func prepare(_ request: URLRequest) -> (Data, HTTPURLResponse)? {
        log.append(request)
        let url = request.url!
        if let index = failures.firstIndex(where: { url.path.contains($0.pathContains) }) {
            let failure = failures.remove(at: index)
            return error(url, failure.status, failure.message)
        }
        guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer access-") == true else {
            return error(url, 401, "Request had invalid authentication credentials.")
        }
        return nil
    }

    private func pull(_ request: URLRequest, subscription name: String) -> (Data, HTTPURLResponse) {
        let url = request.url!
        guard subscriptions[name] != nil else { return error(url, 404, "Resource not found (resource=\(name)).") }
        let body = request.httpBody.flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) }
        let limit = body?["maxMessages"] ?? 100
        let queue = queues[name] ?? []
        let delivered = Array(queue.prefix(limit))
        queues[name] = Array(queue.dropFirst(delivered.count))
        return respond(url, PullResponse(receivedMessages: delivered.isEmpty ? nil : delivered))
    }

    private func handle(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        let url = request.url!
        var resource = String(url.path.dropFirst("/v1/".count))
        var verb: String?
        if let colon = resource.lastIndex(of: ":") {
            verb = String(resource[resource.index(after: colon)...])
            resource = String(resource[..<colon])
        }
        let isTopic = resource.contains("/topics/")
        let body = request.httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        switch (request.httpMethod ?? "GET", verb) {
        case ("GET", nil):
            let exists = isTopic ? topics.contains(resource) : subscriptions[resource] != nil
            return exists ? respond(url, ["name": resource]) : error(url, 404, "Resource not found (resource=\(resource.split(separator: "/").last ?? "")).")
        case ("PUT", nil) where isTopic:
            guard !topics.contains(resource) else { return error(url, 409, "Resource already exists in the project (resource=\(resource)).") }
            topics.insert(resource)
            return respond(url, ["name": resource])
        case ("PUT", nil):
            guard subscriptions[resource] == nil else { return error(url, 409, "Resource already exists in the project (resource=\(resource)).") }
            guard let topic = body?["topic"]?.string, topics.contains(topic) else { return error(url, 404, "Resource not found (resource=topic).") }
            let deadline: Int = if case .number(let value) = body?["ackDeadlineSeconds"] { Int(value) } else { 10 }
            subscriptions[resource] = Subscription(topic: topic, ackDeadlineSeconds: deadline, retention: body?["messageRetentionDuration"]?.string ?? "604800s")
            return respond(url, ["name": resource])
        case ("GET", "getIamPolicy"):
            guard topics.contains(resource) else { return error(url, 404, "Resource not found.") }
            return respond(url, policies[resource] ?? .object(["etag": .string("ACAB")]))
        case ("POST", "setIamPolicy"):
            guard topics.contains(resource), case .object(var policy)? = body?["policy"] else { return error(url, 400, "Bad policy") }
            policy["etag"] = .string("etag-\(UUID().uuidString.prefix(6))")
            policies[resource] = .object(policy)
            return respond(url, JSONValue.object(policy))
        case ("POST", "acknowledge"):
            let ids = body?["ackIds"]?.array?.compactMap(\.string) ?? []
            acked += ids
            return respond(url, [String: String]())
        default:
            return error(url, 404, "Unknown method")
        }
    }

    private func respond<T: Encodable>(_ url: URL, _ body: T) -> (Data, HTTPURLResponse) {
        ((try? JSONEncoder().encode(body)) ?? Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!)
    }

    private func error(_ url: URL, _ status: Int, _ message: String) -> (Data, HTTPURLResponse) {
        let names = [401: "UNAUTHENTICATED", 403: "PERMISSION_DENIED", 404: "NOT_FOUND", 409: "ALREADY_EXISTS"]
        let body: JSONValue = .object(["error": .object(["code": .number(Double(status)), "message": .string(message), "status": .string(names[status] ?? "UNKNOWN")])])
        return ((try? JSONEncoder().encode(body)) ?? Data(), HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!)
    }
}
#endif
