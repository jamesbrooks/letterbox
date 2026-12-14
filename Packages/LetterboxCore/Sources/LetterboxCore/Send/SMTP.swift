import Foundation
import NIO
import Security
import SwiftSMTP

/// What goes over SMTP: the envelope sender, every recipient (Bcc included) and the message without its Bcc header.
public struct SMTPEnvelope: Sendable, Equatable {
    public var from: String
    public var recipients: [String]
    public var data: Data

    public init(from: String, recipients: [String], data: Data) {
        self.from = from
        self.recipients = recipients
        self.data = data
    }
}

public enum SMTPError: Error, Equatable, Sendable {
    /// The server refused the login.
    case authentication(String)
    /// A permanent (5xx) refusal; sending again won't help.
    case rejected(String)
    /// A temporary (4xx) refusal or a lost connection before the message was accepted.
    case temporary(String)
    case missingPassword
    case notConfigured(String)
}

extension SMTPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .authentication(let reply): "The mail server didn't accept the password (\(reply))."
        case .rejected(let reply): "The mail server refused the message: \(reply)"
        case .temporary(let reply): "The mail server couldn't take the message yet: \(reply)"
        case .missingPassword: "Enter the SMTP password to send from this address."
        case .notConfigured(let name): "There's no [smtp.\(name)] section in config.toml."
        }
    }
}

public protocol SMTPTransport: Sendable {
    /// Returns once the server has accepted the message; throws `SMTPError` otherwise.
    func send(_ envelope: SMTPEnvelope, server: AppConfig.SMTPServer, password: String) async throws
}

/// swift-smtp with implicit TLS (or STARTTLS, or plain for local tests) and AUTH LOGIN; one event loop thread per send.
public struct SwiftSMTPTransport: SMTPTransport {
    /// swift-smtp has no reply timeout, so a server that goes quiet would hold the send forever.
    let timeout: TimeInterval

    public init(timeout: TimeInterval = 120) {
        self.timeout = timeout
    }

    public func send(_ envelope: SMTPEnvelope, server: AppConfig.SMTPServer, password: String) async throws {
        let encryption: Configuration.Server.Encryption = switch server.security.lowercased() {
        case "starttls": .startTLS(.always)
        case "plain", "none": .plain
        default: .ssl
        }
        let configuration = Configuration(
            server: .init(hostname: server.host, port: server.port, encryption: encryption),
            connectionTimeOut: .seconds(30),
            credentials: .init(username: server.username, password: password),
            featureFlags: [.useESMTP]
        )
        let tracker = AcceptanceTracker()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { group.shutdownGracefully { _ in } }
        // No connection cap: swift-smtp traps if a capped Mailer is freed right after a failed send.
        let mailer = Mailer(group: group, configuration: configuration, maxConnections: nil, transmissionLogger: tracker)
        let email = PrecomposedEmail(senderAddress: envelope.from, recipientAddresses: envelope.recipients, messageData: envelope.data)
        do {
            try await withTimeout(timeout) { try await mailer.send(email) }
        } catch {
            if tracker.accepted {
                Log.send.info("SMTP closed untidily after accepting the message: \(String(describing: error), privacy: .public)")
                return
            }
            throw Self.classify(error, authenticated: tracker.authenticated)
        }
    }

    private func withTimeout(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> Void) async throws {
        let pending = Locked<CheckedContinuation<Void, any Error>?>(nil)
        let finish: @Sendable (Result<Void, any Error>) -> Void = { result in
            pending.withLock { continuation in
                continuation?.resume(with: result)
                continuation = nil
            }
        }
        var timer: Task<Void, Never>?
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            pending.withLock { $0 = continuation }
            Task {
                do {
                    try await work()
                    finish(.success(()))
                } catch {
                    finish(.failure(error))
                }
            }
            timer = Task {
                try? await Task.sleep(for: .seconds(seconds))
                finish(.failure(SMTPError.temporary("the mail server stopped answering")))
            }
        }
        timer?.cancel()
    }

    static func classify(_ error: any Error, authenticated: Bool) -> SMTPError {
        if let error = error as? SMTPError { return error }
        guard let server = error as? ServerError else { return .temporary(String(describing: error)) }
        let reply = server.serverMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = Int(reply.prefix(3)) ?? 0
        if !authenticated && [530, 534, 535, 454].contains(code) { return .authentication(reply) }
        return (400 ..< 500).contains(code) ? .temporary(reply) : .rejected(reply)
    }
}

/// Watches swift-smtp's transcript: it writes QUIT only after DATA got its 250, so QUIT means the message was accepted.
final class AcceptanceTracker: SMTPLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var sawQuit = false
    private var sawMailFrom = false

    var accepted: Bool { lock.withLock { sawQuit } }
    var authenticated: Bool { lock.withLock { sawMailFrom } }

    func logSMTPMessage(_ message: @autoclosure () -> String) {
        let line = message()
        guard line.hasPrefix("💻") else { return }
        let command = line.dropFirst(2).trimmingCharacters(in: .whitespaces).uppercased()
        lock.withLock {
            if command.hasPrefix("QUIT") { sawQuit = true }
            if command.hasPrefix("MAIL FROM") { sawMailFrom = true }
        }
    }
}

// MARK: - Password

public protocol SMTPPasswordStore: Sendable {
    func password(for username: String) throws -> String?
    func setPassword(_ password: String, for username: String) throws
    func removePassword(for username: String) throws
}

public struct KeychainSMTPPasswordStore: SMTPPasswordStore {
    public static let service = "net.jamesbrooks.letterbox.smtp"

    public init() {}

    private func query(_ username: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: username]
    }

    public func password(for username: String) throws -> String? {
        var query = query(username)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    public func setPassword(_ password: String, for username: String) throws {
        let data = Data(password.utf8)
        let status = SecItemUpdate(query(username) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(username)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Letterbox SMTP (\(username))"
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    public func removePassword(for username: String) throws {
        let status = SecItemDelete(query(username) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

public final class MemorySMTPPasswordStore: SMTPPasswordStore, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [String: String]

    public init(_ passwords: [String: String] = [:]) {
        self.passwords = passwords
    }

    public func password(for username: String) throws -> String? { lock.withLock { passwords[username] } }
    public func setPassword(_ password: String, for username: String) throws { lock.withLock { passwords[username] = password } }
    public func removePassword(for username: String) throws { lock.withLock { passwords[username] = nil } }
}
