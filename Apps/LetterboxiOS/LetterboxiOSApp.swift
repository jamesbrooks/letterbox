import LetterboxCore
import Network
import SwiftUI

@main
struct LetterboxiOSApp: App {
    @State private var app = AppState()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Log.ui.info("Launching")
    }

    var body: some Scene {
        WindowGroup {
            RootView(app: app)
                .task { app.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { app.becameActive() }
                }
        }
    }
}

/// The config folder, its store and the mail model, which waits for the first config.
@MainActor
@Observable
final class AppState {
    private(set) var configStore: ConfigStore?
    private(set) var model: AppModel?
    /// The folder picked in Files, if its bookmark still resolves.
    private(set) var folderURL: URL?
    var folderError: String?
    @ObservationIgnored private let bookmark = FolderBookmark()
    @ObservationIgnored private var started = false

    var theme: Theme { configStore?.theme ?? .baseline }

    var isDemo: Bool {
        #if DEBUG
        CommandLine.arguments.contains("--demo")
        #else
        false
        #endif
    }

    func start() {
        guard !started else { return }
        started = true
        if isDemo {
            open(Self.demoFolder(), access: .direct)
        } else if let url = bookmark.resolve() {
            _ = url.startAccessingSecurityScopedResource()
            open(url, access: .coordinated)
        }
    }

    /// A folder chosen in the Files picker: keep access for the app's life and remember it.
    func choose(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else {
            folderError = "Letterbox couldn't open that folder. Choose it again from Files."
            return
        }
        do {
            try bookmark.save(url)
        } catch {
            Log.config.error("Couldn't save the folder bookmark: \(error.localizedDescription, privacy: .public)")
        }
        if let folderURL, folderURL != url { folderURL.stopAccessingSecurityScopedResource() }
        folderError = nil
        open(url, access: .coordinated)
    }

    func becameActive() {
        configStore?.reload()
        model?.mail.syncAll()
    }

    private func open(_ url: URL, access: ConfigAccess) {
        configStore?.stop()
        folderURL = url
        let store = ConfigStore(folder: ConfigFolder(root: url), access: access)
        configStore = store
        store.start()
        Log.config.info("Config folder \(url.lastPathComponent, privacy: .public)")
        observe(store)
    }

    /// The model is made from the first config that loads, then follows every change.
    private func observe(_ store: ConfigStore) {
        withObservationTracking {
            _ = store.config
            _ = store.theme
            _ = store.hasLoaded
        } onChange: { @Sendable [weak self] in
            Task { @MainActor in
                guard let self, self.configStore === store else { return }
                self.configChanged(store)
                self.observe(store)
            }
        }
        configChanged(store)
    }

    private func configChanged(_ store: ConfigStore) {
        if let model {
            model.apply(store.config, theme: store.theme)
        } else if store.hasLoaded {
            model = AppModel.make(config: store.config, theme: store.theme, demo: isDemo)
        }
    }

    /// Demo mode reads the starter config from the app's own temporary folder, so the simulator needs no pick.
    private static func demoFolder() -> URL {
        URL.temporaryDirectory.appending(path: "DemoConfig", directoryHint: .isDirectory)
    }
}

@MainActor
@Observable
final class AppModel {
    let mail: MailStore
    let reader: ReaderStore
    private(set) var theme = Theme.baseline
    /// The last action, offered for undo at the bottom of the screen for a few seconds.
    var toast: ActionToast?
    /// The window's undo manager, which shake to undo also uses.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored var toastTimer: Task<Void, Never>?
    @ObservationIgnored private var config: AppConfig?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init(services: MailServices?) {
        mail = MailStore(services: services, pullsPubSub: false)
        reader = ReaderStore(loader: services?.bodyLoader)
    }

    static func make(config: AppConfig, theme: Theme, demo: Bool) -> AppModel {
        let services: MailServices?
        #if DEBUG
        if demo {
            Log.ui.info("Starting in demo mode")
            services = try? DemoMail.services(accounts: config.accounts)
        } else {
            services = MailServices.live(clientID: Bundle.main.object(forInfoDictionaryKey: "LBGoogleClientID") as? String)
        }
        #else
        services = MailServices.live(clientID: Bundle.main.object(forInfoDictionaryKey: "LBGoogleClientID") as? String)
        #endif
        let model = AppModel(services: services)
        model.start(config: config, theme: theme)
        return model
    }

    private func start(config: AppConfig, theme: Theme) {
        apply(config, theme: theme)
        observers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.dayChanged() }
        })
        pathMonitor.pathUpdateHandler = { @Sendable [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.mail.setNetworkAvailable(available) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }

    func apply(_ config: AppConfig, theme: Theme) {
        if config != self.config {
            self.config = config
            mail.apply(config)
        }
        reader.newestFirst = config.reader.newestFirst
        reader.palette = theme.readerPalette
        if self.theme != theme { self.theme = theme }
    }
}
