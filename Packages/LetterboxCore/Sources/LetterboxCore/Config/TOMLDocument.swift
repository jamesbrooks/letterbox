import Foundation
import TOMLDecoder

struct TOMLDocument {
    let file: String
    let text: String
    var root: [String: Any]
    var overlayPrefix: String?

    init(text: String, file: String) throws(ConfigError) {
        self.file = file
        self.text = text
        do {
            root = try [String: Any](TOMLTable(source: text))
        } catch {
            throw Self.error(from: error, file: file)
        }
    }

    private static func error(from error: TOMLError, file: String) -> ConfigError {
        let description = error.description
        guard let match = description.firstMatch(of: /^\(Line (\d+)\) (.*)$/) else {
            return ConfigError(file: file, problem: description)
        }
        return ConfigError(file: file, line: Int(match.1), problem: String(match.2))
    }

    func line(of path: [String]) -> Int? {
        if let overlayPrefix, let line = scanLine(of: [overlayPrefix] + path) { return line }
        return scanLine(of: path)
    }

    private func scanLine(of path: [String]) -> Int? {
        var header: [String] = []
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                let name = line.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: "]").first ?? ""
                header = Self.keyPath(String(name))
                if header == path { return index + 1 }
            } else if let equals = line.firstIndex(of: "="), !line.hasPrefix("#") {
                if header + Self.keyPath(String(line[..<equals])) == path { return index + 1 }
            }
        }
        return nil
    }

    private static func keyPath(_ key: String) -> [String] {
        key.split(separator: ".").map {
            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
    }
}

struct TableReader {
    let document: TOMLDocument
    let table: [String: Any]
    let path: [String]

    func error(_ key: String?, _ problem: String) -> ConfigError {
        let keyPath = path + (key.map { [$0] } ?? [])
        return ConfigError(file: document.file, line: document.line(of: keyPath), problem: problem)
    }

    private func name(_ key: String) -> String { (path + [key]).joined(separator: ".") }

    private func value<T>(_ key: String, as _: T.Type, described: String) throws(ConfigError) -> T? {
        guard let raw = table[key] else { return nil }
        guard let value = raw as? T else { throw error(key, "\(name(key)) should be \(described)") }
        return value
    }

    func string(_ key: String) throws(ConfigError) -> String? {
        try value(key, as: String.self, described: "a string")
    }

    func requiredString(_ key: String) throws(ConfigError) -> String {
        guard let value = try string(key) else { throw error(nil, "\(name(key)) is missing") }
        return value
    }

    func int(_ key: String) throws(ConfigError) -> Int? {
        try value(key, as: Int64.self, described: "a whole number").map { Int($0) }
    }

    func bool(_ key: String) throws(ConfigError) -> Bool? {
        try value(key, as: Bool.self, described: "true or false")
    }

    func number(_ key: String) throws(ConfigError) -> Double? {
        guard let raw = table[key] else { return nil }
        if let int = raw as? Int64 { return Double(int) }
        if let double = raw as? Double { return double }
        throw error(key, "\(name(key)) should be a number")
    }

    func strings(_ key: String) throws(ConfigError) -> [String]? {
        guard let raw = table[key] else { return nil }
        guard let array = raw as? [Any], let strings = array as? [String] else { throw error(key, "\(name(key)) should be a list of strings") }
        return strings
    }

    func table(_ key: String) throws(ConfigError) -> TableReader? {
        try value(key, as: [String: Any].self, described: "a table").map {
            TableReader(document: document, table: $0, path: path + [key])
        }
    }

    func tables(_ key: String) throws(ConfigError) -> [TableReader]? {
        guard let raw = table[key] else { return nil }
        guard let array = raw as? [Any], let tables = array as? [[String: Any]] else {
            throw error(key, "\(name(key)) should be a list of [[\(name(key))]] tables")
        }
        return tables.map { TableReader(document: document, table: $0, path: path + [key]) }
    }

    func stringTable(_ key: String) throws(ConfigError) -> [String: String]? {
        guard let table = try table(key) else { return nil }
        var result: [String: String] = [:]
        for name in table.table.keys {
            result[name] = try table.string(name)
        }
        return result
    }
}
