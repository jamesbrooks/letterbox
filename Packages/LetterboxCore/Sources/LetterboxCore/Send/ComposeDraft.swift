import Foundation

/// The editable state of one message being written; saved as a Gmail draft and handed to the outbox.
public struct ComposeDraft: Codable, Sendable, Equatable {
    public var kind: ComposeKind
    public var accountID: String
    public var from: EmailAddress
    /// `gmail` or the name of an `[smtp.<name>]` server.
    public var sendVia: String
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var html: String
    public var attachments: [OutgoingAttachment]
    public var inReplyTo: String?
    public var references: [String]
    public var threadID: String?
    public var gmailDraftID: String?
    /// Stays the same across draft saves and the send, so the Sent copy can be found by it.
    public var messageID: String

    public init(kind: ComposeKind = .new, accountID: String, from: EmailAddress, sendVia: String, to: [EmailAddress] = [], cc: [EmailAddress] = [], bcc: [EmailAddress] = [], subject: String = "", html: String = "", attachments: [OutgoingAttachment] = [], inReplyTo: String? = nil, references: [String] = [], threadID: String? = nil, gmailDraftID: String? = nil, messageID: String? = nil) {
        self.kind = kind
        self.accountID = accountID
        self.from = from
        self.sendVia = sendVia
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.html = html
        self.attachments = attachments
        self.inReplyTo = inReplyTo
        self.references = references
        self.threadID = threadID
        self.gmailDraftID = gmailDraftID
        self.messageID = messageID ?? MIMEHeader.newMessageID(from: from.address)
    }

    public var route: SendRoute { SendRoute(sendVia: sendVia) }

    public var recipientCount: Int { to.count + cc.count + bcc.count }

    /// The message as it goes out: `data:` images become `cid:` parts and a plain-text alternative is added.
    public func outgoing(date: Date) -> OutgoingMessage {
        let (html, images) = ComposeHTML.extractInlineImages(html)
        return OutgoingMessage(
            from: from, to: to, cc: cc, bcc: bcc, subject: subject, html: html, text: ComposeHTML.plainText(html),
            attachments: attachments + images, inReplyTo: inReplyTo, references: references, messageID: messageID, date: date
        )
    }

    public func raw(date: Date) -> Data {
        MIMEBuilder.build(outgoing(date: date))
    }
}
