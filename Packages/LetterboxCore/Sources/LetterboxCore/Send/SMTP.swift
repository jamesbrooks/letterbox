import Foundation
import Network
import Security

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

/// A small SMTP client on Network.framework: implicit TLS, AUTH PLAIN or LOGIN, one connection per send.
public struct NetworkSMTPTransport: SMTPTransport {
    let timeout: TimeInterval
    let quitTimeout: TimeInterval
    /// Replaces the system's certificate check; only tests set it, to trust the fake server's own certificate.
    let trust: (@Sendable (SecTrust) -> Bool)?

    public init(timeout: TimeInterval = 120) {
        self.init(timeout: timeout, trust: nil)
    }

    init(timeout: TimeInterval, quitTimeout: TimeInterval = 5, trust: (@Sendable (SecTrust) -> Bool)?) {
        self.timeout = timeout
        self.quitTimeout = quitTimeout
        self.trust = trust
    }

    public func send(_ envelope: SMTPEnvelope, server: AppConfig.SMTPServer, password: String) async throws {
        guard server.security.lowercased() == "tls" else {
            throw SMTPError.rejected("security = \"\(server.security)\" isn't supported; use \"tls\" (implicit TLS)")
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: server.port)) else {
            throw SMTPError.rejected("port \(server.port) isn't valid")
        }
        let connection = NWConnection(host: NWEndpoint.Host(server.host), port: port, using: parameters())
        let session = SMTPSession(connection: connection, quitTimeout: quitTimeout)
        let progress = Locked(SMTPSession.Progress())
        let timeout = timeout
        defer { connection.cancel() }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await withTaskCancellationHandler {
                        try await session.run(envelope, username: server.username, password: password, progress: progress)
                    } onCancel: {
                        connection.cancel()
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw SMTPError.temporary("the mail server stopped answering")
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            let progress = progress.withLock { $0 }
            if progress.accepted {
                Log.send.info("SMTP closed untidily after accepting the message: \(String(describing: error), privacy: .public)")
                return
            }
            if let error = error as? SMTPError { throw error }
            throw SMTPError.temporary(String(describing: error))
        }
    }

    private func parameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        if let trust {
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { @Sendable _, secTrust, complete in
                complete(trust(sec_trust_copy_ref(secTrust).takeRetainedValue()))
            }, DispatchQueue(label: "smtp-trust"))
        }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 30
        return NWParameters(tls: tls, tcp: tcp)
    }

    static func classify(_ reply: SMTPSession.Reply, authenticated: Bool) -> SMTPError {
        if !authenticated && [530, 534, 535, 454].contains(reply.code) { return .authentication(reply.text) }
        return (400 ..< 500).contains(reply.code) ? .temporary(reply.text) : .rejected(reply.text)
    }
}

/// One SMTP conversation; it runs on a single task, so its buffer needs no lock.
final class SMTPSession: @unchecked Sendable {
    struct Reply: Equatable {
        var code: Int
        var lines: [String]
        var text: String { "\(code) " + lines.joined(separator: " ") }
    }

    struct Progress {
        var authenticated = false
        var accepted = false
    }

    private let connection: NWConnection
    private let quitTimeout: TimeInterval
    private var buffer = Data()

    init(connection: NWConnection, quitTimeout: TimeInterval) {
        self.connection = connection
        self.quitTimeout = quitTimeout
    }

    func run(_ envelope: SMTPEnvelope, username: String, password: String, progress: Locked<Progress>) async throws {
        try await open()
        try expect(await reply(), 220, progress)
        let hello = try await command("EHLO [127.0.0.1]", expecting: 250, progress)
        try await authenticate(Self.authMechanisms(hello), username: username, password: password, progress)
        progress.withLock { $0.authenticated = true }
        try await command("MAIL FROM:<\(envelope.from)>", expecting: 250, progress)
        for recipient in envelope.recipients {
            try expect(await send("RCPT TO:<\(recipient)>"), [250, 251], progress)
        }
        try await command("DATA", expecting: 354, progress)
        try await write(Self.dotStuffed(envelope.data))
        try expect(await reply(), 250, progress)
        progress.withLock { $0.accepted = true }
        await quit()
    }

