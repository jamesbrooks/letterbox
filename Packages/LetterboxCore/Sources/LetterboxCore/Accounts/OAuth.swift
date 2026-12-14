import CryptoKit
import Foundation

public enum AuthError: Error, Equatable, Sendable {
    case notConfigured
    case signInRequired
    case cancelled
    case stateMismatch
    case missingCode
    case denied(String)
    case wrongAccount(expected: String, actual: String)
    case tokenEndpoint(status: Int, message: String)
}

extension AuthError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Letterbox has no Google client ID."
        case .signInRequired: "Sign in again to keep this account in sync."
        case .cancelled: "Sign-in was cancelled."
        case .stateMismatch, .missingCode: "Google sent an unexpected sign-in response. Try again."
        case .denied(let reason): "Google didn't allow the sign-in (\(reason))."
        case .wrongAccount(let expected, let actual): "You signed in as \(actual), but this account is \(expected)."
        case .tokenEndpoint(let status, let message): "Google's token service failed (\(status)): \(message)"
        }
    }
}

public struct OAuthConfiguration: Sendable, Equatable {
    public static let baseScopes = [
        "openid",
        "email",
        "https://www.googleapis.com/auth/gmail.modify",
        "https://www.googleapis.com/auth/gmail.compose",
        "https://www.googleapis.com/auth/gmail.send",
        "https://www.googleapis.com/auth/contacts.readonly",
        "https://www.googleapis.com/auth/contacts.other.readonly",
        "https://www.googleapis.com/auth/directory.readonly",
    ]
    public static let pubsubScope = "https://www.googleapis.com/auth/pubsub"

    public var clientID: String
    public var authorizationEndpoint = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    public var tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    public var revocationEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!

    public init?(clientID: String?) {
        guard let clientID = clientID?.trimmingCharacters(in: .whitespaces),
              clientID.hasSuffix(".apps.googleusercontent.com"),
              !clientID.hasPrefix("YOUR_") else { return nil }
        self.clientID = clientID
    }

    public var redirectScheme: String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    public var redirectURI: String { "\(redirectScheme):/oauth2redirect" }

    public static func scopes(includePubSub: Bool) -> [String] {
        includePubSub ? baseScopes + [pubsubScope] : baseScopes
    }
}

public struct PKCE: Sendable, Equatable {
    public let verifier: String
    public let challenge: String

    public init(verifier: String) {
        self.verifier = verifier
        challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
    }

    public static func generate() -> PKCE {
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        return PKCE(verifier: Data(bytes).base64URLEncoded)
    }
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded text: String) {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 = base64.filter { !$0.isWhitespace }
        while base64.count % 4 != 0 { base64 += "=" }
        self.init(base64Encoded: base64)
    }
}

public struct TokenResponse: Decodable, Sendable, Equatable {
    public var accessToken: String
    public var expiresIn: Int
    public var refreshToken: String?
    public var scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
    }
}

public struct AuthorizationRequest: Sendable {
    public let url: URL
    public let state: String
    public let pkce: PKCE
    public let callbackScheme: String
}

public struct OAuthClient: Sendable {
    public let configuration: OAuthConfiguration
    private let transport: any HTTPTransport

    public init(configuration: OAuthConfiguration, transport: any HTTPTransport) {
        self.configuration = configuration
        self.transport = transport
    }

    public func authorizationRequest(loginHint: String, includePubSub: Bool, pkce: PKCE = .generate(), state: String = UUID().uuidString) -> AuthorizationRequest {
        var components = URLComponents(url: configuration.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: OAuthConfiguration.scopes(includePubSub: includePubSub).joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "login_hint", value: loginHint),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        return AuthorizationRequest(url: components.url!, state: state, pkce: pkce, callbackScheme: configuration.redirectScheme)
    }

    public func code(fromCallback url: URL, expectedState: String) throws(AuthError) -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        if let error = value("error") { throw .denied(error) }
        guard value("state") == expectedState else { throw .stateMismatch }
        guard let code = value("code"), !code.isEmpty else { throw .missingCode }
        return code
    }

    public func exchange(code: String, pkce: PKCE) async throws -> TokenResponse {
        try await tokenRequest([
            ("client_id", configuration.clientID),
            ("code", code),
            ("code_verifier", pkce.verifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", configuration.redirectURI),
        ])
    }

    public func refresh(refreshToken: String) async throws -> TokenResponse {
        try await tokenRequest([
            ("client_id", configuration.clientID),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token"),
        ])
    }

    private func tokenRequest(_ fields: [(String, String)]) async throws -> TokenResponse {
        let (data, response) = try await transport.send(.form(configuration.tokenEndpoint, fields))
        guard response.statusCode == 200 else {
            let body = (try? JSONDecoder().decode(TokenErrorBody.self, from: data))
            if body?.error == "invalid_grant" { throw AuthError.signInRequired }
            throw AuthError.tokenEndpoint(status: response.statusCode, message: body?.error_description ?? body?.error ?? "")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private struct TokenErrorBody: Decodable {
        var error: String
        var error_description: String?
    }
}
