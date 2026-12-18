import Foundation

public enum UnsubscribeOutcome: Sendable, Equatable {
    /// Letterbox unsubscribed by one-click POST or by mail.
    case done(UnsubscribeRecord)
    /// The list only offers a web page, which the app opens.
    case openPage(URL, UnsubscribeRecord)

    public var record: UnsubscribeRecord {
        switch self {
        case .done(let record), .openPage(_, let record): record
        }
    }
}

public enum UnsubscribeError: LocalizedError, Equatable {
    case notAList
    case noIdentity
    case refused(Int)

    public var errorDescription: String? {
        switch self {
        case .notAList: "This message doesn't say how to unsubscribe."
        case .noIdentity: "There's no address to send the unsubscribe request from."
        case .refused(let status): "The list's server refused the request (HTTP \(status))."
        }
    }
}

/// Leaves a mailing list the way its headers ask, and remembers that it did.
public struct Unsubscriber: Sendable {
    let cache: MailCache
    let transport: any HTTPTransport
    let outbox: Outbox
    let now: @Sendable () -> Date

    public init(cache: MailCache, transport: any HTTPTransport, outbox: Outbox, now: @escaping @Sendable () -> Date = { .now }) {
        self.cache = cache
        self.transport = transport
        self.outbox = outbox
        self.now = now
    }

    @concurrent public func unsubscribe(_ message: CachedMessage, accounts: [AppConfig.Account]) async throws -> UnsubscribeOutcome {
        guard let unsubscribe = message.unsubscribe else { throw UnsubscribeError.notAList }
        let outcome: UnsubscribeOutcome
        switch unsubscribe.method {
        case .oneClick(let url):
            var request = URLRequest.form(url, [("List-Unsubscribe", "One-Click")])
            request.httpShouldHandleCookies = false
            request.timeoutInterval = 30
            let (_, response) = try await transport.send(request)
            guard (200 ..< 300).contains(response.statusCode) else { throw UnsubscribeError.refused(response.statusCode) }
            outcome = .done(record(message, .oneClick))
        case .mail(let mail):
            let original = OriginalMessage(accountID: message.accountID, messageID: message.messageID, threadID: message.threadID, from: message.from, to: message.to, cc: message.cc, subject: message.subject, date: message.date)
            guard let sender = ReplyRules.sender(for: original, accounts: accounts) else { throw UnsubscribeError.noIdentity }
            let draft = ComposeDraft(
                accountID: sender.accountID, from: sender.from, sendVia: sender.identity.sendVia,
                to: mail.to.map { EmailAddress(name: nil, address: $0) },
                subject: mail.subject.isEmpty ? "Unsubscribe" : mail.subject,
                html: BodyRenderer.plainTextHTML(mail.body)
            )
            try await outbox.enqueue(draft, delay: 0)
            outcome = .done(record(message, .mail))
        case .web(let url):
            outcome = .openPage(url, record(message, .web))
        }
        try cache.recordUnsubscribe(outcome.record)
        return outcome
    }

    private func record(_ message: CachedMessage, _ method: UnsubscribeRecord.Method) -> UnsubscribeRecord {
        UnsubscribeRecord(listKey: message.listKey, date: now(), method: method)
    }
}
