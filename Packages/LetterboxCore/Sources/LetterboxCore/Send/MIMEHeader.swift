import Foundation

/// RFC 5322 and RFC 2047 helpers for writing and reading header values.
public enum MIMEHeader {
    static let specials = CharacterSet(charactersIn: "()<>[]:;@\\,.\"")

    static func isPlainASCII(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F }
    }

    /// Encoded words (`=?UTF-8?B?...?=`) for text that isn't plain ASCII, short enough to fold under 78 characters.
    public static func encode(_ text: String) -> String {
        guard !isPlainASCII(text) else { return text }
        var words: [String] = []
        var chunk = ""
        for character in text {
            if (chunk + String(character)).utf8.count > 39 {
                words.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { words.append(chunk) }
        return words.map { "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?=" }.joined(separator: " ")
    }

    /// `Name <address>`, with the name quoted or encoded as needed.
    public static func address(_ address: EmailAddress) -> String {
        guard let name = address.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return address.address }
        let display: String
        if !isPlainASCII(name) {
            display = encode(name)
        } else if name.unicodeScalars.contains(where: specials.contains) {
            display = "\"" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        } else {
            display = name
        }
        return "\(display) <\(address.address)>"
    }

    /// A header line folded at whitespace so no line passes 78 characters where possible.
    public static func line(_ name: String, _ value: String) -> String {
        let words = value.split(separator: " ", omittingEmptySubsequences: false)
        var lines: [String] = []
        var current = "\(name):"
        for word in words {
            if current.count + 1 + word.count > 78 && current.count > name.count + 1 {
                lines.append(current)
                current = " \(word)"
            } else {
                current += " \(word)"
            }
        }
        lines.append(current)
        return lines.joined(separator: "\r\n")
    }

    /// Decodes RFC 2047 encoded words; whitespace between adjacent encoded words is dropped.
    public static func decode(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let pattern = #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let source = value as NSString
        var result = ""
        var location = 0
        var previousWasWord = false
        for match in regex.matches(in: value, range: NSRange(location: 0, length: source.length)) {
            let gap = source.substring(with: NSRange(location: location, length: match.range.location - location))
            if !(previousWasWord && gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { result += gap }
            let charset = source.substring(with: match.range(at: 1))
            let encoding = source.substring(with: match.range(at: 2)).uppercased()
            let text = source.substring(with: match.range(at: 3))
            let bytes = encoding == "B" ? Data(base64Encoded: padded(text)) : QuotedPrintable.decode(text.replacingOccurrences(of: "_", with: " "))
            if let bytes {
                result += MessageContent.decode(bytes, charset: charset)
                previousWasWord = true
            } else {
                result += source.substring(with: match.range)
                previousWasWord = false
            }
            location = match.range.location + match.range.length
        }
        return result + source.substring(from: location)
    }

    private static func padded(_ base64: String) -> String {
        let remainder = base64.count % 4
        return remainder == 0 ? base64 : base64 + String(repeating: "=", count: 4 - remainder)
    }

    /// The `<id>` entries of a Message-ID, In-Reply-To or References header.
    public static func messageIDs(_ value: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "<[^<>\\s]+>") else { return [] }
        let source = value as NSString
        return regex.matches(in: value, range: NSRange(location: 0, length: source.length)).map { source.substring(with: $0.range) }
    }

    public static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }

    /// A new Message-ID on the sender's domain.
    public static func newMessageID(from address: String) -> String {
        let domain = address.split(separator: "@").last.map(String.init) ?? "letterbox.local"
        return "<\(UUID().uuidString.lowercased())@\(domain)>"
    }
}

public enum QuotedPrintable {
    /// Encodes text with CRLF line breaks and soft breaks so no line passes 76 characters.
    public static func encode(_ text: String) -> String {
        let normalised = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalised.components(separatedBy: "\n").map(encodeLine).joined(separator: "\r\n")
    }

    private static func encodeLine(_ line: String) -> String {
        let bytes = Array(line.utf8)
        var output: [String] = []
        var current = ""
        for (index, byte) in bytes.enumerated() {
            let isLast = index == bytes.count - 1
            let token: String
            switch byte {
            case 0x20, 0x09:
                token = isLast ? String(format: "=%02X", byte) : String(UnicodeScalar(byte))
            case 0x21 ... 0x7E where byte != 0x3D:
                token = String(UnicodeScalar(byte))
            default:
                token = String(format: "=%02X", byte)
            }
            if current.count + token.count > 75 {
                output.append(current + "=")
                current = ""
            }
            current += token
        }
        output.append(current)
        return output.joined(separator: "\r\n")
    }

    public static func decode(_ text: String) -> Data? {
        var bytes: [UInt8] = []
        let source = Array(text.utf8)
        var index = 0
        while index < source.count {
            let byte = source[index]
            if byte == 0x3D {
                if index + 1 < source.count, source[index + 1] == 0x0A {
                    index += 2
                    continue
                }
                if index + 2 < source.count, source[index + 1] == 0x0D, source[index + 2] == 0x0A {
                    index += 3
                    continue
                }
                if index + 2 < source.count, let value = UInt8(String(decoding: source[(index + 1) ... (index + 2)], as: UTF8.self), radix: 16) {
                    bytes.append(value)
                    index += 3
                    continue
                }
            }
            bytes.append(byte)
            index += 1
        }
        return Data(bytes)
    }
}
