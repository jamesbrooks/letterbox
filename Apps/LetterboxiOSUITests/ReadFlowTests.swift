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

    func testSettingsSavesThePushRelaySecret() {
        XCTAssertTrue(app.collectionViews["messageList"].waitForExistence(timeout: 10), "the Inbox didn't open")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["Settings"].tap()
        let field = app.secureTextFields["relaySecret"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no push relay secret field")
        XCTAssertTrue(app.staticTexts["Set [push] relay_url in config.toml to get badge pushes."].exists)
        field.tap()
        field.typeText("demo-secret")
        app.buttons["Save"].tap()
        XCTAssertEqual(field.placeholderValue, "Saved in the Keychain")
        XCTAssertFalse(app.otherElements["pushProblem"].exists)
        app.buttons["Remove"].tap()
        XCTAssertEqual(field.placeholderValue, "Push relay secret")
    }

    func testHTMLBodyRendersAgainWhenReopened() {
        let list = app.collectionViews["messageList"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "the Inbox didn't open")
        let row = list.staticTexts["Your electricity bill is ready"].firstMatch
        let body = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS 'usage is down'")).firstMatch

        for attempt in 1...2 {
            XCTAssertTrue(row.waitForExistence(timeout: 10), "no bill row on attempt \(attempt)")
            row.tap()
            XCTAssertTrue(body.waitForExistence(timeout: 15), "the HTML body didn't render on attempt \(attempt)")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }

    func testReopenedHTMLCardHasItsFinalHeightAtOnce() {
        let list = app.collectionViews["messageList"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "the Inbox didn't open")
        let row = list.staticTexts["Your electricity bill is ready"].firstMatch
        let body = app.webViews.firstMatch

        XCTAssertTrue(row.waitForExistence(timeout: 10), "no bill row")
        row.tap()
        XCTAssertTrue(body.staticTexts.matching(NSPredicate(format: "label CONTAINS 'usage is down'")).firstMatch.waitForExistence(timeout: 15), "the HTML body didn't render")
        Thread.sleep(forTimeInterval: 1.5)
        let height = body.frame.height
        app.navigationBars.buttons.element(boundBy: 0).tap()

        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(body.waitForExistence(timeout: 2), "no web view on reopen")
        XCTAssertEqual(body.frame.height, height, accuracy: 1, "the reopened card started at another height")
    }
}
