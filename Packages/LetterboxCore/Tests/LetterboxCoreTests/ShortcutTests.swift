import Foundation
import Testing
@testable import LetterboxCore

struct ShortcutTests {
    @Test func parsesModifiersAndNamedKeys() {
        #expect(Shortcut(parsing: "shift+cmd+a") == Shortcut(key: .character("a"), modifiers: [.shift, .command]))
        #expect(Shortcut(parsing: "Ctrl + Cmd + S") == Shortcut(key: .character("s"), modifiers: [.control, .command]))
        #expect(Shortcut(parsing: "opt+command+f")?.description == "⌥⌘F")
        #expect(Shortcut(parsing: "delete") == Shortcut(key: .delete, modifiers: []))
        #expect(Shortcut(parsing: "cmd+backspace")?.description == "⌘⌫")
        #expect(Shortcut(parsing: "cmd++") == nil)
        #expect(Shortcut(parsing: "cmd+") == nil)
        #expect(Shortcut(parsing: "hyper+a") == nil)
        #expect(Shortcut(parsing: "cmd+ab") == nil)
        #expect(Shortcut(parsing: "") == nil)
    }

    @Test func defaultsAreMailsShortcuts() {
        let shortcuts = Shortcuts()
        #expect(shortcuts[.archive].description == "⌃⌘A")
        #expect(shortcuts[.delete].description == "⌫")
        #expect(shortcuts[.flag].description == "⇧⌘L")
        #expect(shortcuts[.toggleRead].description == "⇧⌘U")
        #expect(shortcuts[.getNewMail].description == "⇧⌘N")
        #expect(shortcuts[.newMessage].description == "⌘N")
        #expect(shortcuts[.reply].description == "⌘R")
        #expect(shortcuts[.replyAll].description == "⇧⌘R")
        #expect(shortcuts[.forward].description == "⇧⌘F")
        #expect(shortcuts[.search].description == "⌥⌘F")
        #expect(shortcuts[.toggleSidebar].description == "⌃⌘S")
        #expect(shortcuts[.filterUnread].description == "⌘L")
        let all = ShortcutAction.allCases.map { shortcuts[$0] }
        #expect(Set(all).count == all.count)
    }

    @Test func overridesReplaceDefaultsAndProblemsFallBack() throws {
        let text = """
        [shortcuts]
        archive = "ctrl+cmd+a"
        delete = "cmd+delete"
        flag = "cmd+r"
        launch = "cmd+k"
        reply_all = 3
        """
        let config = try ConfigParser.parse(text, platform: .macos)
        #expect(config.shortcuts[.archive].description == "⌃⌘A")
        #expect(config.shortcuts[.delete].description == "⌘⌫")
        #expect(config.shortcuts[.flag].description == "⇧⌘L")
        #expect(config.shortcuts[.replyAll].description == "⇧⌘R")
        let problems = config.shortcuts.problems
        #expect(problems.count == 3)
        #expect(problems.contains { $0.problem.contains("launch") && $0.line == 5 })
        #expect(problems.contains { $0.problem.contains("reply_all") && $0.line == 6 })
        #expect(problems.contains { $0.problem.contains("flag") && $0.problem.contains("reply") && $0.line == 4 })
    }

    @Test func platformSectionCanOverrideAShortcut() throws {
        let text = """
        [shortcuts]
        archive = "ctrl+cmd+a"

        [macos.shortcuts]
        archive = "cmd+e"
        """
        #expect(try ConfigParser.parse(text, platform: .macos).shortcuts[.archive].description == "⌘E")
        #expect(try ConfigParser.parse(text, platform: .ios).shortcuts[.archive].description == "⌃⌘A")
    }

    @Test func keyPressesFindTheirActionWhateverTheLetterCase() {
        var shortcuts = Shortcuts()
        #expect(shortcuts.action(for: Shortcut(key: .character("A"), modifiers: [.control, .command])) == .archive)
        #expect(shortcuts.action(for: Shortcut(key: .character("a"), modifiers: [.control, .command])) == .archive)
        #expect(shortcuts.action(for: Shortcut(key: .character("a"), modifiers: [.shift, .command])) == nil)
        #expect(shortcuts.action(for: Shortcut(key: .delete, modifiers: [])) == .delete)
        #expect(shortcuts.action(for: Shortcut(key: .character("r"), modifiers: [.command])) == .reply)
        #expect(shortcuts.action(for: Shortcut(key: .character("a"), modifiers: [.command])) == nil)
        shortcuts = Shortcuts(raw: ["archive": "shift+cmd+a"]) { key, problem in ConfigError(file: "config.toml", line: nil, problem: problem) }
        #expect(shortcuts.action(for: Shortcut(key: .character("a"), modifiers: [.shift, .command])) == .archive)
        #expect(shortcuts.action(for: Shortcut(key: .character("a"), modifiers: [.control, .command])) == nil)
    }
}
