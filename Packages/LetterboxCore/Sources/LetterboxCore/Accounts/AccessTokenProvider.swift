import Foundation

public protocol AccessTokenSource: Sendable {
    func accessToken() async throws -> String
    func invalidate() async
}

public actor AccessTokenProvider: AccessTokenSource {
    private let accountID: String
    private let oauth: OAuthClient
    private let store: any TokenStore
    private let now: @Sendable () -> Date
    private var cached: (token: String, expiry: Date)?
    private var refreshing: Task<String, any Error>?

    public init(accountID: String, oauth: OAuthClient, store: any TokenStore, now: @escaping @Sendable () -> Date = Date.init) {
        self.accountID = accountID
        self.oauth = oauth
        self.store = store
        self.now = now
    }

    public func accessToken() async throws -> String {
        if let cached, cached.expiry > now().addingTimeInterval(60) { return cached.token }
        if let refreshing { return try await refreshing.value }
        guard let refreshToken = try store.refreshToken(for: accountID) else { throw AuthError.signInRequired }
        let task = Task<String, any Error> {
            let response = try await oauth.refresh(refreshToken: refreshToken)
            cached = (response.accessToken, now().addingTimeInterval(TimeInterval(response.expiresIn)))
            return response.accessToken
        }
        refreshing = task
        defer { refreshing = nil }
        do {
            return try await task.value
        } catch AuthError.signInRequired {
            Log.auth.error("Refresh token for \(self.accountID, privacy: .public) was rejected")
            throw AuthError.signInRequired
        }
    }

    public func invalidate() {
        cached = nil
    }

    public func store(_ response: TokenResponse) throws {
        if let refreshToken = response.refreshToken {
            try store.setRefreshToken(refreshToken, for: accountID)
        }
        cached = (response.accessToken, now().addingTimeInterval(TimeInterval(response.expiresIn)))
    }
}
