#if DEBUG
import Foundation

/// In-memory stand-in for Google's token endpoint and the Gmail API, used by tests and the Debug-only demo mode.
public final class FakeGmailServer: HTTPTransport, @unchecked Sendable {
    public struct Message: Sendable {
        public var id: String
        public var threadID: String
        public var labelIDs: [String]
        public var from: String
        public var to: String
        public var cc: String
        public var subject: String
        public var date: Date
        public var html: String?
        public var text: String?
        public var attachments: [Attachment]
        public var historyID = 0
        public var rfcMessageID: String?
        public var deliveredTo: [String] = []
        public var replyTo: String?
        public var bcc = ""
        public var inReplyTo: String?
        public var references: String?
        /// Any other headers, such as `List-Unsubscribe`.
        public var headers: [GmailHeader] = []
        /// The raw message as uploaded through send, insert or drafts.
        public var raw: Data?
        /// A `text/calendar` part beside the text and HTML, as calendar invites carry.
        public var calendar: String?

        public init(id: String, threadID: String? = nil, labelIDs: [String] = ["INBOX"], from: String = "Sender <sender@example.com>", to: String = "me@example.com", cc: String = "", subject: String = "Subject", date: Date = .now, html: String? = nil, text: String? = "Hello", attachments: [Attachment] = []) {
            self.id = id
            self.threadID = threadID ?? id
            self.labelIDs = labelIDs
            self.from = from
            self.to = to
            self.cc = cc
            self.subject = subject
            self.date = date
            self.html = html
            self.text = text
            self.attachments = attachments
        }

        var snippet: String {
            let source = text ?? html?
                .replacingOccurrences(of: "(?s)<(style|script)[^>]*>.*?</\\1>", with: " ", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression) ?? ""
            return String(source.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(140))
        }
    }

    public struct Attachment: Sendable {
        public var filename: String
        public var mimeType: String
        public var data: Data
        public var contentID: String?

        public init(filename: String, mimeType: String, data: Data, contentID: String? = nil) {
            self.filename = filename
            self.mimeType = mimeType
            self.data = data
            self.contentID = contentID
        }
    }

    struct Account {
        var labels: [GmailLabel]
        var messages: [String: Message] = [:]
        var history: [HistoryRecord] = []
        var historyID = 1000
        var oldestHistoryID = 0
        var drafts: [String: String] = [:]
    }

    public struct Failure: Sendable {
        var pathContains: String
        var status: Int
        var reason: String?
        var retryAfter: String?
    }

    public static let defaultLabels = [
        GmailLabel(id: "INBOX", name: "INBOX", type: "system"),
        GmailLabel(id: "SENT", name: "SENT", type: "system"),
        GmailLabel(id: "DRAFT", name: "DRAFT", type: "system"),
        GmailLabel(id: "STARRED", name: "STARRED", type: "system"),
        GmailLabel(id: "UNREAD", name: "UNREAD", type: "system"),
        GmailLabel(id: "SPAM", name: "SPAM", type: "system"),
        GmailLabel(id: "TRASH", name: "TRASH", type: "system"),
        GmailLabel(id: "IMPORTANT", name: "IMPORTANT", type: "system"),
        GmailLabel(id: "CATEGORY_PROMOTIONS", name: "CATEGORY_PROMOTIONS", type: "system"),
    ]

    private let lock = NSLock()
    private var accounts: [String: Account] = [:]
    private var refreshTokens: [String: String] = [:]
    private var failures: [Failure] = []
    private var log: [URLRequest] = []
    private var offline = false
    private var quota: Double?
    private var spent: [String: [(Date, Double)]] = [:]
    private var limitErrors = 0
    private var concurrencyLimit: Int?
    private var latency: TimeInterval = 0
    private var inFlight: [String: Int] = [:]
    private var peak: [String: Int] = [:]
    private var completed: [(path: String, at: Date)] = []
    public var historyPageSize = 500
    private var watches: [String: String] = [:]
    private var nextID = 0
    private var uploads: [(email: String, path: String, metadata: [String: Any], raw: Data)] = []
    private var publisher: (@Sendable (_ topic: String, _ data: Data) -> Void)?

    /// Called, like Gmail's push, with the topic and JSON notice whenever a watched mailbox changes.
    public func setPublisher(_ publisher: @escaping @Sendable (_ topic: String, _ data: Data) -> Void) {
        lock.withLock { self.publisher = publisher }
    }

    public func watchedTopic(for email: String) -> String? {
        lock.withLock { watches[email] }
    }

