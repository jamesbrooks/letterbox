import XCTest

/// Runs the Debug app on demo mail with the starter config.
@MainActor
final class ReadFlowTests: XCTestCase {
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

    func testInboxOpensAConversationAndGoesBackToMailboxes() {
        let list = app.collectionViews["messageList"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "the Inbox didn't open")
        XCTAssertTrue(app.navigationBars["Inbox"].waitForExistence(timeout: 5))
        let firstRow = list.cells.element(boundBy: 1)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 10), "the list didn't fill")

        firstRow.tap()
        let reader = app.scrollViews["reader"]
        XCTAssertTrue(reader.waitForExistence(timeout: 5), "the conversation didn't open")
        XCTAssertTrue(reader.label.hasSuffix("Message") || reader.label.hasSuffix("Messages"), "unexpected reader label \(reader.label)")

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        let mailboxes = app.collectionViews["mailboxes"]
        XCTAssertTrue(mailboxes.waitForExistence(timeout: 5), "Back didn't reach Mailboxes")
        XCTAssertTrue(mailboxes.buttons["mailbox-inbox"].exists)
        XCTAssertTrue(mailboxes.buttons["mailbox-sent"].exists)
        XCTAssertTrue(app.staticTexts["Personal"].exists, "no Personal section")
    }
}