    /// The message is already accepted, so QUIT gets only a short wait before the connection is dropped.
    private func quit() async {
        let quitTimeout = quitTimeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = try? await self.send("QUIT") }
            group.addTask { try? await Task.sleep(for: .seconds(quitTimeout)) }
            await group.next()
            connection.cancel()
            group.cancelAll()
        }
    }

    private func authenticate(_ mechanisms: Set<String>, username: String, password: String, _ progress: Locked<Progress>) async throws {
        if mechanisms.contains("PLAIN") {
            let token = Data("\0\(username)\0\(password)".utf8).base64EncodedString()
            try await command("AUTH PLAIN \(token)", expecting: 235, progress)
        } else if mechanisms.contains("LOGIN") {
            try await command("AUTH LOGIN", expecting: 334, progress)
            try await command(Data(username.utf8).base64EncodedString(), expecting: 334, progress)
            try await command(Data(password.utf8).base64EncodedString(), expecting: 235, progress)
        } else {
            throw SMTPError.authentication("the server offers neither AUTH PLAIN nor AUTH LOGIN")
        }
    }

    static func authMechanisms(_ hello: Reply) -> Set<String> {
        var mechanisms = Set<String>()
        for line in hello.lines.dropFirst() {
            let words = line.uppercased().split(whereSeparator: { $0 == " " || $0 == "=" })
            if words.first == "AUTH" { mechanisms.formUnion(words.dropFirst().map(String.init)) }
        }
        return mechanisms
    }

    /// Normalises line endings to CRLF, doubles leading dots, and adds the closing dot line.
    static func dotStuffed(_ data: Data) -> Data {
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        var out = Data(capacity: data.count + data.count / 50 + 8)
        for var line in lines {
            if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
            if line.first == UInt8(ascii: ".") { out.append(UInt8(ascii: ".")) }
            out.append(line)
            out.append(contentsOf: [13, 10])
        }
        out.append(contentsOf: Array(".\r\n".utf8))
        return out
    }

    @discardableResult
    private func command(_ line: String, expecting code: Int, _ progress: Locked<Progress>) async throws -> Reply {
        let reply = try await send(line)
        try expect(reply, [code], progress)
        return reply
    }

    private func expect(_ reply: Reply, _ code: Int, _ progress: Locked<Progress>) throws {
        try expect(reply, [code], progress)
    }

    private func expect(_ reply: Reply, _ codes: Set<Int>, _ progress: Locked<Progress>) throws {
        guard !codes.contains(reply.code) else { return }
        throw NetworkSMTPTransport.classify(reply, authenticated: progress.withLock { $0.authenticated })
    }

    private func send(_ line: String) async throws -> Reply {
        try await write(Data((line + "\r\n").utf8))
        return try await reply()
    }

    func reply() async throws -> Reply {
        var lines: [String] = []
        while true {
            let line = try await readLine()
            guard line.count >= 3, let code = Int(line.prefix(3)) else {
                throw SMTPError.temporary("the mail server sent an unreadable reply")
            }
            lines.append(String(line.dropFirst(4)))
            if line.count == 3 || line[line.index(line.startIndex, offsetBy: 3)] != "-" {
                return Reply(code: code, lines: lines)
            }
        }
    }

    private func readLine() async throws -> String {
        while true {
            if let end = buffer.firstRange(of: Data([13, 10])) {
                let line = String(decoding: buffer[buffer.startIndex ..< end.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex ..< end.upperBound)
                return line
            }
            buffer.append(try await receive())
        }
    }

    private func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { @Sendable data, _, complete, error in
                if let error {
                    continuation.resume(throwing: SMTPError.temporary(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: SMTPError.temporary(complete ? "the mail server closed the connection" : "no data from the mail server"))
                }
            }
        }
    }

    private func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { @Sendable error in
                if let error {
                    continuation.resume(throwing: SMTPError.temporary(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func open() async throws {
        let resumed = Locked(false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.stateUpdateHandler = { @Sendable state in
                let result: Result<Void, any Error>? = switch state {
                case .ready: .success(())
                case .failed(let error), .waiting(let error): .failure(SMTPError.temporary(error.localizedDescription))
                case .cancelled: .failure(SMTPError.temporary("the connection was cancelled"))
                default: nil
                }
                guard let result, resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(with: result)
            }
            connection.start(queue: DispatchQueue(label: "smtp"))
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
