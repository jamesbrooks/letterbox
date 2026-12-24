import Foundation
import GRDB

public struct AccountSummary: Encodable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public var cachedMessages: Int
    public var oldestCached: Date?
}

public struct SearchOutput: Encodable, Equatable, Sendable {
    public enum Source: String, Encodable, Sendable {
        case cache, gmail
    }

    public struct Match: Encodable, Equatable, Sendable {
        public var message: String
        public var from: String
        public var date: Date
        public var snippet: String
    }

    public struct Result: Encodable, Equatable, Sendable {
        public var message: String
        public var thread: String
        public var account: String
        public var date: Date
        public var from: String
        public var subject: String
        public var snippet: String
        public var messagesInThread: Int
        public var unread: Bool
        public var hasAttachment: Bool
        /// The newest message in the thread that matched; `message` can be a later one that didn't.
        public var matchedMessage: Match?

        init(_ conversation: Conversation, matched: CachedMessage?, matchedSnippet: String?) {
            message = conversation.message.id
            thread = conversation.id
            account = conversation.accountID
            date = conversation.date
            from = conversation.message.from?.formatted ?? ""
            subject = conversation.message.subject
            snippet = MatchSnippet.clean(conversation.snippet)
            messagesInThread = conversation.count
            unread = conversation.isUnread
            hasAttachment = conversation.message.hasAttachment
            if let matched {
                let text = matchedSnippet ?? MatchSnippet.clean(matched.snippet)
                matchedMessage = Match(message: matched.id, from: matched.from?.formatted ?? "", date: matched.date, snippet: text)
                if matched.id == message { snippet = text }
            }
        }
    }

    public var source: Source
    public var note: String?
    public var results: [Result]
    /// Some account had more results than the limit; `moreIn` names which.
    public var more = false
    public var moreIn: [String]?
    /// Accounts whose search failed, when others answered.
    public var errors: [String: String]?
}

extension SearchOutput {
    init(source: Source, note: String? = nil, found: [MailReader.AccountResults], errors: [String: String]? = nil) {
        let cut = found.filter(\.more).map(\.accountID).sorted()
        self.init(
            source: source,
            note: note,
            results: found.flatMap(\.results).sorted { $0.date == $1.date ? $0.thread < $1.thread : $0.date > $1.date },
            more: !cut.isEmpty,
            moreIn: cut.isEmpty ? nil : cut,
            errors: errors
        )
    }
}

public struct AttachmentOutput: Encodable, Equatable, Sendable {
    public var part: String
    public var filename: String
    public var mimeType: String
    public var size: Int
    public var inline: Bool
}

public struct MessageOutput: Encodable, Equatable, Sendable {
    public var message: String
    public var thread: String
    public var account: String
    public var date: Date
    public var from: String
    public var to: [String]
    public var cc: [String]
    public var subject: String
    public var unread: Bool
    public var text: String
    public var html: String?
    public var attachments: [AttachmentOutput]
}

public struct SavedAttachment: Encodable, Equatable, Sendable {
    public var part: String
    public var filename: String
    public var mimeType: String
    public var size: Int
    public var path: String
}

public enum MailReaderError: Error, Equatable, LocalizedError {
    case unknownAccount(String, valid: [String])
    case badReference(String)
    case notFound(String)
    case unknownPart(String, valid: [String])
    case emptyAttachment(String)
    case everyAccountFailed([String: String])

    public var errorDescription: String? {
        switch self {
        case .unknownAccount(let id, let valid): "There's no account called \(id). Accounts: \(valid.joined(separator: ", "))."
        case .badReference(let text): "\(text) isn't a reference. Use account/ID, as search prints it."
        case .notFound(let reference): "There's no \(reference). It may have been deleted, or be a thread rather than a message, or the other way round."
        case .unknownPart(let part, let valid): "The message has no attachment part \(part). Parts: \(valid.isEmpty ? "none" : valid.joined(separator: ", "))."
        case .emptyAttachment(let part): "Attachment part \(part) has nothing to download."
        case .everyAccountFailed(let errors): errors.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: " ")
        }
    }
}

/// What the `letterbox` command does, read only: it never writes the cache or changes mail.
public struct MailReader: Sendable {
    private let cache: MailCache
    private let configured: [AppConfig.Account]
    private let clients: @Sendable (String) -> GmailClient?

    public init(cache: MailCache, accounts: [AppConfig.Account], clients: @escaping @Sendable (String) -> GmailClient?) {
        self.cache = cache
        configured = accounts
        self.clients = clients
    }

    public func accounts() throws -> [AccountSummary] {
        try cache.writer.read { db in
            try configured.map { account in
                let row = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS count, MIN(date) AS oldest FROM message WHERE accountID = ?", arguments: [account.id])
                return AccountSummary(id: account.id, name: account.name, address: account.gmail, cachedMessages: row?["count"] ?? 0, oldestCached: row?["oldest"])
            }
        }
    }

