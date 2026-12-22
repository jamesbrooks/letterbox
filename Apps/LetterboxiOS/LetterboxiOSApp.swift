import BackgroundTasks
import LetterboxCore
import Network
import SwiftUI
import UserNotifications

@main
struct LetterboxiOSApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var app = AppState.make()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Log.ui.info("Launching")
    }

    var body: some Scene {
        WindowGroup {
            RootView(app: app)
                .task { app.start() }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active: app.becameActive()
                    case .background:
                        AppState.scheduleRefresh()
                        app.model?.finishOutboxInBackground()
                    default: break
                    }
                }
        }
        .backgroundTask(.appRefresh(AppState.refreshTaskID)) {
            await AppState.refreshInBackground()
        }
    }
}

/// Hands APNs device tokens to the app state, which may still be waiting for its config.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppState.shared?.received(deviceToken: deviceToken.hexString)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Log.push.error("APNs registration failed: \(error.localizedDescription, privacy: .public)")
        AppState.shared?.model?.apnsFailed(error.localizedDescription)
    }
}

/// The config folder, its store and the mail model, which waits for the first config.
@MainActor
@Observable
final class AppState {
    nonisolated static let refreshTaskID = "net.jamesbrooks.letterbox.ios.refresh"
    /// The one app state, for the background refresh task, which runs outside any view.
    private(set) static var shared: AppState?
    private(set) var configStore: ConfigStore?
    private(set) var model: AppModel?
    /// The folder picked in Files, if its bookmark still resolves.
    private(set) var folderURL: URL?
    var folderError: String?
    /// This launch's APNs device token, kept for a model made after it arrived.
    @ObservationIgnored private var deviceToken: String?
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

    static func make() -> AppState {
        let state = AppState()
        shared = state
        return state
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

    func received(deviceToken: String) {
        self.deviceToken = deviceToken
        model?.received(deviceToken: deviceToken)
    }

    func becameActive() {
        configStore?.reload()
        model?.mail.syncAll()
    }

    /// Asks iOS for a Background App Refresh in about 15 minutes; iOS decides when it really runs.
    nonisolated static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = .now.addingTimeInterval(15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Log.sync.error("Couldn't schedule a background refresh: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func refreshInBackground() async {
        await shared?.backgroundRefresh()
    }

    /// Background App Refresh: load the config if this launch hasn't, sync every account, set the badge.
    func backgroundRefresh() async {
        Self.scheduleRefresh()
        start()
        for _ in 0..<100 where model == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let model else {
            Log.sync.info("Background refresh skipped: no config loaded")
            return
        }
        let started = Date.now
        await model.mail.syncAllAndWait()
        await model.updateBadge()
        Log.sync.info("Background refresh synced in \(Date.now.timeIntervalSince(started), format: .fixed(precision: 2), privacy: .public) s")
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
            if let deviceToken { model?.received(deviceToken: deviceToken) }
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
    private(set) var senderCircles = false
    /// The last action, offered for undo at the bottom of the screen for a few seconds.
    var toast: ActionToast?
    /// The message being written, shown as a sheet.
    var composing: ComposeSession?
    /// The window's undo manager, which shake to undo also uses.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored var toastTimer: Task<Void, Never>?
    @ObservationIgnored private var badgeCount: Int?
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private(set) var config: AppConfig?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Why the relay can't push the badge to this phone, for the banner.
    private(set) var pushProblem: String?
    let relaySecrets: any RelaySecretStore
    @ObservationIgnored private var registrar: RelayRegistrar?
    @ObservationIgnored private var registrarURL: URL?
    @ObservationIgnored private var registration: Task<Void, Never>?
    @ObservationIgnored private var deviceToken: String?
    @ObservationIgnored private var askedForToken = false

    private init(services: MailServices?, demo: Bool) {
        isDemo = demo
        relaySecrets = demo ? MemoryRelaySecretStore() : KeychainRelaySecretStore()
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
        let model = AppModel(services: services, demo: demo)
        model.start(config: config, theme: theme)
        return model
    }

    static let searchAllMailboxesKey = "searchAllMailboxes"

    private func start(config: AppConfig, theme: Theme) {
        mail.searchAllMailboxes = UserDefaults.standard.object(forKey: Self.searchAllMailboxesKey) as? Bool ?? true
        apply(config, theme: theme)
        observers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mail.dayChanged() }
        })
        pathMonitor.pathUpdateHandler = { @Sendable [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.mail.setNetworkAvailable(available) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
        if !isDemo {
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.badge]) }
        }
        observeBadge()
    }

    /// Keeps the app badge on the unified Inbox count, as the Mac's Dock badge.
    private func observeBadge() {
        withObservationTracking {
            _ = mail.inboxUnreadTotal
        } onChange: { @Sendable [weak self] in
            Task { @MainActor in self?.observeBadge() }
        }
        Task { await updateBadge() }
    }

    func updateBadge() async {
        await setBadge(mail.inboxUnreadTotal)
    }

    private func setBadge(_ count: Int) async {
        guard count != badgeCount else { return }
        badgeCount = count
        do {
            try await UNUserNotificationCenter.current().setBadgeCount(count)
        } catch {
            Log.ui.debug("Badge not set: \(error.localizedDescription, privacy: .public)")
        }
    }

    func apply(_ config: AppConfig, theme: Theme) {
        if config != self.config {
            self.config = config
            mail.apply(config)
            configureRelay()
        }
        reader.newestFirst = config.reader.newestFirst
        if senderCircles != config.list.senderCircles { senderCircles = config.list.senderCircles }
        reader.palette = theme.readerPalette
        if self.theme != theme { self.theme = theme }
    }
}

// MARK: - Push relay

extension AppModel {
    var relayURL: URL? { config?.push.relayURL }

    /// Sets up registration when the config names a relay and the Keychain has its secret; asks iOS for the device token.
    func configureRelay() {
        guard !isDemo, let services = mail.services, let url = relayURL, (try? relaySecrets.secret()) != nil else {
            registration?.cancel()
            registrar = nil
            registrarURL = nil
            pushProblem = nil
            return
        }
        if registrar == nil || registrarURL != url {
            registration?.cancel()
            let secrets = relaySecrets
            registrarURL = url
            registrar = RelayRegistrar(
                client: RelayClient(baseURL: url, transport: services.transport),
                // Every install is development-signed from the Mac, so pushes go through the APNs sandbox.
                environment: .sandbox,
                secret: { (try? secrets.secret()) ?? nil },
                report: { [weak self] state in Task { @MainActor in self?.relayStateChanged(state) } }
            )
            if deviceToken != nil { register() }
        }
        if !askedForToken {
            askedForToken = true
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func received(deviceToken: String) {
        self.deviceToken = deviceToken
        register()
    }

    /// A new secret was saved in Settings: register again with it.
    func relaySecretChanged() {
        registrar = nil
        configureRelay()
    }

    func apnsFailed(_ message: String) {
        pushProblem = "This iPhone couldn't register for push: \(message)"
    }

    private func register() {
        guard let registrar, let deviceToken else { return }
        registration?.cancel()
        registration = Task { await registrar.register(token: deviceToken) }
    }

    private func relayStateChanged(_ state: RelayRegistrar.State) {
        pushProblem = state.problem
        if case .registered(let badge) = state {
            Task { await setBadge(badge) }
        }
    }
}

