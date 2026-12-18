import Foundation
import Security

public struct BitbucketCredentials: Sendable, Equatable {
    public var username: String
    public var token: String

    public init(username: String, token: String) {
        self.username = username
        self.token = token
    }
}

/// Where the read-only Bitbucket API token lives: one item, username as its account.
public protocol BitbucketCredentialStore: Sendable {
    func credentials() throws -> BitbucketCredentials?
    func save(_ credentials: BitbucketCredentials) throws
    func remove() throws
}

public struct KeychainBitbucketCredentialStore: BitbucketCredentialStore {
    public static let service = "net.jamesbrooks.letterbox.bitbucket"

    public init() {}

    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service]
    }

    /// The first item under the service, whoever added it.
    public func credentials() throws -> BitbucketCredentials? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item = result as? [String: Any], let data = item[kSecValueData as String] as? Data,
              let username = item[kSecAttrAccount as String] as? String, let token = String(data: data, encoding: .utf8) else { throw KeychainError(status: status) }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return username.isEmpty || trimmed.isEmpty ? nil : BitbucketCredentials(username: username, token: trimmed)
    }

    public func save(_ credentials: BitbucketCredentials) throws {
        try remove()
        var item = base
        item[kSecAttrAccount as String] = credentials.username
        item[kSecValueData as String] = Data(credentials.token.utf8)
        item[kSecAttrLabel as String] = "Letterbox Bitbucket token"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func remove() throws {
        let status = SecItemDelete(base as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

public final class MemoryBitbucketCredentialStore: BitbucketCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: BitbucketCredentials?

    public init(_ credentials: BitbucketCredentials? = nil) {
        stored = credentials
    }

    public func credentials() throws -> BitbucketCredentials? { lock.withLock { stored } }
    public func save(_ credentials: BitbucketCredentials) throws { lock.withLock { stored = credentials } }
    public func remove() throws { lock.withLock { stored = nil } }
}