    public func search(_ text: String, account: String?, limit: Int, remote: Bool) async throws -> SearchOutput {
        let ids = try account.map { [try known($0)] } ?? configured.map(\.id)
        let query = SearchQuery(text)
        guard remote || !query.isLocallySupported else {
            let found = try ids.map { try cachedSearch(query, accountID: $0, limit: limit) }
            return SearchOutput(source: .cache, note: "Searched recent mail only. Add --remote to search everything.", found: found)
        }
        let outcomes = await withTaskGroup(of: RemoteOutcome.self, returning: [RemoteOutcome].self) { group in
            for id in ids {
                group.addTask {
                    do {
                        return RemoteOutcome(accountID: id, found: try await remoteSearch(query, accountID: id, limit: limit))
                    } catch {
                        return RemoteOutcome(accountID: id, failure: CLIFailure.text(error))
                    }
                }
            }
            // Collected in here: appending to a variable outside the group lost every row in Release builds (Swift 6.4.4).
            var outcomes: [RemoteOutcome] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes
        }
        let errors = Dictionary(uniqueKeysWithValues: outcomes.compactMap { outcome in outcome.failure.map { (outcome.accountID, $0) } })
        if !errors.isEmpty, errors.count == ids.count { throw MailReaderError.everyAccountFailed(errors) }
        return SearchOutput(source: .gmail, found: outcomes.compactMap(\.found), errors: errors.isEmpty ? nil : errors)
    }

    struct AccountResults: Sendable {
        var accountID: String
        var results: [SearchOutput.Result]
        var more: Bool
    }

    private struct RemoteOutcome: Sendable {
        var accountID: String
        var found: AccountResults?
        var failure: String?
    }

    private func cachedSearch(_ query: SearchQuery, accountID: String, limit: Int) throws -> AccountResults {
        let found = try cache.search(query, scope: nil, accountIDs: [accountID], limit: limit)
        let more = try found.count == limit && cache.search(query, scope: nil, accountIDs: [accountID], limit: limit + 1).count > limit
        let results = try found.map { conversation in
            let text = MatchSnippet.isVisible(query, in: conversation.message) ? nil : try cache.bodyText(messageID: conversation.message.messageID, accountID: accountID)
            return SearchOutput.Result(conversation, matched: conversation.message, matchedSnippet: text.flatMap { MatchSnippet.around(query, in: $0) })
        }
        return AccountResults(accountID: accountID, results: results, more: more)
    }

    private func remoteSearch(_ query: SearchQuery, accountID: String, limit: Int) async throws -> AccountResults {
        let client = try client(accountID)
        // The thread list doesn't say which message matched, so the message list is asked the same question.
        async let threadList = client.threads(query: query.raw, maxResults: limit)
        async let messageList = client.messages(query: query.raw, maxResults: 500)
        let (threads, messages) = try await (threadList, messageList)
        let matches = Dictionary(grouping: messages.messages ?? [], by: \.threadId).mapValues { Set($0.map(\.id)) }
        let cachedHistory = try cache.threadHistoryIDs(for: accountID)

        let results = try await withThrowingTaskGroup(of: SearchOutput.Result?.self, returning: [SearchOutput.Result].self) { group in
            for thread in threads.threads ?? [] {
                let isCurrent = thread.historyId != nil && cachedHistory[thread.id] == thread.historyId
                group.addTask {
                    try await remoteResult(ThreadRef(accountID: accountID, threadID: thread.id), query: query, matching: matches[thread.id] ?? [], isCurrent: isCurrent, client: client)
                }
            }
            var results: [SearchOutput.Result] = []
            for try await result in group { if let result { results.append(result) } }
            return results
        }
        return AccountResults(accountID: accountID, results: results, more: threads.nextPageToken != nil)
    }

    private func remoteResult(_ thread: ThreadRef, query: SearchQuery, matching: Set<String>, isCurrent: Bool, client: GmailClient) async throws -> SearchOutput.Result? {
        var messages = isCurrent ? try cache.thread(thread.threadID, accountID: thread.accountID) : []
        if messages.isEmpty {
            messages = try await GmailSearch.metadata([thread.threadID], accountID: thread.accountID, client: client)[thread] ?? []
        }
        guard let conversation = MailCache.conversation(thread, messages, matched: [], includesHidden: query.includesBinAndSpam) else { return nil }
        let matched = messages.filter { matching.contains($0.messageID) }.max { $0.date < $1.date }
        var snippet: String?
        if let matched, !MatchSnippet.isVisible(query, in: matched) {
            var text = try cache.bodyText(messageID: matched.messageID, accountID: thread.accountID)
            if text == nil, let content = try? await BodyLoader.fetchContent(messageID: matched.messageID, client: client).content {
                text = SearchText.plain(html: content.html, text: content.text)
            }
            snippet = text.flatMap { MatchSnippet.around(query, in: $0) }
        }
        return SearchOutput.Result(conversation, matched: matched, matchedSnippet: snippet)
    }

    public func show(_ reference: String, html: Bool) async throws -> MessageOutput {
        let (account, id) = try split(reference)
        let fetched = try await fetching(reference) { try await BodyLoader.fetchContent(messageID: id, client: client(account)) }
        return output(fetched.message, fetched.content, account: account, html: html)
    }

