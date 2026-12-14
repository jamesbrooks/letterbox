import Foundation
import Security
@testable import LetterboxCore

/// A throwaway self-signed identity for 127.0.0.1, used only by the fake SMTP server in tests.
enum TestTLS {
    private static let pkcs12 = """
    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
    SwQgYQICCAA=
    """

    static func identity() -> SecIdentity {
        let data = Data(base64Encoded: pkcs12, options: .ignoreUnknownCharacters)!
        let options = [kSecImportExportPassphrase: "letterbox-test", kSecImportToMemoryOnly: true] as CFDictionary
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options, &items)
        precondition(status == errSecSuccess, "couldn't import the test identity: \(status)")
        let first = (items as! [[CFString: Any]])[0]
        return first[kSecImportItemIdentity] as! SecIdentity
    }

    static let certificate: Data = {
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity(), &certificate)
        return SecCertificateCopyData(certificate!) as Data
    }()

    /// Trusts only the fake server's own certificate.
    static let trust: @Sendable (SecTrust) -> Bool = { trust in
        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
        return chain?.first.map { SecCertificateCopyData($0) as Data } == certificate
    }

    static func transport(timeout: TimeInterval = 10, quitTimeout: TimeInterval = 5) -> NetworkSMTPTransport {
        NetworkSMTPTransport(timeout: timeout, quitTimeout: quitTimeout, trust: trust)
    }

    static func server(mechanisms: [String] = ["LOGIN", "PLAIN"]) -> FakeSMTPServer {
        FakeSMTPServer(username: "login@mailhost.example", password: "secret", ownedDomains: ["home.example"], identity: identity(), mechanisms: mechanisms)
    }
}
