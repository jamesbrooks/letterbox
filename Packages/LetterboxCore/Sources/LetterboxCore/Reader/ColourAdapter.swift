import Foundation

/// Keeps sender-set text colours readable when mail renders straight on the reader background.
struct ColourAdapter {
    let background: ThemeColor
    let text: String
    let secondaryText: String
    let lightens: Bool

    static let minimumContrast = 4.5

    init?(palette: ReaderPalette) {
        guard let background = Self.parse(palette.background) else { return nil }
        self.background = background
        text = palette.text
        secondaryText = palette.secondaryText
        lightens = background.luminance < 0.5
    }

    /// The colour to use instead of `value`, or nil to keep it.
    func adapt(_ value: String) -> String? {
        guard let colour = Self.parse(value), colour.alpha > 0 else { return nil }
        let contrast = colour.contrast(with: background)
        if contrast >= Self.minimumContrast { return nil }
        if colour.saturation < 0.25 { return contrast < 2 ? text : secondaryText }
        var hsl = colour.hsl
        while hsl.l > 0, hsl.l < 1 {
            hsl.l = lightens ? min(1, hsl.l + 0.05) : max(0, hsl.l - 0.05)
            let candidate = ThemeColor(hue: hsl.h, saturation: hsl.s, lightness: hsl.l)
            if candidate.contrast(with: background) >= Self.minimumContrast { return candidate.hex }
        }
        return text
    }

    static var colourDeclaration: Regex<(Substring, Substring, Substring, Substring)> { #/(?i)(^|[;{\s])(color\s*:\s*)([^;}!]+)/# }

    /// Rewrites the `color` values in an inline style or a CSS block, leaving rules that set their own background alone.
    func adaptCSS(_ css: String) -> String {
        css.replacing(#/[^{}]*\{[^{}]*\}|[^{}]+/#) { block in
            let text = String(block.output)
            if BodyRenderer.setsBackground(css: text) { return text }
            return text.replacing(Self.colourDeclaration) { match in
                let value = String(match.output.3)
                let trailing = value.hasSuffix(" ") ? " " : ""
                guard let replacement = adapt(value) else { return String(match.output.0) }
                return "\(match.output.1)\(match.output.2)\(replacement)\(trailing)"
            }
        }
    }

    static let named: [String: String] = [
        "black": "#000000", "windowtext": "#000000", "buttontext": "#000000", "canvastext": "#000000", "captiontext": "#000000",
        "white": "#ffffff", "gray": "#808080", "grey": "#808080", "dimgray": "#696969", "dimgrey": "#696969",
        "darkgray": "#a9a9a9", "darkgrey": "#a9a9a9", "silver": "#c0c0c0", "lightgray": "#d3d3d3", "lightgrey": "#d3d3d3",
        "darkslategray": "#2f4f4f", "darkslategrey": "#2f4f4f", "slategray": "#708090", "slategrey": "#708090",
        "red": "#ff0000", "darkred": "#8b0000", "maroon": "#800000", "firebrick": "#b22222", "crimson": "#dc143c",
        "green": "#008000", "darkgreen": "#006400", "olive": "#808000", "lime": "#00ff00",
        "blue": "#0000ff", "navy": "#000080", "darkblue": "#00008b", "mediumblue": "#0000cd", "midnightblue": "#191970",
        "purple": "#800080", "indigo": "#4b0082", "darkviolet": "#9400d3", "teal": "#008080", "darkcyan": "#008b8b",
        "brown": "#a52a2a", "saddlebrown": "#8b4513", "orange": "#ffa500", "darkorange": "#ff8c00", "yellow": "#ffff00",
    ]

    static func parse(_ value: String) -> ThemeColor? {
        let text = value.trimmingCharacters(in: .whitespaces).lowercased()
        if let hex = named[text] { return ThemeColor(parsing: hex) }
        if text.hasPrefix("#") { return ThemeColor(parsing: text) }
        guard let match = text.wholeMatch(of: /rgba?\(([^)]*)\)/) else { return nil }
        let parts = match.1.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" }).map(String.init)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        func channel(_ part: String, scale: Double) -> Double? {
            if part.hasSuffix("%") { return Double(part.dropLast()).map { $0 / 100 } }
            return Double(part).map { $0 / scale }
        }
        guard let r = channel(parts[0], scale: 255), let g = channel(parts[1], scale: 255), let b = channel(parts[2], scale: 255) else { return nil }
        let alpha = parts.count == 4 ? channel(parts[3], scale: 1) ?? 1 : 1
        return ThemeColor(red: r, green: g, blue: b, alpha: alpha)
    }
}

extension ThemeColor {
    /// White for labels on this colour when it reads well enough for bold UI text, else near-black.
    public var legibleInk: ThemeColor {
        let white = ThemeColor(red: 1, green: 1, blue: 1)
        return contrast(with: white) >= 3 ? white : ThemeColor(red: 0.08, green: 0.08, blue: 0.1)
    }

    var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func contrast(with other: ThemeColor) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    var saturation: Double { hsl.s }

    var hsl: (h: Double, s: Double, l: Double) {
        let high = max(red, green, blue), low = min(red, green, blue)
        let l = (high + low) / 2
        guard high > low else { return (0, 0, l) }
        let d = high - low
        let s = l > 0.5 ? d / (2 - high - low) : d / (high + low)
        let h: Double
        switch high {
        case red: h = (green - blue) / d + (green < blue ? 6 : 0)
        case green: h = (blue - red) / d + 2
        default: h = (red - green) / d + 4
        }
        return (h / 6, s, l)
    }

    init(hue: Double, saturation: Double, lightness: Double) {
        func channel(_ t: Double, _ p: Double, _ q: Double) -> Double {
            var t = t
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1 / 6 { return p + (q - p) * 6 * t }
            if t < 1 / 2 { return q }
            if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
            return p
        }
        let q = lightness < 0.5 ? lightness * (1 + saturation) : lightness + saturation - lightness * saturation
        let p = 2 * lightness - q
        self.init(red: channel(hue + 1 / 3, p, q), green: channel(hue, p, q), blue: channel(hue - 1 / 3, p, q))
    }

    var hex: String {
        func byte(_ c: Double) -> String { String(format: "%02x", Int((min(max(c, 0), 1) * 255).rounded())) }
        return "#" + byte(red) + byte(green) + byte(blue)
    }
}
