import LetterboxCore
import SwiftUI

/// The item's state as a small coloured capsule; `text` replaces the state title, as inline rows add a detail.
struct LensPill: View {
    let item: LensItem
    var text: String?

    var body: some View {
        Text(text ?? item.stateTitle)
            .font(Self.font)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(.white)
            .background(Self.colour(item), in: Capsule())
    }

    #if os(iOS)
    private static let font = Font.caption.weight(.semibold)
    #else
    private static let font = Font.system(size: 11, weight: .semibold)
    #endif

    static func colour(_ state: LensState) -> Color {
        switch state {
        case .open, .passing, .delivered: Color(red: 0.12, green: 0.53, blue: 0.24)
        case .merged, .done: Color(red: 0.51, green: 0.31, blue: 0.84)
        case .declined, .failing, .cancelled: Color(red: 0.75, green: 0.22, blue: 0.2)
        case .ordered: Color(red: 0.4, green: 0.44, blue: 0.5)
        case .shipped: Color(red: 0.0, green: 0.4, blue: 0.8)
        case .outForDelivery: Color(red: 0.85, green: 0.45, blue: 0.05)
        }
    }

    /// Open tasks are blue, as in Jira, rather than an open pull request's green; the digest row is grey.
    static func colour(_ item: LensItem) -> Color {
        if item.isDigest { return colour(.ordered) }
        return item.lens == .tasks && item.state == .open ? Color(red: 0.0, green: 0.4, blue: 0.8) : colour(item.state)
    }
}
