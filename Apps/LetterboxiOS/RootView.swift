import LetterboxCore
import SwiftUI
import UniformTypeIdentifiers

enum Route: Hashable {
    case mailbox(MailboxSelection)
    case conversation(Conversation)
}

struct RootView: View {
    @Environment(\.undoManager) private var undoManager
    let app: AppState
    /// Opens on the unified Inbox with Mailboxes one step back, as iOS Mail does.
    @State private var path: [Route] = [.mailbox(.unified(.inbox))]

    var body: some View {
        Group {
            if app.configStore == nil {
                WelcomeView(app: app)
            } else if let model = app.model {
                NavigationStack(path: $path) {
                    MailboxesView(app: app, model: model)
                        .navigationDestination(for: Route.self) { route in
                            switch route {
                            case .mailbox(let selection):
                                MessageListView(app: app, model: model, selection: selection)
                            case .conversation(let conversation):
                                ConversationScreen(model: model, conversation: conversation)
                            }
                        }
                }
                .overlay(alignment: .bottom) {
                    VStack(spacing: 8) {
                        OutboxToasts(model: model)
                        ActionToastView(model: model)
                    }
                    .padding(.bottom, model.toast == nil ? 64 : 0)
                }
                .animation(.snappy, value: model.toast)
                .animation(.snappy, value: model.mail.undoableSend)
                .animation(.snappy, value: model.mail.outbox)
                .sheet(item: Binding(get: { model.composing }, set: { model.composing = $0 })) { session in
                    ComposeView(model: model, session: session)
                        .environment(\.theme, app.theme)
                        .preferredColorScheme(app.theme.colorScheme)
                        .tint(app.theme.color(.accent))
                }
                .passwordAlert(Binding(get: { model.composing == nil ? model.mail.passwordNeeded.map { PasswordPrompt(server: $0.server, username: $0.username) } : nil }, set: { if $0 == nil { model.mail.passwordNeeded = nil } })) { password, prompt in
                    try? model.saveSMTPPassword(password, server: prompt.server)
                }
                .onAppear { model.undoManager = undoManager }
                .onChange(of: undoManager) { model.undoManager = undoManager }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .environment(\.theme, app.theme)
        .preferredColorScheme(app.theme.colorScheme)
        .tint(app.theme.color(.accent))
        .foregroundStyle(app.theme.color(.text))
    }
}

/// First launch: the config folder has to be picked in Files, since iOS apps can't read iCloud Drive by path.
private struct WelcomeView: View {
    @Environment(\.theme) private var theme
    let app: AppState

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "folder.badge.gearshape")
                .font(.system(size: 52))
                .foregroundStyle(theme.color(.accent))
            Text("Choose Your Config Folder")
                .font(.title2.bold())
            Text("Letterbox reads config.toml and its themes from a folder you pick once, usually iCloud Drive › Letterbox. An empty folder gets a starter config.")
                .multilineTextAlignment(.center)
                .foregroundStyle(theme.color(.secondaryText))
            if let error = app.folderError {
                Text(error).foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            FolderPickerButton(app: app, title: "Choose Config Folder")
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.color(.window))
    }
}

/// Opens the Files picker for folders and hands the choice to the app.
struct FolderPickerButton: View {
    let app: AppState
    let title: String
    @State private var picking = false

    var body: some View {
        Button(title) { picking = true }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): app.choose(url)
                case .failure(let error): app.folderError = error.localizedDescription
                }
            }
    }
}
