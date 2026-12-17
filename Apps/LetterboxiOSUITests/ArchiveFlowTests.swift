import XCTest

/// The three archive flows and undo, on demo mail.
@MainActor
final class ArchiveFlowTests: XCTestCase {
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

    /// The list's rows in order, by their `row-` identifiers.
    private func rows() -> [XCUIElement] {
        XCTAssertTrue(list.waitForExistence(timeout: 10), "the Inbox didn't open")
        let query = list.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'row-'"))
        XCTAssertTrue(query.firstMatch.waitForExistence(timeout: 15), "the list didn't fill")
        return query.allElementsBoundByIndex
    }

    private func row(_ identifier: String) -> XCUIElement {
        list.descendants(matching: .any)[identifier]
    }

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
        return XCTWaiter().wait(for: [gone], timeout: timeout) == .completed
    }

    func testFullSwipeArchivesARowAndUndoBringsItBack() {
        let first = rows()[0]
        let id = first.identifier
        let start = first.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        let end = first.coordinate(withNormalizedOffset: CGVector(dx: -0.2, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.1)
        XCTAssertTrue(waitForGone(row(id)), "the swiped row stayed")
        XCTAssertTrue(app.otherElements["actionToast"].waitForExistence(timeout: 3) || app.buttons["toastUndo"].exists, "no toast")

        app.buttons["toastUndo"].tap()
        XCTAssertTrue(row(id).waitForExistence(timeout: 5), "Undo didn't bring the row back")
    }

    func testEditModeArchivesTheSelectedRows() {
        let current = rows()
        let ids = [current[0].identifier, current[1].identifier]
        app.buttons["editButton"].tap()
        row(ids[0]).tap()
        row(ids[1]).tap()
        XCTAssertTrue(app.navigationBars["2 Selected"].waitForExistence(timeout: 3))
        app.buttons["bulkArchive"].tap()
        XCTAssertTrue(waitForGone(row(ids[0])) && waitForGone(row(ids[1])), "the selected rows stayed")
        XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 3), "Edit mode didn't end")
    }

    func testEditModeDeleteAsksFirst() {
        let id = rows()[0].identifier
        app.buttons["editButton"].tap()
        row(id).tap()
        app.buttons["bulkDelete"].tap()
        let confirm = app.buttons["Delete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "no confirmation")
        XCTAssertTrue(row(id).exists, "the row went before confirming")
        confirm.tap()
        XCTAssertTrue(waitForGone(row(id)), "the deleted row stayed")
    }

    func testArchiveInAConversationOpensTheNextOne() {
        let current = rows()
        let firstID = current[0].identifier
        let nextID = current[1].identifier
        current[0].tap()
        let reader = app.scrollViews["reader"]
        XCTAssertTrue(reader.waitForExistence(timeout: 5), "the conversation didn't open")

        app.buttons["conversationArchive"].tap()
        let marker = app.descendants(matching: .any)["open-\(nextID.dropFirst(4))"]
        XCTAssertTrue(marker.waitForExistence(timeout: 5), "the next conversation didn't open")

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        XCTAssertFalse(row(firstID).exists, "the archived conversation is still in the list")
    }
}
