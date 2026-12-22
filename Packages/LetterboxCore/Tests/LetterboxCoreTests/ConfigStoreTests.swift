import Foundation
import Testing
@testable import LetterboxCore

@MainActor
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


    @Test func firstRunCreatesFolderStarterConfigAndThemes() throws {
        let created = try folder.createMissingFiles()
        #expect(created.count == ConfigFolder.themeNames.count + 1)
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
        #expect(created.count == ConfigFolder.themeNames.count)
        #expect(try String(contentsOf: folder.configFile, encoding: .utf8) == "theme = \"moss\"\n")
    }

    @Test func anExistingFolderGainsNewThemesWithoutLosingEdits() throws {
        try FileManager.default.createDirectory(at: folder.themesFolder, withIntermediateDirectories: true)
        try write("theme = \"slate\"\n", to: folder.configFile)
        for name in ConfigFolder.themeNames where name != "paper" {
            try write("sidebar = \"#123456\"\n", to: folder.themeFile(name))
        }
        let created = try folder.createMissingFiles()
        #expect(created == [folder.themeFile("paper")])
        #expect(try String(contentsOf: folder.themeFile("slate"), encoding: .utf8) == "sidebar = \"#123456\"\n")
    }

    @Test func startLoadsConfigAndTheme() throws {
        try folder.createMissingFiles()
        try write("theme = \"slate\"\n", to: folder.configFile)
        let store = ConfigStore(folder: folder, access: .direct, platform: .macos)
        store.reload()
        #expect(store.error == nil)
        #expect(store.config.theme == "slate")
        #expect(store.theme.name == "slate")
        #expect(store.theme[.accent] == ThemeColor(parsing: "#4fb8a8"))
    }

    @Test func invalidConfigKeepsLastGoodAndReportsFileAndLine() throws {
        try folder.createMissingFiles()
        try write("theme = \"ember\"\n", to: folder.configFile)
        let store = ConfigStore(folder: folder, access: .direct, platform: .macos)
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
        let store = ConfigStore(folder: folder, access: .direct, platform: .macos)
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
        let store = ConfigStore(folder: folder, access: .direct, platform: .macos)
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
        let store = ConfigStore(folder: folder, access: .direct, platform: .macos)
        store.reload()
        #expect(store.theme.name == "baseline")
        #expect(store.error == ConfigError(file: "themes/neon.toml", problem: "file not found"))
    }

    #if os(macOS)
    @Test func liveReloadPicksUpConfigAndThemeEdits() async throws {
        let store = ConfigStore(folder: folder, access: .direct, platform: .macos, watchLatency: 0.01)
        store.start()
        #expect(store.theme.name == "baseline")
        try await Task.sleep(for: .milliseconds(50))

        try write("theme = \"midnight\"\n", to: folder.configFile)
        #expect(await waitUntil { store.theme.name == "midnight" })

        try write("accent = \"#ff0000\"\n", to: folder.themeFile("midnight"))
        #expect(await waitUntil { store.theme[.accent] == ThemeColor(red: 1, green: 0, blue: 0) })
        #expect(store.theme[.rowSelection] == Theme.baseline[.rowSelection])
    }
    #endif

    private func coordinatedWrite(_ text: String, to url: URL) throws {
        var coordinationError: NSError?
        var writeError: (any Error)?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { url in
            do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { writeError = error }
        }
        if let error = coordinationError ?? writeError { throw error }
    }

    @Test func coordinatedAccessReloadsThroughTheFilePresenter() async throws {
        let store = ConfigStore(folder: folder, access: .coordinated, platform: .ios)
        store.start()
        defer { store.stop() }
        #expect(await waitUntil { store.config.accounts.count == 2 })
        #expect(store.theme.name == "baseline")

        try coordinatedWrite("theme = \"moss\"\n[ios]\ntheme = \"ember\"\n[sync\n", to: folder.configFile)
        #expect(await waitUntil { store.error?.line == 4 })
        #expect(store.theme.name == "baseline")
    }
}

@Suite struct FolderBookmarkTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "letterbox-bookmark-\(UUID().uuidString)", directoryHint: .isDirectory)
    let suite = "letterbox-tests-\(UUID().uuidString)"

    private var bookmark: FolderBookmark {
        let suite = suite
        return FolderBookmark(key: "folder", defaults: { UserDefaults(suiteName: suite)! })
    }

    @Test func nothingSavedResolvesToNil() {
        #expect(bookmark.resolve() == nil)
        #expect(!bookmark.isSaved)
    }

    @Test func savedFolderResolvesAfterMoving() throws {
        let folder = root.appending(path: "Letterbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try bookmark.save(folder)
        #expect(bookmark.isSaved)
        #expect(bookmark.resolve()?.standardizedFileURL.resolvingSymlinksInPath() == folder.standardizedFileURL.resolvingSymlinksInPath())

        let moved = root.appending(path: "Moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: folder, to: moved)
        #expect(bookmark.resolve()?.standardizedFileURL.resolvingSymlinksInPath().lastPathComponent == "Moved")

        bookmark.clear()
        #expect(bookmark.resolve() == nil)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test func unreadableBookmarkResolvesToNil() {
        UserDefaults(suiteName: suite)!.set(Data("nope".utf8), forKey: "folder")
        #expect(bookmark.resolve() == nil)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }
}
