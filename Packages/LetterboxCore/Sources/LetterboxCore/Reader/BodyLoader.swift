import Foundation
import UniformTypeIdentifiers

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
    /// The unsubscribe and code bars, from the row as it is after the body was fetched.
    public var banners = MessageBanners()
}

/// What the reader's bars above a message body show.
public struct MessageBanners: Sendable, Equatable {
    public var unsubscribe: ListUnsubscribe?
    public var listKey = ""
    public var listName = ""
    public var unsubscribed: UnsubscribeRecord?
    public var code: String?
    public var signInLink: URL?
    public var invite: Invite?
    /// Other cached invites at the same time.
    public var clashes: [Invite] = []

    public init() {}

    public init(message: CachedMessage, unsubscribed: UnsubscribeRecord? = nil, clashes: [Invite] = []) {
        unsubscribe = message.unsubscribe
        listKey = message.listKey
        listName = ListUnsubscribe.name(listID: message.listID, from: message.from)
        self.unsubscribed = unsubscribed
        code = message.code
        signInLink = message.signInLink.flatMap(URL.init(string:))
        invite = message.invite
        self.clashes = clashes
    }

    public var isEmpty: Bool { unsubscribe == nil && code == nil && signInLink == nil && invite == nil }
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

    /// Every thread of a lens item, read or fetched like `thread`.
    @concurrent public func threads(of item: LensItem) async throws -> [CachedMessage] {
        var all: [CachedMessage] = []
        for thread in item.threads { all += try await self.thread(accountID: thread.accountID, threadID: thread.threadID) }
        return all
    }

    /// The cached emails of a lens item, across threads.
    @concurrent public func lensMessages(_ key: String) async throws -> [CachedMessage] {
        try cache.messages(lensKey: key)
    }

    @concurrent public func load(_ message: CachedMessage, palette: ReaderPalette) async throws -> LoadedBody {
        let body = try await cachedOrFetched(message)
        let allowed = try loadsRemoteImages() || cache.isImageAllowed(Self.key(.message, message)) || (!message.fromAddress.isEmpty && cache.isImageAllowed(Self.key(.sender, message)))
        let rendered = BodyRenderer.render(html: body.html, text: body.text, inlineImages: body.inlineImages, allowRemote: allowed, palette: palette)
        let current = try cache.message(message.messageID, accountID: message.accountID) ?? message
        let unsubscribed = current.unsubscribe == nil ? nil : try cache.unsubscribe(listKey: current.listKey)
        let clashes = try current.invite.map { try $0.clashes(in: cache.invites(), excluding: current.messageID) } ?? []
        return LoadedBody(rendered: rendered, attachments: body.attachments.filter { !$0.isInline || body.html == nil }, remoteAllowed: allowed, banners: MessageBanners(message: current, unsubscribed: unsubscribed, clashes: clashes))
    }

    /// Fetches and caches the body of mail that looks like it carries a code, so the code is found before the notification goes out.
    @concurrent public func detectCode(in message: CachedMessage) async throws {
        guard !message.hasCode, CodeDetector.isLikely(subject: message.subject) else { return }
        _ = try await cachedOrFetched(message)
    }

    /// Whether a new message's body is worth fetching now: a likely code, an order or Asana task not yet read from its body, or a likely invite.
    public static func wantsBody(_ message: CachedMessage) -> Bool {
        guard !message.has("SENT"), !message.has("DRAFT") else { return false }
        if !message.hasCode, CodeDetector.isLikely(subject: message.subject) { return true }
        if let event = message.lensEvent, event.lens == .orders, event.order?.fromBody != true { return true }
        if wantsTaskBody(message) { return true }
        return message.invite == nil && Invites.isLikely(subject: message.subject)
    }

    /// Asana mail about one task whose body hasn't given the task's id yet.
    public static func wantsTaskBody(_ message: CachedMessage) -> Bool {
        guard let event = message.lensEvent, event.provider == .asana, event.kind != .digest else { return false }
        return event.task?.fromBody != true
    }

    /// Fetches and caches a body so codes, order details and invites are found without opening it.
    @concurrent public func readAhead(_ message: CachedMessage) async throws {
        guard Self.wantsBody(message) else { return }
        _ = try await cachedOrFetched(message)
    }

