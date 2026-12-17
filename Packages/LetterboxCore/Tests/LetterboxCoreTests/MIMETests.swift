import Foundation
import Testing
@testable import LetterboxCore

struct MIMETests {
    func message(html: String = "<div>Hello <b>there</b></div>", attachments: [OutgoingAttachment] = [], bcc: [EmailAddress] = []) -> OutgoingMessage {
        OutgoingMessage(
            from: EmailAddress(name: "Sam Writer", address: "me@home.example"),
            to: [EmailAddress(name: "Zoë Ōtani", address: "zoe@example.com"), EmailAddress(name: "Smith, Tom", address: "tom@example.com")],
            cc: [EmailAddress(name: nil, address: "ana@example.com")],
            bcc: bcc,
            subject: "Café ☕️ plans for the weekend, with a subject long enough to need folding over lines",
            html: html,
            text: ComposeHTML.plainText(html),
            attachments: attachments,
            inReplyTo: "<orig@example.com>",
            references: ["<first@example.com>", "<orig@example.com>"],
            messageID: "<new-1@home.example>",
            date: .at("2026-12-14T03:04:05Z")
        )
    }

    func headerBlock(_ raw: Data) -> String {
        let text = String(decoding: raw, as: UTF8.self)
        return String(text[..<text.range(of: "\r\n\r\n")!.lowerBound])
    }

    @Test func threadingHeadersAndEncodedWords() throws {
        let raw = MIMEBuilder.build(message())
        let parsed = MIMEParser.parse(raw)
        #expect(parsed.header("Message-ID") == "<new-1@home.example>")
        #expect(parsed.header("In-Reply-To") == "<orig@example.com>")
        #expect(parsed.header("References") == "<first@example.com> <orig@example.com>")
        #expect(parsed.header("MIME-Version") == "1.0")
        #expect(MIMEHeader.decode(try #require(parsed.header("Subject"))) == message().subject)
        let to = try #require(parsed.header("To"))
        #expect(to.contains("=?UTF-8?B?"))
        #expect(to.contains("\"Smith, Tom\" <tom@example.com>"))
        #expect(MIMEHeader.decode(to).contains("Zoë Ōtani <zoe@example.com>"))
        #expect(parsed.header("From") == "Sam Writer <me@home.example>")
        #expect(parsed.header("Date") == MIMEHeader.date(.at("2026-12-14T03:04:05Z")))
    }

