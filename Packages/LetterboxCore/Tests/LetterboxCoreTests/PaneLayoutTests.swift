import LetterboxCore
import Testing

struct PaneLayoutTests {
    private func layout(_ width: Double, wantsSidebar: Bool = true, gutters: PaneLayout.Gutters = .plain) -> PaneLayout {
        PaneLayout(width: width, wantsSidebar: wantsSidebar, sidebar: 230, list: 370, minList: 260, minReader: 420, gutters: gutters)
    }

    private func floating(_ width: Double, wantsSidebar: Bool = true) -> PaneLayout {
        layout(width, wantsSidebar: wantsSidebar, gutters: .floating)
    }

    @Test func aWideWindowShowsEverythingAtFullWidth() {
        #expect(layout(1400) == PaneLayout(width: 1400, wantsSidebar: true, sidebar: 230, list: 370, minList: 260, minReader: 420))
        #expect(layout(1400).showsSidebar)
        #expect(layout(1400).listWidth == 370)
        #expect(layout(1022).listWidth == 370)
        #expect(layout(1400).readerWidth == 798)
    }

    @Test func theListShrinksOnceTheReaderIsAtItsMinimum() {
        #expect(layout(1000).showsSidebar)
        #expect(layout(1000).listWidth == 348)
        #expect(layout(912).showsSidebar)
        #expect(layout(912).listWidth == 260)
        #expect(layout(1000).readerWidth == 420)
    }

    @Test func theSidebarHidesThenTheListShrinksAgain() {
        #expect(!layout(911).showsSidebar)
        #expect(layout(911).listWidth == 370)
        #expect(layout(750).listWidth == 329)
        #expect(layout(600).listWidth == 260)
        #expect(layout(750).readerWidth == 420)
    }

    @Test func aCollapsedSidebarStaysHidden() {
        #expect(!layout(1400, wantsSidebar: false).showsSidebar)
        #expect(layout(700, wantsSidebar: false).listWidth == 279)
    }

    @Test func plainGuttersAreTheOnePointBorders() {
        #expect(PaneLayout.Gutters.plain.width(sidebar: 230, list: 370, reader: 420) == 1022)
        #expect(PaneLayout.Gutters.plain.width(sidebar: nil, list: 260, reader: 420) == 681)
    }

    @Test func floatingCardsTakeTheirGuttersFromTheReaderFirst() {
        #expect(PaneLayout.Gutters.floating.width(sidebar: 230, list: 370, reader: 420) == 1037)
        #expect(floating(1400).listWidth == 370)
        #expect(floating(1400).readerWidth == 783)
        #expect(floating(1037).readerWidth == 420)
        #expect(floating(1000).listWidth == 333)
        #expect(floating(1000).readerWidth == 420)
    }

    @Test func floatingCardsHideTheSidebarAtAWiderWindow() {
        #expect(floating(927).showsSidebar)
        #expect(floating(927).listWidth == 260)
        #expect(!floating(926).showsSidebar)
        #expect(floating(926).listWidth == 370)
        #expect(floating(750).listWidth == 304)
        #expect(floating(750).readerWidth == 420)
        #expect(PaneLayout.Gutters.floating.width(sidebar: nil, list: 260, reader: 420) == 706)
    }

    @Test func aCollapsedSidebarStaysHiddenWithFloatingCards() {
        #expect(!floating(1400, wantsSidebar: false).showsSidebar)
        #expect(floating(1400, wantsSidebar: false).listWidth == 370)
        #expect(floating(1400, wantsSidebar: false).readerWidth == 1004)
    }
}
