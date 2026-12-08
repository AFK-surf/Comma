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
    private func selectText(_ app: XCUIApplication, longBubble: Bool = false) -> XCUIElement {
        XCTAssertTrue(app.routerComposer.waitForExistence(timeout: 10))

        let message = longBubble
            ? app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "第五部分：")).firstMatch
            : bubble(app, 28)
        XCTAssertTrue(message.waitUntilHittable())
        let messageFrame = message.frame
        if longBubble {
            // For a tall bubble, iOS places the context menu below the lifted preview; pressing and dragging into the
            // menu item activates "Select Text" reliably across iOS 27 context-menu window layouts.
            message.press(forDuration: 1.2)
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let sbButton = springboard.buttons["Select Text"].firstMatch
            let appButton = app.buttons["Select Text"].firstMatch
            if appButton.exists {
                appButton.tap()
            } else if sbButton.exists {
                sbButton.tap()
            } else {
                let selectPoint = app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: 120, dy: app.frame.height * 0.90))
                selectPoint.tap()
            }
        } else {
            message.press(forDuration: 1.2)
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            // The context menu's window is outside the fixture's accessibility tree on iOS 27;
            // "Select Text" is the last item directly above the lifted bubble.
            let selectPoint = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: messageFrame.minX + 100, dy: messageFrame.minY - 56))
            selectPoint.tap()
        }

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

        let preview = app.otherElements["shareImagePreviewCard"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 3), "The floating share card preview appears above the share sheet")
        XCTAssertGreaterThanOrEqual(preview.frame.width, 200, "The preview card renders at a readable width")
        shot("2-share-sheet")

        // Save Image asks for add-only Photos access through the system, then adds the picture.
        save.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "OK", "Allow Full Access"])).firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 5), "Save Image asks for access to add to Photos")
        shot("3-photos-access")
        allow.tap()
        XCTAssertTrue(save.waitUntilGone(timeout: 10), "The share sheet closes once the picture is saved")
        XCTAssertTrue(preview.waitUntilGone(timeout: 5), "The floating preview closes with the share sheet")
        shot("4-saved")
    }

    func testLongShareCardPreviewKeepsReadableWidthAndScrollsInPlace() throws {
        let app = XCUIApplication.fixture(light: true, arguments: ["--launch-in-chat", "--hide-metrics", "--long-share-message"])
        let selection = selectText(app, longBubble: true)
        let share = app.menuItems["Share as Image"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 3), "The edit menu offers the selection as an image")
        share.tap()

        func action(_ label: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        let copy = action("Copy")
        XCTAssertTrue(copy.waitForExistence(timeout: 10), "The share sheet opens for a long selection")
        XCTAssertTrue(selection.waitUntilGone(timeout: 3))
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))

        let scroll = app.scrollViews["shareImagePreviewScroll"].firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 3), "A very long share card renders in a scrollable preview container")
        XCTAssertGreaterThanOrEqual(scroll.frame.width, 210, "A long card keeps a readable width instead of shrinking to a strip")
        shot("long-1-top")
        let beforeScrollShot = scroll.screenshot().pngRepresentation

        // Drag upward inside the floating card to scroll down toward the bottom QR footer without closing the sheet.
        let center = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let upper = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.20))
        center.press(forDuration: 0.05, thenDragTo: upper)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(copy.exists, "Scrolling the long card keeps the share sheet open")
        let afterScrollShot = scroll.screenshot().pngRepresentation
        XCTAssertNotEqual(beforeScrollShot, afterScrollShot, "Dragging inside the long card visibly scrolls its content")
        shot("long-2-scrolled")

        // Tap the blurred backdrop outside the floating card to dismiss cleanly.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.25)).tap()
        XCTAssertTrue(copy.waitUntilGone(timeout: 5), "Tapping the backdrop dismisses the share sheet")
        XCTAssertTrue(scroll.waitUntilGone(timeout: 5), "The floating preview retracts and closes")
        shot("long-3-dismissed")
    }

    func testShareSheetCancelledSwipeDownKeepsPreviewAlive() throws {
        let app = XCUIApplication.fixture(light: true, arguments: ["--launch-in-chat", "--hide-metrics"])
        let selection = selectText(app)
        let share = app.menuItems["Share as Image"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 3))
        share.tap()

        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        XCTAssertTrue(selection.waitUntilGone(timeout: 3))
        RunLoop.current.run(until: Date().addingTimeInterval(0.7))

        let preview = app.otherElements["shareImagePreviewCard"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 3))

        // Drag the sheet header slowly downward (~24 pt, below dismiss threshold) and hold past the close animation
        // duration so UIKit cancels the interactive dismiss on release; the card and backdrop must stay intact.
        let sheetHeader = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.60))
        let pulledDown = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.63))
        sheetHeader.press(
            forDuration: 0.05,
            thenDragTo: pulledDown,
            withVelocity: XCUIGestureVelocity(20),
            thenHoldForDuration: 0.6
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(copy.exists, "A cancelled slight pull-down keeps the share sheet open")
        XCTAssertTrue(preview.exists, "Cancelling a sheet pull-down keeps the floating share card alive")
        shot("cancel-1-alive")

        // Expand the native `.pageSheet` to `.large` (via "View More" if shown, or dragging the sheet header upward);
        // because the card is mounted below the sheet's presentedView inside its containerView, the expanded sheet
        // naturally covers the card and keeps share actions usable above it.
        let viewMore = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "View More")).firstMatch
        if viewMore.waitForExistence(timeout: 1.5) {
            viewMore.tap()
        } else {
            let expandStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.52))
            let expandEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.14))
            expandStart.press(forDuration: 0.05, thenDragTo: expandEnd)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.7))
        XCTAssertTrue(copy.exists, "Expanding the share sheet to .large keeps its actions usable above the card")
        shot("cancel-2-large")

        let viewLess = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "View Less")).firstMatch
        if viewLess.exists {
            viewLess.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.7))
            XCTAssertTrue(preview.isHittable, "Returning to .medium reveals the floating card again")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.25)).tap()
        } else {
            let close = app.buttons["Close"].firstMatch
            if close.exists {
                close.tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)))
            }
        }
        XCTAssertTrue(copy.waitUntilGone(timeout: 5))
        XCTAssertTrue(preview.waitUntilGone(timeout: 5))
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
