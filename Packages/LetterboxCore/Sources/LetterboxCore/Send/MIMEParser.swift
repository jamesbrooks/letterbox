import Foundation

/// A parsed MIME entity with its transfer encoding undone; enough to read back messages Letterbox builds.
public struct MIMEPart: Sendable, Equatable {
    public var headers: [(name: String, value: String)]
    public var body: Data
    public var parts: [MIMEPart]

    public static func == (lhs: MIMEPart, rhs: MIMEPart) -> Bool {
        lhs.headers.map(\.name) == rhs.headers.map(\.name) && lhs.headers.map(\.value) == rhs.headers.map(\.value) && lhs.body == rhs.body && lhs.parts == rhs.parts
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public func headers(_ name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    /// The lowercased media type, `text/plain` when missing.
    public var contentType: String {
        (header("Content-Type") ?? "text/plain").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "text/plain"
    }

    public func parameter(_ name: String, of headerName: String = "Content-Type") -> String? {
        guard let value = header(headerName) else { return nil }
        for parameter in value.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            let key = pair[0].lowercased()
            if key == name.lowercased() { return pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            if key == name.lowercased() + "*", let range = pair[1].range(of: "''") {
                return String(pair[1][range.upperBound...]).removingPercentEncoding
            }
        }
        return nil
    }

    public var text: String {
        MessageContent.decode(body, charset: parameter("charset"))
    }

    /// Every leaf part, depth first.
    public var leaves: [MIMEPart] {
        parts.isEmpty ? [self] : parts.flatMap(\.leaves)
    }

    public var filename: String? {
        parameter("filename", of: "Content-Disposition") ?? parameter("name")
    }

    public var contentID: String? {
        header("Content-ID").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) }
    }
}

public enum MIMEParser {
    public static func parse(_ data: Data) -> MIMEPart {
        let bytes = [UInt8](data)
        let (headerEnd, bodyStart) = splitHeaders(bytes)
        let headers = parseHeaders(String(decoding: bytes[0 ..< headerEnd], as: UTF8.self))
        let rawBody = Array(bytes[bodyStart...])
        var part = MIMEPart(headers: headers, body: Data(), parts: [])
        if part.contentType.hasPrefix("multipart/"), let boundary = part.parameter("boundary") {
            part.parts = split(rawBody, boundary: boundary).map { parse(Data($0)) }
            return part
        }
        switch part.header("Content-Transfer-Encoding")?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64":
            let text = String(decoding: rawBody, as: UTF8.self).components(separatedBy: .whitespacesAndNewlines).joined()
            part.body = Data(base64Encoded: text) ?? Data()
        case "quoted-printable":
            part.body = QuotedPrintable.decode(String(decoding: rawBody, as: UTF8.self)) ?? Data()
        default:
            part.body = Data(rawBody)
        }
        return part
    }

    private static func splitHeaders(_ bytes: [UInt8]) -> (Int, Int) {
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x0A {
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A { return (index, index + 2) }
                if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A { return (index, index + 3) }
            }
            index += 1
        }
        return (bytes.count, bytes.count)
    }

    static func parseHeaders(_ text: String) -> [(name: String, value: String)] {
        var result: [(name: String, value: String)] = []
        for line in text.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if !result.isEmpty { result[result.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces) }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            result.append((String(line[..<colon]), String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
        }
        return result
    }

    private static func split(_ body: [UInt8], boundary: String) -> [[UInt8]] {
        let text = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        var parts: [[UInt8]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "--\(boundary)--" {
                if let current { parts.append(Array(current.joined(separator: "\r\n").utf8)) }
                return parts
            }
            if line == "--\(boundary)" {
                if let current { parts.append(Array(current.joined(separator: "\r\n").utf8)) }
                current = []
                continue
            }
            current?.append(line)
        }
        if let current { parts.append(Array(current.joined(separator: "\r\n").utf8)) }
        return parts
    }
}
