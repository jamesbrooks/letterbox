import LetterboxCore
import SwiftUI

/// The Settings window: SMTP passwords, which live only in the Keychain.
struct SettingsView: View {
    let model: AppModel?
    let config: AppConfig
    @State private var passwords: [String: String] = [:]
    @State private var saved: [String: Bool] = [:]

    var body: some View {
        Form {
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
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onAppear(perform: load)
    }

    private func load() {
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

    private func remove(_ server: AppConfig.SMTPServer, _ name: String) {
        try? model?.mail.services?.passwords.removePassword(for: server.username)
        saved[name] = false
    }
}
