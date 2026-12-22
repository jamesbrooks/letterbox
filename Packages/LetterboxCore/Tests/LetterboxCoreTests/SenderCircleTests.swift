import Foundation
import Testing
@testable import LetterboxCore

struct SenderCircleTests {
    @Test func initialsComeFromTheFirstTwoWords() {
        #expect(SenderCircle.initials("Mia Torres") == "MT")
        #expect(SenderCircle.initials("northside vet clinic") == "NV")
        #expect(SenderCircle.initials("CI") == "C")
        #expect(SenderCircle.initials("O'Brien, Dana") == "OD")
        #expect(SenderCircle.initials("") == "")
    }

    @Test func colourIsStableForAnAddressWhateverItsCase() {
        #expect(SenderCircle.colourIndex("mia@example.com") == 7)
        #expect(SenderCircle.colourIndex("vet@example.com") == 5)
        #expect(SenderCircle.colourIndex("MIA@Example.com") == SenderCircle.colourIndex("mia@example.com"))
        #expect(SenderCircle(name: "Mia", address: "mia@example.com").colour == SenderCircle(name: "Mia T", address: "mia@example.com").colour)
    }

    @Test func coloursSpreadAcrossThePalette() {
        let used = Set((0 ..< 200).map { SenderCircle.colourIndex("person\($0)@example.com") })
        #expect(used.count == SenderCircle.palette.count)
    }

    @Test func whiteInitialsReachAAContrastOnEveryColour() {
        #expect(SenderCircle.palette.count == 8)
        let white = ThemeColor(red: 1, green: 1, blue: 1)
        for colour in SenderCircle.palette {
            #expect(colour.contrast(with: white) >= 4.5, "\(colour.hex)")
        }
    }

    @Test func circleNamesTheSenderInTheInboxAndTheRecipientInSent() throws {
        var received = CachedMessage(accountID: "personal", message: GmailMessage(id: "a", threadId: "t1", labelIds: ["INBOX"]))
        received.fromName = "Mia Torres"
        received.fromAddress = "mia@example.com"
        var sent = CachedMessage(accountID: "personal", message: GmailMessage(id: "b", threadId: "t2", labelIds: ["SENT"]))
        sent.fromName = "Me"
        sent.to = [EmailAddress(name: "Dana Cole", address: "dana@example.com")]

        let inbox = try #require(Conversation.build(from: [received], labelID: "INBOX").first)
        #expect(inbox.circle == SenderCircle(name: "Mia Torres", address: "mia@example.com"))
        #expect(inbox.circle.initials == "MT")
        let outbox = try #require(Conversation.build(from: [sent], labelID: "SENT").first)
        #expect(outbox.sender == "To: Dana")
        #expect(outbox.circle.initials == "DC")
        #expect(outbox.circle.colour == SenderCircle.palette[SenderCircle.colourIndex("dana@example.com")])
    }

    @Test func listSettingIsOffByDefaultAndCanBeSetPerPlatform() throws {
        #expect(try ConfigParser.parse(ConfigParserTests.example, platform: .macos).list.senderCircles == false)
        let text = """
        [list]
        sender_circles = false

        [macos.list]
        sender_circles = true
        """
        #expect(try ConfigParser.parse(text, platform: .macos).list.senderCircles)
        #expect(try ConfigParser.parse(text, platform: .ios).list.senderCircles == false)
        #expect(throws: ConfigError.self) { try ConfigParser.parse("[list]\nsender_circles = 1", platform: .ios) }
    }
}