    public func thread(_ reference: String) async throws -> [MessageOutput] {
        let (account, id) = try split(reference)
        let client = try client(account)
        let thread = try await fetching(reference) { try await client.thread(id: id, format: .full) }
        var messages: [MessageOutput] = []
        for message in (thread.messages ?? []).sorted(by: { $0.date < $1.date }) {
            messages.append(output(message, try await BodyLoader.content(of: message, client: client), account: account, html: false))
        }
        return messages
    }

    public func attachments(_ reference: String, part: String?, into folder: URL) async throws -> [SavedAttachment] {
        let (account, id) = try split(reference)
        let client = try client(account)
        let (message, content) = try await fetching(reference) { try await BodyLoader.fetchContent(messageID: id, client: client) }
        let wanted = content.attachments.filter { part == nil ? !$0.isInline : ($0.partID ?? "") == part }
        if let part, wanted.isEmpty { throw MailReaderError.unknownPart(part, valid: content.attachments.map { $0.partID ?? "" }) }

        var downloads: [(AttachmentInfo, Data)] = []
        for attachment in wanted {
            if let attachmentID = attachment.attachmentID {
                downloads.append((attachment, try await client.attachment(messageID: id, attachmentID: attachmentID)))
            } else if let data = Self.embeddedData(part: attachment.partID, in: message.payload) {
                downloads.append((attachment, data))
            } else {
                throw MailReaderError.emptyAttachment(attachment.partID ?? "")
            }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try downloads.map { attachment, data in
            let url = try Self.save(data, named: Self.safeName(attachment.filename, mimeType: attachment.mimeType), into: folder)
            return SavedAttachment(part: attachment.partID ?? "", filename: url.lastPathComponent, mimeType: attachment.mimeType, size: data.count, path: url.path(percentEncoded: false))
        }
    }

    private func known(_ account: String) throws -> String {
        guard configured.contains(where: { $0.id == account }) else { throw MailReaderError.unknownAccount(account, valid: configured.map(\.id)) }
        return account
    }

    private func client(_ account: String) throws -> GmailClient {
        guard let client = clients(account) else { throw AuthError.notConfigured }
        return client
    }

    /// Splits `account/ID`; the ID goes into a request path, so only the characters real ones use are allowed.
    private func split(_ reference: String) throws -> (account: String, id: String) {
        let pieces = reference.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 2, !pieces[1].isEmpty,
              pieces[1].unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "-" || $0 == "_") })
        else { throw MailReaderError.badReference(reference) }
        return (try known(pieces[0]), pieces[1])
    }

    private func fetching<T>(_ reference: String, _ fetch: () async throws -> T) async throws -> T {
        do {
            return try await fetch()
        } catch GmailError.notFound {
            throw MailReaderError.notFound(reference)
        } catch GmailError.http(status: 400, _) {
            throw MailReaderError.notFound(reference)
        }
    }

    private func output(_ message: GmailMessage, _ content: MessageContent, account: String, html: Bool) -> MessageOutput {
        let headers = CachedMessage(accountID: account, message: message)
        return MessageOutput(
            message: headers.id,
            thread: "\(account)/\(message.threadId)",
            account: account,
            date: headers.date,
            from: headers.from?.formatted ?? "",
            to: headers.to.map(\.formatted),
            cc: headers.cc.map(\.formatted),
            subject: headers.subject,
            unread: headers.isUnread,
            text: SearchText.plain(html: content.html, text: content.text),
            html: html ? content.html : nil,
            attachments: content.attachments.map { AttachmentOutput(part: $0.partID ?? "", filename: $0.filename, mimeType: $0.mimeType, size: $0.size, inline: $0.isInline) }
        )
    }

    /// Small parts can carry their data in the message instead of an attachment ID.
    static func embeddedData(part id: String?, in part: GmailPart?) -> Data? {
        guard let part else { return nil }
        if part.partId == id, let data = part.body?.data { return Data(base64URLEncoded: data) }
        return part.parts?.lazy.compactMap { embeddedData(part: id, in: $0) }.first
    }

    /// A visible file name with no path in it, whatever the sender called the file.
    static func safeName(_ filename: String, mimeType: String) -> String {
        let last = filename.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        let printable = String(String.UnicodeScalarView(last.unicodeScalars.filter { !hidden.contains($0.properties.generalCategory) }))
        let visible = printable.drop { $0 == "." || $0 == "-" || $0.isWhitespace }
        let name = BodyLoader.fileName(String(visible), mimeType: mimeType)
        guard name.utf8.count > 200 else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 20 ? "" : ".\(ext)"
        var base = name.dropLast(suffix.count)
        while base.utf8.count + suffix.utf8.count > 200 { base.removeLast() }
        return base + suffix
    }

    private static func save(_ data: Data, named name: String, into folder: URL) throws -> URL {
        let folder = folder.absoluteURL.standardizedFileURL
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var number = 1
        while true {
            let candidate = number == 1 ? name : ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            let url = folder.appending(path: candidate, directoryHint: .notDirectory)
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }
}
