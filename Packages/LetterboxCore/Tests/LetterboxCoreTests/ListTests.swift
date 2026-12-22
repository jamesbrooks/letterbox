import Foundation
import Testing
@testable import LetterboxCore

struct ConversationTests {
    func message(_ id: String, account: String = "personal", thread: String, labels: [String], at: String, from: String = "A <a@example.com>", to: String = "Tom Jones <tom@example.com>") -> CachedMessage {
        var gmail = GmailMessage(id: id, threadId: thread, labelIds: labels, snippet: "snippet \(id)", internalDate: String(Int(Date.at(at).timeIntervalSince1970 * 1000)))
        gmail.payload = GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "From", value: from), GmailHeader(name: "To", value: to), GmailHeader(name: "Subject", value: "S \(thread)")])
        return CachedMessage(accountID: account, message: gmail)
    }

    @Test func groupsThreadsAcrossAccountsNewestFirst() {
        let messages = [
            message("1", thread: "t1", labels: ["INBOX"], at: "2026-12-14T01:00:00Z"),
            message("2", thread: "t1", labels: ["SENT"], at: "2026-12-14T02:00:00Z", from: "Me <me@example.com>"),
            message("3", thread: "t1", labels: ["INBOX", "UNREAD"], at: "2026-12-14T03:00:00Z", from: "B <b@example.com>"),
            message("4", thread: "t1", labels: ["DRAFT"], at: "2026-12-14T04:00:00Z"),
            message("5", account: "work", thread: "t1", labels: ["INBOX"], at: "2026-12-14T05:00:00Z", from: "C <c@example.com>"),
            message("6", thread: "t2", labels: ["SENT"], at: "2026-12-14T06:00:00Z"),
        ]
        let inbox = Conversation.build(from: messages, labelID: "INBOX")
        #expect(inbox.map(\.id) == ["work/t1", "personal/t1"])
        #expect(inbox[1].message.messageID == "3")
        #expect(inbox[1].count == 3)
        #expect(inbox[1].isUnread)
        #expect(inbox[1].sender == "B")
        #expect(inbox[0].isUnread == false)

        let sent = Conversation.build(from: messages, labelID: "SENT")
        #expect(sent.map(\.id) == ["personal/t2", "personal/t1"])
        #expect(sent[0].sender == "To: Tom")

        let workOnly = Conversation.build(from: messages, labelID: "INBOX", accountIDs: ["work"])
        #expect(workOnly.map(\.id) == ["work/t1"])
        #expect(Conversation.build(from: messages, labelID: "DRAFT").first?.count == 4)
    }

    @Test func snapshotCountsConversationsAndUnread() {
        let messages = [
            message("1", thread: "t1", labels: ["INBOX", "UNREAD"], at: "2026-12-14T01:00:00Z"),
            message("2", thread: "t2", labels: ["INBOX"], at: "2026-12-14T02:00:00Z"),
            message("3", account: "work", thread: "t3", labels: ["INBOX", "UNREAD", "STARRED"], at: "2026-12-14T03:00:00Z"),
        ]
        let snapshot = MailSnapshot(messages: messages)
        #expect(snapshot.conversations(.inbox, accountID: nil).count == 3)
        #expect(snapshot.unreadCount(.inbox, accountID: nil) == 2)
        #expect(snapshot.unreadCount(.inbox, accountID: "personal") == 1)
        #expect(snapshot.conversations(.flagged, accountID: nil).count == 1)
        #expect(snapshot.conversations(.drafts, accountID: nil).isEmpty)
    }
}

struct DayGroupTests {
    let adelaide = TimeZone(identifier: "Australia/Adelaide")!
    let locale = Locale(identifier: "en_AU")

