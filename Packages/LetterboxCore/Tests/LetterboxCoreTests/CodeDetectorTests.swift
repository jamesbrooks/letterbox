import Foundation
import Testing
@testable import LetterboxCore

struct CodeDetectorTests {
    @Test(arguments: [
        ("Your Example verification code is 482913", "482913"),
        ("482913 is your Northwind sign-in code", "482913"),
        ("Your code: 482 913", "482913"),
        ("Use 4829-1307 to verify your email", "48291307"),
        ("Your one-time passcode is 5521. It expires in 10 minutes.", "5521"),
        ("Enter this code to log in:\n\nK7Q2ZP\n\nIf this wasn't you, ignore this email.", "K7Q2ZP"),
        ("Your Fabrikam OTP is AB12-CD34", "AB12-CD34"),
        ("Your PIN is 0042", "0042"),
        ("Two-factor authentication code\n\n731 206", "731206"),
        ("Here's your login code for Tailspin: 66120418", "66120418"),
        ("Hi Sam, your account verification code is 902114.", "902114"),
    ])
    func findsCodes(text: String, expected: String) {
        #expect(CodeDetector.code(in: text) == expected)
    }

    @Test(arguments: [
        "Your order 482913 has shipped",
        "Order #48291 is on its way. Track your code-free delivery.",
        "Invoice number 20931 is due. Your code of conduct is attached.",
        "Total $1234.56. Use code SAVE20 for 20% off your next order",
        "Promo code WINTER25 gets you free delivery",
        "Your verification is booked for 19 December 2026",
        "Code review on 12/19/2026 at 10:30",
        "Call us on 0412 345 678 if this code didn't work",
        "Questions about your code? Ring +61 8 8123 4567",
        "Your login on 19 Dec 2026 from 203.0.113.5",
        "Zip code 90210",
        "Please send me the code for the build, commit a1b2c3d",
        "Booking reference: QX7F2L\nManage your booking at https://harbourair.example/manage",
        "Measured the bench again; it's 2400 mm, not 2600.",
        "Your tracking code is 1Z999AA10123456784",
        "Your verification code is ready",
        "Code 2026 conference tickets now on sale in March",
        "Re: Pull request #32: [WEB-3479] Scan code dependencies in CI",
        "WEB-1182 code review is done",
    ])
    func ignoresOtherNumbers(text: String) {
        #expect(CodeDetector.code(in: text) == nil)
    }

    @Test func likelySubjects() {
        #expect(CodeDetector.isLikely(subject: "Your sign-in code"))
        #expect(CodeDetector.isLikely(subject: "Verify your email address"))
        #expect(CodeDetector.isLikely(subject: "Log in to Northwind"))
        #expect(CodeDetector.isLikely(subject: "Your magic link"))
        #expect(!CodeDetector.isLikely(subject: "Christmas lunch plans"))
        #expect(!CodeDetector.isLikely(subject: "Your electricity bill is ready"))
    }

    @Test func bodyTextKeepsBlocksApart() {
        let html = "<p>Your code is</p><p><b>482913</b></p><p>2026 Example Pty Ltd</p>"
        #expect(CodeDetector.code(in: CodeDetector.text(html: html, text: nil)) == "482913")
        #expect(CodeDetector.text(html: html, text: "plain wins") == "plain wins")
    }

    @Test func oneSignInLinkInHTML() {
        let html = """
        <p>Click below to sign in to Tailspin.</p>
        <a href="https://tailspin.example/magic?token=abc&amp;u=1" style="x"><span>Sign in</span></a>
        <a href="https://tailspin.example/help">Help</a>
        <a href="https://tailspin.example/unsub">Unsubscribe</a>
        """
        #expect(CodeDetector.signInLink(html: html, text: nil) == "https://tailspin.example/magic?token=abc&u=1")
    }

    @Test func noLinkWhenSeveralOrInsecure() {
        let two = #"<a href="https://a.example/1">Log in</a> <a href="https://a.example/2">Log in on the web</a>"#
        #expect(CodeDetector.signInLink(html: two, text: nil) == nil)
        let sameTwice = #"<a href="https://a.example/1">Sign in</a> <a href="https://a.example/1">Sign in now</a>"#
        #expect(CodeDetector.signInLink(html: sameTwice, text: nil) == "https://a.example/1")
        #expect(CodeDetector.signInLink(html: #"<a href="http://a.example/1">Sign in</a>"#, text: nil) == nil)
        #expect(CodeDetector.signInLink(html: #"<a href="https://a.example/u">Confirm unsubscribe</a>"#, text: nil) == nil)
    }

    @Test func signInLinkInPlainText() {
        let text = "Hi Sam,\n\nUse this link to log in:\nhttps://wingtip.example/login/xyz.\n\nThanks"
        #expect(CodeDetector.signInLink(html: nil, text: text) == "https://wingtip.example/login/xyz")
        #expect(CodeDetector.signInLink(html: nil, text: "Read more at https://wingtip.example/blog") == nil)
    }

    @Test func displaySplitsSixAndEightDigits() {
        #expect(CodeDetector.display("482913") == "482 913")
        #expect(CodeDetector.display("48291307") == "4829 1307")
        #expect(CodeDetector.display("5521") == "5521")
        #expect(CodeDetector.display("K7Q2ZP") == "K7Q2ZP")
    }

    @Test func cachedMessagesCarryCodesFromSubjectOrSnippet() {
        func message(subject: String, snippet: String, labels: [String] = ["INBOX"]) -> CachedMessage {
            CachedMessage(accountID: "personal", message: GmailMessage(id: "m", threadId: "t", labelIds: labels, snippet: snippet, internalDate: "0", payload: GmailPart(mimeType: "text/plain", headers: [GmailHeader(name: "Subject", value: subject), GmailHeader(name: "From", value: "Northwind <no-reply@northwind.example>")])))
        }
        #expect(message(subject: "482913 is your Northwind code", snippet: "").code == "482913")
        #expect(message(subject: "Sign in to Northwind", snippet: "Your verification code is 731206. It expires soon.").code == "731206")
        #expect(message(subject: "Re: your code is 482913", snippet: "", labels: ["SENT"]).code == nil)
        #expect(message(subject: "Lunch", snippet: "See you at 12").signIn == nil)
    }
}