    /// A file for Calendar: the message's `.ics` attachment, else the stored calendar text.
    @concurrent public func inviteFile(for message: CachedMessage) async throws -> URL {
        let body = try await cachedOrFetched(message)
        if let attachment = body.attachments.first(where: { MessageContent.isCalendar(mimeType: $0.mimeType, filename: $0.filename) && $0.attachmentID != nil }) {
            return try await download(attachment, of: message)
        }
        let current = try cache.message(message.messageID, accountID: message.accountID) ?? message
        guard let ics = current.invite?.ics else { throw GmailError.notFound }
        return try Self.writeTemporary(Data(ics.utf8), named: "invite.ics", mimeType: "text/calendar", for: message)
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
        if content.calendar == nil, let pending = content.pendingCalendar {
            content.calendar = MessageContent.decode(try await client.attachment(messageID: message.messageID, attachmentID: pending.attachmentID), charset: pending.charset)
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
        try cache.apply(Self.findings(full, message: message, html: content.html, text: content.text, calendar: content.calendar), messageID: message.messageID, accountID: message.accountID)
        return body
    }

    /// List headers from the full message, and for likely mail without a code yet, a code or sign-in link from the body.
    static func findings(_ full: GmailMessage, message: CachedMessage, html: String?, text: String?, calendar: String? = nil) -> FullMessageFindings {
        let headers = full.payload
        var findings = FullMessageFindings(listUnsubscribe: headers?.header("List-Unsubscribe"), listUnsubscribePost: headers?.header("List-Unsubscribe-Post"), listID: headers?.header("List-Id"))
        findings.invite = calendar.flatMap { ICalendar.invite($0) }
        if !message.has("SENT"), !message.has("DRAFT"), message.lensEvent.map({ $0.lens == .orders }) ?? true {
            let reading = OrderReader.read(html: html, text: text, date: message.date)
            if message.lensEvent != nil || reading.structured { findings.order = reading }
        }
        if let event = message.lensEvent, event.provider == .asana, event.kind != .digest {
            findings.task = AsanaReader.read(html: html, text: text)
        }
        guard !message.hasCode, !message.has("SENT"), !message.has("DRAFT"), CodeDetector.isLikely(subject: message.subject) else { return findings }
        findings.code = CodeDetector.code(in: CodeDetector.text(html: html, text: text))
        if findings.code == nil { findings.signInLink = CodeDetector.signInLink(html: html, text: text) }
        return findings
    }

    /// Downloads an attachment into a temporary folder and returns its file URL.
    @concurrent public func download(_ attachment: AttachmentInfo, of message: CachedMessage) async throws -> URL {
        guard let client = clients(message.accountID), let attachmentID = attachment.attachmentID else { throw GmailError.notFound }
        let data = try await client.attachment(messageID: message.messageID, attachmentID: attachmentID)
        return try Self.writeTemporary(data, named: attachment.filename, mimeType: attachment.mimeType, for: message)
    }

    /// Writes an image a page showed to a temporary file, named as its attachment when it is one; web images are fetched again.
    @concurrent public func imageFile(source: String, contentID: String?, of message: CachedMessage) async throws -> URL {
        guard let url = URL(string: source), let scheme = url.scheme?.lowercased() else { throw URLError(.unsupportedURL) }
        switch scheme {
        case "data":
            let mimeType = String(source.dropFirst(5).prefix { $0 != ";" && $0 != "," })
            let attachment = try contentID.flatMap { id in
                try cache.body(messageID: message.messageID, accountID: message.accountID)?.attachments.first { $0.contentID == id }
            }
            return try Self.writeTemporary(try Data(contentsOf: url), named: attachment?.filename ?? "Image", mimeType: attachment?.mimeType ?? mimeType, for: message)
        case "http", "https":
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) { throw URLError(.badServerResponse) }
            let name = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? "Image" : url.lastPathComponent
            return try Self.writeTemporary(data, named: name, mimeType: response.mimeType ?? "", for: message)
        default:
            throw URLError(.unsupportedURL)
        }
    }

    static func writeTemporary(_ data: Data, named filename: String, mimeType: String, for message: CachedMessage) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Letterbox/\(message.messageID)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: fileName(filename, mimeType: mimeType))
        try data.write(to: url, options: .atomic)
        return url
    }

    /// A safe file name, given the extension its type implies when it has none.
    static func fileName(_ filename: String, mimeType: String) -> String {
        var name = filename.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        if name.isEmpty { name = "attachment" }
        if (name as NSString).pathExtension.isEmpty, let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension { name += ".\(ext)" }
        return name
    }

    /// Copies a file into a folder, numbering the name as Finder does when one is already there.
    public static func copy(_ file: URL, into folder: URL) throws -> URL {
        let base = file.deletingPathExtension().lastPathComponent
        let ext = file.pathExtension
        var destination = folder.appending(path: file.lastPathComponent)
        var number = 2
        while FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
            destination = folder.appending(path: ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        try FileManager.default.copyItem(at: file, to: destination)
        return destination
    }
}
