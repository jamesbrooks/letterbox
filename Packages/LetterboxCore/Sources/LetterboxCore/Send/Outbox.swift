import Foundation
import GRDB

public enum OutboxState: String, Codable, Sendable {
    /// Waiting for the undo window to pass, a retry, or a password.
    case queued
    case sending
    /// The SMTP server accepted it; the copy in Gmail's Sent is still to come.
    case sent
    /// Done; the row is removed straight after.
    case copied
    case failed
}

public struct OutboxItem: Codable, Sendable, Equatable, Identifiable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "outbox"

    public var id: Int64?
    public var accountID: String
    public var sendVia: String
    public var state: OutboxState
    public var raw: Data
    public var envelopeFrom: String
    public var recipients: [String]
    public var threadID: String?
    public var rfcMessageID: String
    public var subject: String
    public var draft: ComposeDraft
    public var notBefore: Date
    public var attempts: Int
    public var lastError: String?
    /// The server (SMTP or Gmail) took the message; it must never be sent again.
    public var accepted: Bool
    public var waitingForPassword: Bool
    /// Letterbox stopped while this was being sent.
    public var interrupted: Bool
    public var createdAt: Date

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    public var route: SendRoute { SendRoute(sendVia: sendVia) }
}

public enum OutboxEvent: Sendable, Equatable {
    case sent(accountID: String, subject: String)
    case failed(id: Int64, subject: String, reason: String)
    case needsPassword(server: String, username: String)
    case offline
}

