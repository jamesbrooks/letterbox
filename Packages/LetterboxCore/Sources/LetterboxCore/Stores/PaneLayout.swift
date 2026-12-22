/// How the Mac window shares its width, as Mail does: the reader gives way first, then the list, then the sidebar hides and the list shrinks again.
public struct PaneLayout: Equatable, Sendable {
    public var showsSidebar: Bool
    public var listWidth: Double
    public var readerWidth: Double

    public init(width: Double, wantsSidebar: Bool, sidebar: Double, list: Double, minList: Double, minReader: Double, gutters: Gutters = .plain) {
        showsSidebar = wantsSidebar && width >= gutters.width(sidebar: sidebar, list: minList, reader: minReader)
        let room = width - gutters.width(sidebar: showsSidebar ? sidebar : nil, list: 0, reader: minReader)
        listWidth = min(list, max(minList, room))
        readerWidth = room - listWidth + minReader
    }

    /// The space around the panes: borders in the plain window, the surface around floating cards.
    public struct Gutters: Equatable, Sendable {
        public var afterSidebar: Double
        /// Before the list when the sidebar is hidden.
        public var leading: Double
        public var between: Double
        public var trailing: Double

        public static let plain = Gutters(afterSidebar: 1, leading: 0, between: 1, trailing: 0)
        public static let floating = Gutters(afterSidebar: 0, leading: 9, between: 8, trailing: 9)

        public init(afterSidebar: Double, leading: Double, between: Double, trailing: Double) {
            self.afterSidebar = afterSidebar
            self.leading = leading
            self.between = between
            self.trailing = trailing
        }

        /// The window width these panes fill; `sidebar` is nil when it's hidden.
        public func width(sidebar: Double?, list: Double, reader: Double) -> Double {
            (sidebar.map { $0 + afterSidebar } ?? leading) + list + between + reader + trailing
        }
    }
}
