import Foundation

public struct ThemeColor: Equatable, Sendable {
    public var red, green, blue, alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public init?(parsing text: String) {
        let value = text.trimmingCharacters(in: .whitespaces).lowercased()
        if value.hasPrefix("#") {
            var hex = String(value.dropFirst())
            if hex.count == 3 || hex.count == 4 { hex = hex.map { "\($0)\($0)" }.joined() }
            guard hex.count == 6 || hex.count == 8, let number = UInt64(hex, radix: 16) else { return nil }
            let full = hex.count == 6 ? number << 8 | 0xff : number
            self.init(
                red: Double(full >> 24 & 0xff) / 255,
                green: Double(full >> 16 & 0xff) / 255,
                blue: Double(full >> 8 & 0xff) / 255,
                alpha: Double(full & 0xff) / 255
            )
        } else if let match = value.wholeMatch(of: /rgba?\(([^)]*)\)/) {
            let parts = match.1.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 3 || parts.count == 4, parts.count == match.1.split(separator: ",").count else { return nil }
            self.init(red: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255, alpha: parts.count == 4 ? parts[3] : 1)
        } else {
            return nil
        }
    }
}

public struct Theme: Equatable, Sendable {
    public enum ColorKey: String, CaseIterable, Sendable {
        case window, sidebar, list, reader, toolbar, divider, text, avatar, accent
        case sidebarSelection = "sidebar_selection"
        case sidebarSelectionText = "sidebar_selection_text"
        case sidebarIcon = "sidebar_icon"
        case paneBorder = "pane_border"
        case secondaryText = "secondary_text"
        case groupLabel = "group_label"
        case searchField = "search_field"
        case rowSelection = "row_selection"
        case rowSelectionText = "row_selection_text"
        case rowSelectionSecondaryText = "row_selection_secondary_text"
        case emailBackground = "email_background"
        case messageCard = "message_card"
        case threadCount = "thread_count"
    }

    public var name: String
    public var colors: [ColorKey: ThemeColor]
    public var rowCornerRadius: Double
    public var rowInset: Double

    public subscript(key: ColorKey) -> ThemeColor { colors[key] ?? ThemeColor(red: 1, green: 0, blue: 1) }

    public static let baselineSource: String = {
        guard let url = ConfigFolder.starterURL(for: "baseline", theme: true),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }()

    public static let baseline: Theme = {
        do {
            return try parse(baselineSource, name: "baseline", file: "baseline.toml")
        } catch {
            fatalError("Bundled baseline theme is invalid: \(error)")
        }
    }()

    public static func parse(_ text: String, name: String, file: String) throws(ConfigError) -> Theme {
        let document = try TOMLDocument(text: text, file: file)
        let fallback = try TOMLDocument(text: baselineSource, file: "baseline.toml").root
        let table = fallback.merging(document.root) { _, theme in theme }
        let reader = TableReader(document: document, table: table, path: [])

        var raw: [ColorKey: String] = [:]
        for key in ColorKey.allCases {
            guard let value = try reader.string(key.rawValue) else {
                throw reader.error(nil, "\(key.rawValue) is missing")
            }
            raw[key] = value
        }
        guard let accentText = raw[.accent], let accent = ThemeColor(parsing: accentText) else {
            throw reader.error(ColorKey.accent.rawValue, "accent should be a colour like \"#0a84ff\"")
        }
        var colors: [ColorKey: ThemeColor] = [:]
        for (key, value) in raw {
            if value == "accent" {
                colors[key] = accent
            } else if let color = ThemeColor(parsing: value) {
                colors[key] = color
            } else {
                throw reader.error(key.rawValue, "\(key.rawValue) has an unreadable colour \"\(value)\"")
            }
        }
        return Theme(
            name: name,
            colors: colors,
            rowCornerRadius: try reader.number("row_corner_radius") ?? 0,
            rowInset: try reader.number("row_inset") ?? 0
        )
    }
}