    @Test func groupsByLocalDay() {
        let grouping = DayGrouping(now: .at("2026-12-14T02:00:00Z"), timeZone: adelaide, locale: locale)
        #expect(grouping.group(for: .at("2026-12-13T13:30:00Z")) == .today)
        #expect(grouping.group(for: .at("2026-12-13T13:29:00Z")) == .yesterday)
        #expect(grouping.group(for: .at("2026-12-12T13:30:00Z")) == .yesterday)
        #expect(grouping.group(for: .at("2026-12-12T13:29:00Z")) == .previous7Days)
        #expect(grouping.group(for: .at("2026-12-06T13:30:00Z")) == .previous7Days)
        #expect(grouping.group(for: .at("2026-12-06T13:29:00Z")) == .previous30Days)
        #expect(grouping.group(for: .at("2026-11-13T13:30:00Z")) == .previous30Days)
        #expect(grouping.group(for: .at("2026-11-13T13:29:00Z")) == .older)
        #expect(grouping.group(for: .at("2026-12-15T00:00:00Z")) == .today)
    }

    @Test func sameInstantGroupsDifferentlyInDifferentTimeZones() {
        let now = Date.at("2026-12-14T02:00:00Z")
        let message = Date.at("2026-12-13T12:00:00Z")
        #expect(DayGrouping(now: now, timeZone: adelaide, locale: locale).group(for: message) == .yesterday)
        #expect(DayGrouping(now: now, timeZone: TimeZone(identifier: "America/Los_Angeles")!, locale: locale).group(for: message) == .today)
        #expect(DayGrouping(now: now, timeZone: TimeZone(identifier: "UTC")!, locale: locale).group(for: message) == .yesterday)
    }

    @Test func crossingMidnightMovesTodayToYesterday() {
        let message = Date.at("2026-12-14T12:00:00Z")
        let before = DayGrouping(now: .at("2026-12-14T13:29:00Z"), timeZone: adelaide, locale: locale)
        #expect(before.group(for: message) == .today)
        #expect(before.nextMidnight == .at("2026-12-14T13:30:00Z"))
        let after = DayGrouping(now: before.nextMidnight.addingTimeInterval(1), timeZone: adelaide, locale: locale)
        #expect(after.group(for: message) == .yesterday)
    }

    @Test func sectionsKeepOrderAndSkipEmptyGroups() {
        let grouping = DayGrouping(now: .at("2026-12-14T02:00:00Z"), timeZone: adelaide, locale: locale)
        let dates: [Date] = [.at("2026-12-14T01:00:00Z"), .at("2026-12-14T00:00:00Z"), .at("2026-10-01T00:00:00Z")]
        let sections = grouping.sections(dates) { $0 }
        #expect(sections.map(\.group) == [.today, .older])
        #expect(sections[0].items == Array(dates.prefix(2)))
    }

    @Test func timeLabels() {
        let grouping = DayGrouping(now: .at("2026-12-14T02:00:00Z"), timeZone: adelaide, locale: locale)
        #expect(grouping.timeLabel(for: .at("2026-12-14T01:19:00Z")).hasPrefix("11:49"))
        #expect(grouping.timeLabel(for: .at("2026-12-13T01:00:00Z")) == "Yesterday")
        #expect(grouping.timeLabel(for: .at("2026-12-10T01:00:00Z")) == "Thursday")
        #expect(grouping.timeLabel(for: .at("2026-12-02T01:00:00Z")) == "2/12/26")
    }
}

