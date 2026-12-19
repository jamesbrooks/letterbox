import AppKit
import LetterboxCore
import SwiftUI

/// The Settings window holds only what config.toml can't: account sign-in, SMTP passwords and the Bitbucket token, which live in the Keychain.
struct SettingsView: View {
    let model: AppModel?
    let configStore: ConfigStore
    @State private var passwords: [String: String] = [:]
    @State private var saved: [String: Bool] = [:]
    @State private var bitbucketUser = ""
    @State private var bitbucketToken = ""
    @State private var bitbucketSaved: String?
    @State private var bitbucketProblem: String?

    private var config: AppConfig { configStore.config }

    var body: some View {
        Form {
            Section("Accounts") {
                if config.accounts.isEmpty {
                    Text("No [[accounts]] in config.toml.").foregroundStyle(.secondary)
                }
                ForEach(config.accounts, id: \.id) { account in
                    let state = model?.mail.accounts.first { $0.id == account.id }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.name)
                            Text(statusText(state, gmail: account.gmail))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model?.mail.isConfigured == true {
                            if state?.status == .signingIn {
                                ProgressView().controlSize(.small)
                            } else {
                                SignInButton(mail: model?.mail, accountID: account.id, title: isSignedIn(state) ? "Sign In Again" : "Sign In")
                            }
                        }
                    }
                }
                if model?.mail.isConfigured == false {
                    Text("Google sign-in isn't configured in this build.").foregroundStyle(.secondary)
                }
            }
            Section("Outgoing mail") {
                if config.smtp.isEmpty {
                    Text("No [smtp] servers in config.toml.").foregroundStyle(.secondary)
                }
                ForEach(config.smtp.keys.sorted(), id: \.self) { name in
                    let server = config.smtp[name]!
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(name): \(server.username) at \(server.host):\(String(server.port))")
                        HStack {
                            SecureField(saved[name] == true ? "Saved in the Keychain" : "Password", text: Binding(get: { passwords[name] ?? "" }, set: { passwords[name] = $0 }))
                            Button("Save") { save(name, server) }
                                .disabled((passwords[name] ?? "").isEmpty)
                            Button("Remove") { remove(server, name) }
                                .disabled(saved[name] != true)
                        }
                    }
                }
            }
            if let store = model?.mail.services?.bitbucketCredentials {
                Section {
                    Text(bitbucketSaved.map { "Live pull request state uses the read-only token saved for \($0)." } ?? "Add a read-only Bitbucket API token to show live pull request state.")
                        .foregroundStyle(.secondary)
                    TextField("Username", text: $bitbucketUser)
                    HStack {
                        SecureField(bitbucketSaved == nil ? "API token" : "Saved in the Keychain", text: $bitbucketToken)
                        Button("Save") { saveBitbucket(store) }
                            .disabled(bitbucketUser.trimmingCharacters(in: .whitespaces).isEmpty || bitbucketToken.isEmpty)
                        Button("Remove") { removeBitbucket(store) }
                            .disabled(bitbucketSaved == nil)
                    }
                    if let bitbucketProblem {
                        Text(bitbucketProblem).foregroundStyle(.red)
                    }
                } header: {
                    Text("Bitbucket")
                } footer: {
                    Text("A username and token under [bitbucket] in config.toml take precedence over this one.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Text("Everything else is set in config.toml, which syncs through iCloud Drive. Passwords never go there.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Open Config Folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([configStore.folder.configFile])
                    }
                    Button("Reload Config") { configStore.reload() }
                }
            } header: {
                Text("Config")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onAppear(perform: load)
    }

    private func isSignedIn(_ state: AccountState?) -> Bool {
        switch state?.status {
        case .ready, .syncing, .filling, .needsSignIn: true
        default: false
        }
    }

    private func statusText(_ state: AccountState?, gmail: String) -> String {
        switch state?.status {
        case .ready, .syncing, .filling: "Signed in as \(gmail)"
        case .signingIn: "Signing in as \(gmail)…"
        case .needsSignIn: "\(gmail) needs to sign in again"
        case .failed(let message): message
        case .signedOut, nil: "Not signed in (\(gmail))"
        }
    }

    private func load() {
        if let login = (try? model?.mail.services?.bitbucketCredentials?.credentials()) ?? nil {
            bitbucketSaved = login.username
            bitbucketUser = login.username
        }
        guard let store = model?.mail.services?.passwords else { return }
        for (name, server) in config.smtp {
            saved[name] = ((try? store.password(for: server.username)) ?? nil)?.isEmpty == false
        }
    }

    private func save(_ name: String, _ server: AppConfig.SMTPServer) {
        guard let store = model?.mail.services?.passwords, let password = passwords[name] else { return }
        try? store.setPassword(password, for: server.username)
        passwords[name] = ""
        saved[name] = true
        model?.mail.smtpPasswordSaved()
    }

    private func saveBitbucket(_ store: any BitbucketCredentialStore) {
        let username = bitbucketUser.trimmingCharacters(in: .whitespaces)
        do {
            try store.save(BitbucketCredentials(username: username, token: bitbucketToken.trimmingCharacters(in: .whitespacesAndNewlines)))
            bitbucketSaved = username
            bitbucketProblem = nil
        } catch {
            bitbucketProblem = "Couldn't save the token in the Keychain."
        }
        bitbucketToken = ""
        model?.mail.bitbucketAccessChanged()
    }

    private func removeBitbucket(_ store: any BitbucketCredentialStore) {
        do {
            try store.remove()
            bitbucketSaved = nil
            bitbucketProblem = nil
        } catch {
            bitbucketProblem = "Couldn't remove the token from the Keychain."
        }
        model?.mail.bitbucketAccessChanged()
    }

    private func remove(_ server: AppConfig.SMTPServer, _ name: String) {
        try? model?.mail.services?.passwords.removePassword(for: server.username)
        saved[name] = false
    }
}
