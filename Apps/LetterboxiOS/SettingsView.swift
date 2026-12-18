import LetterboxCore
import SwiftUI

/// Only what config.toml can't hold: sign-in, SMTP passwords, the push relay secret and the config folder.
struct SettingsView: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let app: AppState
    let model: AppModel
    @State private var relaySecret = ""
    @State private var relaySecretSaved = false
    @State private var relayError: String?
    @State private var smtpPasswords: [String: String] = [:]
    @State private var smtpSaved: [String: Bool] = [:]
    @State private var smtpError: String?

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
                    ForEach(smtpServers, id: \.0) { name, server in
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(server.username) on \(server.host)")
                                .font(.footnote)
                                .foregroundStyle(theme.color(.secondaryText))
                            SecureField(smtpSaved[name] == true ? "Saved in the Keychain" : "Password", text: Binding(get: { smtpPasswords[name] ?? "" }, set: { smtpPasswords[name] = $0 }))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .accessibilityIdentifier("smtpPassword-\(name)")
                            HStack {
                                Button("Save") { saveSMTP(name, server) }
                                    .disabled((smtpPasswords[name] ?? "").isEmpty)
                                Spacer()
                                Button("Remove", role: .destructive) { removeSMTP(name, server) }
                                    .disabled(smtpSaved[name] != true)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("Outgoing mail")
                } footer: {
                    Text(smtpError ?? (smtpServers.isEmpty ? "No [smtp] servers in config.toml." : "Passwords stay in the Keychain, never in config.toml."))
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
        .onAppear {
            relaySecretSaved = ((try? model.relaySecrets.secret()) ?? nil)?.isEmpty == false
            refreshSMTP()
        }
        .environment(\.theme, app.theme)
        .preferredColorScheme(app.theme.colorScheme)
        .tint(app.theme.color(.accent))
    }

    private var smtpServers: [(String, AppConfig.SMTPServer)] {
        (model.config?.smtp ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private func refreshSMTP() {
        guard let store = model.mail.services?.passwords else { return }
        for (name, server) in smtpServers {
            smtpSaved[name] = ((try? store.password(for: server.username)) ?? nil)?.isEmpty == false
        }
    }

    private func saveSMTP(_ name: String, _ server: AppConfig.SMTPServer) {
        guard let password = smtpPasswords[name], !password.isEmpty else { return }
        do {
            try model.saveSMTPPassword(password, server: name)
            smtpPasswords[name] = ""
            smtpError = nil
        } catch {
            smtpError = "Couldn't save it in the Keychain: \(error.localizedDescription)"
        }
        refreshSMTP()
    }

    private func removeSMTP(_ name: String, _ server: AppConfig.SMTPServer) {
        try? model.mail.services?.passwords.removePassword(for: server.username)
        refreshSMTP()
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
