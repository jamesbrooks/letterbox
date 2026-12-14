import AppKit
import AuthenticationServices
import LetterboxCore
import SwiftUI

@MainActor
final class WebAuthSession: NSObject, WebAuthenticator, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    nonisolated(unsafe) private var anchor: ASPresentationAnchor?

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme)) { @Sendable callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: AuthError.cancelled)
                } else {
                    continuation.resume(throwing: error ?? AuthError.cancelled)
                }
            }
            anchor = NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
            session.presentationContextProvider = self
            self.session = session
            if !session.start() {
                continuation.resume(throwing: AuthError.cancelled)
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor!
    }
}

struct SignInButton: View {
    let mail: MailStore?
    let accountID: String
    let title: String
    @State private var authenticator = WebAuthSession()

    var body: some View {
        Button(title) {
            guard let mail else { return }
            Task { await mail.signIn(accountID, using: authenticator) }
        }
        .controlSize(.small)
        .disabled(mail?.isDemo != false)
    }
}
