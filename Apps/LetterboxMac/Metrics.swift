import LetterboxCore
import SwiftUI

enum Metrics {
    static let sidebarWidth: CGFloat = 230
    static let listWidth: CGFloat = 370
    static let minListWidth: CGFloat = 260
    static let minReaderWidth: CGFloat = 420
    static let minSearchWidth: CGFloat = 200
    static let headerHeight: CGFloat = 52
    static let trafficLightsWidth: CGFloat = 78
    static let flag = Color(red: 0xf5 / 255, green: 0xa6 / 255, blue: 0x23 / 255)

    static let cardRadius: CGFloat = 12
    static let floatingInset: CGFloat = 9

    static func gutters(floating: Bool) -> PaneLayout.Gutters { floating ? .floating : .plain }

    static func paneLayout(width: CGFloat, wantsSidebar: Bool, floating: Bool) -> PaneLayout {
        PaneLayout(width: width, wantsSidebar: wantsSidebar, sidebar: sidebarWidth, list: listWidth, minList: minListWidth, minReader: minReaderWidth, gutters: gutters(floating: floating))
    }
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
