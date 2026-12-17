import Testing
@testable import LetterboxCore

struct FindTextTests {
    @Test func countsVisibleMatchesIgnoringCase() {
        let body = BodyRenderer.render(html: "<html><head><title>Active</title><style>.active{}</style></head><body><p>Error: <b>Active</b>Record</p><div style=\"display: none\">active preheader</div><p>ActiveRe&hellip; and activeactive</p></body></html>", text: nil, allowRemote: false)
        #expect(FindText.count("active", in: body) == 4)
        #expect(FindText.count("ACTIVERECORD", in: body) == 1)
        #expect(FindText.count("", in: body) == 0)
    }

    @Test func matchesAcrossElements() {
        let body = BodyRenderer.render(html: "<p>Hand<b>zin</b> app</p>", text: nil, allowRemote: false)
        #expect(FindText.count("handzin", in: body) == 1)
    }

    @Test func plainTextRanges() {
        let text = "Café notes\nsecond café line"
        let ranges = FindText.ranges(of: "CAFÉ", in: text)
        #expect(ranges.map { String(text[$0]) } == ["Café", "café"])
        let body = BodyRenderer.render(html: nil, text: text, allowRemote: false)
        #expect(FindText.count("café", in: body) == 2)
    }

    @Test func matchesDoNotOverlap() {
        #expect(FindText.ranges(of: "aa", in: "aaaa").count == 2)
    }
}
