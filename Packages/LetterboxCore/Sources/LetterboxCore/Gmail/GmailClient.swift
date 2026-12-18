import Foundation

public enum GmailError: Error, Equatable, Sendable {
    case notFound
    case rateLimited
    case http(status: Int, message: String)
    case decoding(String)
}

extension GmailError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: "The server couldn't find that item."
        case .rateLimited: "The server is limiting requests. Letterbox will try again shortly."
        case .http(let status, let message): "The server returned \(status): \(message)"
        case .decoding(let detail): "Letterbox couldn't read the server's response (\(detail))."
        }
    }
}

public enum MessageFormat: Sendable {
    case minimal, metadata, full, raw

    var name: String {
        switch self {
        case .minimal: "minimal"
        case .metadata: "metadata"
        case .full: "full"
        case .raw: "raw"
        }
    }
}

struct ModifyRequest: Codable {
    var ids: [String]?
    var addLabelIds: [String]
    var removeLabelIds: [String]
}

struct UploadMetadata: Codable {
    var threadId: String?
    var labelIds: [String]?
}

struct DraftMetadata: Codable {
    var id: String?
    var message: UploadMetadata
}

public struct DraftRef: Codable, Sendable, Equatable {
    public var id: String
    public var message: MessageRef?
}

struct DraftList: Codable {
    var drafts: [DraftRef]?
    var nextPageToken: String?
}

struct WatchRequest: Codable {
    var topicName: String
}

public struct WatchResponse: Codable, Sendable, Equatable {
    public var historyId: String
    /// Milliseconds since 1970, as a string.
    public var expiration: String

    public var expirationDate: Date? {
        Double(expiration).map { Date(timeIntervalSince1970: $0 / 1000) }
    }
}

public struct GmailClient: Sendable {
    public static let baseURL = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/")!
    public static let uploadURL = URL(string: "https://gmail.googleapis.com/upload/gmail/v1/users/me/")!
    public static let metadataHeaders = ["From", "To", "Cc", "Subject", "Date", "Message-ID", "List-Unsubscribe", "List-Unsubscribe-Post", "List-Id"]

    private let transport: any HTTPTransport
    private let tokens: any AccessTokenSource
    private let retry: RetryPolicy
    public let pacer: RequestPacer
    public private(set) var priority: RequestPriority = .interactive

    public init(transport: any HTTPTransport, tokens: any AccessTokenSource, retry: RetryPolicy = RetryPolicy(), pacer: RequestPacer? = nil) {
        self.transport = transport
        self.tokens = tokens
        self.retry = retry
        self.pacer = pacer ?? RequestPacer(sleep: retry.sleep)
    }

    /// The same client and pacer, queueing its requests at `priority`.
    public func with(priority: RequestPriority) -> GmailClient {
        var copy = self
        copy.priority = priority
        return copy
    }

    public func profile() async throws -> GmailProfile {
        try await get("profile")
    }

    public func labels() async throws -> [GmailLabel] {
        let list: LabelList = try await get("labels")
        return list.labels ?? []
    }

    /// One label with its counts; `threadsUnread` for INBOX is the unread count Letterbox shows.
    public func labelCounts(id: String) async throws -> LabelCounts {
        try await get("labels/\(id)")
    }

    public func messages(labelIDs: [String] = [], query: String? = nil, pageToken: String? = nil, maxResults: Int = 100) async throws -> MessageList {
        try await get("messages", listQuery(labelIDs: labelIDs, query: query, pageToken: pageToken, maxResults: maxResults))
    }

    /// The headers reply rules need, which the cache doesn't keep.
    public func replyHeaders(messageID: String) async throws -> GmailMessage {
        let names = ["From", "To", "Cc", "Reply-To", "Delivered-To", "Subject", "Date", "Message-ID", "References", "In-Reply-To"]
        return try await get("messages/\(messageID)", [URLQueryItem(name: "format", value: "metadata")] + names.map { URLQueryItem(name: "metadataHeaders", value: $0) })
    }

    /// The headers the reader's Details shows, including Bcc on mail James sent.
    public func detailHeaders(messageID: String) async throws -> GmailMessage {
        let names = ["From", "To", "Cc", "Bcc", "Reply-To", "Date"]
        return try await get("messages/\(messageID)", [URLQueryItem(name: "format", value: "metadata")] + names.map { URLQueryItem(name: "metadataHeaders", value: $0) })
    }

    /// The message's RFC 822 bytes.
    public func rawMessage(id: String) async throws -> Data {
        let message = try await message(id: id, format: .raw)
        guard let raw = message.raw, let data = Data(base64URLEncoded: raw) else { throw GmailError.decoding("raw message") }
        return data
    }

    public func message(id: String, format: MessageFormat) async throws -> GmailMessage {
        try await get("messages/\(id)", formatQuery(format))
    }

