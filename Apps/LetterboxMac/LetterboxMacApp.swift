import AppKit
import LetterboxCore
import Network
import SwiftUI

@main
struct LetterboxMacApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var configStore = ConfigStore(folder: .launch)
    @State private var model: AppModel?
    @AppStorage(UIStateKey.sidebarCollapsed) private var sidebarCollapsed = false

    init() {
        Log.ui.info("Launching")
        // The main window isn't restorable (see WindowConfigurator), and stray arguments mustn't open as documents, so nothing stops it opening.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSTreatUnknownArgumentsAsOpen": false])
        Notifier.shared.install()
    }

    var body: some Scene {
        Window("Letterbox", id: "main") {
            MainWindow(model: model)
                .environment(configStore)
                .environment(\.theme, configStore.theme)
                .task {
                    guard model == nil else { return }
                    configStore.start()
                    let model = AppModel.make(config: configStore.config)
                    model.reader.palette = configStore.theme.readerPalette
                    model.reader.newestFirst = configStore.config.reader.newestFirst
                    model.theme = configStore.theme
                    model.fillPanel?.theme = configStore.theme
                    model.shortcuts = configStore.config.shortcuts
                    self.model = model
                }
                .onChange(of: configStore.config) { _, config in
                    model?.mail.apply(config)
                    model?.shortcuts = config.shortcuts
                    model?.config = config
                    model?.fillOffer.isEnabled = config.codes.fillPanel
                    model?.reader.newestFirst = config.reader.newestFirst
                }
                .onChange(of: configStore.theme) { _, theme in
                    model?.reader.palette = theme.readerPalette
                    model?.theme = theme
                    model?.fillPanel?.theme = theme
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            MailCommands(model: model, shortcuts: configStore.config.shortcuts, sidebarCollapsed: $sidebarCollapsed)
        }
        Settings {
            SettingsView(model: model, configStore: configStore)
        }
    }
}

/// Closing the main window leaves Letterbox running in the Dock, as Mail does.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@MainActor
@Observable
final class AppModel {
    let mail: MailStore
    let reader: ReaderStore
    var isSearchFocused = false
    var shortcuts = Shortcuts()
    var config = AppConfig()
    var theme = Theme.baseline
    /// A compose window is the key window, so mail actions stay out of its way.
    var isComposeKey = false
    @ObservationIgnored let composeWindows = ComposeWindows()
    let find = ReaderFind()
    let copies = SignInCopies()
    let fillOffer = FillOffer()
    @ObservationIgnored private(set) var fillPanel: FillPanelController?
    /// Bumped by Mailbox Search (⌥⌘F) to focus the search field.
    var searchRequests = 0
    /// The window is too narrow for the sidebar, so it's hidden though the person hasn't hidden it.
    var sidebarCrowded = false
    @ObservationIgnored weak var mainWindow: NSWindow?
    /// The main window has been out of sight for a while, so the reader has given up its web views.
    private(set) var readerParked = false
    @ObservationIgnored private var parkTask: Task<Void, Never>?
    /// Bumped to move keyboard focus to the message list.
    var listFocusRequest = ListFocusRequest()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let keyMonitor = KeyMonitor()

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
            if CommandLine.arguments.contains("--demo-code"), let simulate = model.mail.services?.simulateNewMail {
                Task {
                    var filling = false
                    while !filling || model.mail.accounts.contains(where: { $0.status != .ready }) {
                        filling = filling || model.mail.accounts.contains { $0.status != .ready }
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                    simulate()
                    model.mail.syncAll()
                }
            }
            return model
        }
        #endif
        let clientID = Bundle.main.object(forInfoDictionaryKey: "LBGoogleClientID") as? String
        let model = AppModel(services: MailServices.live(clientID: clientID))
        model.start(config: config)
        return model
    }

    private func start(config: AppConfig) {
        self.config = config
        composeWindows.model = self
        mail.notifier = { Notifier.shared.post($0) }
        fillOffer.isEnabled = config.codes.fillPanel
        fillPanel = FillPanelController(mail: mail, offer: fillOffer, copies: copies)
        Notifier.shared.onCopy = { [weak self] in self?.fillOffer.copiedElsewhere($0) }
        Notifier.shared.setOpener { [weak self] id in self?.mail.open(conversationID: id) }
        mail.searchAllMailboxes = UserDefaults.standard.object(forKey: UIStateKey.searchAllMailboxes) as? Bool ?? true
        mail.apply(config)
        keyMonitor.install(for: self)
        if mail.isConfigured { Notifier.shared.requestAuthorization() }
        observeDockBadge()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.systemWillSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.systemDidWake() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.fillOffer.letterboxActivated()
                self?.mail.syncAll()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.dayChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.mainWindow else { return }
                self.mainWindowVisibilityChanged(window.occlusionState.contains(.visible))
            }
        })
        pathMonitor.pathUpdateHandler = { @Sendable [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.mail.setNetworkAvailable(available) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }

    private func mainWindowVisibilityChanged(_ visible: Bool) {
        if visible {
            parkTask?.cancel()
            parkTask = nil
            guard readerParked else { return }
            ReaderWebViewPool.shared.unpark()
            readerParked = false
        } else if parkTask == nil, !readerParked {
            parkTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                guard let self, !Task.isCancelled else { return }
                parkTask = nil
                ReaderWebViewPool.shared.park()
                readerParked = true
            }
        }
    }

    func focusList(selectingFirst: Bool) {
        if selectingFirst, mail.listSelection.isEmpty, let first = mail.rowIDs.first { mail.listSelection.select(first) }
        listFocusRequest = ListFocusRequest(token: listFocusRequest.token + 1)
    }

    /// Keeps the Dock badge on the unified Inbox count, even with the window closed.
    private func observeDockBadge() {
        let label = withObservationTracking {
            mail.dockBadgeLabel
        } onChange: { @Sendable [weak self] in
            Task { @MainActor in self?.observeDockBadge() }
        }
        guard NSApp.dockTile.badgeLabel != label else { return }
        NSApp.dockTile.badgeLabel = label
        Log.ui.debug("Dock badge \(label ?? "cleared", privacy: .public)")
    }
}

enum UIStateKey {
    static let sidebarCollapsed = "sidebarCollapsed"
    static let expandedAccounts = "expandedAccounts"
    static let searchAllMailboxes = "searchAllMailboxes"
}

struct ListFocusRequest: Equatable {
    var token = 0
}

extension ConfigFolder {
    /// Debug builds read `LETTERBOX_CONFIG_FOLDER` so UI tests run on a known config; a path argument would be opened as a document.
    static var launch: ConfigFolder {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["LETTERBOX_CONFIG_FOLDER"], !path.isEmpty {
            return ConfigFolder(root: URL(filePath: path, directoryHint: .isDirectory))
        }
        #endif
        return .iCloud
    }

    /// `iCloud Drive/Letterbox/`, which the Mac reads by path.
    static var iCloud: ConfigFolder {
        ConfigFolder(root: FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Mobile Documents/com~apple~CloudDocs/Letterbox", directoryHint: .isDirectory))
    }
}
