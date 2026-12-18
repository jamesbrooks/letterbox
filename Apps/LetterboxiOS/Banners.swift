import AuthenticationServices
import LetterboxCore
import SwiftUI

/// Config problems, refused changes and ended sign-ins, above the list.
struct Banners: View {
    let app: AppState
    let mail: MailStore

    var body: some View {
        VStack(spacing: 6) {
            if let error = app.configStore?.error {
                Banner(systemImage: "exclamationmark.triangle.fill", title: "There's a problem in \(error.file)\(error.line.map { ", line \($0)" } ?? "")", detail: error.problem)
                    .accessibilityIdentifier("configError")
            }
            if let notice = mail.notice {
                Banner(systemImage: "exclamationmark.triangle.fill", title: notice, detail: nil) {
                    Button("Dismiss", systemImage: "xmark") { mail.notice = nil }
                        .labelStyle(.iconOnly)
                }
            }
            let badgeProblems = [app.model?.pushProblem].compactMap(\.self) + mail.watchProblems
            if !badgeProblems.isEmpty {
                Banner(systemImage: "bell.slash.fill", title: "The badge only updates while Letterbox is open", detail: badgeProblems.joined(separator: "\n"))
                    .accessibilityIdentifier("pushProblem")
            }
            ForEach(mail.accounts.filter { $0.status == .needsSignIn }) { account in
                Banner(systemImage: "person.crop.circle.badge.exclamationmark", title: "\(account.name) needs you to sign in again", detail: "Google ended the sign-in for \(account.gmail).") {
                    SignInButton(mail: mail, accountID: account.id, title: "Sign In Again")
                }
            }
        }
        .padding(.horizontal, 12)
    }
}

private struct Banner<Accessory: View>: View {
    @Environment(\.theme) private var theme
    let systemImage: String
    let title: String
    let detail: String?
    @ViewBuilder var accessory: Accessory

    init(systemImage: String, title: String, detail: String?, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.systemImage = systemImage
        self.title = title
        self.detail = detail
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(theme.color(.secondaryText))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .padding(12)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        .background(theme.color(.list), in: RoundedRectangle(cornerRadius: 12))
    }
}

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
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else {
                continuation.resume(throwing: AuthError.cancelled)
                return
            }
            anchor = window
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
    let mail: MailStore
    let accountID: String
    let title: String
    @State private var authenticator = WebAuthSession()

    var body: some View {
        Button(title) {
            Task { await mail.signIn(accountID, using: authenticator) }
        }
        .font(.subheadline.weight(.semibold))
        .textCase(nil)
        .disabled(mail.isDemo || !mail.isConfigured)
    }
}