    public func threads(labelIDs: [String] = [], query: String? = nil, pageToken: String? = nil, maxResults: Int = 100) async throws -> ThreadList {
        try await get("threads", listQuery(labelIDs: labelIDs, query: query, pageToken: pageToken, maxResults: maxResults))
    }

    public func thread(id: String, format: MessageFormat) async throws -> GmailThread {
        try await get("threads/\(id)", formatQuery(format))
    }

    public func history(startHistoryID: String, pageToken: String? = nil) async throws -> HistoryList {
        var items = [URLQueryItem(name: "startHistoryId", value: startHistoryID), URLQueryItem(name: "maxResults", value: "500")]
        if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        return try await get("history", items)
    }

    public func attachment(messageID: String, attachmentID: String) async throws -> Data {
        let attachment: GmailAttachment = try await get("messages/\(messageID)/attachments/\(attachmentID)")
        guard let data = Data(base64URLEncoded: attachment.data) else { throw GmailError.decoding("attachment data") }
        return data
    }

    public func modifyThread(id: String, adding: [String], removing: [String]) async throws {
        _ = try await send(post("threads/\(id)/modify", ModifyRequest(ids: nil, addLabelIds: adding, removeLabelIds: removing)))
    }

    public func trashThread(id: String) async throws {
        _ = try await send(post("threads/\(id)/trash", nil as ModifyRequest?))
    }

    public func untrashThread(id: String) async throws {
        _ = try await send(post("threads/\(id)/untrash", nil as ModifyRequest?))
    }

    /// Changes labels on up to 1,000 messages per request.
    public func trashMessage(id: String) async throws {
        _ = try await send(post("messages/\(id)/trash", nil as ModifyRequest?))
    }

    public func untrashMessage(id: String) async throws {
        _ = try await send(post("messages/\(id)/untrash", nil as ModifyRequest?))
    }

    public func batchModify(messageIDs: [String], adding: [String], removing: [String]) async throws {
        for start in stride(from: 0, to: messageIDs.count, by: 1000) {
            let ids = Array(messageIDs[start ..< min(start + 1000, messageIDs.count)])
            _ = try await send(post("messages/batchModify", ModifyRequest(ids: ids, addLabelIds: adding, removeLabelIds: removing)))
        }
    }

    /// Asks Gmail to publish a notice to the Pub/Sub topic whenever this mailbox changes; lapses after 7 days.
    public func watch(topic: String) async throws -> WatchResponse {
        let data = try await send(post("watch", WatchRequest(topicName: topic)))
        do {
            return try JSONDecoder().decode(WatchResponse.self, from: data)
        } catch {
            throw GmailError.decoding("WatchResponse: \(error)")
        }
    }

    // MARK: Sending and drafts

    /// Sends a raw RFC 822 message; Gmail delivers it (Bcc included) and keeps it in Sent.
    public func sendMessage(raw: Data, threadID: String?) async throws -> MessageRef {
        try await upload("messages/send", method: "POST", metadata: UploadMetadata(threadId: threadID), raw: raw)
    }

    /// Adds a message to the mailbox without sending it, dated by its Date header.
    public func insertMessage(raw: Data, labelIDs: [String], threadID: String?) async throws -> MessageRef {
        try await upload("messages", method: "POST", query: [URLQueryItem(name: "internalDateSource", value: "dateHeader")], metadata: UploadMetadata(threadId: threadID, labelIds: labelIDs), raw: raw)
    }

    public func createDraft(raw: Data, threadID: String?) async throws -> DraftRef {
        try await upload("drafts", method: "POST", metadata: DraftMetadata(message: UploadMetadata(threadId: threadID)), raw: raw)
    }

    public func updateDraft(id: String, raw: Data, threadID: String?) async throws -> DraftRef {
        try await upload("drafts/\(id)", method: "PUT", metadata: DraftMetadata(id: id, message: UploadMetadata(threadId: threadID)), raw: raw)
    }

    public func deleteDraft(id: String) async throws {
        var request = request("drafts/\(id)", [])
        request.httpMethod = "DELETE"
        _ = try await send(request)
    }

    /// The draft that holds a message, found by paging through the drafts list.
    public func draftID(forMessage messageID: String) async throws -> String? {
        var pageToken: String?
        repeat {
            var query = [URLQueryItem(name: "maxResults", value: "500")]
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let list: DraftList = try await get("drafts", query)
            if let match = list.drafts?.first(where: { $0.message?.id == messageID }) { return match.id }
            pageToken = list.nextPageToken
        } while pageToken != nil
        return nil
    }

    /// Messages carrying this Message-ID, optionally within one label (for example Sent).
    public func messages(rfc822MessageID: String, labelID: String? = nil) async throws -> [MessageRef] {
        let bare = rfc822MessageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        return try await messages(labelIDs: labelID.map { [$0] } ?? [], query: "rfc822msgid:\(bare)", maxResults: 10).messages ?? []
    }