    @Test func linesStayShortAndUseCRLF() {
        let long = String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. ", count: 40) + "😀 é"
        let raw = MIMEBuilder.build(message(html: "<p>\(long)</p>", attachments: [OutgoingAttachment(filename: "a.bin", mimeType: "application/octet-stream", data: Data(repeating: 7, count: 5000))]))
        let text = String(decoding: raw, as: UTF8.self)
        #expect(!text.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        for line in text.components(separatedBy: "\r\n") {
            #expect(line.count <= 78, "\(line)")
        }
        #expect(text.unicodeScalars.allSatisfy { $0.isASCII })
    }

    @Test func plainMessageIsAlternativeWithTextAndHTML() throws {
        let parsed = MIMEParser.parse(MIMEBuilder.build(message()))
        #expect(parsed.contentType == "multipart/alternative")
        #expect(parsed.parts.map(\.contentType) == ["text/plain", "text/html"])
        #expect(parsed.parts[0].text == "Hello there")
        #expect(parsed.parts[1].text.contains("<div>Hello <b>there</b></div>"))
        #expect(parsed.parts[1].header("Content-Transfer-Encoding") == "quoted-printable")
    }

    @Test func inlineImagesBecomeRelatedCIDParts() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let html = "<div>Look <img src=\"data:image/png;base64,\(png.base64EncodedString())\"> and again <img src=\"data:image/png;base64,\(png.base64EncodedString())\"></div>"
        let (rewritten, images) = ComposeHTML.extractInlineImages(html)
        #expect(images.count == 1)
        let cid = try #require(images.first?.contentID)
        #expect(rewritten.components(separatedBy: "cid:\(cid)").count == 3)
        #expect(!rewritten.contains("data:"))
        let parsed = MIMEParser.parse(MIMEBuilder.build(message(html: rewritten, attachments: images)))
        #expect(parsed.contentType == "multipart/related")
        #expect(parsed.parts.map(\.contentType) == ["multipart/alternative", "image/png"])
        #expect(parsed.parts[1].contentID == cid)
        #expect(parsed.parts[1].body == png)
        #expect(parsed.parts[1].header("Content-Disposition")?.hasPrefix("inline") == true)
    }

    @Test func attachmentsWrapEverythingInMixed() throws {
        let pdf = OutgoingAttachment(filename: "Résumé 2026.pdf", mimeType: "application/pdf", data: Data((0 ..< 300).map { UInt8($0 % 256) }))
        let image = OutgoingAttachment(filename: "image-1.png", mimeType: "image/png", data: Data([1, 2]), contentID: "img1@letterbox")
        let parsed = MIMEParser.parse(MIMEBuilder.build(message(html: "<img src=\"cid:img1@letterbox\">", attachments: [pdf, image])))
        #expect(parsed.contentType == "multipart/mixed")
        #expect(parsed.parts.map(\.contentType) == ["multipart/related", "application/pdf"])
        #expect(parsed.parts[0].parts.map(\.contentType) == ["multipart/alternative", "image/png"])
        #expect(parsed.parts[1].body == pdf.data)
        #expect(parsed.parts[1].filename == "Résumé 2026.pdf")
        #expect(parsed.parts[1].header("Content-Disposition")?.hasPrefix("attachment") == true)
    }

    @Test func unreferencedContentIDIsAnOrdinaryAttachment() {
        let image = OutgoingAttachment(filename: "photo.png", mimeType: "image/png", data: Data([1]), contentID: "gone@letterbox")
        let parsed = MIMEParser.parse(MIMEBuilder.build(message(attachments: [image])))
        #expect(parsed.contentType == "multipart/mixed")
        #expect(parsed.parts.map(\.contentType) == ["multipart/alternative", "image/png"])
    }

    @Test func bccIsKeptForTheSentCopyAndStrippedForSMTP() {
        let bcc = [EmailAddress(name: "Secret", address: "secret@example.com")]
        let full = MIMEBuilder.build(message(bcc: bcc))
        #expect(MIMEParser.parse(full).header("Bcc") == "Secret <secret@example.com>")
        let smtp = MIMEBuilder.removingBcc(full)
        #expect(MIMEParser.parse(smtp).header("Bcc") == nil)
        #expect(!headerBlock(smtp).contains("secret@example.com"))
        #expect(MIMEParser.parse(smtp).parts.count == 2)
        #expect(message(bcc: bcc).envelopeRecipients == ["zoe@example.com", "tom@example.com", "ana@example.com", "secret@example.com"])
    }

    @Test func foldedBccIsRemovedWhole() {
        let many = (1 ... 8).map { EmailAddress(name: "Person \($0)", address: "person\($0)@example.com") }
        let smtp = MIMEBuilder.removingBcc(MIMEBuilder.build(message(bcc: many)))
        #expect(!headerBlock(smtp).contains("person"))
        #expect(MIMEParser.parse(smtp).header("Message-ID") == "<new-1@home.example>")
    }

    @Test func quotedPrintableRoundTrips() {
        let text = "Trailing space \nTabs\there = sign\nÜnïcödé and a very long line " + String(repeating: "x", count: 200)
        let encoded = QuotedPrintable.encode(text)
        #expect(encoded.components(separatedBy: "\r\n").allSatisfy { $0.count <= 76 })
        #expect(String(decoding: QuotedPrintable.decode(encoded)!, as: UTF8.self) == text.replacingOccurrences(of: "\n", with: "\r\n"))
    }

    @Test func encodedWordsDecode() {
        #expect(MIMEHeader.decode("=?utf-8?q?Caf=C3=A9_time?= and =?UTF-8?B?4piV?=") == "Café time and ☕")
        #expect(MIMEHeader.decode("=?UTF-8?B?Q2Fm?= =?UTF-8?B?w6k=?=") == "Café")
        #expect(MIMEHeader.decode(MIMEHeader.encode(String(repeating: "ünïcode ", count: 20))) == String(repeating: "ünïcode ", count: 20))
    }

    @Test func plainTextFromHTML() {
        let html = "<div>Hi Tom,</div><div><br></div><p>See <a href=\"https://example.com/x\">the plan</a>.</p><ul><li>One</li><li>Two</li></ul><blockquote type=\"cite\"><div>Old line</div><div>Second</div></blockquote><style>p{}</style>"
        #expect(ComposeHTML.plainText(html) == "Hi Tom,\n\nSee the plan <https://example.com/x>.\n• One\n• Two\n> Old line\n> Second")
    }

    @Test func quotingSanitisesAndInlinesImages() {
        let quoted = ComposeHTML.quotable(html: "<html><head><style>p{color:red}</style><script>x()</script></head><body><p onclick=\"x()\">Hi <img src=\"cid:logo@x\"><a href=\"javascript:x()\">y</a><img src=\"https://example.com/t.png\"></p></body></html>", text: nil, inlineImages: ["logo@x": "data:image/png;base64,AA=="])
        #expect(quoted.contains("<style>p{color:red}</style>"))
        #expect(!quoted.contains("script"))
        #expect(!quoted.contains("onclick"))
        #expect(!quoted.contains("javascript"))
        #expect(quoted.contains("data:image/png;base64,AA=="))
        #expect(quoted.contains("https://example.com/t.png"))
        #expect(ComposeHTML.quotable(html: nil, text: "a < b\nline two", inlineImages: [:]) == "<div>a &lt; b<br>line two</div>")
    }

    @Test func detectsSenderColours() {
        #expect(ComposeHTML.setsOwnColours("<blockquote><span style=\"color:#222\">Sig</span></blockquote>"))
        #expect(ComposeHTML.setsOwnColours("<font color=\"black\">Hi</font>"))
        #expect(ComposeHTML.setsOwnColours("<table bgcolor=\"#fff\"></table>"))
        #expect(ComposeHTML.setsOwnColours("<style>p { background-color: white }</style>"))
        #expect(!ComposeHTML.setsOwnColours("<div><br></div><div>On 1 May, Ann wrote:</div><blockquote type=\"cite\"><div>Colour: blue</div></blockquote>"))
    }
}
