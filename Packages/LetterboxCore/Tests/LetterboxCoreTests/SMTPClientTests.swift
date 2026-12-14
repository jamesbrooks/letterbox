import Foundation
import Testing
@testable import LetterboxCore

struct SMTPClientTests {
    let message = Data("From: shop@home.example\r\nTo: priya@example.com\r\nSubject: Hi\r\n\r\nHello\r\n".utf8)

    func config(_ port: UInt16, security: String = "tls") -> AppConfig.SMTPServer {
        AppConfig.SMTPServer(host: "127.0.0.1", port: Int(port), security: security, username: "login@mailhost.example")
    }

    func envelope(_ data: Data? = nil, from: String = "shop@home.example") -> SMTPEnvelope {
        SMTPEnvelope(from: from, recipients: ["priya@example.com", "hidden@example.com"], data: data ?? message)
    }

    func refusal(_ body: () async throws -> Void) async -> SMTPError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? SMTPError
        }
    }

    @Test func readsMultiLineRepliesAndSendsOverTLS() async throws {
        let smtp = TestTLS.server()
        smtp.multiLineGreeting = true
        let port = try await smtp.start()
        defer { smtp.stop() }
        try await TestTLS.transport().send(envelope(), server: config(port), password: "secret")
        let transaction = try #require(smtp.transactions.first)
        #expect(transaction.mailFrom == "shop@home.example")
        #expect(transaction.recipients == ["priya@example.com", "hidden@example.com"])
        #expect(transaction.data == message)
    }

    @Test func prefersAuthPlainWhenOffered() async throws {
        let smtp = TestTLS.server(mechanisms: ["LOGIN", "PLAIN"])
        let port = try await smtp.start()
        defer { smtp.stop() }
        try await TestTLS.transport().send(envelope(), server: config(port), password: "secret")
        #expect(smtp.mechanismsUsed == ["PLAIN"])
        #expect(smtp.transactions.first?.username == "login@mailhost.example")
    }

    @Test func fallsBackToAuthLogin() async throws {
        let smtp = TestTLS.server(mechanisms: ["LOGIN"])
        let port = try await smtp.start()
        defer { smtp.stop() }
        try await TestTLS.transport().send(envelope(), server: config(port), password: "secret")
        #expect(smtp.mechanismsUsed == ["LOGIN"])
        #expect(smtp.transactions.count == 1)
    }

    @Test func serverWithoutPlainOrLoginIsAnAuthenticationProblem() async throws {
        let smtp = TestTLS.server(mechanisms: ["CRAM-MD5"])
        let port = try await smtp.start()
        defer { smtp.stop() }
        let error = await refusal { try await TestTLS.transport().send(envelope(), server: config(port), password: "secret") }
        guard case .authentication = error else { Issue.record("expected an authentication error, got \(String(describing: error))"); return }
        #expect(smtp.transactions.isEmpty)
    }

    @Test func wrongPasswordIsAnAuthenticationProblem() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        let error = await refusal { try await TestTLS.transport().send(envelope(), server: config(port), password: "wrong") }
        #expect(error == .authentication("535 5.7.8 Authentication credentials invalid"))
    }

    @Test func dotStuffsAndNormalisesLineEndings() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        let body = Data("Subject: Dots\n\n.hidden\r\n..two\n.\nend\n".utf8)
        try await TestTLS.transport().send(envelope(body), server: config(port), password: "secret")
        let received = String(decoding: try #require(smtp.transactions.first).data, as: UTF8.self)
        #expect(received == "Subject: Dots\r\n\r\n.hidden\r\n..two\r\n.\r\nend\r\n")
    }

    @Test func dotStuffingDoublesOnlyLeadingDots() {
        let stuffed = SMTPSession.dotStuffed(Data("a.b\r\n.c\r\n.".utf8))
        #expect(String(decoding: stuffed, as: UTF8.self) == "a.b\r\n..c\r\n..\r\n.\r\n")
    }

    @Test func temporaryAndPermanentRefusalsAreTold() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        smtp.rejectNextData(with: "451 4.3.0 Try again later")
        let temporary = await refusal { try await TestTLS.transport().send(envelope(), server: config(port), password: "secret") }
        #expect(temporary == .temporary("451 4.3.0 Try again later"))
        smtp.rejectNextData(with: "554 5.7.1 Message refused")
        let permanent = await refusal { try await TestTLS.transport().send(envelope(), server: config(port), password: "secret") }
        #expect(permanent == .rejected("554 5.7.1 Message refused"))
        let sender = await refusal { try await TestTLS.transport().send(envelope(from: "me@elsewhere.example"), server: config(port), password: "secret") }
        #expect(sender == .rejected("553 5.7.1 Sender address not owned by this login"))
        #expect(smtp.transactions.isEmpty)
    }

    @Test func silentServerTimesOut() async throws {
        let smtp = TestTLS.server()
        smtp.isSilent = true
        let port = try await smtp.start()
        defer { smtp.stop() }
        let started = Date()
        let error = await refusal { try await TestTLS.transport(timeout: 0.1).send(envelope(), server: config(port), password: "secret") }
        #expect(error == .temporary("the mail server stopped answering"))
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func dropAfterAcceptanceStillCountsAsSent() async throws {
        let smtp = TestTLS.server()
        smtp.dropAfterNextData()
        let port = try await smtp.start()
        defer { smtp.stop() }
        try await TestTLS.transport().send(envelope(), server: config(port), password: "secret")
        #expect(smtp.transactions.count == 1)
    }

    @Test func unansweredQuitDoesNotHoldAnAcceptedSend() async throws {
        let smtp = TestTLS.server()
        smtp.ignoresQuit = true
        let port = try await smtp.start()
        defer { smtp.stop() }
        let started = Date()
        try await TestTLS.transport(timeout: 30, quitTimeout: 0.05).send(envelope(), server: config(port), password: "secret")
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(smtp.transactions.count == 1)
    }

    @Test func untrustedCertificateIsRefused() async throws {
        let smtp = TestTLS.server()
        let port = try await smtp.start()
        defer { smtp.stop() }
        let error = await refusal { try await NetworkSMTPTransport(timeout: 10).send(envelope(), server: config(port), password: "secret") }
        guard case .temporary = error else { Issue.record("expected a TLS failure, got \(String(describing: error))"); return }
        #expect(smtp.transactions.isEmpty)
    }

    @Test func onlyImplicitTLSIsAccepted() async throws {
        let error = await refusal { try await TestTLS.transport().send(envelope(), server: config(1, security: "starttls"), password: "secret") }
        guard case .rejected = error else { Issue.record("expected a refusal, got \(String(describing: error))"); return }
    }

    @Test func readsAuthMechanismsFromEHLO() {
        let hello = SMTPSession.Reply(code: 250, lines: ["mail.example", "PIPELINING", "AUTH=LOGIN", "AUTH CRAM-MD5 plain"])
        #expect(SMTPSession.authMechanisms(hello) == ["LOGIN", "CRAM-MD5", "PLAIN"])
    }
}
