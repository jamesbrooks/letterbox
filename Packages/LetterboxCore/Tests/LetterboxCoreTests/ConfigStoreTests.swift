import Foundation
import Testing
@testable import LetterboxCore

@MainActor
@Suite(.serialized)
final class ConfigStoreTests {
    let root: URL
    let folder: ConfigFolder

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "letterbox-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folder = ConfigFolder(root: root.appending(path: "Letterbox", directoryHint: .isDirectory))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test func firstRunCreatesFolderStarterConfigAndThemes() throws {
        let created = try folder.createMissingFiles()
        #expect(created.count == 7)
        #expect(FileManager.default.fileExists(atPath: folder.configFile.path))
        for name in ConfigFolder.themeNames {
            #expect(FileManager.default.fileExists(atPath: folder.themeFile(name).path))
        }
        let config = try ConfigParser.parse(String(contentsOf: folder.configFile, encoding: .utf8), platform: .macos)
        #expect(config.accounts.count == 2)
    }

    @Test func existingFilesAreNeverOverwritten() throws {
        try FileManager.default.createDirectory(at: folder.themesFolder, withIntermediateDirectories: true)
        try write("theme = \"moss\"\n", to: folder.configFile)
        let created = try folder.createMissingFiles()
        #expect(created.count == 6)
        #expect(try String(contentsOf: folder.configFile, encoding: .utf8) == "theme = \"moss\"\n")
    }

    @Test func startLoadsConfigAndTheme() throws {
        try folder.createMissingFiles()
        try write("theme = \"slate\"\n", to: folder.configFile)
        let store = ConfigStore(folder: folder, platform: .macos)
        store.reload()
        #expect(store.error == nil)
        #expect(store.config.theme == "slate")
        #expect(store.theme.name == "slate")
        #expect(store.theme[.accent] == ThemeColor(parsing: "#4fb8a8"))
    }

    @Test func invalidConfigKeepsLastGoodAndReportsFileAndLine() throws {
        try folder.createMissingFiles()
        try write("theme = \"ember\"\n", to: folder.configFile)
        let store = ConfigStore(folder: folder, platform: .macos)
        store.reload()
        #expect(store.theme.name == "ember")

        try write("theme = \"ember\"\n[sync\npoll_minutes = 3\n", to: folder.configFile)
        store.reload()
        #expect(store.config.theme == "ember")
        #expect(store.theme.name == "ember")
        #expect(store.error?.file == "config.toml")
        #expect(store.error?.line == 2)

        try write("theme = \"moss\"\n", to: folder.configFile)
        store.reload()
        #expect(store.error == nil)
        #expect(store.theme.name == "moss")
    }

    @Test func badShortcutShowsTheBannerButKeepsTheRestOfTheConfig() throws {
        try folder.createMissingFiles()
        try write("theme = \"moss\"\n[shortcuts]\narchive = \"hyper+a\"\nflag = \"cmd+j\"\n", to: folder.configFile)
        let store = ConfigStore(folder: folder, platform: .macos)
        store.reload()
        #expect(store.config.theme == "moss")
        #expect(store.config.shortcuts[.flag].description == "⌘J")
        #expect(store.config.shortcuts[.archive].description == "⌃⌘A")
        #expect(store.error?.line == 3)
        #expect(store.error?.problem.contains("shortcuts.archive") == true)
    }

    @Test func invalidThemeKeepsLastGoodTheme() throws {
        try folder.createMissingFiles()
        try write("theme = \"plum\"\n", to: folder.configFile)
        let store = ConfigStore(folder: folder, platform: .macos)
        store.reload()
        let plum = store.theme

        try write("sidebar = \"nope\"\n", to: folder.themeFile("plum"))
        store.reload()
        #expect(store.theme == plum)
        #expect(store.error == ConfigError(file: "themes/plum.toml", line: 1, problem: "sidebar has an unreadable colour \"nope\""))
    }

    @Test func missingThemeFileIsReported() throws {
        try folder.createMissingFiles()
        try write("theme = \"neon\"\n", to: folder.configFile)
        let store = ConfigStore(folder: folder, platform: .macos)
        store.reload()
        #expect(store.theme.name == "baseline")
        #expect(store.error == ConfigError(file: "themes/neon.toml", problem: "file not found"))
    }

    @Test func liveReloadPicksUpConfigAndThemeEdits() async throws {
        let store = ConfigStore(folder: folder, platform: .macos)
        store.start()
        #expect(store.theme.name == "baseline")
        try await Task.sleep(for: .milliseconds(300))

        try write("theme = \"midnight\"\n", to: folder.configFile)
        #expect(await waitUntil { store.theme.name == "midnight" })

        try write("accent = \"#ff0000\"\n", to: folder.themeFile("midnight"))
        #expect(await waitUntil { store.theme[.accent] == ThemeColor(red: 1, green: 0, blue: 0) })
        #expect(store.theme[.rowSelection] == Theme.baseline[.rowSelection])
    }
}
