import Foundation

/// A sender's initials on a colour that stays the same for their address across launches and devices.
public struct SenderCircle: Equatable, Sendable {
    public var initials: String
    public var colour: ThemeColor

    /// White initials reach at least 4.5:1 contrast on each of these.
    static let palette = ["#5e3f9e", "#2a6b47", "#8a5a00", "#a33a2e", "#4a5763", "#1f6b78", "#2f5da8", "#a23a6e"].compactMap(ThemeColor.init(parsing:))

    public init(name: String, address: String) {
        initials = Self.initials(name)
        colour = Self.palette[Self.colourIndex(address.isEmpty ? name : address)]
    }

    public static func initials(_ name: String) -> String {
        let words = name.filter { $0.isLetter || $0 == " " }.split(separator: " ").prefix(2)
        return words.compactMap(\.first).map(String.init).joined().uppercased()
    }

    /// FNV-1a, because Swift's `Hasher` is seeded per launch.
    static func colourIndex(_ key: String) -> Int {
        var hash: UInt32 = 2_166_136_261
        for byte in key.lowercased().utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return Int(hash % UInt32(palette.count))
    }
}
