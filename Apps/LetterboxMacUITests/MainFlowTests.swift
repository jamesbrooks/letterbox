import XCTest

/// Runs the Debug app on demo mail with the starter config in a temporary folder.
@MainActor
final class MainFlowTests: XCTestCase {
    private var app: XCUIApplication!
    private var configFolder: URL!

    override func setUp() async throws {
        continueAfterFailure = false
        configFolder = FileManager.default.temporaryDirectory.appending(path: "letterbox-uitests-\(UUID().uuidString)")
        app = XCUIApplication()
        app.launchArguments = ["-sidebarCollapsed", "NO", "-searchAllMailboxes", "YES", "--demo"]
        app.launchEnvironment["LETTERBOX_CONFIG_FOLDER"] = configFolder.path
        app.launch()
    }

    override func tearDown() async throws {
        app.terminate()
        try? FileManager.default.removeItem(at: configFolder)
    }

    private var list: XCUIElement { app.tables["messageList"] }

    private func waitForRows(_ count: Int = 5) {
        let row = list.cells.element(boundBy: count)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the list didn't fill")
    }

    /// Row labels lose "Unread" once a conversation is opened.
    private func stable(_ label: String) -> String {
        label.hasPrefix("Unread, ") ? String(label.dropFirst("Unread, ".count)) : label
    }

    private func row(_ label: String) -> XCUIElement {
        list.cells.containing(NSPredicate(format: "label ENDSWITH %@", label)).firstMatch
    }

    private func search(_ text: String) {
        let field = app.textFields["searchField"]
        field.click()
        field.typeText(text)
    }

    private func openFirstResult(containing text: String) {
        let row = list.cells.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "no result for \(text)")
        row.click()
    }

    func testLaunchShowsInbox() {
        XCTAssertEqual(app.staticTexts["mailboxTitle"].value as? String ?? app.staticTexts["mailboxTitle"].label, "Inbox")
        waitForRows()
    }

    func testShiftDownTwiceThenArchiveSelectsTheNext() throws {
        waitForRows()
        let before = try topRows()
        XCTAssertGreaterThan(before.count, 4)
        row(before[0].label).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).click()
        list.typeKey(.downArrow, modifierFlags: .shift)
        list.typeKey(.downArrow, modifierFlags: .shift)
        XCTAssertEqual(try topRows().filter(\.selected).map(\.label), before.prefix(3).map(\.label))
        app.typeKey("a", modifierFlags: [.control, .command])
        var after = try topRows()
        let deadline = Date.now.addingTimeInterval(5)
        while after.first?.label != before[3].label, Date.now < deadline {
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
            after = try topRows()
        }
        XCTAssertEqual(after.first?.label, before[3].label, "the archived conversations are still listed")
        XCTAssertEqual(after.filter(\.selected).map(\.label), [before[3].label])
    }

    /// The first few message rows from one snapshot of the list; querying rows one at a time walks every row.
    private func topRows() throws -> [(label: String, selected: Bool)] {
        let snapshot = try list.snapshot()
        return snapshot.children.filter { $0.elementType == .tableRow }.prefix(10).compactMap { row in
            guard let cell = row.children.first(where: { $0.elementType == .cell }), cell.label.contains(", ") else { return nil }
            return (stable(cell.label), row.isSelected)
        }
    }

    func testOpeningALongThreadShowsEveryMessage() {
        waitForRows()
        search("Kitchen renovation")
        openFirstResult(containing: "Kitchen renovation")
        let reader = app.scrollViews["reader"]
        XCTAssertTrue(reader.waitForExistence(timeout: 5))
        XCTAssertEqual(reader.label, "50 Messages")
    }

    func testReplyComesFromTheAliasTheMailWasSentTo() {
        waitForRows()
        search("parcel")
        openFirstResult(containing: "Your parcel is on its way")
        app.typeKey("r", modifierFlags: .command)
        let from = app.windows.descendants(matching: .any)["composeFrom"]
        XCTAssertTrue(from.waitForExistence(timeout: 5))
        XCTAssertTrue((from.title + from.label + (from.value as? String ?? "")).contains("orders@example.com"))
        app.typeKey("w", modifierFlags: .command)
    }

    func testSearchFindsAMessage() {
        waitForRows()
        search("booking is confirmed")
        let row = list.cells.containing(NSPredicate(format: "label CONTAINS %@", "Your booking is confirmed")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(list.cells.containing(NSPredicate(format: "label CONTAINS %@", "Weekend plans")).firstMatch.exists)
    }

    func testImagesOfferMailsAttachmentItems() {
        waitForRows()
        search("Your receipt")
        openFirstResult(containing: "Your receipt")
        let image = app.webViews.images["Mailhost"].firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 5))
        image.rightClick()
        XCTAssertTrue(app.menuItems["Open Attachment"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.menuItems["Save to Downloads Folder"].exists)
        XCTAssertFalse(app.menuItems["Download Image"].exists)
        XCTAssertFalse(app.menuItems["Open Image in New Window"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }
}
