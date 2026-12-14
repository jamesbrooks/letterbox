import Foundation

/// Builds the starting draft for each way a compose window opens.
public struct ComposeFactory: Sendable {
    let accounts: [AppConfig.Account]
    let clients: @Sendable (String) -> GmailClient?
    let bodies: BodyLoader

    public init(accounts: [AppConfig.Account], clients: @escaping @Sendable (String) -> GmailClient?, bodies: BodyLoader) {
        self.accounts = accounts
        self.clients = clients
        self.bodies = bodies
    }

    public func new(accountID: String?) -> ComposeDraft? {
        let account = accounts.first { $0.id == accountID } ?? accounts.first
        guard let account, let sender = ReplyRules.defaultSender(for: account) else { return nil }
        return ComposeDraft(kind: .new, accountID: account.id, from: sender.from, sendVia: sender.identity.sendVia)
    }

    /// Reply, reply all or forward: headers from Gmail, the body from the cache, the original's attachments for a forward.
    @concurrent public func respond(_ kind: ComposeKind, to message: CachedMessage) async throws -> ComposeDraft {
        guard let client = clients(message.accountID) else { throw AuthError.signInRequired }
        let headers = try await client.replyHeaders(messageID: message.messageID)
        let original = OriginalMessage(accountID: message.accountID, message: headers)
        guard let sender = ReplyRules.sender(for: original, accounts: accounts) else { throw ComposeError.noIdentity(message.accountID) }
        let body = try await bodies.content(of: message)
        let quoted = ComposeHTML.quotable(html: body.html, text: body.text, inlineImages: body.inlineImages)
        let (to, cc) = ReplyRules.recipients(kind, original: original, accounts: accounts)
        var draft = ComposeDraft(
            kind: kind, accountID: sender.accountID, from: sender.from, sendVia: sender.identity.sendVia, to: to, cc: cc,
            subject: ReplyRules.subject(kind, original: original.subject),
            html: kind == .forward ? ComposeHTML.forwardBody(original: original, quoted: quoted) : ComposeHTML.replyBody(original: original, quoted: quoted),
            threadID: message.threadID
        )
        if kind == .forward {
            for attachment in body.attachments where !(attachment.isInline && body.html != nil) {
                let data = try await bodies.attachmentData(attachment, of: message)
                draft.attachments.append(OutgoingAttachment(filename: attachment.filename, mimeType: attachment.mimeType, data: data))
            }
        } else {
            draft.inReplyTo = original.rfcMessageID
            draft.references = ReplyRules.references(for: original)
        }
        return draft
    }

    /// Opens a saved Gmail draft for editing, keeping its Message-ID, thread and draft id.
    @concurrent public func reopen(_ message: CachedMessage) async throws -> ComposeDraft {
        guard let client = clients(message.accountID) else { throw AuthError.signInRequired }
        async let draftID = client.draftID(forMessage: message.messageID)
        let parsed = MIMEParser.parse(try await client.rawMessage(id: message.messageID))
        let from = EmailAddress.parse(MIMEHeader.decode(parsed.header("From") ?? ""))
        let account = accounts.first { $0.id == message.accountID }
        let sender = from.flatMap { address in account.flatMap { ReplyRules.match(address.address, in: $0) } } ?? account.flatMap(ReplyRules.defaultSender)
        guard let sender else { throw ComposeError.noIdentity(message.accountID) }
        var html: String?
        var text: String?
        var inline: [String: String] = [:]
        var attachments: [OutgoingAttachment] = []
        for leaf in parsed.leaves {
            let disposition = leaf.header("Content-Disposition")?.lowercased() ?? ""
            if leaf.filename == nil && leaf.contentID == nil && leaf.contentType == "text/html" && html == nil {
                html = leaf.text
            } else if leaf.filename == nil && leaf.contentID == nil && leaf.contentType == "text/plain" && text == nil {
                text = leaf.text
            } else if let cid = leaf.contentID, leaf.contentType.hasPrefix("image/"), !disposition.hasPrefix("attachment") {
                inline[cid] = "data:\(leaf.contentType);base64,\(leaf.body.base64EncodedString())"
            } else {
                attachments.append(OutgoingAttachment(filename: leaf.filename ?? "attachment", mimeType: leaf.contentType, data: leaf.body))
            }
        }
        let bodyHTML = html.map { BodyRenderer.sanitizedFragment($0, inlineImages: inline) } ?? ComposeHTML.quotable(html: nil, text: text, inlineImages: [:])
        let decodeList = { (name: String) in EmailAddress.parseList(parsed.header(name).map(MIMEHeader.decode)) }
        return ComposeDraft(
            kind: .draft, accountID: sender.accountID, from: EmailAddress(name: from?.name ?? sender.from.name, address: from?.address ?? sender.from.address),
            sendVia: sender.identity.sendVia, to: decodeList("To"), cc: decodeList("Cc"), bcc: decodeList("Bcc"),
            subject: MIMEHeader.decode(parsed.header("Subject") ?? ""), html: bodyHTML, attachments: attachments,
            inReplyTo: parsed.header("In-Reply-To"), references: MIMEHeader.messageIDs(parsed.header("References") ?? ""),
            threadID: message.threadID, gmailDraftID: try await draftID, messageID: parsed.header("Message-ID")
        )
    }

    /// Every identity of every account, for the From menu, plus `current` if it's an alias.
    public func fromChoices(including current: ComposeDraft?) -> [SenderChoice] {
        var choices = accounts.flatMap { account in
            account.identities.map { SenderChoice(accountID: account.id, identity: $0, from: EmailAddress(name: $0.name, address: $0.address)) }
        }
        if let current, !choices.contains(where: { $0.accountID == current.accountID && $0.from.address.lowercased() == current.from.address.lowercased() }),
           let account = accounts.first(where: { $0.id == current.accountID }), let alias = ReplyRules.match(current.from.address, in: account) {
            let index = (choices.lastIndex { $0.accountID == current.accountID } ?? choices.count - 1) + 1
            choices.insert(alias, at: index)
        }
        return choices
    }
}

public enum ComposeError: Error, Equatable, LocalizedError {
    case noIdentity(String)
    case noRecipients
    case invalidAddress(String)

    public var errorDescription: String? {
        switch self {
        case .noIdentity(let id): "The \(id) account has no [[accounts.identities]] in config.toml to send from."
        case .noRecipients: "Add at least one recipient."
        case .invalidAddress(let address): "“\(address)” doesn't look like an email address."
        }
    }
}
