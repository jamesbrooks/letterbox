import Foundation

public struct OutgoingAttachment: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: UUID
    public var filename: String
    public var mimeType: String
    public var data: Data
    /// Set for images shown inline through `cid:`.
    public var contentID: String?

    public init(id: UUID = UUID(), filename: String, mimeType: String, data: Data, contentID: String? = nil) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
        self.contentID = contentID
    }
}

/// Everything needed to write one message's MIME.
public struct OutgoingMessage: Codable, Sendable, Equatable {
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var html: String
    public var text: String
    public var attachments: [OutgoingAttachment]
    public var inReplyTo: String?
    public var references: [String]
    public var messageID: String
    public var date: Date

    public init(from: EmailAddress, to: [EmailAddress], cc: [EmailAddress] = [], bcc: [EmailAddress] = [], subject: String, html: String, text: String, attachments: [OutgoingAttachment] = [], inReplyTo: String? = nil, references: [String] = [], messageID: String, date: Date) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.html = html
        self.text = text
        self.attachments = attachments
        self.inReplyTo = inReplyTo
        self.references = references
        self.messageID = messageID
        self.date = date
    }

    /// SMTP envelope recipients: To, Cc and Bcc, once each.
    public var envelopeRecipients: [String] {
        var seen = Set<String>()
        return (to + cc + bcc).map(\.address).filter { seen.insert($0.lowercased()).inserted }
    }
}

public enum MIMEBuilder {
    /// The full message with Bcc kept, as Gmail stores a sent copy; strip Bcc with `removingBcc` before SMTP.
    public static func build(_ message: OutgoingMessage, boundary: () -> String = { "lb-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }) -> Data {
        var headers: [String] = []
        headers.append(MIMEHeader.line("From", MIMEHeader.address(message.from)))
        if !message.to.isEmpty { headers.append(MIMEHeader.line("To", message.to.map(MIMEHeader.address).joined(separator: ", "))) }
        if !message.cc.isEmpty { headers.append(MIMEHeader.line("Cc", message.cc.map(MIMEHeader.address).joined(separator: ", "))) }
        if !message.bcc.isEmpty { headers.append(MIMEHeader.line("Bcc", message.bcc.map(MIMEHeader.address).joined(separator: ", "))) }
        headers.append(MIMEHeader.line("Subject", MIMEHeader.encode(message.subject)))
        headers.append("Date: \(MIMEHeader.date(message.date))")
        headers.append("Message-ID: \(message.messageID)")
        if let inReplyTo = message.inReplyTo { headers.append("In-Reply-To: \(inReplyTo)") }
        if !message.references.isEmpty { headers.append(MIMEHeader.line("References", message.references.joined(separator: " "))) }
        headers.append("MIME-Version: 1.0")

        let referenced = Set(message.attachments.compactMap { attachment in
            attachment.contentID.flatMap { message.html.contains("cid:\($0)") ? $0 : nil }
        })
        let inline = message.attachments.filter { $0.contentID.map(referenced.contains) ?? false }
        let files = message.attachments.filter { !($0.contentID.map(referenced.contains) ?? false) }

        var body = alternative(text: message.text, html: htmlDocument(message.html), boundary: boundary())
        if !inline.isEmpty {
            body = multipart("related", [body] + inline.map { attachmentPart($0, inline: true) }, boundary: boundary(), extra: " type=\"multipart/alternative\";")
        }
        if !files.isEmpty {
            body = multipart("mixed", [body] + files.map { attachmentPart($0, inline: false) }, boundary: boundary())
        }
        return Data((headers.joined(separator: "\r\n") + "\r\n" + body).utf8)
    }

    /// The message without its Bcc header, for SMTP recipients.
    public static func removingBcc(_ raw: Data) -> Data {
        removingHeader("Bcc", from: raw)
    }

    public static func removingHeader(_ name: String, from raw: Data) -> Data {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = raw.range(of: separator) else { return raw }
        let head = String(decoding: raw[raw.startIndex ..< end.lowerBound], as: UTF8.self)
        var kept: [String] = []
        var skipping = false
        for line in head.components(separatedBy: "\r\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if !skipping { kept.append(line) }
                continue
            }
            skipping = line.lowercased().hasPrefix(name.lowercased() + ":")
            if !skipping { kept.append(line) }
        }
        return Data(kept.joined(separator: "\r\n").utf8) + raw[end.lowerBound...]
    }

    static func htmlDocument(_ fragment: String) -> String {
        "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\"></head><body>\(fragment)</body></html>"
    }

    /// A body part: its headers, a blank line, its content (no trailing CRLF).
    private static func part(_ headers: [String], _ content: String) -> String {
        headers.joined(separator: "\r\n") + "\r\n\r\n" + content
    }

    private static func alternative(text: String, html: String, boundary: String) -> String {
        let textPart = part(["Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: quoted-printable"], QuotedPrintable.encode(text))
        let htmlPart = part(["Content-Type: text/html; charset=utf-8", "Content-Transfer-Encoding: quoted-printable"], QuotedPrintable.encode(html))
        return multipart("alternative", [textPart, htmlPart], boundary: boundary)
    }

    private static func multipart(_ subtype: String, _ parts: [String], boundary: String, extra: String = "") -> String {
        var lines = ["Content-Type: multipart/\(subtype);\(extra)\r\n boundary=\"\(boundary)\"", ""]
        for part in parts {
            lines.append("--\(boundary)")
            lines.append(part)
        }
        lines.append("--\(boundary)--")
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    private static func attachmentPart(_ attachment: OutgoingAttachment, inline: Bool) -> String {
        let name = parameter("name", attachment.filename)
        var headers = [
            "Content-Type: \(attachment.mimeType); \(name)",
            "Content-Transfer-Encoding: base64",
            "Content-Disposition: \(inline ? "inline" : "attachment"); \(parameter("filename", attachment.filename))",
        ]
        if inline, let contentID = attachment.contentID { headers.append("Content-ID: <\(contentID)>") }
        let base64 = attachment.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        return part(headers, base64)
    }

    /// `name="file.pdf"`, or RFC 2231 `name*=UTF-8''…` when the name isn't plain ASCII.
    static func parameter(_ key: String, _ value: String) -> String {
        if MIMEHeader.isPlainASCII(value) {
            return "\(key)=\"\(value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "!#$&+-.^_`|~")).subtracting(CharacterSet(charactersIn: "%"))
        let ascii = CharacterSet(charactersIn: Unicode.Scalar(0x21) ... Unicode.Scalar(0x7E)).intersection(allowed)
        return "\(key)*=UTF-8''\(value.addingPercentEncoding(withAllowedCharacters: ascii) ?? value)"
    }
}
