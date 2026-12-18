import Foundation
import Observation

/// How the config folder is read and watched.
public enum ConfigAccess: Sendable {
    /// Plain reads and FSEvents, for the Mac's iCloud Drive folder.
    case direct
    /// Reads through `NSFileCoordinator`, which downloads files that aren't local yet, off the main actor, and a file presenter for changes.
    case coordinated

    public static var platformDefault: ConfigAccess {
        #if os(macOS)
        .direct
        #else
        .coordinated
        #endif
    }
}

@MainActor
@Observable
public final class ConfigStore {
    public private(set) var config = AppConfig()
    public private(set) var theme = Theme.baseline
    public private(set) var error: ConfigError?
    /// Whether the folder has been read at least once.
    public private(set) var hasLoaded = false

    public let folder: ConfigFolder
    private let access: ConfigAccess
    private let platform: Platform
    private let watchLatency: TimeInterval
    @ObservationIgnored private var watcher: FolderWatcher?
    /// Changes each loaded config before it's used, as demo mode does to add its lens folder.
    @ObservationIgnored public var adjust: (@MainActor (AppConfig) -> AppConfig)?
    @ObservationIgnored private var generation = 0

    public init(folder: ConfigFolder, access: ConfigAccess = .platformDefault, platform: Platform = .current, watchLatency: TimeInterval = 0.25) {
        self.folder = folder
        self.access = access
        self.platform = platform
        self.watchLatency = watchLatency
    }

    public func start() {
        do {
            let created = try folder.createMissingFiles()
            if !created.isEmpty { Log.config.info("Created \(created.count) starter files in \(self.folder.root.path, privacy: .public)") }
        } catch {
            Log.config.error("Couldn't create the config folder: \(error.localizedDescription, privacy: .public)")
        }
        reload()
        let onChange: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        watcher?.stop()
        switch access {
        case .direct:
            #if os(macOS)
            watcher = FSEventsFolderWatcher(url: folder.root, latency: watchLatency, onChange: onChange)
            #else
            watcher = PresenterFolderWatcher(url: folder.root, onChange: onChange)
            #endif
        case .coordinated:
            watcher = PresenterFolderWatcher(url: folder.root, onChange: onChange)
        }
    }

    /// Stops watching the folder, before another folder replaces it.
    public func stop() {
        watcher?.stop()
        watcher = nil
        generation += 1
    }

    /// Reads config and theme again; with coordinated access the result arrives a moment later.
    public func reload() {
        generation += 1
        let folder = folder
        let platform = platform
        let currentTheme = config.theme
        switch access {
        case .direct:
            apply(Self.load(folder: folder, platform: platform, currentTheme: currentTheme, read: Self.readDirect))
        case .coordinated:
            let generation = generation
            Task {
                let loaded = await Task.detached(priority: .userInitiated) {
                    Self.load(folder: folder, platform: platform, currentTheme: currentTheme, read: Self.readCoordinated)
                }.value
                guard generation == self.generation else { return }
                self.apply(loaded)
            }
        }
    }

    struct Loaded: Sendable {
        var config: AppConfig?
        var theme: Theme?
        var problem: ConfigError?
    }

    nonisolated static func load(folder: ConfigFolder, platform: Platform, currentTheme: String, read: (URL) throws -> String) -> Loaded {
        var loaded = Loaded()
        do {
            let text = try readFile(folder.configFile, name: "config.toml", read: read)
            loaded.config = try ConfigParser.parse(text, platform: platform)
        } catch {
            loaded.problem = error
        }
        let themeName = loaded.config?.theme ?? currentTheme
        let themePath = "themes/\(themeName).toml"
        do {
            let text = try readFile(folder.themeFile(themeName), name: themePath, read: read)
            loaded.theme = try Theme.parse(text, name: themeName, file: themePath)
        } catch {
            loaded.problem = loaded.problem ?? error
        }
        return loaded
    }

    private func apply(_ loaded: Loaded) {
        if !hasLoaded { hasLoaded = true }
        if let parsed = loaded.config.map({ adjust?($0) ?? $0 }), parsed != config { config = parsed }
        if let parsed = loaded.theme, parsed != theme { theme = parsed }
        let problem = loaded.problem ?? config.shortcuts.problems.first
        if problem != self.error { self.error = problem }
        if let problem {
            Log.config.error("Config problem: \(problem.description, privacy: .public)")
        } else {
            Log.config.info("Loaded config with theme \(self.config.theme, privacy: .public)")
        }
    }

    nonisolated private static func readFile(_ url: URL, name: String, read: (URL) throws -> String) throws(ConfigError) -> String {
        do {
            return try read(url)
        } catch {
            let missing = !FileManager.default.fileExists(atPath: url.path)
            throw ConfigError(file: name, problem: missing ? "file not found" : "couldn't read the file (\(error.localizedDescription))")
        }
    }

    nonisolated static func readDirect(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    nonisolated static func readCoordinated(_ url: URL) throws -> String {
        var coordinationError: NSError?
        var result: Result<String, any Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { url in
            result = Result { try String(contentsOf: url, encoding: .utf8) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}
