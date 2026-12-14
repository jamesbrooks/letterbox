import LetterboxCore
import SwiftUI

extension Color {
    init(_ color: ThemeColor) {
        self.init(.sRGB, red: color.red, green: color.green, blue: color.blue, opacity: color.alpha)
    }
}

extension Theme {
    func color(_ key: ColorKey) -> Color { Color(self[key]) }

    var colorScheme: ColorScheme {
        let window = self[.window]
        return 0.2126 * window.red + 0.7152 * window.green + 0.0722 * window.blue < 0.5 ? .dark : .light
    }
}

extension EnvironmentValues {
    @Entry var theme: Theme = .baseline
}

enum Metrics {
    static let sidebarWidth: CGFloat = 230
    static let listWidth: CGFloat = 370
    static let headerHeight: CGFloat = 52
    static let trafficLightsWidth: CGFloat = 78
    static let flag = Color(red: 0xf5 / 255, green: 0xa6 / 255, blue: 0x23 / 255)
}

struct IconButton: View {
    let systemImage: String
    let label: String
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

extension Theme {
    var readerPalette: ReaderPalette {
        ReaderPalette(text: self[.text].css, secondaryText: self[.secondaryText].css, accent: self[.accent].css, card: self[.emailBackground].css, background: self[.reader].css, isDark: colorScheme == .dark)
    }
}

extension ThemeColor {
    var css: String {
        "rgba(\(Int(red * 255)), \(Int(green * 255)), \(Int(blue * 255)), \(alpha))"
    }
}
