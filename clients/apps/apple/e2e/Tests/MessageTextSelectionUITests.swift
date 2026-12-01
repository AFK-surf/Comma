import XCTest

/// Selecting text from a message's long-press menu opens the system edit menu bar automatically,
/// without requiring an extra tap on the selected text. The bar's Share as Image opens the system share sheet with
/// the selection's share card, which Copy and Save Image take as a picture.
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

    /// Selects message 28's text through its long-press menu.
    private func selectText(_ app: XCUIApplication) -> XCUIElement {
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
        return selection
    }

    /// Writes the screen to `$SHARE_SHOTS`, for looking at it; nothing when unset.
    private func shot(_ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["SHARE_SHOTS"], !directory.isEmpty else { return }
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    func testShareAsImageOpensTheShareSheetWithCopyAndSaveImage() throws {
        let app = XCUIApplication.fixture(light: true, arguments: ["--launch-in-chat", "--hide-metrics"])
        let selection = selectText(app)
        let share = app.menuItems["Share as Image"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 3), "The edit menu offers the selection as an image")
        shot("1-edit-menu")
        share.tap()

        // The system share sheet opens at once, with the picture's own actions.
        func action(_ label: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        let copy = action("Copy")
        let save = action("Save Image")
        XCTAssertTrue(copy.waitForExistence(timeout: 10), "The share sheet offers Copy")
        XCTAssertTrue(save.exists, "The share sheet offers Save Image")
        XCTAssertTrue(selection.waitUntilGone(timeout: 3), "The selection ends as the share sheet opens")
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        shot("2-share-sheet")

        // Save Image asks for add-only Photos access through the system, then adds the picture.
        save.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "OK", "Allow Full Access"])).firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 5), "Save Image asks for access to add to Photos")
        shot("3-photos-access")
        allow.tap()
        XCTAssertTrue(save.waitUntilGone(timeout: 10), "The share sheet closes once the picture is saved")
        shot("4-saved")
    }

    func testSelectTextShowsSystemEditMenuAutomatically() throws {
        let app = XCUIApplication.fixture(light: true, arguments: ["--launch-in-chat", "--hide-metrics"])
        let selection = selectText(app)

        let copyItem = app.menuItems["Copy"].firstMatch
        XCTAssertTrue(copyItem.waitForExistence(timeout: 2.0),
                      "System edit menu (Copy) should appear automatically after tapping Select Text.")
        saveShot("After tapping Select Text", envKey: "SELECT_TEXT_SHOT")

        copyItem.tap()
        app.at(0.5, 0.25).tap()
        XCTAssertTrue(selection.waitUntilGone(timeout: 3), "Tapping outside ends text selection")
    }
}
