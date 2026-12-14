import Foundation
import Observation

@MainActor
@Observable
public final class ConfigStore {
    public private(set) var config = AppConfig()
    public private(set) var theme = Theme.baseline
    public private(set) var error: ConfigError?

    public let folder: ConfigFolder
    private let platform: Platform
    private let watchLatency: TimeInterval
    @ObservationIgnored private var watcher: FolderWatcher?

    public init(folder: ConfigFolder = .iCloud, platform: Platform = .current, watchLatency: TimeInterval = 0.25) {
        self.folder = folder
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
        watcher = FolderWatcher(url: folder.root, latency: watchLatency) { [weak self] in
            Task { @MainActor in self?.reload() }
        }
    }

    public func reload() {
        var problem: ConfigError?
        do {
            let text = try read(folder.configFile, name: "config.toml")
            let parsed = try ConfigParser.parse(text, platform: platform)
            if parsed != config { config = parsed }
        } catch {
            problem = error
        }
        let themeName = "themes/\(config.theme).toml"
        do {
            let text = try read(folder.themeFile(config.theme), name: themeName)
            let parsed = try Theme.parse(text, name: config.theme, file: themeName)
            if parsed != theme { theme = parsed }
        } catch {
            problem = problem ?? error
        }
        problem = problem ?? config.shortcuts.problems.first
        if problem != self.error { self.error = problem }
        if let problem {
            Log.config.error("Config problem: \(problem.description, privacy: .public)")
        } else {
            Log.config.info("Loaded config with theme \(self.config.theme, privacy: .public)")
        }
    }

    private func read(_ url: URL, name: String) throws(ConfigError) -> String {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            let missing = !FileManager.default.fileExists(atPath: url.path)
            throw ConfigError(file: name, problem: missing ? "file not found" : "couldn't read the file (\(error.localizedDescription))")
        }
    }
}
