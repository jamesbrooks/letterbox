#if DEBUG
import Foundation
import Network
import Security

/// One SMTP transaction a fake server or transport accepted.
public struct SMTPTransaction: Sendable, Equatable {
    public var username: String?
    public var mailFrom: String
    public var recipients: [String]
    public var data: Data
}

/// An SMTP server on localhost that behaves like Purelymail: implicit TLS when given an identity, AUTH PLAIN or LOGIN, and MAIL FROM must be on a domain the login owns.
public final class FakeSMTPServer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "fake-smtp")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var accepted: [SMTPTransaction] = []
    private var rejectData: String?
    private var dropAfterData = false
    private var usedMechanisms: [String] = []
    private var silent = false
    private var longGreeting = false
    private var quitIgnored = false
    public let username: String
    public let password: String
    public let ownedDomains: Set<String>
    public let mechanisms: [String]
    private let identity: SecIdentity?

    public init(username: String, password: String, ownedDomains: Set<String>, identity: SecIdentity? = nil, mechanisms: [String] = ["LOGIN", "PLAIN"]) {
        self.username = username
        self.password = password
        self.ownedDomains = Set(ownedDomains.map { $0.lowercased() })
        self.identity = identity
        self.mechanisms = mechanisms
    }

    public var transactions: [SMTPTransaction] { lock.withLock { accepted } }

    /// The AUTH mechanism each login used, in order.
    public var mechanismsUsed: [String] { lock.withLock { usedMechanisms } }

    /// Accept connections but never answer.
    public var isSilent: Bool {
        get { lock.withLock { silent } }
        set { lock.withLock { silent = newValue } }
    }

    /// Greet with a multi-line 220 reply.
    public var multiLineGreeting: Bool {
        get { lock.withLock { longGreeting } }
        set { lock.withLock { longGreeting = newValue } }
    }

    /// Never answer QUIT, leaving the connection open.
    public var ignoresQuit: Bool {
        get { lock.withLock { quitIgnored } }
        set { lock.withLock { quitIgnored = newValue } }
    }

    fileprivate func usedMechanism(_ name: String) { lock.withLock { usedMechanisms.append(name) } }

    /// The next DATA gets this reply (for example "451 4.3.0 try later") instead of 250.
    public func rejectNextData(with reply: String) { lock.withLock { rejectData = reply } }

    /// Accept the next message, then drop the connection instead of answering QUIT.
    public func dropAfterNextData() { lock.withLock { dropAfterData = true } }

    public func start() async throws -> UInt16 {
        let parameters: NWParameters
        if let identity, let secIdentity = sec_identity_create(identity) {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
            parameters = NWParameters(tls: tls)
        } else {
            parameters = .tcp
        }
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        lock.withLock { self.listener = listener }
        listener.newConnectionHandler = { @Sendable [weak self] connection in self?.accept(connection) }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            let resumed = Locked(false)
            listener.stateUpdateHandler = { @Sendable state in
                let shouldResume = resumed.withLock { done in
                    guard !done else { return false }
                    switch state {
                    case .ready, .failed: done = true; return true
                    default: return false
                    }
                }
                guard shouldResume else { return }
                switch state {
                case .ready: continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        lock.withLock {
            listener?.cancel()
            connections.forEach { $0.cancel() }
            connections = []
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        let (silent, longGreeting) = lock.withLock { (silent, longGreeting) }
        guard !silent else { return }
        let session = Session(server: self, connection: connection)
        session.reply(longGreeting ? "220-fake.smtp ESMTP\r\n220-No unsolicited mail\r\n220 Ready" : "220 fake.smtp ESMTP")
        session.read()
    }

    fileprivate func record(_ transaction: SMTPTransaction) -> (reply: String, drop: Bool) {
        lock.withLock {
            if let reply = rejectData {
                rejectData = nil
                return (reply, false)
            }
            accepted.append(transaction)
            let drop = dropAfterData
            dropAfterData = false
            return ("250 2.0.0 queued", drop)
        }
    }

    private final class Session: @unchecked Sendable {
        enum Stage { case command, authPlain, authUser, authPassword, data }
        let server: FakeSMTPServer
        let connection: NWConnection
        var buffer = Data()
        var stage = Stage.command
        var user: String?
        var authed = false
        var from: String?
        var recipients: [String] = []
        var dropAfterReply = false

        init(server: FakeSMTPServer, connection: NWConnection) {
            self.server = server
            self.connection = connection
        }

        func reply(_ line: String, close: Bool = false) {
            connection.send(content: Data((line + "\r\n").utf8), completion: .contentProcessed { @Sendable [connection] _ in
                if close { connection.cancel() }
            })
        }

        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { @Sendable [self] data, _, complete, error in
                if let data { buffer.append(data) }
                process()
                if complete || error != nil { connection.cancel(); return }
                read()
            }
        }

        private func process() {
            while true {
                if stage == .data {
                    guard let end = buffer.range(of: Data("\r\n.\r\n".utf8)) else { return }
                    let body = String(decoding: buffer[buffer.startIndex ..< end.lowerBound], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex ..< end.upperBound)
                    let unstuffed = body.components(separatedBy: "\r\n").map { $0.hasPrefix("..") ? String($0.dropFirst()) : $0 }.joined(separator: "\r\n")
                    let (line, drop) = server.record(SMTPTransaction(username: user, mailFrom: from ?? "", recipients: recipients, data: Data((unstuffed + "\r\n").utf8)))
                    stage = .command
                    from = nil
                    recipients = []
                    if drop {
                        reply(line, close: true)
                        return
                    }
                    reply(line)
                    continue
                }
                guard let end = buffer.range(of: Data("\r\n".utf8)) else { return }
                let line = String(decoding: buffer[buffer.startIndex ..< end.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex ..< end.upperBound)
                handle(line)
            }
        }

        private func handle(_ line: String) {
            switch stage {
            case .authPlain:
                stage = .command
                plain(line)
                return
            case .authUser:
                user = Data(base64Encoded: line).map { String(decoding: $0, as: UTF8.self) }
                stage = .authPassword
                reply("334 UGFzc3dvcmQ6")
                return
            case .authPassword:
                let password = Data(base64Encoded: line).map { String(decoding: $0, as: UTF8.self) }
                stage = .command
                authed = user == server.username && password == server.password
                reply(authed ? "235 2.7.0 Authentication successful" : "535 5.7.8 Authentication credentials invalid")
                return
            case .command, .data:
                break
            }
            let upper = line.uppercased()
            if upper.hasPrefix("EHLO") || upper.hasPrefix("HELO") {
                let auth = server.mechanisms.isEmpty ? "" : "250-AUTH \(server.mechanisms.joined(separator: " "))\r\n"
                reply("250-fake.smtp\r\n250-PIPELINING\r\n250-SIZE 52428800\r\n\(auth)250 8BITMIME")
            } else if upper.hasPrefix("AUTH PLAIN"), server.mechanisms.contains("PLAIN") {
                server.usedMechanism("PLAIN")
                let token = line.dropFirst("AUTH PLAIN".count).trimmingCharacters(in: .whitespaces)
                if token.isEmpty {
                    stage = .authPlain
                    reply("334 ")
                } else {
                    plain(token)
                }
            } else if upper.hasPrefix("AUTH LOGIN"), server.mechanisms.contains("LOGIN") {
                server.usedMechanism("LOGIN")
                stage = .authUser
                reply("334 VXNlcm5hbWU6")
            } else if upper.hasPrefix("MAIL FROM:") {
                let address = Self.address(line)
                let domain = address.split(separator: "@").last.map { $0.lowercased() } ?? ""
                if !authed {
                    reply("530 5.7.0 Authentication required")
                } else if !server.ownedDomains.contains(domain) {
                    reply("553 5.7.1 Sender address not owned by this login")
                } else {
                    from = address
                    reply("250 2.1.0 Ok")
                }
            } else if upper.hasPrefix("RCPT TO:") {
                guard from != nil else { return reply("503 5.5.1 MAIL first") }
                recipients.append(Self.address(line))
                reply("250 2.1.5 Ok")
            } else if upper == "DATA" {
                guard !recipients.isEmpty else { return reply("503 5.5.1 RCPT first") }
                stage = .data
                reply("354 End data with <CR><LF>.<CR><LF>")
            } else if upper == "QUIT" {
                guard !server.ignoresQuit else { return }
                reply("221 2.0.0 Bye", close: true)
            } else if upper == "RSET" || upper == "NOOP" {
                reply("250 2.0.0 Ok")
            } else {
                reply("502 5.5.2 Unknown command")
            }
        }

        private func plain(_ token: String) {
            let parts = Data(base64Encoded: token).map { $0.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) } } ?? []
            user = parts.count == 3 ? parts[1] : nil
            authed = parts.count == 3 && parts[1] == server.username && parts[2] == server.password
            reply(authed ? "235 2.7.0 Authentication successful" : "535 5.7.8 Authentication credentials invalid")
        }

        static func address(_ line: String) -> String {
            guard let open = line.firstIndex(of: "<"), let close = line.lastIndex(of: ">"), open < close else {
                return line.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            }
            return String(line[line.index(after: open) ..< close])
        }
    }
}

