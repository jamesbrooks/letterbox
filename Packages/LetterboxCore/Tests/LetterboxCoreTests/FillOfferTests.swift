import Foundation
import Testing
@testable import LetterboxCore

@MainActor
struct FillOfferTests {
    final class Clock {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    let clock = Clock()
    let offer: FillOffer

    init() {
        let clock = clock
        offer = FillOffer(now: { clock.now })
    }

    func arrival(_ id: String = "m", code: String? = "482913", link: String? = nil, minutesAgo: Double = 1) -> ArrivedSignIn {
        var message = CachedMessage(accountID: "p", message: SignInCodeTests.gmail(id, subject: "Your sign-in code"))
        message.date = clock.now.addingTimeInterval(-minutesAgo * 60)
        message.code = code
        message.signInLink = link
        return ArrivedSignIn(message: message, signIn: message.signIn!)
    }

    @Test func offersAFreshCodeWhileAnotherAppIsInFront() {
        offer.arrived(arrival(), letterboxActive: false)
        #expect(offer.current?.code == "482913")
        #expect(offer.current?.sender == "Fernhill Hosting")
        #expect(offer.current?.status == .ready)
    }

    @Test func leavesOutLinksOldMailLetterboxInFrontAndTurnedOff() {
        offer.arrived(arrival(code: nil, link: "https://example.com/sign-in"), letterboxActive: false)
        offer.arrived(arrival(minutesAgo: 10), letterboxActive: false)
        offer.arrived(arrival(), letterboxActive: true)
        #expect(offer.current == nil)
        offer.isEnabled = false
        offer.arrived(arrival(), letterboxActive: false)
        #expect(offer.current == nil)
    }

    @Test func aNewerCodeReplacesTheOneShownButAnOlderOneDoesNot() {
        offer.arrived(arrival("a", code: "111111", minutesAgo: 2), letterboxActive: false)
        offer.arrived(arrival("b", code: "222222", minutesAgo: 1), letterboxActive: false)
        #expect(offer.current?.code == "222222")
        offer.arrived(arrival("c", code: "333333", minutesAgo: 3), letterboxActive: false)
        #expect(offer.current?.code == "222222")
    }

    @Test func goesAfterTwoMinutes() {
        offer.arrived(arrival(), letterboxActive: false)
        clock.now += 119
        offer.expire()
        #expect(offer.current != nil)
        clock.now += 1
        offer.expire()
        #expect(offer.current == nil)
    }

    @Test func goesTwoSecondsAfterFilling() {
        offer.arrived(arrival(), letterboxActive: false)
        clock.now += 30
        offer.set(.filled)
        #expect(offer.deadline == clock.now + 2)
        clock.now += 2
        offer.expire()
        #expect(offer.current == nil)
    }

    @Test func otherStatusesKeepTheFullLifetime() {
        offer.arrived(arrival(), letterboxActive: false)
        let shown = clock.now
        offer.set(.needsField)
        #expect(offer.current?.status == .needsField)
        #expect(offer.deadline == shown + 120)
    }

    @Test func closeCopyElsewhereActivationAndTurningOffClearIt() {
        offer.arrived(arrival(), letterboxActive: false)
        offer.copiedElsewhere("999999")
        #expect(offer.current != nil)
        offer.copiedElsewhere("482913")
        #expect(offer.current == nil)

        offer.arrived(arrival(), letterboxActive: false)
        offer.letterboxActivated()
        #expect(offer.current == nil)

        offer.arrived(arrival(), letterboxActive: false)
        offer.dismiss()
        #expect(offer.current == nil)

        offer.arrived(arrival(), letterboxActive: false)
        offer.isEnabled = false
        #expect(offer.current == nil)
    }
}

struct FillDecisionTests {
    @Test func picksWhatFillDoes() {
        #expect(FillDecision.action(trusted: false, askedForPermission: false, secureInput: false, field: .editable) == .copy(askPermission: true))
        #expect(FillDecision.action(trusted: false, askedForPermission: true, secureInput: false, field: .editable) == .copy(askPermission: false))
        #expect(FillDecision.action(trusted: true, askedForPermission: false, secureInput: true, field: .editable) == .copy(askPermission: false))
        #expect(FillDecision.action(trusted: true, askedForPermission: false, secureInput: false, field: .notEditable) == .askForField)
        #expect(FillDecision.action(trusted: true, askedForPermission: false, secureInput: false, field: .editable) == .type)
        #expect(FillDecision.action(trusted: true, askedForPermission: false, secureInput: false, field: .unknown) == .type)
    }

    @Test func classifiesTheFocusedElement() {
        #expect(FillDecision.field(role: "AXTextField", subrole: nil, editable: nil) == .editable)
        #expect(FillDecision.field(role: "AXTextField", subrole: "AXSecureTextField", editable: nil) == .editable)
        #expect(FillDecision.field(role: "AXTextArea", subrole: nil, editable: nil) == .editable)
        #expect(FillDecision.field(role: "AXButton", subrole: nil, editable: nil) == .notEditable)
        #expect(FillDecision.field(role: "AXWebArea", subrole: nil, editable: nil) == .notEditable)
        #expect(FillDecision.field(role: "AXLink", subrole: nil, editable: true) == .notEditable)
        #expect(FillDecision.field(role: nil, subrole: nil, editable: nil) == .unknown)
        #expect(FillDecision.field(role: "AXWindow", subrole: nil, editable: nil) == .unknown)
        #expect(FillDecision.field(role: "AXGroup", subrole: nil, editable: true) == .editable)
    }
}
