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

    var readerPalette: ReaderPalette {
        ReaderPalette(text: self[.text].css, secondaryText: self[.secondaryText].css, accent: self[.accent].css, card: self[.emailBackground].css, background: self[.reader].css, isDark: colorScheme == .dark)
    }
}

extension EnvironmentValues {
    @Entry var theme: Theme = .baseline
}

extension ThemeColor {
    var css: String {
        "rgba(\(Int(red * 255)), \(Int(green * 255)), \(Int(blue * 255)), \(alpha))"
    }
}
