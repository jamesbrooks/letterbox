import Foundation

public struct ConfigFolder: Sendable {
    public static let themeNames = ["baseline", "slate", "ember", "midnight", "moss", "plum", "paper"]

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var configFile: URL { root.appending(path: "config.toml") }
    public var themesFolder: URL { root.appending(path: "themes", directoryHint: .isDirectory) }

    public func themeFile(_ name: String) -> URL { themesFolder.appending(path: "\(name).toml") }

    static func starterURL(for name: String, theme: Bool = false) -> URL? {
        Bundle.module.url(forResource: name, withExtension: "toml", subdirectory: theme ? "Themes" : nil)
    }

    @discardableResult
    public func createMissingFiles() throws -> [URL] {
        let files = FileManager.default
        try files.createDirectory(at: themesFolder, withIntermediateDirectories: true)
        var created: [URL] = []
        var starters = [(configFile, Self.starterURL(for: "config"))]
        for name in Self.themeNames {
            starters.append((themeFile(name), Self.starterURL(for: name, theme: true)))
        }
        for (target, source) in starters where !files.fileExists(atPath: target.path) {
            guard let source else { continue }
            try files.copyItem(at: source, to: target)
            created.append(target)
        }
        return created
    }
}

#if os(macOS)
extension ConfigFolder {
    /// `iCloud Drive/Letterbox/`, which the Mac reads by path.
    public static var iCloud: ConfigFolder {
        ConfigFolder(root: FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Mobile Documents/com~apple~CloudDocs/Letterbox", directoryHint: .isDirectory))
    }
}
#endif
