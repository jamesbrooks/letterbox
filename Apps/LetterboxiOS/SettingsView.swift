import LetterboxCore
import SwiftUI

/// Only what config.toml can't hold: sign-in, the push relay secret and the config folder.
struct SettingsView: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let app: AppState
    let model: AppModel
    @State private var relaySecret = ""
    @State private var relaySecretSaved = false
    @State private var relayError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Accounts") {
                    ForEach(model.mail.accounts) { account in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.name)
                                Text(status(account))
                                    .font(.footnote)
                                    .foregroundStyle(theme.color(.secondaryText))
                            }
                            Spacer()
                            if account.status == .signedOut || account.status == .needsSignIn {
                                SignInButton(mail: model.mail, accountID: account.id, title: account.status == .signedOut ? "Sign In" : "Sign In Again")
                            }
                        }
                    }
                }
                .listRowBackground(theme.color(.list))
                Section {
                    SecureField(relaySecretSaved ? "Saved in the Keychain" : "Push relay secret", text: $relaySecret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("relaySecret")
                    HStack {
                        Button("Save", action: saveRelaySecret)
                            .disabled(relaySecret.isEmpty)
                        Spacer()
                        Button("Remove", role: .destructive, action: removeRelaySecret)
                            .disabled(!relaySecretSaved)
                    }
                    .buttonStyle(.borderless)
                } header: {
                    Text("Push relay")
                } footer: {
                    Text(relayError ?? model.relayURL.map { "Badge pushes come from \($0.host() ?? $0.absoluteString)." } ?? "Set [push] relay_url in config.toml to get badge pushes.")
                }
                .listRowBackground(theme.color(.list))
                Section {
                    LabeledContent("Folder", value: app.folderURL?.lastPathComponent ?? "None")
                    FolderPickerButton(app: app, title: "Choose Config Folder")
                    Button("Reload Config") { app.configStore?.reload() }
                } header: {
                    Text("Config")
                } footer: {
                    if let error = app.folderError { Text(error) }
                }
                .listRowBackground(theme.color(.list))
            }
            .scrollContentBackground(.hidden)
            .background(theme.color(.sidebar))
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { relaySecretSaved = ((try? model.relaySecrets.secret()) ?? nil)?.isEmpty == false }
        .environment(\.theme, app.theme)
        .preferredColorScheme(app.theme.colorScheme)
        .tint(app.theme.color(.accent))
    }

    private func saveRelaySecret() {
        let secret = relaySecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { return }
        do {
            try model.relaySecrets.setSecret(secret)
            relaySecret = ""
            relaySecretSaved = true
            relayError = nil
            model.relaySecretChanged()
        } catch {
            relayError = "Couldn't save it in the Keychain: \(error.localizedDescription)"
            Log.push.error("Couldn't save the relay secret: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func removeRelaySecret() {
        try? model.relaySecrets.removeSecret()
        relaySecretSaved = false
        model.relaySecretChanged()
    }

    private func status(_ account: AccountState) -> String {
        switch account.status {
        case .signedOut: model.mail.isConfigured ? "Not signed in" : "Needs the iPhone OAuth client ID"
        case .signingIn: "Signing in…"
        case .needsSignIn: "Google ended the sign-in for \(account.gmail)"
        case .failed(let message): message
        case .syncing, .filling, .ready: model.mail.isDemo ? "Demo mail" : "Signed in as \(account.gmail)"
        }
    }
}