    private func upload<Metadata: Encodable, Result: Decodable>(_ path: String, method: String, query: [URLQueryItem] = [], metadata: Metadata, raw: Data) async throws -> Result {
        var components = URLComponents(url: Self.uploadURL.appending(path: path), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "uploadType", value: "multipart")] + query
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        let boundary = "lb-upload-\(UUID().uuidString)"
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body += (try? JSONEncoder().encode(metadata)) ?? Data("{}".utf8)
        body += Data("\r\n--\(boundary)\r\nContent-Type: message/rfc822\r\n\r\n".utf8)
        body += raw
        body += Data("\r\n--\(boundary)--\r\n".utf8)
        request.httpBody = body
        let data = try await send(request)
        do {
            return try JSONDecoder().decode(Result.self, from: data)
        } catch {
            throw GmailError.decoding("\(Result.self): \(error)")
        }
    }

    private func post<Body: Encodable>(_ path: String, _ body: Body?) -> URLRequest {
        var request = request(path, [])
        request.httpMethod = "POST"
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(body)
        }
        return request
    }

    private func listQuery(labelIDs: [String], query: String?, pageToken: String?, maxResults: Int) -> [URLQueryItem] {
        var items = labelIDs.map { URLQueryItem(name: "labelIds", value: $0) }
        if let query { items.append(URLQueryItem(name: "q", value: query)) }
        if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        items.append(URLQueryItem(name: "maxResults", value: String(maxResults)))
        return items
    }

    private func formatQuery(_ format: MessageFormat) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "format", value: format.name)]
        if format == .metadata {
            items += Self.metadataHeaders.map { URLQueryItem(name: "metadataHeaders", value: $0) }
        }
        return items
    }

    func request(_ path: String, _ query: [URLQueryItem]) -> URLRequest {
        var components = URLComponents(url: Self.baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func get<T: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async throws -> T {
        let data = try await send(request(path, query))
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GmailError.decoding("\(T.self): \(error)")
        }
    }

    private func send(_ base: URLRequest) async throws -> Data {
        var attempt = 0
        var limitedAttempts = 0
        var refreshedToken = false
        let method = base.httpMethod ?? "GET"
        let path = base.url?.path ?? ""
        let cost = GmailQuota.cost(method: method, path: path)
        while true {
            var request = base
            request.setValue("Bearer \(try await tokens.accessToken())", forHTTPHeaderField: "Authorization")
            let permit = try await pacer.acquire(cost, priority: priority)
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.send(request)
            } catch {
                await pacer.failed(permit)
                throw error
            }
            if (200 ..< 300).contains(response.statusCode) {
                await pacer.succeeded(permit)
                return data
            }
            let body = try? JSONDecoder().decode(GmailErrorBody.self, from: data)
            let reasons = body?.error.errors?.compactMap(\.reason) ?? []
            let message = body?.error.message ?? ""
            let limited = response.statusCode == 429
                || (response.statusCode == 403 && reasons.contains { $0 == "rateLimitExceeded" || $0 == "userRateLimitExceeded" })
            if limited {
                let kind: RateLimitKind = message.localizedCaseInsensitiveContains("concurrent") ? .concurrency : .rate
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                Log.sync.info("Gmail \(response.statusCode) \(reasons.joined(separator: ","), privacy: .public) on \(GmailQuota.operation(method: method, path: path), privacy: .public): \(message, privacy: .public)")
                await pacer.rateLimited(permit, kind: kind, retryAfter: retryAfter)
                limitedAttempts += 1
                guard limitedAttempts <= retry.maxRetries else { throw GmailError.rateLimited }
                continue
            }
            await pacer.failed(permit)
            switch response.statusCode {
            case 401 where !refreshedToken:
                refreshedToken = true
                await tokens.invalidate()
                continue
            case 401:
                throw AuthError.signInRequired
            case 404:
                throw GmailError.notFound
            case 500, 502, 503, 504:
                guard attempt < retry.maxRetries else {
                    throw GmailError.http(status: response.statusCode, message: message)
                }
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                let delay = retry.delay(attempt: attempt, retryAfter: retryAfter)
                attempt += 1
                Log.sync.info("Gmail returned \(response.statusCode); retrying in \(delay, format: .fixed(precision: 1)) s")
                try await retry.sleep(delay)
            default:
                if response.statusCode == 403 || response.statusCode == 429 {
                    Log.sync.info("Gmail \(response.statusCode) \(reasons.joined(separator: ","), privacy: .public) on \(GmailQuota.operation(method: method, path: path), privacy: .public): \(message, privacy: .public)")
                }
                throw GmailError.http(status: response.statusCode, message: message.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: response.statusCode) : message)
            }
        }
    }
}
