import AppKit
import LetterboxCore
import Network
import SwiftUI

@main
struct LetterboxMacApp: App {
    @State private var configStore = ConfigStore()
    @State private var model: AppModel?
    @AppStorage(UIStateKey.sidebarCollapsed) private var sidebarCollapsed = false

    init() {
        Log.ui.info("Launching")
    }

    var body: some Scene {
        Window("Letterbox", id: "main") {
            MainWindow(model: model)
                .environment(configStore)
                .environment(\.theme, configStore.theme)
                .task {
                    configStore.start()
                    let model = AppModel.make(config: configStore.config)
                    model.reader.palette = configStore.theme.readerPalette
                    self.model = model
                }
                .onChange(of: configStore.config) { _, config in model?.mail.apply(config) }
                .onChange(of: configStore.theme) { _, theme in model?.reader.palette = theme.readerPalette }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .sidebar) {
                Button(sidebarCollapsed ? "Show Sidebar" : "Hide Sidebar") {
                    withAnimation(.easeInOut(duration: 0.2)) { sidebarCollapsed.toggle() }
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
            }
            CommandMenu("Mailbox") {
                Button("Get New Mail") { model?.mail.syncAll() }
                    .keyboardShortcut("n", modifiers: [.shift, .command])
                    .disabled(model?.mail.isConfigured != true)
            }
        }
    }
}

@MainActor
final class AppModel {
    let mail: MailStore
    let reader: ReaderStore
    private var observers: [NSObjectProtocol] = []
    private let pathMonitor = NWPathMonitor()

    private init(services: MailServices?) {
        mail = MailStore(services: services)
        reader = ReaderStore(loader: services?.bodyLoader)
    }

    static func make(config: AppConfig) -> AppModel {
        #if DEBUG
        if CommandLine.arguments.contains("--demo") {
            Log.ui.info("Starting in demo mode")
            let model = AppModel(services: try? DemoMail.services(accounts: config.accounts))
            model.start(config: config)
            return model
        }
        #endif
        let clientID = Bundle.main.object(forInfoDictionaryKey: "LBGoogleClientID") as? String
        let model = AppModel(services: MailServices.live(clientID: clientID))
        model.start(config: config)
        return model
    }

    private func start(config: AppConfig) {
        mail.apply(config)
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.syncAll() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.syncAll() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.dayChanged() }
        })
        pathMonitor.pathUpdateHandler = { @Sendable [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.mail.setNetworkAvailable(available) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }
}

enum UIStateKey {
    static let sidebarCollapsed = "sidebarCollapsed"
    static let expandedAccounts = "expandedAccounts"
}