struct SanitizerTests {
    @Test func stripsScriptsHandlersAndDangerousURLs() {
        let html = #"""
        <html><head><script>alert(1)</script><link rel="stylesheet" href="https://x.example/a.css"><meta http-equiv="refresh" content="0;url=https://x"></head>
        <body onload="evil()"><p onclick="x()">Hi <a href="javascript:alert(1)">bad</a> <a href="https://ok.example/">ok</a></p>
        <iframe src="https://x.example"></iframe><form action="https://x"><input name=a></form><object data="x.swf"></object></body></html>
        """#
        let rendered = BodyRenderer.sanitize(html, allowRemote: false)
        let body = rendered.html.lowercased()
        #expect(!body.contains("alert(1)</script"))
        #expect(!body.contains("<script"))
        #expect(!body.contains("onload"))
        #expect(!body.contains("onclick"))
        #expect(!body.contains("javascript:"))
        #expect(!body.contains("<iframe"))
        #expect(!body.contains("<form"))
        #expect(!body.contains("<object"))
        #expect(!body.contains("x.example/a.css"))
        #expect(body.contains(#"href="https://ok.example/""#))
        #expect(rendered.html.contains("script-src 'none'"))
    }

    @Test func blocksRemoteImagesUntilAllowed() {
        let html = #"""
        <style>.hero{background:url("https://track.example/bg.png")}</style>
        <img src="https://track.example/pixel.gif" width="1"><img src="cid:logo"><img src="data:image/png;base64,AAAA">
        <table><tr><td background="http://x.example/b.jpg" style="background-image: url(https://x.example/c.png); color: red">x</td></tr></table>
        """#
        let blocked = BodyRenderer.sanitize(html, inlineImages: ["logo": "data:image/png;base64,TE9HTw=="], allowRemote: false)
        #expect(blocked.blockedRemoteContent)
        #expect(!blocked.html.contains("track.example"))
        #expect(!blocked.html.contains("x.example"))
        #expect(blocked.html.contains("data:image/png;base64,TE9HTw=="))
        #expect(blocked.html.contains("data:image/png;base64,AAAA"))
        #expect(blocked.html.contains("color: red"))
        #expect(blocked.html.contains("img-src data:;"))

        let allowed = BodyRenderer.sanitize(html, allowRemote: true)
        #expect(!allowed.blockedRemoteContent)
        #expect(allowed.html.contains("https://track.example/pixel.gif"))
        #expect(allowed.html.contains("img-src data: https: http:"))
    }

    @Test func plainTextIsEscapedLinkedAndQuoted() {
        let rendered = BodyRenderer.render(html: nil, text: "See <b>this</b> at https://example.com/a?b=1&c=2\n> quoted line", allowRemote: false)
        #expect(rendered.html.contains("&lt;b&gt;this&lt;/b&gt;"))
        #expect(rendered.html.contains(#"<a href="https://example.com/a?b=1&amp;c=2">"#))
        #expect(rendered.html.contains(#"<span class="lb-quote">&gt; quoted line</span>"#))
        #expect(!rendered.blockedRemoteContent)
    }

    @Test func plainTextMailAlsoComesAsNativeLinesWithLinksAndQuotes() throws {
        let rendered = BodyRenderer.render(html: nil, text: "See <b>this</b> at https://example.com/a?b=1&c=2\r\n> quoted line\nftp://skip.example", allowRemote: false)
        let lines = try #require(rendered.plainText)
        #expect(lines.map { String($0.text.characters) } == ["See <b>this</b> at https://example.com/a?b=1&c=2", "> quoted line", "ftp://skip.example"])
        #expect(lines.map(\.isQuote) == [false, true, false])
        let links = lines[0].text.runs.compactMap { run in run.link.map { ($0.absoluteString, String(lines[0].text[run.range].characters)) } }
        #expect(links.count == 1)
        #expect(links.first?.0 == "https://example.com/a?b=1&c=2")
        #expect(links.first?.1 == "https://example.com/a?b=1&c=2")
        #expect(lines[2].text.runs.allSatisfy { $0.link == nil })
        #expect(BodyRenderer.render(html: "<p>Hi</p>", text: "Hi", allowRemote: false).plainText == nil)
    }

    let dark = ReaderPalette(text: "rgba(230, 230, 230, 1.0)", secondaryText: "rgba(163, 163, 168, 1.0)", accent: "rgba(10, 132, 255, 1.0)", card: "rgba(255, 255, 255, 1.0)", background: "rgba(30, 30, 30, 1.0)", isDark: true)

    @Test func unstyledMailUsesTheThemeOnATransparentBackground() {
        for html in [
            "<p>Hi <b>there</b>, see <a href=\"https://example.com\">this</a>.</p>",
            #"<div dir="ltr">Thanks<blockquote style="margin:0 0 0 .8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex">quoted</blockquote></div>"#,
            ##"<table style="border-color:#ccc;width:100%"><tr><td>Cell</td></tr></table>"##,
        ] {
            let rendered = BodyRenderer.sanitize(html, allowRemote: false, palette: dark)
            #expect(!rendered.isStyled, "\(html)")
            #expect(rendered.html.contains("background:transparent"))
            #expect(rendered.html.contains("color:rgba(230, 230, 230, 1.0)"))
            #expect(rendered.html.contains("a{color:rgba(10, 132, 255, 1.0)}"))
            #expect(rendered.html.contains(#"<meta name="color-scheme" content="dark">"#))
        }
        let plain = BodyRenderer.render(html: nil, text: "Hello", allowRemote: false, palette: dark)
        #expect(!plain.isStyled)
        #expect(plain.html.contains("background:transparent"))
    }

    @Test func mailWithItsOwnBackgroundsKeepsItsLookOnTheCard() {
        for html in [
            ##"<table bgcolor="#f4f4f4"><tr><td>Newsletter</td></tr></table>"##,
            ##"<body style="background-color: #fafafa">Hi</body>"##,
            ##"<body bgcolor="#ffffff"><p style="color:#000">Hi</p></body>"##,
            "<style>body { background: #eee; } .x{padding:0}</style><p>Hi</p>",
            "<style>.wrapper { background-color: #123456 }</style><div class=\"wrapper\">Hi</div>",
            #"<table><tr><td background="https://x.example/bg.png">Hi</td></tr></table>"#,
            ##"<div style="background-image:url(data:image/png;base64,AA==)">Hi</div>"##,
        ] {
            let rendered = BodyRenderer.sanitize(html, allowRemote: false, palette: dark)
            #expect(rendered.isStyled, "\(html)")
            #expect(rendered.html.contains("html{background:rgba(255, 255, 255, 1.0)}"))
            #expect(rendered.html.contains(#"<meta name="color-scheme" content="light">"#))
            #expect(!rendered.html.contains("background:transparent"))
            #expect(rendered.html.contains("padding:16px;box-sizing:border-box"), "a full-width body with padding would overflow and trip the table fit")
        }
    }

    @Test func mailThatPinsThePageToTheWindowHeightStillGrowsToItsContent() throws {
        let html = "<html><head><style>html, body, .document { height: 100% !important; }</style></head><body><div class=\"document\">Hi</div></body></html>"
        let rendered = BodyRenderer.sanitize(html, allowRemote: false).html
        let senderRule = try #require(rendered.range(of: "height: 100% !important"))
        let override = try #require(rendered.range(of: ":root,:root>body{height:auto!important;min-height:0!important}"))
        #expect(senderRule.upperBound < override.lowerBound)
        #expect(BodyRenderer.render(html: nil, text: "Hi", allowRemote: false).html.contains(":root,:root>body{height:auto!important"))
        #expect(rendered.contains(":root{overflow:hidden!important}"))
        #expect(rendered.contains(":root.lb-fit table"))
    }

    @Test func readerPagesLayOutAtTheDeviceWidth() {
        let viewport = "<meta name=\"viewport\" content=\"width=device-width\">"
        #expect(BodyRenderer.render(html: "<p>Hi</p>", text: nil, allowRemote: false).html.contains(viewport))
        #expect(BodyRenderer.sanitize("<html><head><meta name=\"viewport\" content=\"width=1200\"></head><body>Hi</body></html>", allowRemote: false).html.components(separatedBy: "name=\"viewport\"").count == 2)
    }

    @Test func appleMailReplyWithBlackSpansRendersDarkWithThemeText() {
        let html = #"<html><body style="overflow-wrap: break-word; -webkit-nbsp-mode: space; line-break: after-white-space;">Sounds good.<br><div><span style="color: rgb(0, 0, 0);">James</span><br><span style="caret-color: rgb(0, 0, 0); color: rgb(0, 0, 0);">Good Dog</span></div></body></html>"#
        let rendered = BodyRenderer.sanitize(html, allowRemote: false, palette: dark)
        #expect(!rendered.isStyled)
        #expect(rendered.html.contains("background:transparent"))
        #expect(!rendered.html.contains(#""color: rgb(0, 0, 0)"#))
        #expect(!rendered.html.contains("; color: rgb(0, 0, 0)"))
        #expect(rendered.html.contains(#""color: rgba(230, 230, 230, 1.0)"#))
    }

    @Test func outlookAndGmailRepliesWithBlackTextRenderDark() {
        for html in [
            ##"<style>p.MsoNormal, li.MsoNormal { margin:0cm; font-size:11.0pt; color:windowtext }</style><p class="MsoNormal"><span style="color:#000000">Thanks</span></p>"##,
            ##"<div dir="ltr"><font color="#000000">Cheers</font><div style="color:#222222">Sig</div></div>"##,
            #"<div style="color: black">Hi</div>"#,
        ] {
            let rendered = BodyRenderer.sanitize(html, allowRemote: false, palette: dark)
            #expect(!rendered.isStyled, "\(html)")
            #expect(!rendered.html.lowercased().contains("windowtext"), "\(html)")
            #expect(!rendered.html.contains("#000000"), "\(html)")
            #expect(!rendered.html.contains("#222222"), "\(html)")
            #expect(!rendered.html.contains("color: black"), "\(html)")
        }
    }

    @Test func midGreyTextBecomesSecondaryText() {
        let rendered = BodyRenderer.sanitize(#"<p style="color:#666666">Sent from my phone</p>"#, allowRemote: false, palette: dark)
        #expect(!rendered.isStyled)
        #expect(rendered.html.contains("color:rgba(163, 163, 168, 1.0)"))
    }

    @Test func colouredTextStaysReadableOnTheDarkReader() {
        let red = BodyRenderer.sanitize(#"<span style="color:#ff3b30">Urgent</span>"#, allowRemote: false, palette: dark)
        #expect(!red.isStyled)
        #expect(red.html.contains("color:#ff3b30"))
        let darkRed = BodyRenderer.sanitize(##"<font color="#8b0000">Urgent</font>"##, allowRemote: false, palette: dark)
        #expect(!darkRed.html.contains("8b0000"))
        let adapter = ColourAdapter(palette: dark)!
        let lightened = try! #require(adapter.adapt("#8b0000"))
        let colour = try! #require(ColourAdapter.parse(lightened))
        #expect(colour.contrast(with: adapter.background) >= ColourAdapter.minimumContrast)
        #expect(colour.red > colour.green && colour.red > colour.blue)
        #expect(adapter.adapt("#e6e6e6") == nil)
        #expect(adapter.adapt("inherit") == nil)
    }

    @Test func inlineHighlightsDontForceTheCard() {
        for html in [
            "<p>Read <mark>this part</mark> first</p>",
            #"<p>Read <span style="background-color: yellow; color: black">this part</span> first</p>"#,
            "<style>mark, span.hl { background: #ff0 }</style><p><span class=\"hl\">x</span></p>",
        ] {
            let rendered = BodyRenderer.sanitize(html, allowRemote: false, palette: dark)
            #expect(!rendered.isStyled, "\(html)")
        }
        let highlighted = BodyRenderer.sanitize(#"<span style="background-color: yellow; color: black">x</span>"#, allowRemote: false, palette: dark)
        #expect(highlighted.html.contains("color: black"))
    }

    @Test func lightReaderKeepsDarkSenderColours() {
        let rendered = BodyRenderer.sanitize(#"<span style="color: rgb(0, 0, 0)">Hi</span>"#, allowRemote: false, palette: .light)
        #expect(rendered.html.contains("color: rgb(0, 0, 0)"))
        #expect(rendered.html.contains(#"<meta name="color-scheme" content="light">"#))
        let adapter = ColourAdapter(palette: .light)!
        let adapted = try! #require(adapter.adapt("#ffd60a"))
        let darkened = try! #require(ColourAdapter.parse(adapted))
        #expect(darkened.contrast(with: adapter.background) >= ColourAdapter.minimumContrast)
        #expect(darkened.luminance < ThemeColor(parsing: "#ffd60a")!.luminance)
        #expect(adapter.adapt("#f2f2f2") == ReaderPalette.light.text)
    }
}
