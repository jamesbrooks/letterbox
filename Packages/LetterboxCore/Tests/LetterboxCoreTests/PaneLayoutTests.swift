import LetterboxCore
import Testing

struct PaneLayoutTests {
    private func layout(_ width: Double, wantsSidebar: Bool = true) -> PaneLayout {
        PaneLayout(width: width, wantsSidebar: wantsSidebar, sidebar: 230, list: 370, minList: 260, minReader: 420)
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
}