/// Persistent outbox: queued → sending → sent → copied. Never resends a message a server accepted.
public actor Outbox {
    public static let maxAttempts = 8

    private let cache: MailCache
    private let clients: @Sendable (String) -> GmailClient?
    private let smtp: any SMTPTransport
    private let passwords: any SMTPPasswordStore
    private let servers: @Sendable (String) -> AppConfig.SMTPServer?
    private let now: @Sendable () -> Date
    private var handler: (@Sendable (OutboxEvent) -> Void)?
    private var inFlight: Int64?
    private var running: Task<Void, Never>?
    private var rerun = false
    private var wake: Task<Void, Never>?

    public init(cache: MailCache, clients: @escaping @Sendable (String) -> GmailClient?, smtp: any SMTPTransport, passwords: any SMTPPasswordStore, servers: @escaping @Sendable (String) -> AppConfig.SMTPServer?, now: @escaping @Sendable () -> Date = { .now }) {
        self.cache = cache
        self.clients = clients
        self.smtp = smtp
        self.passwords = passwords
        self.servers = servers
        self.now = now
    }

    public func setHandler(_ handler: @escaping @Sendable (OutboxEvent) -> Void) {
        self.handler = handler
    }

    // MARK: Queueing, undo, retry

    /// Builds the message now and queues it to go after `delay` seconds (the undo window).
    @discardableResult
    public func enqueue(_ draft: ComposeDraft, delay: TimeInterval) throws -> Int64 {
        let date = now()
        let raw = draft.raw(date: date)
        var item = OutboxItem(
            accountID: draft.accountID, sendVia: draft.sendVia, state: .queued, raw: raw, envelopeFrom: draft.from.address,
            recipients: draft.outgoing(date: date).envelopeRecipients, threadID: draft.threadID, rfcMessageID: draft.messageID,
            subject: draft.subject, draft: draft, notBefore: date.addingTimeInterval(max(delay, 0)), attempts: 0, lastError: nil,
            accepted: false, waitingForPassword: false, interrupted: false, createdAt: date
        )
        try cache.writer.write { db in try item.insert(db) }
        Log.send.info("Queued a message via \(draft.sendVia, privacy: .public) to \(item.recipients.count) recipients")
        kick()
        return item.id!
    }

    /// Takes a message back before it goes; nil once it's on its way.
    public func undo(_ id: Int64) throws -> ComposeDraft? {
        guard id != inFlight else { return nil }
        return try cache.writer.write { db in
            guard let item = try OutboxItem.fetchOne(db, key: id), item.state == .queued, !item.accepted else { return nil }
            try item.delete(db)
            return item.draft
        }
    }

    /// Tries a failed message again: only the Sent copy if the server already took it.
    public func retry(_ id: Int64) throws {
        try cache.writer.write { db in
            guard var item = try OutboxItem.fetchOne(db, key: id), item.state == .failed else { return }
            item.state = item.accepted ? .sent : .queued
            item.attempts = 0
            item.notBefore = .distantPast
            item.lastError = nil
            item.waitingForPassword = false
            try item.update(db)
        }
        kick()
    }

    /// Drops a failed or waiting message and returns its draft, for editing.
    public func discard(_ id: Int64) throws -> ComposeDraft? {
        guard id != inFlight else { return nil }
        return try cache.writer.write { db in
            guard let item = try OutboxItem.fetchOne(db, key: id), item.state == .failed || item.state == .queued else { return nil }
            try item.delete(db)
            return item.draft
        }
    }

    /// Releases messages that were waiting for an SMTP password.
    public func passwordChanged() {
        _ = try? cache.writer.write { db in
            try db.execute(sql: "UPDATE outbox SET waitingForPassword = 0, notBefore = ? WHERE waitingForPassword = 1", arguments: [Date.distantPast])
        }
        kick()
    }

    /// Run once at launch: a send interrupted by a quit is checked (Gmail) or handed to James (SMTP), never blindly repeated.
    public func recover() throws {
        try cache.writer.write { db in
            for var item in try OutboxItem.filter(Column("state") == OutboxState.sending.rawValue).fetchAll(db) {
                item.interrupted = true
                if item.route == .gmail {
                    item.state = .queued
                } else {
                    item.state = .failed
                    item.lastError = "Letterbox stopped while sending this, so it may already have gone out. Check before sending it again."
                }
                try item.update(db)
            }
        }
        kick()
    }

    public func items() throws -> [OutboxItem] {
        try cache.writer.read { db in try OutboxItem.order(Column("id")).fetchAll(db) }
    }

    // MARK: Draining

    private func kick() {
        Task { await self.drain() }
    }

    public func drain() async {
        if let running {
            rerun = true
            await running.value
            return
        }
        let task = Task { await self.drainUntilQuiet() }
        running = task
        await task.value
    }

    private func drainUntilQuiet() async {
        repeat {
            rerun = false
            await drainOnce()
        } while rerun
        running = nil
    }

    /// For an app about to be suspended: sends what's due, waits out undo windows and retries, and returns once nothing is left to go, the deadline passes or the task is cancelled.
    public func finishPending(until deadline: Date, sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) async {
        while !Task.isCancelled {
            await drain()
            guard let next = nextDue(), next <= deadline else { return }
            do {
                try await sleep(max(next.timeIntervalSince(now()), 1))
            } catch {
                return
            }
        }
    }

    /// When the next message still to go is due; nil when only failed or password-blocked ones remain.
    private func nextDue() -> Date? {
        ((try? items()) ?? [])
            .filter { ($0.state == .queued || $0.state == .sent || $0.state == .sending || $0.state == .copied) && !$0.waitingForPassword }
            .map(\.notBefore)
            .min()
    }

    private enum Outcome { case done, retryLater(Date), stop }

    private func drainOnce() async {
        let items: [OutboxItem]
        do {
            items = try self.items()
        } catch {
            Log.send.error("Couldn't read the outbox: \(error.localizedDescription, privacy: .public)")
            return
        }
        var earliest: Date?
        for item in items where item.state == .queued || item.state == .sent || item.state == .copied {
            if item.state == .copied {
                await finish(item)
                continue
            }
            if item.waitingForPassword { continue }
            if item.notBefore > now() {
                earliest = min(earliest ?? item.notBefore, item.notBefore)
                continue
            }
            inFlight = item.id
            let outcome = await process(item)
            inFlight = nil
            switch outcome {
            case .done: break
            case .retryLater(let date): earliest = min(earliest ?? date, date)
            case .stop:
                scheduleWake(at: nil)
                return
            }
        }
        scheduleWake(at: earliest)
    }

    private func process(_ item: OutboxItem) async -> Outcome {
        guard let client = clients(item.accountID) else { return .done }
        if item.state == .sent { return await copyToSent(item, client: client) }
        switch item.route {
        case .gmail: return await sendThroughGmail(item, client: client)
        case .smtp(let name): return await sendThroughSMTP(item, server: name, client: client)
        }
    }

    private func sendThroughGmail(_ item: OutboxItem, client: GmailClient) async -> Outcome {
        var item = item
        do {
            if item.interrupted || item.attempts > 0, !(try await client.messages(rfc822MessageID: item.rfcMessageID, labelID: "SENT")).isEmpty {
                Log.send.info("A message retried after an interruption was already in Sent")
                await finish(item)
                return .done
            }
            item.state = .sending
            try save(item)
            do {
                _ = try await client.sendMessage(raw: item.raw, threadID: item.threadID)
            } catch GmailError.notFound where item.threadID != nil {
                _ = try await client.sendMessage(raw: item.raw, threadID: nil)
            }
            item.accepted = true
            item.state = .copied
            try? save(item)
            await finish(item)
            return .done
        } catch {
            return failure(item, error, revertTo: .queued)
        }
    }

    private func sendThroughSMTP(_ item: OutboxItem, server name: String, client: GmailClient) async -> Outcome {
        var item = item
        guard let server = servers(name) else {
            return fail(item, SMTPError.notConfigured(name).localizedDescription)
        }
        let password: String?
        do {
            password = try passwords.password(for: server.username)
        } catch {
            return fail(item, "Couldn't read the SMTP password from the Keychain: \(error.localizedDescription)")
        }
        guard let password, !password.isEmpty else {
            waitForPassword(&item, server: name, username: server.username, reason: SMTPError.missingPassword.localizedDescription)
            return .done
        }
        do {
            item.state = .sending
            try save(item)
            let envelope = SMTPEnvelope(from: item.envelopeFrom, recipients: item.recipients, data: MIMEBuilder.removingBcc(item.raw))
            try await smtp.send(envelope, server: server, password: password)
        } catch let error as SMTPError {
            if case .authentication = error {
                item.state = .queued
                waitForPassword(&item, server: name, username: server.username, reason: error.localizedDescription)
                return .done
            }
            return failure(item, error, revertTo: .queued)
        } catch {
            return failure(item, error, revertTo: .queued)
        }
        Log.send.info("SMTP accepted a message via \(name, privacy: .public)")
        item.accepted = true
        item.state = .sent
        item.attempts = 0
        item.lastError = nil
        do {
            try save(item)
        } catch {
            Log.send.error("Couldn't record an accepted send: \(error.localizedDescription, privacy: .public)")
        }
        return await copyToSent(item, client: client)
    }

    /// Puts the Sent copy into Gmail, unless one with the same Message-ID is already there.
    private func copyToSent(_ item: OutboxItem, client: GmailClient) async -> Outcome {
        var item = item
        do {
            if try await client.messages(rfc822MessageID: item.rfcMessageID, labelID: "SENT").isEmpty {
                do {
                    _ = try await client.insertMessage(raw: item.raw, labelIDs: ["SENT"], threadID: item.threadID)
                } catch GmailError.notFound where item.threadID != nil {
                    _ = try await client.insertMessage(raw: item.raw, labelIDs: ["SENT"], threadID: nil)
                }
            } else {
                Log.send.info("The Sent copy was already in Gmail")
            }
            item.state = .copied
            try? save(item)
            await finish(item)
            return .done
        } catch {
            return failure(item, error, revertTo: .sent)
        }
    }

    private func waitForPassword(_ item: inout OutboxItem, server: String, username: String, reason: String) {
        item.state = .queued
        item.waitingForPassword = true
        item.lastError = reason
        try? save(item)
        handler?(.needsPassword(server: server, username: username))
    }

    private func failure(_ item: OutboxItem, _ error: any Error, revertTo state: OutboxState) -> Outcome {
        var item = item
        item.state = state
        if error.isOffline {
            try? save(item)
            handler?(.offline)
            return .stop
        }
        if case AuthError.signInRequired = error {
            item.lastError = error.localizedDescription
            try? save(item)
            return .done
        }
        guard Self.isTransient(error), item.attempts + 1 < Self.maxAttempts else {
            let prefix = item.accepted ? "Sent, but a copy couldn't be saved to Sent: " : ""
            return fail(item, prefix + error.localizedDescription)
        }
        item.attempts += 1
        item.notBefore = now().addingTimeInterval(ActionQueue.backoff(attempt: item.attempts))
        item.lastError = error.localizedDescription
        Log.send.info("Send step failed (\(error.localizedDescription, privacy: .public)); try \(item.attempts) of \(Self.maxAttempts)")
        try? save(item)
        return .retryLater(item.notBefore)
    }

    private func fail(_ item: OutboxItem, _ reason: String) -> Outcome {
        var item = item
        item.state = .failed
        item.lastError = reason
        Log.send.error("Sending failed: \(reason, privacy: .public)")
        try? save(item)
        if let id = item.id { handler?(.failed(id: id, subject: item.subject, reason: reason)) }
        return .done
    }

    private func finish(_ item: OutboxItem) async {
        if let draftID = item.draft.gmailDraftID, let client = clients(item.draft.accountID) {
            do {
                try await client.deleteDraft(id: draftID)
            } catch GmailError.notFound {
            } catch {
                Log.send.info("Couldn't delete the draft after sending: \(error.localizedDescription, privacy: .public)")
            }
        }
        try? remove(item.id)
        handler?(.sent(accountID: item.accountID, subject: item.subject))
    }

    private func remove(_ id: Int64?) throws {
        _ = try cache.writer.write { db in try OutboxItem.deleteOne(db, key: id) }
    }

    private func save(_ item: OutboxItem) throws {
        try cache.writer.write { db in try item.update(db) }
    }

    static func isTransient(_ error: any Error) -> Bool {
        switch error {
        case GmailError.rateLimited: true
        case GmailError.http(let status, _): status >= 500 || status == 429
        case SMTPError.temporary: true
        case is URLError: true
        default: false
        }
    }

    private func scheduleWake(at date: Date?) {
        wake?.cancel()
        guard let date else { return }
        let delay = max(date.timeIntervalSince(now()), 0.05)
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.drain()
        }
    }
}

extension MailCache {
    static func createOutbox(_ db: Database) throws {
        try db.create(table: "outbox") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("accountID", .text).notNull()
            t.column("sendVia", .text).notNull()
            t.column("state", .text).notNull()
            t.column("raw", .blob).notNull()
            t.column("envelopeFrom", .text).notNull()
            t.column("recipients", .jsonText).notNull()
            t.column("threadID", .text)
            t.column("rfcMessageID", .text).notNull()
            t.column("subject", .text).notNull()
            t.column("draft", .jsonText).notNull()
            t.column("notBefore", .datetime).notNull()
            t.column("attempts", .integer).notNull()
            t.column("lastError", .text)
            t.column("accepted", .boolean).notNull()
            t.column("waitingForPassword", .boolean).notNull()
            t.column("interrupted", .boolean).notNull()
            t.column("createdAt", .datetime).notNull()
        }
    }
}
