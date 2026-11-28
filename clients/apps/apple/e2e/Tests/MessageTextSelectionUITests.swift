import XCTest

/// Selecting text from a message's long-press menu opens the system edit menu bar automatically,
/// without requiring an extra tap on the selected text.
@MainActor final class MessageTextSelectionUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func bubble(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message \(index).")).firstMatch
    }

    private func saveShot(_ name: String, envKey: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let path = ProcessInfo.processInfo.environment[envKey], !path.isEmpty {
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: path))
        }
    }

    func testSelectTextShowsSystemEditMenuAutomatically() throws {
        let app = XCUIApplication.fixture(light: true, arguments: ["--launch-in-chat", "--hide-metrics"])
        XCTAssertTrue(app.routerComposer.waitForExistence(timeout: 10))

        let message = bubble(app, 28)
        XCTAssertTrue(message.waitUntilHittable())
        let messageFrame = message.frame
        message.press(forDuration: 1.2)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        // The context menu's window is outside the fixture's accessibility tree on iOS 27;
        // "Select Text" is the last item directly above the lifted bubble.
        let selectPoint = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: messageFrame.minX + 100, dy: messageFrame.minY - 56))
        selectPoint.tap()

        let selection = app.textViews["messageTextSelection"].firstMatch
        XCTAssertTrue(selection.waitForExistence(timeout: 5), "The bubble turns into selectable text")

        let copyItem = app.menuItems["Copy"].firstMatch
        XCTAssertTrue(copyItem.waitForExistence(timeout: 2.0),
                      "System edit menu (Copy) should appear automatically after tapping Select Text.")
        saveShot("After tapping Select Text", envKey: "SELECT_TEXT_SHOT")

        copyItem.tap()
        app.at(0.5, 0.25).tap()
        XCTAssertTrue(selection.waitUntilGone(timeout: 3), "Tapping outside ends text selection")
    }
}
