import Foundation

public enum ComposeKind: String, Codable, Sendable {
    case new, reply, replyAll, forward, draft
}

/// The headers of a message being replied to or forwarded.
public struct OriginalMessage: Sendable, Equatable {
    public var accountID: String
    public var messageID: String
    public var threadID: String
    public var from: EmailAddress?
    public var replyTo: [EmailAddress]
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var deliveredTo: [String]
    public var subject: String
    public var date: Date
    public var rfcMessageID: String?
    public var references: [String]

    public init(accountID: String, messageID: String, threadID: String, from: EmailAddress?, replyTo: [EmailAddress] = [], to: [EmailAddress], cc: [EmailAddress] = [], deliveredTo: [String] = [], subject: String, date: Date, rfcMessageID: String? = nil, references: [String] = []) {
        self.accountID = accountID
        self.messageID = messageID
        self.threadID = threadID
        self.from = from
        self.replyTo = replyTo
        self.to = to
        self.cc = cc
        self.deliveredTo = deliveredTo
        self.subject = subject
        self.date = date
        self.rfcMessageID = rfcMessageID
        self.references = references
    }

    /// Reads the headers Gmail returns for a message (`format=metadata` or `full`).
    public init(accountID: String, message: GmailMessage) {
        let part = message.payload
        let all = { (name: String) in part?.headers?.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value) ?? [] }
        self.init(
            accountID: accountID,
            messageID: message.id,
            threadID: message.threadId,
            from: EmailAddress.parseList(part?.header("From")).first,
            replyTo: EmailAddress.parseList(part?.header("Reply-To")),
            to: EmailAddress.parseList(part?.header("To")),
            cc: EmailAddress.parseList(part?.header("Cc")),
            deliveredTo: all("Delivered-To").flatMap { EmailAddress.parseList($0).map(\.address) },
            subject: part?.header("Subject").map(MIMEHeader.decode) ?? "",
            date: message.date,
            rfcMessageID: part?.header("Message-ID")?.trimmingCharacters(in: .whitespaces),
            references: MIMEHeader.messageIDs(part?.header("References") ?? "")
        )
    }
}

/// Which account, identity and From address a message goes out with.
public struct SenderChoice: Equatable, Sendable, Hashable {
    public var accountID: String
    public var identity: AppConfig.Identity
    public var from: EmailAddress

    public init(accountID: String, identity: AppConfig.Identity, from: EmailAddress) {
        self.accountID = accountID
        self.identity = identity
        self.from = from
    }

    public var route: SendRoute { SendRoute(sendVia: identity.sendVia) }
}

/// `gmail` sends through the Gmail API; any other `send_via` names an `[smtp.<name>]` server.
public enum SendRoute: Equatable, Hashable, Sendable {
    case gmail
    case smtp(String)

    public init(sendVia: String) {
        self = sendVia.lowercased() == "gmail" ? .gmail : .smtp(sendVia)
    }

    public var name: String {
        switch self {
        case .gmail: "gmail"
        case .smtp(let name): name
        }
    }
}



public enum ReplyRules {
    /// The account that received the message decides the account; the first of James's addresses in To, Cc, then Delivered-To decides From.
    public static func sender(for original: OriginalMessage, accounts: [AppConfig.Account]) -> SenderChoice? {
        guard let account = accounts.first(where: { $0.id == original.accountID }) else { return nil }
        let candidates = original.to.map(\.address) + original.cc.map(\.address) + original.deliveredTo
        for address in candidates {
            if let choice = match(address, in: account) { return choice }
        }
        return defaultSender(for: account)
    }

    public static func defaultSender(for account: AppConfig.Account) -> SenderChoice? {
        guard let identity = account.identities.first(where: \.isDefault) ?? account.identities.first else { return nil }
        return SenderChoice(accountID: account.id, identity: identity, from: EmailAddress(name: identity.name, address: identity.address))
    }

    static func match(_ address: String, in account: AppConfig.Account) -> SenderChoice? {
        let lower = address.lowercased()
        if let identity = account.identities.first(where: { $0.address.lowercased() == lower }) {
            return SenderChoice(accountID: account.id, identity: identity, from: EmailAddress(name: identity.name, address: identity.address))
        }
        guard let domain = lower.split(separator: "@").last.map(String.init), lower.contains("@") else { return nil }
        if let identity = account.identities.first(where: { $0.catchAllDomain?.lowercased() == domain }) {
            return SenderChoice(accountID: account.id, identity: identity, from: EmailAddress(name: identity.name, address: lower))
        }
        return nil
    }

    /// Whether an address belongs to James: an account's Gmail address, an identity, or anything on a catch-all domain.
    public static func isMine(_ address: String, accounts: [AppConfig.Account]) -> Bool {
        let lower = address.lowercased()
        let domain = lower.split(separator: "@").last.map(String.init) ?? ""
        return accounts.contains { account in
            account.gmail.lowercased() == lower || account.identities.contains { identity in
                identity.address.lowercased() == lower || identity.catchAllDomain?.lowercased() == domain
            }
        }
    }

    /// To and Cc for a reply or reply all; James's own addresses are left out unless that leaves nobody.
    public static func recipients(_ kind: ComposeKind, original: OriginalMessage, accounts: [AppConfig.Account]) -> (to: [EmailAddress], cc: [EmailAddress]) {
        guard kind == .reply || kind == .replyAll else { return ([], []) }
        let mine = { (address: EmailAddress) in isMine(address.address, accounts: accounts) }
        let fromMe = original.from.map(mine) ?? false
        let target: [EmailAddress]
        if fromMe {
            target = original.to
        } else if !original.replyTo.isEmpty {
            target = original.replyTo
        } else {
            target = original.from.map { [$0] } ?? []
        }
        guard kind == .replyAll else { return (dedupe(target), []) }
        var seen = Set<String>()
        let to = dedupe((target + (fromMe ? [] : original.to)).filter { !mine($0) }, seen: &seen)
        let cc = dedupe(original.cc.filter { !mine($0) }, seen: &seen)
        if to.isEmpty && cc.isEmpty { return (dedupe(target), []) }
        if to.isEmpty { return (cc, []) }
        return (to, cc)
    }

    public static func subject(_ kind: ComposeKind, original: String) -> String {
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .reply, .replyAll:
            return trimmed.range(of: #"^(re|aw|sv)\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil ? trimmed : "Re: \(trimmed)"
        case .forward:
            return trimmed.range(of: #"^(fwd?|wg)\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil ? trimmed : "Fwd: \(trimmed)"
        case .new, .draft:
            return trimmed
        }
    }

    /// `References` for a reply: the original's references followed by its own Message-ID.
    public static func references(for original: OriginalMessage) -> [String] {
        var ids = original.references
        if let id = original.rfcMessageID, !ids.contains(id) { ids.append(id) }
        return ids
    }

    private static func dedupe(_ list: [EmailAddress]) -> [EmailAddress] {
        var seen = Set<String>()
        return dedupe(list, seen: &seen)
    }

    private static func dedupe(_ list: [EmailAddress], seen: inout Set<String>) -> [EmailAddress] {
        list.filter { seen.insert($0.address.lowercased()).inserted }
    }
}
