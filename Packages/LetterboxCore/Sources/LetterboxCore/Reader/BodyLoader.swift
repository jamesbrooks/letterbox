import Foundation

public enum ImageAllowance: Sendable {
    case message, sender
}

/// The addresses Details shows; Bcc and Reply-To aren't cached, so they're fetched when Details opens.
public struct MessageDetails: Sendable, Equatable {
    public var from: EmailAddress?
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var replyTo: [EmailAddress]
    public var date: Date

    public init(from: EmailAddress?, to: [EmailAddress], cc: [EmailAddress], bcc: [EmailAddress] = [], replyTo: [EmailAddress] = [], date: Date) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.date = date
    }

    public init(cached message: CachedMessage) {
        self.init(from: message.from, to: message.to, cc: message.cc, date: message.date)
    }
}

public struct LoadedBody: Sendable, Equatable {
    public var rendered: RenderedBody
    public var attachments: [AttachmentInfo]
    public var remoteAllowed: Bool
}

/// Fetches, caches and renders bodies; every call runs off the main actor.
public struct BodyLoader: Sendable {
    let cache: MailCache
    let clients: @Sendable (String) -> GmailClient?
    let limitBytes: @Sendable () -> Int
    let loadsRemoteImages: @Sendable () -> Bool
    var maxInlineImageBytes = 3_000_000

    public init(cache: MailCache, clients: @escaping @Sendable (String) -> GmailClient?, limitBytes: @escaping @Sendable () -> Int, loadsRemoteImages: @escaping @Sendable () -> Bool = { false }) {
        self.cache = cache
        self.clients = clients
        self.limitBytes = limitBytes
        self.loadsRemoteImages = loadsRemoteImages
    }

    /// The thread from the cache; a thread that isn't cached (an older search result, a label view) is fetched and cached first.
    @concurrent public func thread(accountID: String, threadID: String) async throws -> [CachedMessage] {
        var cached = try cache.thread(threadID, accountID: accountID)
        if cached.isEmpty, let client = clients(accountID) {
            try cache.replaceThread(try await client.thread(id: threadID, format: .metadata), for: accountID)
            cached = try cache.thread(threadID, accountID: accountID)
        }
        if !cached.isEmpty { try cache.markOpened(threadID: threadID, accountID: accountID) }
        return cached
    }

    @concurrent public func load(_ message: CachedMessage, palette: ReaderPalette) async throws -> LoadedBody {
        let body = try await cachedOrFetched(message)
        let allowed = try loadsRemoteImages() || cache.isImageAllowed(Self.key(.message, message)) || (!message.fromAddress.isEmpty && cache.isImageAllowed(Self.key(.sender, message)))
        let rendered = BodyRenderer.render(html: body.html, text: body.text, inlineImages: body.inlineImages, allowRemote: allowed, palette: palette)
        return LoadedBody(rendered: rendered, attachments: body.attachments.filter { !$0.isInline || body.html == nil }, remoteAllowed: allowed)
    }

    @concurrent public func allowImages(_ allowance: ImageAllowance, for message: CachedMessage) async throws {
        try cache.allowImages(Self.key(allowance, message))
    }

    static func key(_ allowance: ImageAllowance, _ message: CachedMessage) -> String {
        switch allowance {
        case .message: "message:\(message.accountID)/\(message.messageID)"
        case .sender: "sender:\(message.fromAddress.lowercased())"
        }
    }

    @concurrent public func details(of message: CachedMessage) async throws -> MessageDetails {
        guard let client = clients(message.accountID) else { throw AuthError.signInRequired }
        let headers = try await client.detailHeaders(messageID: message.messageID).payload
        return MessageDetails(
            from: EmailAddress.parseList(headers?.header("From")).first ?? message.from,
            to: EmailAddress.parseList(headers?.header("To")),
            cc: EmailAddress.parseList(headers?.header("Cc")),
            bcc: EmailAddress.parseList(headers?.header("Bcc")),
            replyTo: EmailAddress.parseList(headers?.header("Reply-To")),
            date: message.date
        )
    }

    /// The stored body (fetching it if needed), unrendered, for quoting in a reply or forward.
    @concurrent public func content(of message: CachedMessage) async throws -> CachedBody {
        try await cachedOrFetched(message)
    }

    @concurrent public func attachmentData(_ attachment: AttachmentInfo, of message: CachedMessage) async throws -> Data {
        guard let client = clients(message.accountID), let attachmentID = attachment.attachmentID else { throw GmailError.notFound }
        return try await client.attachment(messageID: message.messageID, attachmentID: attachmentID)
    }

    private func cachedOrFetched(_ message: CachedMessage) async throws -> CachedBody {
        if let body = try cache.body(messageID: message.messageID, accountID: message.accountID) { return body }
        guard let client = clients(message.accountID) else { throw AuthError.signInRequired }
        let full = try await client.message(id: message.messageID, format: .full)
        var content = MessageContent(payload: full.payload)
        for pending in content.pendingBodies {
            let data = try await client.attachment(messageID: message.messageID, attachmentID: pending.attachmentID)
            let text = MessageContent.decode(data, charset: pending.charset)
            if pending.isHTML { content.html = (content.html ?? "") + text } else if content.text == nil { content.text = text }
        }
        var inline: [String: String] = [:]
        var budget = maxInlineImageBytes
        for attachment in content.attachments where attachment.isInline && attachment.mimeType.hasPrefix("image/") {
            guard let contentID = attachment.contentID, let attachmentID = attachment.attachmentID, attachment.size <= budget else { continue }
            let data = try await client.attachment(messageID: message.messageID, attachmentID: attachmentID)
            budget -= data.count
            inline[contentID] = "data:\(attachment.mimeType);base64,\(data.base64EncodedString())"
        }
        let body = CachedBody(accountID: message.accountID, messageID: message.messageID, html: content.html, text: content.text, attachments: content.attachments, inlineImages: inline, lastAccess: .now)
        try cache.storeBody(body, limitBytes: limitBytes())
        return body
    }

    /// Downloads an attachment into a temporary folder and returns its file URL.
    @concurrent public func download(_ attachment: AttachmentInfo, of message: CachedMessage) async throws -> URL {
        guard let client = clients(message.accountID), let attachmentID = attachment.attachmentID else { throw GmailError.notFound }
        let data = try await client.attachment(messageID: message.messageID, attachmentID: attachmentID)
        let folder = FileManager.default.temporaryDirectory.appending(path: "Letterbox/\(message.messageID)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = attachment.filename.replacingOccurrences(of: "/", with: "-")
        let url = folder.appending(path: name.isEmpty ? "attachment" : name)
        try data.write(to: url, options: .atomic)
        return url
    }
}
