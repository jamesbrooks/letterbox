import Foundation
import Testing
@testable import LetterboxCore

struct OAuthTests {
    let configuration = OAuthConfiguration(clientID: testClientID)!

    @Test func pkceMatchesRFC7636Example() {
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(pkce.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func generatedVerifierIsURLSafeAndLongEnough() {
        let pkce = PKCE.generate()
        #expect(pkce.verifier.count >= 43)
        #expect(pkce.verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(PKCE.generate() != pkce)
    }

    @Test func configurationRejectsMissingOrPlaceholderClientIDs() {
        #expect(OAuthConfiguration(clientID: nil) == nil)
        #expect(OAuthConfiguration(clientID: "") == nil)
        #expect(OAuthConfiguration(clientID: "YOUR_CLIENT_ID.apps.googleusercontent.com") == nil)
        #expect(OAuthConfiguration(clientID: "$(GOOGLE_CLIENT_ID)") == nil)
    }

    @Test func redirectUsesReversedClientID() {
        #expect(configuration.redirectScheme == "com.googleusercontent.apps.1234-abc")
        #expect(configuration.redirectURI == "com.googleusercontent.apps.1234-abc:/oauth2redirect")
    }

    @Test func authorizationURLCarriesPKCEAndScopes() throws {
        let client = OAuthClient(configuration: configuration, transport: FakeGmailServer())
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        let request = client.authorizationRequest(loginHint: "me@example.com", includePubSub: true, pkce: pkce, state: "s1")
        let components = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(components.host == "accounts.google.com")
        #expect(items["client_id"] == testClientID)
        #expect(items["redirect_uri"] == "com.googleusercontent.apps.1234-abc:/oauth2redirect")
        #expect(items["response_type"] == "code")
        #expect(items["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["state"] == "s1")
        #expect(items["login_hint"] == "me@example.com")
        #expect(items["access_type"] == "offline")
        let scopes = items["scope"]!.split(separator: " ").map(String.init)
        #expect(scopes.contains("https://www.googleapis.com/auth/gmail.modify"))
        #expect(scopes.contains(OAuthConfiguration.pubsubScope))
        #expect(request.callbackScheme == "com.googleusercontent.apps.1234-abc")

        let work = client.authorizationRequest(loginHint: "w@example.com", includePubSub: false)
        #expect(!work.url.absoluteString.contains("pubsub"))
    }

    @Test func callbackParsing() throws {
        let client = OAuthClient(configuration: configuration, transport: FakeGmailServer())
        let ok = URL(string: "com.googleusercontent.apps.1234-abc:/oauth2redirect?state=s1&code=4/abc&scope=email")!
        #expect(try client.code(fromCallback: ok, expectedState: "s1") == "4/abc")
        #expect(throws: AuthError.stateMismatch) { try client.code(fromCallback: ok, expectedState: "other") }
        let denied = URL(string: "com.googleusercontent.apps.1234-abc:/oauth2redirect?error=access_denied&state=s1")!
        #expect(throws: AuthError.denied("access_denied")) { try client.code(fromCallback: denied, expectedState: "s1") }
        let empty = URL(string: "com.googleusercontent.apps.1234-abc:/oauth2redirect?state=s1")!
        #expect(throws: AuthError.missingCode) { try client.code(fromCallback: empty, expectedState: "s1") }
    }

    @Test func exchangeAndRefreshAgainstFakeTokenEndpoint() async throws {
        let server = FakeGmailServer()
        let client = OAuthClient(configuration: configuration, transport: server)
        let pkce = PKCE.generate()
        let tokens = try await client.exchange(code: "code-me@example.com", pkce: pkce)
        #expect(tokens.accessToken == "access-me@example.com")
        let refreshToken = try #require(tokens.refreshToken)

        let body = String(data: try #require(server.requests.last?.httpBody), encoding: .utf8)!
        #expect(body.contains("grant_type=authorization_code"))
        #expect(body.contains("code_verifier=\(pkce.verifier)"))
        #expect(body.contains("redirect_uri=com.googleusercontent.apps.1234-abc%3A%2Foauth2redirect"))
        #expect(!body.contains("client_secret"))

        let refreshed = try await client.refresh(refreshToken: refreshToken)
        #expect(refreshed.accessToken == "access-me@example.com")

        server.revokeRefreshTokens(for: "me@example.com")
        await #expect(throws: AuthError.signInRequired) { try await client.refresh(refreshToken: refreshToken) }
    }

    @Test func providerCachesRefreshesOnExpiryAndSharesInFlightRefresh() async throws {
        let server = FakeGmailServer()
        let refreshToken = server.issueRefreshToken(for: "me@example.com")
        let store = MemoryTokenStore(["personal": refreshToken])
        let clock = MutableClock(.at("2026-12-14T10:00:00Z"))
        let provider = AccessTokenProvider(accountID: "personal", oauth: OAuthClient(configuration: configuration, transport: server), store: store, now: clock.now)

        async let first = provider.accessToken()
        async let second = provider.accessToken()
        #expect(try await [first, second] == ["access-me@example.com", "access-me@example.com"])
        #expect(server.requestCount(pathContains: "/token") == 1)

        _ = try await provider.accessToken()
        #expect(server.requestCount(pathContains: "/token") == 1)

        clock.advance(3600)
        _ = try await provider.accessToken()
        #expect(server.requestCount(pathContains: "/token") == 2)

        await provider.invalidate()
        server.revokeRefreshTokens(for: "me@example.com")
        await #expect(throws: AuthError.signInRequired) { try await provider.accessToken() }
    }

    @Test func providerWithoutRefreshTokenNeedsSignIn() async {
        let provider = AccessTokenProvider(accountID: "work", oauth: OAuthClient(configuration: configuration, transport: FakeGmailServer()), store: MemoryTokenStore())
        await #expect(throws: AuthError.signInRequired) { try await provider.accessToken() }
    }
}

/// A test bundle with no host app has no keychain entitlement on the iOS simulator (-34018), so this runs on the Mac.
@Suite(.serialized, .enabled(if: Platform.current == .macos))
struct KeychainTests {
    let store = KeychainTokenStore(service: "net.jamesbrooks.letterbox.tests.\(UUID().uuidString)")

    @Test func roundTripUpdateAndRemove() throws {
        defer { try? store.removeRefreshToken(for: "personal") }
        #expect(try store.refreshToken(for: "personal") == nil)
        try store.setRefreshToken("first", for: "personal")
        #expect(try store.refreshToken(for: "personal") == "first")
        try store.setRefreshToken("second", for: "personal")
        #expect(try store.refreshToken(for: "personal") == "second")
        #expect(try store.refreshToken(for: "work") == nil)
        try store.removeRefreshToken(for: "personal")
        #expect(try store.refreshToken(for: "personal") == nil)
        try store.removeRefreshToken(for: "personal")
    }
}
