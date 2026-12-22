/// How the Mac window shares its width, as Mail does: the reader gives way first, then the list, then the sidebar hides and the list shrinks again.
public struct PaneLayout: Equatable, Sendable {
    public var showsSidebar: Bool
    public var listWidth: Double
    public var readerWidth: Double

    public init(width: Double, wantsSidebar: Bool, sidebar: Double, list: Double, minList: Double, minReader: Double, border: Double = 1) {
        let sidebarSpace = sidebar + border
        showsSidebar = wantsSidebar && width >= sidebarSpace + minList + border + minReader
        let room = width - (showsSidebar ? sidebarSpace : 0) - border - minReader
        listWidth = min(list, max(minList, room))
        readerWidth = room - listWidth + minReader
    }
}
