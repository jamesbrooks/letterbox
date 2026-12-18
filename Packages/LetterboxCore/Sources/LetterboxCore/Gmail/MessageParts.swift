import Foundation

public struct EmailAddress: Codable, Sendable, Equatable, Hashable {
    public var name: String?
    public var address: String

    public init(name: String?, address: String) {
        self.name = name
        self.address = address
    }

    public var displayName: String {
        if let name, !name.isEmpty { return name }
        return address
    }

    public var formatted: String {
        if let name, !name.isEmpty { return "\(name) <\(address)>" }
        return address
    }

    public static func parseList(_ header: String?) -> [EmailAddress] {
        guard let header else { return [] }
        var entries: [String] = []
        var current = ""
        var inQuotes = false
        var inAngle = false
        for character in header {
            switch character {
            case "\"": inQuotes.toggle()
            case "<" where !inQuotes: inAngle = true
            case ">" where !inQuotes: inAngle = false
            case ",", ";":
                if !inQuotes && !inAngle {
                    entries.append(current)
                    current = ""
                    continue
                }
            default: break
            }
            current.append(character)
        }
        entries.append(current)
        return entries.compactMap(parse)
    }

    public static func parse(_ text: String) -> EmailAddress? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            let address = String(trimmed[trimmed.index(after: open) ..< close]).trimmingCharacters(in: .whitespaces)
            var name = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
            name = name.replacingOccurrences(of: "\\\"", with: "\"")
            return EmailAddress(name: name.isEmpty ? nil : name, address: address)
        }
        return EmailAddress(name: nil, address: trimmed)
    }
}

public struct AttachmentInfo: Codable, Sendable, Equatable, Hashable {
    public var partID: String?
    public var filename: String
    public var mimeType: String
    public var size: Int
    public var attachmentID: String?
    public var contentID: String?
    public var isInline: Bool
}

public struct MessageContent: Sendable, Equatable {
    public var html: String?
    public var text: String?
    public var attachments: [AttachmentInfo]
    public var pendingBodies: [(partID: String, attachmentID: String, isHTML: Bool, charset: String?)]
    /// The first `text/calendar` part or `.ics` file, when its data came inline.
    public var calendar: String?
    /// The same part's attachment id when its data has to be fetched.
    public var pendingCalendar: (attachmentID: String, charset: String?)?

    public static func == (lhs: MessageContent, rhs: MessageContent) -> Bool {
        lhs.html == rhs.html && lhs.text == rhs.text && lhs.attachments == rhs.attachments && lhs.pendingBodies.count == rhs.pendingBodies.count && lhs.calendar == rhs.calendar
    }

    public init(payload: GmailPart?) {
        html = nil
        text = nil
        attachments = []
        pendingBodies = []
        if let payload { walk(payload) }
    }

    static func isCalendar(mimeType: String, filename: String) -> Bool {
        mimeType == "text/calendar" || mimeType == "application/ics" || filename.lowercased().hasSuffix(".ics")
    }

    private mutating func walk(_ part: GmailPart) {
        let mime = (part.mimeType ?? "text/plain").lowercased()
        if mime.hasPrefix("multipart/") {
            for child in part.parts ?? [] { walk(child) }
            return
        }
        let disposition = part.header("Content-Disposition")?.lowercased() ?? ""
        let contentID = part.header("Content-ID").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) }
        let filename = part.filename ?? ""
        if Self.isCalendar(mimeType: mime, filename: filename), calendar == nil, pendingCalendar == nil {
            let charset = Self.charset(part.header("Content-Type"))
            if let data = part.body?.data, let bytes = Data(base64URLEncoded: data) {
                calendar = Self.decode(bytes, charset: charset)
            } else if let attachmentID = part.body?.attachmentId {
                pendingCalendar = (attachmentID, charset)
            }
        }
        let isAttachment = !filename.isEmpty || disposition.hasPrefix("attachment") || (contentID != nil && !mime.hasPrefix("text/"))
        if isAttachment {
            attachments.append(AttachmentInfo(
                partID: part.partId,
                filename: filename.isEmpty ? "Untitled" : filename,
                mimeType: mime,
                size: part.body?.size ?? 0,
                attachmentID: part.body?.attachmentId,
                contentID: contentID,
                isInline: contentID != nil && !disposition.hasPrefix("attachment")
            ))
            return
        }
        guard mime == "text/html" || mime == "text/plain" else { return }
        let isHTML = mime == "text/html"
        let charset = Self.charset(part.header("Content-Type"))
        if let data = part.body?.data, let bytes = Data(base64URLEncoded: data) {
            let decoded = Self.decode(bytes, charset: charset)
            if isHTML {
                if html == nil { html = decoded } else { html! += decoded }
            } else if text == nil {
                text = decoded
            }
        } else if let attachmentID = part.body?.attachmentId {
            pendingBodies.append((part.partId ?? "", attachmentID, isHTML, charset))
        }
    }

    public static func charset(_ contentType: String?) -> String? {
        guard let contentType else { return nil }
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0].lowercased() == "charset" {
                return pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        return nil
    }

    public static func decode(_ data: Data, charset: String?) -> String {
        if let charset, charset.lowercased() != "utf-8", charset.lowercased() != "us-ascii" {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
                if let text = String(data: data, encoding: encoding) { return text }
            }
        }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }
}
