import XCTest

/// Lens folders, lens and inline cards, and the code, invite and list bars, on demo mail.
/// Set `TEST_RUNNER_LB_SCREENSHOTS` to a folder to keep a screenshot of each screen there.
@MainActor
final class LensFlowTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()
    }

    override func tearDown() async throws {
        app.terminate()
    }

    private var list: XCUIElement { app.collectionViews["messageList"] }

    private func row(containing text: String) -> XCUIElement {
        list.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'row-' AND label CONTAINS %@", text)).firstMatch
    }

    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    private func snap(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["LB_SCREENSHOTS"] {
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: folder).appending(path: "\(name).png"))
        }
    }

    /// The row, scrolling down the list until it's made.
    private func find(_ text: String) -> XCUIElement {
        let found = row(containing: text)
        XCTAssertTrue(list.waitForExistence(timeout: 15), "the list didn't open")
        for _ in 0..<4 where !found.exists {
            list.swipeDown()
        }
        for _ in 0..<8 where !found.waitForExistence(timeout: 2) {
            list.swipeUp()
        }
        XCTAssertTrue(found.exists, "no row with \(text)")
        return found
    }

    private func open(_ text: String, expecting identifier: String) {
        find(text).tap()
        let element = app.descendants(matching: .any)[identifier]
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(identifier) didn't show for \(text)")
        if !element.isHittable { app.scrollViews["reader"].swipeDown() }
    }

    private func scrollToTop() {
        app.scrollViews["reader"].swipeDown()
        app.scrollViews["reader"].swipeDown()
    }

    func testInboxShowsOrderInviteCodeAndListBars() {
        XCTAssertTrue(row(containing: "sign-in code").waitForExistence(timeout: 15), "the Inbox didn't fill")
        snap("inbox")

        open("has shipped", expecting: "lensCard")
        scrollToTop()
        XCTAssertTrue(app.buttons["archiveAll"].exists)
        snap("order-inbox")
        back()

        open("Sprint planning", expecting: "inviteBar")
        snap("invite")
        back()

        open("sign-in code", expecting: "codeBar")
        app.buttons["copyCode"].tap()
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 2), "Copy didn't say Copied")
        snap("code")
        back()

        open("What to plant", expecting: "listBar")
        snap("list")
    }

    func testPullRequestsAndTasksFoldersShowLensRows() {
        XCTAssertTrue(list.waitForExistence(timeout: 15))
        back()
        let folder = app.buttons["folder-Pull Requests"]
        XCTAssertTrue(folder.waitForExistence(timeout: 10), "no Pull Requests folder")
        folder.tap()
        let first = list.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'row-lens/'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15), "no lens rows")
        snap("pull-requests")

        first.tap()
        XCTAssertTrue(app.descendants(matching: .any)["lensCard"].waitForExistence(timeout: 10), "no lens card")
        scrollToTop()
        snap("pull-request")
        back()
        back()

        app.buttons["folder-Tasks"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 15), "no task rows")
        snap("tasks")
    }

    func testSwipeArchivesEveryEmailOfALensItem() {
        XCTAssertTrue(list.waitForExistence(timeout: 15))
        back()
        app.buttons["folder-Pull Requests"].tap()
        let first = list.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'row-lens/'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15), "no lens rows")
        let id = first.identifier
        let start = first.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        let end = first.coordinate(withNormalizedOffset: CGVector(dx: -0.2, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.1)
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: list.descendants(matching: .any)[id])
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 5), .completed, "the swiped item stayed")
        XCTAssertTrue(app.buttons["toastUndo"].waitForExistence(timeout: 3))
        app.buttons["toastUndo"].tap()
        XCTAssertTrue(list.descendants(matching: .any)[id].waitForExistence(timeout: 5), "Undo didn't bring the item back")
    }
}