/// A transport-level SMTP fake for tests and demo mode; it records what would have gone out.
public final class RecordingSMTPTransport: SMTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [SMTPTransaction] = []
    private var failures: [SMTPError] = []
    private var offline = false
    public var ownedDomains: Set<String>?

    public init(ownedDomains: Set<String>? = nil) {
        self.ownedDomains = ownedDomains
    }

    public var transactions: [SMTPTransaction] { lock.withLock { sent } }

    public func failNext(_ error: SMTPError) { lock.withLock { failures.append(error) } }

    public var isOffline: Bool {
        get { lock.withLock { offline } }
        set { lock.withLock { offline = newValue } }
    }

    public func send(_ envelope: SMTPEnvelope, server: AppConfig.SMTPServer, password: String) async throws {
        try lock.withLock {
            if offline { throw URLError(.notConnectedToInternet) }
            if !failures.isEmpty { throw failures.removeFirst() }
            if let ownedDomains, let domain = envelope.from.split(separator: "@").last.map({ $0.lowercased() }), !ownedDomains.contains(domain) {
                throw SMTPError.rejected("553 5.7.1 Sender address not owned by this login")
            }
            sent.append(SMTPTransaction(username: server.username, mailFrom: envelope.from, recipients: envelope.recipients, data: envelope.data))
        }
    }
}
#endif
