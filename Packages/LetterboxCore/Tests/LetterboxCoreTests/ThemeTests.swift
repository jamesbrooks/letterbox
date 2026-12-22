import Testing
@testable import LetterboxCore

struct ThemeTests {
    @Test func parsesColourFormats() {
        #expect(ThemeColor(parsing: "#ff0000") == ThemeColor(red: 1, green: 0, blue: 0))
        #expect(ThemeColor(parsing: "#0f0") == ThemeColor(red: 0, green: 1, blue: 0))
        #expect(ThemeColor(parsing: "#0000ff80") == ThemeColor(red: 0, green: 0, blue: 1, alpha: 128.0 / 255))
        #expect(ThemeColor(parsing: "rgba(255, 0, 0, 0.5)") == ThemeColor(red: 1, green: 0, blue: 0, alpha: 0.5))
        #expect(ThemeColor(parsing: "rgb(0,0,0)") == ThemeColor(red: 0, green: 0, blue: 0))
        #expect(ThemeColor(parsing: "blue") == nil)
        #expect(ThemeColor(parsing: "#12345") == nil)
        #expect(ThemeColor(parsing: "rgba(1,2)") == nil)
    }

    @Test func bundledThemesAllParse() throws {
        for name in ConfigFolder.themeNames {
            let url = try #require(ConfigFolder.starterURL(for: name, theme: true))
            let theme = try Theme.parse(try String(contentsOf: url, encoding: .utf8), name: name, file: "\(name).toml")
            #expect(theme.colors.count == Theme.ColorKey.allCases.count)
        }
    }

    @Test func paperIsLightAndItsTextReadsAtFourAndAHalfToOne() throws {
        let url = try #require(ConfigFolder.starterURL(for: "paper", theme: true))
        let theme = try Theme.parse(try String(contentsOf: url, encoding: .utf8), name: "paper", file: "paper.toml")
        #expect(theme[.window].luminance > 0.5)
        let pairs: [(Theme.ColorKey, Theme.ColorKey)] = [
            (.text, .window), (.text, .sidebar), (.text, .list), (.text, .reader), (.text, .messageCard), (.text, .searchField),
            (.secondaryText, .list), (.secondaryText, .reader), (.secondaryText, .messageCard), (.secondaryText, .searchField),
            (.groupLabel, .sidebar), (.groupLabel, .list), (.sidebarSelectionText, .sidebarSelection),
            (.rowSelectionText, .rowSelection), (.rowSelectionSecondaryText, .rowSelection),
            (.accent, .reader), (.accent, .messageCard), (.accent, .sidebar), (.threadCount, .list),
        ]
        for (text, background) in pairs {
            let ratio = theme[text].contrast(with: theme[background])
            #expect(ratio >= 4.5, "\(text.rawValue) on \(background.rawValue) is \(ratio):1")
        }
    }

    @Test func baselineHasDesignValues() {
        let theme = Theme.baseline
        #expect(theme[.sidebar] == ThemeColor(parsing: "#2b2b2d"))
        #expect(theme[.accent] == ThemeColor(parsing: "#0a84ff"))
        #expect(theme[.sidebarIcon] == theme[.accent])
        #expect(theme.rowCornerRadius == 0)
    }

    @Test func missingKeysFallBackToBaseline() throws {
        let theme = try Theme.parse("""
        sidebar = "#111111"
        row_inset = 6
        """, name: "partial", file: "themes/partial.toml")
        #expect(theme[.sidebar] == ThemeColor(parsing: "#111111"))
        #expect(theme[.list] == Theme.baseline[.list])
        #expect(theme[.accent] == Theme.baseline[.accent])
        #expect(theme.rowInset == 6)
        #expect(theme.rowCornerRadius == 0)
    }

    @Test func accentValueUsesTheThemesAccent() throws {
        let theme = try Theme.parse("""
        accent = "#9aa8ff"
        row_selection = "accent"
        """, name: "custom", file: "themes/custom.toml")
        #expect(theme[.rowSelection] == ThemeColor(parsing: "#9aa8ff"))
        #expect(theme[.threadCount] == ThemeColor(parsing: "#9aa8ff"))
        #expect(theme[.sidebarIcon] == ThemeColor(parsing: "#9aa8ff"))
    }

    @Test func unreadableColourReportsKeyAndLine() {
        #expect(throws: ConfigError(file: "themes/bad.toml", line: 3, problem: "list has an unreadable colour \"greenish\"")) {
            try Theme.parse("""
            # Bad
            sidebar = "#111111"
            list = "greenish"
            """, name: "bad", file: "themes/bad.toml")
        }
    }
}
