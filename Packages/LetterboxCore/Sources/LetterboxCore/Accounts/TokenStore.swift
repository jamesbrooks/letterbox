import Foundation
import Security

public protocol TokenStore: Sendable {
    func refreshToken(for accountID: String) throws -> String?
    func setRefreshToken(_ token: String, for accountID: String) throws
    func removeRefreshToken(for accountID: String) throws
}

public struct KeychainError: Error, Equatable {
    public let status: OSStatus
}

public struct KeychainTokenStore: TokenStore {
    public static let defaultService = "net.jamesbrooks.letterbox.google"
    private let service: String
    private let label: String

    public init(service: String = defaultService, label: String = "Letterbox Google sign-in") {
        self.service = service
        self.label = label
    }

    private func query(_ accountID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: accountID]
    }

    public func refreshToken(for accountID: String) throws -> String? {
        var query = query(accountID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    public func setRefreshToken(_ token: String, for accountID: String) throws {
        let data = Data(token.utf8)
        let status = SecItemUpdate(query(accountID) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(accountID)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "\(label) (\(accountID))"
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    public func removeRefreshToken(for accountID: String) throws {
        let status = SecItemDelete(query(accountID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

public final class MemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String]

    public init(_ tokens: [String: String] = [:]) {
        self.tokens = tokens
    }

    public func refreshToken(for accountID: String) throws -> String? {
        lock.withLock { tokens[accountID] }
    }

    public func setRefreshToken(_ token: String, for accountID: String) throws {
        lock.withLock { tokens[accountID] = token }
    }

    public func removeRefreshToken(for accountID: String) throws {
        lock.withLock { tokens[accountID] = nil }
    }
}