    private func publishLocked(_ email: String) {
        guard let topic = watches[email], let publisher, let historyID = accounts[email]?.historyID else { return }
        publisher(topic, Data(#"{"emailAddress":"\#(email)","historyId":\#(historyID)}"#.utf8))
    }

    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(now: @escaping @Sendable () -> Date = { .now }, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.now = now
        self.sleep = sleep
    }

    public convenience init(clock: VirtualClock) {
        self.init(now: clock.now, sleep: clock.sleep)
    }

    public var requests: [URLRequest] { lock.withLock { log } }

    /// Makes the server answer 403 rateLimitExceeded once a user spends more than this many quota units in a second, as Gmail does.
    public func enforceQuota(unitsPerSecond: Double) {
        lock.withLock { quota = unitsPerSecond }
    }

    public var rateLimitErrors: Int { lock.withLock { limitErrors } }

    /// Makes the server answer 429 "Too many concurrent requests for user" past this many requests in flight per user,
    /// and hold every Gmail request open for `latency` seconds so requests overlap.
    public func enforceConcurrency(_ limit: Int?, latency: TimeInterval) {
        lock.withLock {
            concurrencyLimit = limit
            self.latency = latency
        }
    }

    public func peakInFlight(for email: String) -> Int { lock.withLock { peak[email] ?? 0 } }

    /// When the first successful Gmail request whose path contains `fragment` finished.
    public func completionTime(pathContains fragment: String) -> Date? {
        lock.withLock { completed.first { $0.path.contains(fragment) }?.at }
    }

    public func requestCount(pathContains fragment: String) -> Int {
        requests.filter { $0.url?.path.contains(fragment) == true }.count
    }

    public func resetRequests() { lock.withLock { log.removeAll() } }

    public func addAccount(_ email: String, labels: [GmailLabel] = FakeGmailServer.defaultLabels) {
        lock.withLock { accounts[email] = Account(labels: labels) }
    }

    @discardableResult
    public func issueRefreshToken(for email: String) -> String {
        let token = "refresh-\(email)-\(UUID().uuidString.prefix(8))"
        lock.withLock { refreshTokens[token] = email }
        return token
    }

    public func revokeRefreshTokens(for email: String) {
        lock.withLock { refreshTokens = refreshTokens.filter { $0.value != email } }
    }

    public func failNext(_ count: Int = 1, pathContains: String = "/gmail/", status: Int, reason: String? = nil, retryAfter: String? = nil) {
        lock.withLock { failures += Array(repeating: Failure(pathContains: pathContains, status: status, reason: reason, retryAfter: retryAfter), count: count) }
    }

    public func add(_ message: Message, to email: String) {
        lock.withLock {
            var message = message
            accounts[email]!.historyID += 1
            message.historyID = accounts[email]!.historyID
            accounts[email]!.messages[message.id] = message
            accounts[email]!.history.append(HistoryRecord(id: String(message.historyID), messagesAdded: [.init(message: ref(message))]))
            publishLocked(email)
        }
    }

    public func seed(_ messages: [Message], to email: String) {
        lock.withLock {
            for var message in messages {
                accounts[email]!.historyID += 1
                message.historyID = accounts[email]!.historyID
                accounts[email]!.messages[message.id] = message
            }
            accounts[email]!.oldestHistoryID = accounts[email]!.historyID
        }
    }

    public func changeLabels(_ id: String, in email: String, adding: [String] = [], removing: [String] = []) {
        lock.withLock { changeLabelsLocked(id, in: email, adding: adding, removing: removing) }
    }

    private func changeLabelsLocked(_ id: String, in email: String, adding: [String], removing: [String]) {
        guard var message = accounts[email]?.messages[id] else { return }
        let added = adding.filter { !message.labelIDs.contains($0) }
        let removed = removing.filter { message.labelIDs.contains($0) && !adding.contains($0) }
        guard !added.isEmpty || !removed.isEmpty else { return }
        accounts[email]!.historyID += 1
        let historyID = accounts[email]!.historyID
        message.labelIDs = message.labelIDs.filter { !removed.contains($0) } + added
        message.historyID = historyID
        accounts[email]!.messages[id] = message
        var record = HistoryRecord(id: String(historyID))
        if !added.isEmpty { record.labelsAdded = [.init(message: ref(message), labelIds: added)] }
        if !removed.isEmpty { record.labelsRemoved = [.init(message: ref(message), labelIds: removed)] }
        accounts[email]!.history.append(record)
        publishLocked(email)
    }

    public func delete(_ id: String, in email: String) {
        lock.withLock { removeLocked(id, in: email) }
    }

    private func removeLocked(_ id: String, in email: String) {
        guard let message = accounts[email]?.messages.removeValue(forKey: id) else { return }
        accounts[email]!.historyID += 1
        accounts[email]!.history.append(HistoryRecord(id: String(accounts[email]!.historyID), messagesDeleted: [.init(message: ref(message))]))
        publishLocked(email)
    }

    private func addLocked(_ message: Message, to email: String) {
        var message = message
        accounts[email]!.historyID += 1
        message.historyID = accounts[email]!.historyID
        accounts[email]!.messages[message.id] = message
        accounts[email]!.history.append(HistoryRecord(id: String(message.historyID), messagesAdded: [.init(message: ref(message))]))
        publishLocked(email)
    }

    private func handleUpload(_ parts: [String], email: String, request: URLRequest) -> (Data, HTTPURLResponse) {
        let url = request.url!
        guard let (metadata, raw) = Self.splitUpload(request) else { return respond(url, 400, ["error": ["code": 400, "message": "Bad upload"]]) }
        let kind = parts.joined(separator: "/").hasPrefix("drafts") ? "drafts" : parts.joined(separator: "/")
        uploads.append((email, kind, metadata, raw))
        nextID += 1
        let id = "up-\(nextID)"
        let messageMeta = (metadata["message"] as? [String: Any]) ?? metadata
        var threadID = messageMeta["threadId"] as? String
        if let given = threadID, !accounts[email]!.messages.values.contains(where: { $0.threadID == given }) {
            return notFound(url)
        }
        threadID = threadID ?? id
        let date = MIMEParser.parse(raw).header("Date").flatMap(Self.parseDate) ?? .now
        switch (kind, request.httpMethod) {
        case ("messages/send", "POST"):
            addLocked(Self.message(fromRaw: raw, id: id, threadID: threadID!, labelIDs: ["SENT"], date: date), to: email)
            return respond(url, 200, MessageRef(id: id, threadId: threadID!))
        case ("messages", "POST"):
            let labels = metadata["labelIds"] as? [String] ?? []
            addLocked(Self.message(fromRaw: raw, id: id, threadID: threadID!, labelIDs: labels, date: date), to: email)
            return respond(url, 200, MessageRef(id: id, threadId: threadID!))
        case ("drafts", "POST"):
            let draftID = "d-\(nextID)"
            accounts[email]!.drafts[draftID] = id
            addLocked(Self.message(fromRaw: raw, id: id, threadID: threadID!, labelIDs: ["DRAFT"], date: date), to: email)
            return respond(url, 200, DraftRef(id: draftID, message: MessageRef(id: id, threadId: threadID!)))
        case ("drafts", "PUT"):
            guard parts.count == 2, let old = accounts[email]!.drafts[parts[1]] else { return notFound(url) }
            removeLocked(old, in: email)
            accounts[email]!.drafts[parts[1]] = id
            addLocked(Self.message(fromRaw: raw, id: id, threadID: threadID!, labelIDs: ["DRAFT"], date: date), to: email)
            return respond(url, 200, DraftRef(id: parts[1], message: MessageRef(id: id, threadId: threadID!)))
        default:
            return notFound(url)
        }
    }

    static func parseDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.date(from: text)
    }

    static func splitUpload(_ request: URLRequest) -> ([String: Any], Data)? {
        guard let type = request.value(forHTTPHeaderField: "Content-Type"), let range = type.range(of: "boundary="), let body = request.httpBody else { return nil }
        let boundary = Data("--\(type[range.upperBound...])".utf8)
        let separator = Data("\r\n\r\n".utf8)
        guard let first = body.range(of: boundary), let metaStart = body.range(of: separator, in: first.upperBound ..< body.endIndex),
              let second = body.range(of: boundary, in: metaStart.upperBound ..< body.endIndex),
              let rawStart = body.range(of: separator, in: second.upperBound ..< body.endIndex),
              let end = body.range(of: Data("\r\n".utf8) + boundary, options: .backwards) else { return nil }
        let metadata = (try? JSONSerialization.jsonObject(with: body[metaStart.upperBound ..< second.lowerBound])) as? [String: Any] ?? [:]
        return (metadata, Data(body[rawStart.upperBound ..< end.lowerBound]))
    }

    public func expireHistory(for email: String) {
        lock.withLock { accounts[email]!.oldestHistoryID = accounts[email]!.historyID + 1 }
    }

    public func message(_ id: String, in email: String) -> Message? {
        lock.withLock { accounts[email]?.messages[id] }
    }

    public func messages(in email: String) -> [Message] {
        lock.withLock { accounts[email].map { Array($0.messages.values) } ?? [] }
    }

    /// Makes a seeded DRAFT message a draft Gmail knows about.
    public func registerDraft(messageID: String, in email: String) {
        lock.withLock { accounts[email]?.drafts["d-\(messageID)"] = messageID }
    }

    /// Draft id to message id.
    public func drafts(in email: String) -> [String: String] {
        lock.withLock { accounts[email]?.drafts ?? [:] }
    }

    /// Raw messages uploaded to `messages/send`, `messages` (insert) or `drafts`, in order.
    public func uploaded(_ kind: String) -> [(email: String, threadID: String?, labelIDs: [String], raw: Data)] {
        lock.withLock {
            uploads.filter { $0.path == kind }.map { ($0.email, $0.metadata["threadId"] as? String ?? ($0.metadata["message"] as? [String: Any])?["threadId"] as? String, $0.metadata["labelIds"] as? [String] ?? [], $0.raw) }
        }
    }

    /// Builds a stored message from raw MIME, the way Gmail reads an upload.
    public static func message(fromRaw raw: Data, id: String, threadID: String, labelIDs: [String], date: Date = .now) -> Message {
        let parsed = MIMEParser.parse(raw)
        var text: String?
        var html: String?
        var attachments: [Attachment] = []
        for leaf in parsed.leaves {
            let isFile = leaf.filename != nil || leaf.contentID != nil
            if !isFile && leaf.contentType == "text/plain" && text == nil {
                text = leaf.text
            } else if !isFile && leaf.contentType == "text/html" && html == nil {
                html = leaf.text
            } else if isFile {
                attachments.append(Attachment(filename: leaf.filename ?? "attachment", mimeType: leaf.contentType, data: leaf.body, contentID: leaf.header("Content-Disposition")?.lowercased().hasPrefix("inline") == true ? leaf.contentID : nil))
            }
        }
        var message = Message(id: id, threadID: threadID, labelIDs: labelIDs, from: parsed.header("From") ?? "", to: parsed.header("To") ?? "", cc: parsed.header("Cc") ?? "", subject: MIMEHeader.decode(parsed.header("Subject") ?? ""), date: date, html: html, text: text, attachments: attachments)
        message.rfcMessageID = parsed.header("Message-ID")
        message.bcc = parsed.header("Bcc") ?? ""
        message.inReplyTo = parsed.header("In-Reply-To")
        message.references = parsed.header("References")
        message.raw = raw
        return message
    }

    // MARK: Transport

    /// When true every request fails as if the Mac were offline.
    public var isOffline: Bool {
        get { lock.withLock { offline } }
        set { lock.withLock { offline = newValue } }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (email, delay, refused) = lock.withLock { () -> (String?, TimeInterval, Bool) in
            guard request.url?.host != "oauth2.googleapis.com", let email = bearerEmail(request), latency > 0 || concurrencyLimit != nil else { return (nil, 0, false) }
            if let concurrencyLimit, inFlight[email, default: 0] >= concurrencyLimit {
                limitErrors += 1
                return (nil, 0, true)
            }
            inFlight[email, default: 0] += 1
            peak[email] = max(peak[email] ?? 0, inFlight[email]!)
            return (email, latency, false)
        }
        if refused {
            return respond(request.url!, 429, ["error": ["code": 429, "message": "Too many concurrent requests for user", "errors": [["reason": "rateLimitExceeded"]]]])
        }
        if delay > 0 { try? await sleep(delay) }
        return try lock.withLock {
            if let email { inFlight[email, default: 1] -= 1 }
            if offline { throw URLError(.notConnectedToInternet) }
            let result = try handle(request)
            if email != nil, (200 ..< 300).contains(result.1.statusCode) { completed.append((request.url!.path, now())) }
            return result
        }
    }

    private func handlePost(_ parts: [String], email: String, request: URLRequest) -> (Data, HTTPURLResponse) {
        let url = request.url!
        let body = request.httpBody.flatMap { try? JSONDecoder().decode(ModifyRequest.self, from: $0) }
        let threadMessageIDs = { (thread: String) in self.accounts[email]!.messages.values.filter { $0.threadID == thread }.map(\.id) }
        switch (parts.first, parts.count, parts.last) {
        case ("watch", 1, _):
            guard let topic = request.httpBody.flatMap({ try? JSONDecoder().decode(WatchRequest.self, from: $0) })?.topicName else {
                return respond(url, 400, ["error": ["code": 400, "message": "topicName missing"]])
            }
            watches[email] = topic
            let expiration = Int64(now().addingTimeInterval(7 * 24 * 3600).timeIntervalSince1970 * 1000)
            return respond(url, 200, WatchResponse(historyId: String(accounts[email]!.historyID), expiration: String(expiration)))
        case ("threads", 3, "modify"), ("threads", 3, "trash"), ("threads", 3, "untrash"):
            let ids = threadMessageIDs(parts[1])
            guard !ids.isEmpty else { return notFound(url) }
            for id in ids {
                switch parts[2] {
                case "trash": changeLabelsLocked(id, in: email, adding: ["TRASH"], removing: [])
                case "untrash": changeLabelsLocked(id, in: email, adding: [], removing: ["TRASH"])
                default: changeLabelsLocked(id, in: email, adding: body?.addLabelIds ?? [], removing: body?.removeLabelIds ?? [])
                }
            }
            return respond(url, 200, GmailThread(id: parts[1], historyId: String(accounts[email]!.historyID), snippet: nil, messages: nil))
        case ("messages", 3, "trash"), ("messages", 3, "untrash"):
            guard accounts[email]!.messages[parts[1]] != nil else { return notFound(url) }
            if parts[2] == "trash" {
                changeLabelsLocked(parts[1], in: email, adding: ["TRASH"], removing: [])
            } else {
                changeLabelsLocked(parts[1], in: email, adding: [], removing: ["TRASH"])
            }
            return respond(url, 200, ["id": parts[1]])
        case ("messages", 2, "batchModify"):
            for id in body?.ids ?? [] {
                changeLabelsLocked(id, in: email, adding: body?.addLabelIds ?? [], removing: body?.removeLabelIds ?? [])
            }
            return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: [:])!)
        default:
            return notFound(url)
        }
    }

    private func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        log.append(request)
        let url = request.url!
        if let index = failures.firstIndex(where: { url.path.contains($0.pathContains) }) {
            let failure = failures.remove(at: index)
            let body = ["error": ["code": failure.status, "message": "Injected failure", "errors": [["reason": failure.reason ?? "backendError"]]]]
            return respond(url, failure.status, body, headers: failure.retryAfter.map { ["Retry-After": $0] } ?? [:])
        }
        if url.host == "oauth2.googleapis.com" { return token(request) }
        guard let email = bearerEmail(request) else { return respond(url, 401, ["error": ["code": 401, "message": "No token"]]) }
        guard let account = accounts[email] else { return respond(url, 401, ["error": ["code": 401, "message": "Unknown account"]]) }
        if let quota {
            let time = now()
            let cost = GmailQuota.cost(method: request.httpMethod ?? "GET", path: url.path)
            var window = (spent[email] ?? []).filter { time.timeIntervalSince($0.0) < 1 }
            if window.reduce(0, { $0 + $1.1 }) + cost > quota {
                spent[email] = window
                limitErrors += 1
                return respond(url, 403, ["error": ["code": 403, "message": "User-rate limit exceeded", "errors": [["reason": "rateLimitExceeded"]]]])
            }
            window.append((time, cost))
            spent[email] = window
        }
        let isUpload = url.path.hasPrefix("/upload/")
        let path = url.path.replacingOccurrences(of: "/upload/gmail/v1/users/me/", with: "").replacingOccurrences(of: "/gmail/v1/users/me/", with: "")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value }
        let values = { (name: String) in query.filter { $0.name == name }.compactMap(\.value) }
        let parts = path.split(separator: "/").map(String.init)
        if isUpload { return handleUpload(parts, email: email, request: request) }
        if request.httpMethod == "DELETE", parts.first == "drafts", parts.count == 2 {
            guard let messageID = accounts[email]!.drafts.removeValue(forKey: parts[1]) else { return notFound(url) }
            removeLocked(messageID, in: email)
            return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        if request.httpMethod == "POST" { return handlePost(parts, email: email, request: request) }

        switch parts.first {
        case "profile":
            return respond(url, 200, GmailProfile(emailAddress: email, historyId: String(account.historyID)))
        case "labels" where parts.count == 2:
            let threads = Dictionary(grouping: account.messages.values.filter { !$0.labelIDs.contains("TRASH") && !$0.labelIDs.contains("SPAM") }, by: \.threadID)
            let inLabel = threads.values.filter { $0.contains { $0.labelIDs.contains(parts[1]) } }
            return respond(url, 200, LabelCounts(id: parts[1], threadsUnread: inLabel.filter { $0.contains { $0.labelIDs.contains("UNREAD") } }.count, threadsTotal: inLabel.count))
        case "labels":
            return respond(url, 200, LabelList(labels: account.labels))
        case "messages" where parts.count == 1:
            let matches = filtered(account, labelIDs: values("labelIds"), query: value("q")).sorted { $0.date > $1.date }
            let (page, next) = paginate(matches, value("pageToken"), Int(value("maxResults") ?? "100") ?? 100)
            return respond(url, 200, MessageList(messages: page.map { MessageRef(id: $0.id, threadId: $0.threadID) }, nextPageToken: next))
        case "messages" where parts.count == 2:
            guard let message = account.messages[parts[1]] else { return notFound(url) }
            return respond(url, 200, encode(message, format: value("format") ?? "full"))
        case "messages" where parts.count == 4 && parts[2] == "attachments":
            guard let message = account.messages[parts[1]], let index = Int(parts[3].replacingOccurrences(of: "att-", with: "")),
                  message.attachments.indices.contains(index) else { return notFound(url) }
            return respond(url, 200, GmailAttachment(size: message.attachments[index].data.count, data: message.attachments[index].data.base64URLEncoded))
        case "threads" where parts.count == 1:
            let matches = filtered(account, labelIDs: values("labelIds"), query: value("q"))
            let threadIDs = Set(matches.map(\.threadID))
            let threads = threadIDs.map { id in threadMessages(account, id) }.sorted { $0.last!.date > $1.last!.date }
            let (page, next) = paginate(threads, value("pageToken"), Int(value("maxResults") ?? "100") ?? 100)
            let list = page.map { messages in
                GmailThread(id: messages[0].threadID, historyId: String(messages.map(\.historyID).max()!), snippet: messages.last!.snippet, messages: nil)
            }
            return respond(url, 200, ThreadList(threads: list, nextPageToken: next))
        case "threads" where parts.count == 2:
            let messages = threadMessages(account, parts[1])
            guard !messages.isEmpty else { return notFound(url) }
            let format = value("format") ?? "full"
            return respond(url, 200, GmailThread(id: parts[1], historyId: String(messages.map(\.historyID).max()!), snippet: nil, messages: messages.map { encode($0, format: format) }))
        case "drafts" where parts.count == 1:
            let list = account.drafts.sorted { $0.key < $1.key }.map { DraftRef(id: $0.key, message: MessageRef(id: $0.value, threadId: account.messages[$0.value]?.threadID ?? $0.value)) }
            return respond(url, 200, ["drafts": list.map { ["id": $0.id, "message": ["id": $0.message!.id, "threadId": $0.message!.threadId]] }] as [String: Any])
        case "history":
            guard let start = Int(value("startHistoryId") ?? ""), start >= account.oldestHistoryID else { return notFound(url) }
            let records = account.history.filter { Int($0.id)! > start }
            let (page, next) = paginate(records, value("pageToken"), historyPageSize)
            return respond(url, 200, HistoryList(history: page.isEmpty ? nil : page, nextPageToken: next, historyId: String(account.historyID)))
        default:
            return notFound(url)
        }
    }

    private func token(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        let url = request.url!
        var components = URLComponents()
        components.percentEncodedQuery = String(data: request.httpBody ?? Data(), encoding: .utf8)
        let fields = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        switch fields["grant_type"] {
        case "authorization_code":
            guard let code = fields["code"], code.hasPrefix("code-"), fields["code_verifier"]?.isEmpty == false else {
                return respond(url, 400, ["error": "invalid_grant"])
            }
            let email = String(code.dropFirst(5))
            let refresh = "refresh-\(email)-\(UUID().uuidString.prefix(8))"
            refreshTokens[refresh] = email
            return respond(url, 200, ["access_token": "access-\(email)", "expires_in": 3599, "refresh_token": refresh, "scope": "email"] as [String: Any])
        case "refresh_token":
            guard let email = refreshTokens[fields["refresh_token"] ?? ""] else {
                return respond(url, 400, ["error": "invalid_grant", "error_description": "Token has been expired or revoked."])
            }
            return respond(url, 200, ["access_token": "access-\(email)", "expires_in": 3599] as [String: Any])
        default:
            return respond(url, 400, ["error": "unsupported_grant_type"])
        }
    }

    private func bearerEmail(_ request: URLRequest) -> String? {
        guard let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer access-") else { return nil }
        let email = String(header.dropFirst("Bearer access-".count))
        return refreshTokens.values.contains(email) ? email : nil
    }

    private func filtered(_ account: Account, labelIDs: [String], query: String?) -> [Message] {
        var messages = Array(account.messages.values).filter { !$0.labelIDs.contains("SPAM") && !$0.labelIDs.contains("TRASH") || labelIDs.contains("SPAM") || labelIDs.contains("TRASH") }
        if !labelIDs.isEmpty { messages = messages.filter { message in labelIDs.allSatisfy(message.labelIDs.contains) } }
        if let query, query.hasPrefix("rfc822msgid:") {
            let wanted = String(query.dropFirst("rfc822msgid:".count)).trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            return messages.filter { $0.rfcMessageID?.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) == wanted }
        }
        if let query, !query.isEmpty, !query.contains(" OR ") || query.contains("\"") {
            return messages.filter { Self.matches($0, SearchQuery(query), labels: account.labels) }
        }
        if let query, !query.isEmpty {
            let wanted = query.components(separatedBy: " OR ").map { term -> String in
                switch term.trimmingCharacters(in: .whitespaces).lowercased() {
                case "in:inbox": "INBOX"
                case "in:sent": "SENT"
                case "in:drafts": "DRAFT"
                case "is:starred": "STARRED"
                case "is:unread": "UNREAD"
                case let other where other.hasPrefix("label:"): String(term.trimmingCharacters(in: .whitespaces).dropFirst(6))
                default: term
                }
            }
            messages = messages.filter { message in wanted.contains(where: message.labelIDs.contains) }
        }
        return messages
    }

    /// A rough stand-in for Gmail search: whole words, the operators Letterbox parses, Bin and Spam left out unless asked for.
    static func matches(_ message: Message, _ query: SearchQuery, labels: [GmailLabel]) -> Bool {
        if !query.includesBinAndSpam && (message.labelIDs.contains("TRASH") || message.labelIDs.contains("SPAM")) { return false }
        if !query.requiredLabels.allSatisfy(message.labelIDs.contains) || query.excludedLabels.contains(where: message.labelIDs.contains) { return false }
        for name in query.labelNames {
            let ids = labels.filter { SearchQuery.labelKey($0.name) == SearchQuery.labelKey(name) }.map(\.id)
            if !ids.contains(where: message.labelIDs.contains) { return false }
        }
        if query.hasAttachment && !message.attachments.contains(where: { $0.contentID == nil }) { return false }
        if let before = query.before, message.date >= before { return false }
        if let after = query.after, message.date < after { return false }
        let fields: [SearchQuery.Field: Set<String>] = [
            .subject: Set(SearchQuery.tokens(message.subject)),
            .sender: Set(SearchQuery.tokens(message.from)),
            .recipients: Set(SearchQuery.tokens(message.to + " " + message.cc)),
            .any: Set(SearchQuery.tokens([message.subject, message.from, message.to, message.cc, message.text ?? "", message.html.map(SearchText.strip) ?? ""].joined(separator: " "))),
        ]
        return query.terms.allSatisfy { term in
            let found = term.tokens.allSatisfy { fields[term.field]?.contains($0) == true }
            return term.negated ? !found : found
        }
    }

    private func threadMessages(_ account: Account, _ threadID: String) -> [Message] {
        account.messages.values.filter { $0.threadID == threadID }.sorted { $0.date < $1.date }
    }

    private func paginate<T>(_ items: [T], _ token: String?, _ size: Int) -> ([T], String?) {
        let start = Int(token ?? "0") ?? 0
        let end = min(start + size, items.count)
        guard start < end else { return ([], nil) }
        return (Array(items[start ..< end]), end < items.count ? String(end) : nil)
    }

    private func ref(_ message: Message) -> GmailMessage {
        GmailMessage(id: message.id, threadId: message.threadID, labelIds: message.labelIDs)
    }

    private func encode(_ message: Message, format: String) -> GmailMessage {
        var result = GmailMessage(
            id: message.id,
            threadId: message.threadID,
            labelIds: message.labelIDs,
            snippet: message.snippet,
            historyId: String(message.historyID),
            internalDate: String(Int64(message.date.timeIntervalSince1970 * 1000))
        )
        guard format != "minimal" else { return result }
        if format == "raw" {
            let raw = message.raw ?? MIMEBuilder.build(OutgoingMessage(
                from: EmailAddress.parse(message.from) ?? EmailAddress(name: nil, address: "unknown@example.com"),
                to: EmailAddress.parseList(message.to), cc: EmailAddress.parseList(message.cc), subject: message.subject,
                html: message.html ?? BodyRenderer.plainTextHTML(message.text ?? ""), text: message.text ?? "",
                attachments: message.attachments.map { OutgoingAttachment(filename: $0.filename, mimeType: $0.mimeType, data: $0.data, contentID: $0.contentID) },
                messageID: message.rfcMessageID ?? "<\(message.id)@fake.example>", date: message.date))
            result.raw = raw.base64URLEncoded
            return result
        }
        var headers = [
            GmailHeader(name: "From", value: message.from),
            GmailHeader(name: "To", value: message.to),
            GmailHeader(name: "Subject", value: message.subject),
            GmailHeader(name: "Date", value: message.date.formatted(.iso8601)),
            GmailHeader(name: "Message-ID", value: message.rfcMessageID ?? "<\(message.id)@fake.example>"),
        ]
        if !message.cc.isEmpty { headers.append(GmailHeader(name: "Cc", value: message.cc)) }
        if !message.bcc.isEmpty { headers.append(GmailHeader(name: "Bcc", value: message.bcc)) }
        headers += message.deliveredTo.map { GmailHeader(name: "Delivered-To", value: $0) }
        if let replyTo = message.replyTo { headers.append(GmailHeader(name: "Reply-To", value: replyTo)) }
        if let inReplyTo = message.inReplyTo { headers.append(GmailHeader(name: "In-Reply-To", value: inReplyTo)) }
        if let references = message.references { headers.append(GmailHeader(name: "References", value: references)) }
        headers += message.headers
        if format == "metadata" {
            let type = message.attachments.contains { $0.contentID == nil } ? "multipart/mixed" : message.html != nil ? "multipart/alternative" : "text/plain"
            result.payload = GmailPart(mimeType: type, headers: headers)
            return result
        }
        var alternatives: [GmailPart] = []
        if let text = message.text {
            alternatives.append(GmailPart(partId: "0.0", mimeType: "text/plain", headers: [GmailHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")], body: GmailBody(size: text.utf8.count, data: Data(text.utf8).base64URLEncoded)))
        }
        if let html = message.html {
            alternatives.append(GmailPart(partId: "0.1", mimeType: "text/html", headers: [GmailHeader(name: "Content-Type", value: "text/html; charset=\"utf-8\"")], body: GmailBody(size: html.utf8.count, data: Data(html.utf8).base64URLEncoded)))
        }
        if let calendar = message.calendar {
            alternatives.append(GmailPart(partId: "0.2", mimeType: "text/calendar", headers: [GmailHeader(name: "Content-Type", value: "text/calendar; charset=\"utf-8\"; method=REQUEST")], body: GmailBody(size: calendar.utf8.count, data: Data(calendar.utf8).base64URLEncoded)))
        }
        var parts = [GmailPart(partId: "0", mimeType: "multipart/alternative", parts: alternatives)]
        for (index, attachment) in message.attachments.enumerated() {
            var partHeaders = [GmailHeader(name: "Content-Type", value: attachment.mimeType)]
            if let contentID = attachment.contentID {
                partHeaders.append(GmailHeader(name: "Content-ID", value: "<\(contentID)>"))
                partHeaders.append(GmailHeader(name: "Content-Disposition", value: "inline"))
            } else {
                partHeaders.append(GmailHeader(name: "Content-Disposition", value: "attachment; filename=\"\(attachment.filename)\""))
            }
            parts.append(GmailPart(partId: String(index + 1), mimeType: attachment.mimeType, filename: attachment.filename, headers: partHeaders, body: GmailBody(attachmentId: "att-\(index)", size: attachment.data.count)))
        }
        result.payload = GmailPart(partId: "", mimeType: "multipart/mixed", headers: headers, parts: parts)
        return result
    }

    private func notFound(_ url: URL) -> (Data, HTTPURLResponse) {
        respond(url, 404, ["error": ["code": 404, "message": "Requested entity was not found."]])
    }

    private func respond<T: Encodable>(_ url: URL, _ status: Int, _ body: T, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        let data = (try? JSONEncoder().encode(body)) ?? Data()
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }

    private func respond(_ url: URL, _ status: Int, _ body: [String: Any], headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
}
#endif
