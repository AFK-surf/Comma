import XCTest

@MainActor final class HomeStatusSwitchTapUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launchHome() -> (app: XCUIApplication, rowCoord: XCUICoordinate, awayCoord: XCUICoordinate) {
        let app = XCUIApplication.fixture(arguments: ["--home-pager-probe", "--show-touches"])
        let review0 = app.element("task-review0")
        XCTAssertTrue(review0.waitUntilHittable(timeout: 10), "Home should load")
        let rowFrame = review0.frame
        let appFrame = app.frame
        let rowCoord = app.coordinate(withNormalizedOffset: CGVector(
            dx: (rowFrame.midX - appFrame.minX) / appFrame.width,
            dy: (rowFrame.midY - appFrame.minY) / appFrame.height
        ))
        // Away point near the bottom-right empty area above the status switcher so dragging there cancels the button press.
        let awayCoord = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.72))
        return (app, rowCoord, awayCoord)
    }

    private func probeSummary(_ app: XCUIApplication) -> String {
        app.staticTexts["homePagerProbe"].label
    }

    private func waitForProbe(_ app: XCUIApplication, timeout: TimeInterval = 4, matching predicate: String) -> String {
        let el = app.staticTexts["homePagerProbe"]
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: el)
        _ = XCTWaiter().wait(for: [exp], timeout: timeout)
        return el.label
    }

    /// Test 1: A complete tap on the target page while `moving == true` opens `done0` via the overlay and cancels
    /// the in-flight spring arrival callback.
    func testTapWhileMovingOpensTaskViaOverlayAndCancelsArrival() {
        let (app, rowCoord, _) = launchHome()

        PerfSignal.turnHomeToDone.post()
        Thread.sleep(forTimeInterval: 0.08)
        rowCoord.tap()

        XCTAssertTrue(app.element("chatComposer").waitForExistence(timeout: 3), "Task detail should open immediately")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Summarize this week’s support tickets"))
            .firstMatch.waitForExistence(timeout: 2), "Opened task should be done0")

        // Wait past the ~470ms spring logicallyComplete window to confirm commit() cancelled the in-flight arrival.
        Thread.sleep(forTimeInterval: 0.65)
        let summary = probeSummary(app)
        NSLog("HOME_PAGER_PROBE_TEST1 %@", summary)
        XCTAssertTrue(summary.contains("td(m=1,a=0)"), "Expected touchDown while moving=1, arrivals=0; got: \(summary)")
        XCTAssertTrue(summary.contains("tu(m=1,a=0)"), "Expected touchUp while moving=1, arrivals=0; got: \(summary)")
        XCTAssertTrue(summary.contains("opens=overlay:done0|"), "Expected exactly one overlay open of done0; got: \(summary)")
        XCTAssertTrue(summary.contains("arrivals=0|"), "Expected commit() to keep arrivals=0; got: \(summary)")
        XCTAssertTrue(summary.contains("moving=0|"), "Expected moving to settle to 0; got: \(summary)")
    }

    /// Test 2: Holding a finger down on the overlay row across `arrivals` (~470ms) and releasing still opens `done0`
    /// once via the overlay without dropping or double-opening.
    func testHoldAcrossArrivalAndReleaseOpensTaskOnceViaOverlay() {
        let (app, rowCoord, _) = launchHome()

        PerfSignal.turnHomeToDone.post()
        Thread.sleep(forTimeInterval: 0.08)
        rowCoord.press(forDuration: 0.9)

        XCTAssertTrue(app.element("chatComposer").waitForExistence(timeout: 3), "Releasing after crossing arrival must open task")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Summarize this week’s support tickets"))
            .firstMatch.waitForExistence(timeout: 2), "Opened task should be done0")

        let summary = waitForProbe(app, timeout: 3, matching: "label BEGINSWITH 'moving=0|'")
        NSLog("HOME_PAGER_PROBE_TEST2 %@", summary)
        XCTAssertTrue(summary.contains("td(m=1,a=0)"), "Expected touchDown before arrival; got: \(summary)")
        XCTAssertTrue(summary.contains("arr(m=1,h=1,a=1)"), "Expected arrival while held=1 & moving=1; got: \(summary)")
        XCTAssertTrue(summary.contains("tu(m=1,a=1)"), "Expected touchUp after arrival while moving=1; got: \(summary)")
        XCTAssertTrue(summary.contains("opens=overlay:done0|"), "Expected exactly one overlay open of done0; got: \(summary)")
        XCTAssertTrue(summary.contains("moving=0|"), "Expected moving to clear after release; got: \(summary)")
    }

    /// Test 3: Holding across `arrivals` and dragging away cancels the tap without opening a task and still dismisses
    /// the overlay (`moving == false`).
    func testHoldAcrossArrivalAndDragAwayCancelsWithoutStickingOverlay() {
        let (app, rowCoord, awayCoord) = launchHome()

        PerfSignal.turnHomeToDone.post()
        Thread.sleep(forTimeInterval: 0.08)
        rowCoord.press(forDuration: 0.9, thenDragTo: awayCoord)

        let summary = waitForProbe(app, timeout: 3, matching: "label BEGINSWITH 'moving=0|'")
        NSLog("HOME_PAGER_PROBE_TEST3 %@", summary)
        XCTAssertFalse(app.element("chatComposer").exists, "Dragging away must not open the task")
        XCTAssertTrue(summary.contains("arr(m=1,h=1,a=1)"), "Expected arrival while held=1; got: \(summary)")
        XCTAssertTrue(summary.contains("opens=none|"), "Expected no task opens; got: \(summary)")
        XCTAssertTrue(summary.contains("moving=0|"), "Expected overlay to dismiss after drag-away release; got: \(summary)")
    }

    /// Test 4: Tapping the real `Done` switcher button followed immediately by a coordinate tap on the first row
    /// opens `done0` on the first tap with exactly one open event.
    func testRealSwitcherTapFollowedByFirstRowTapOpensDone0Once() {
        let (app, rowCoord, _) = launchHome()
        let doneTab = app.buttons["Done"]
        XCTAssertTrue(doneTab.waitUntilHittable(timeout: 5), "Done switcher button should appear")
        let doneFrame = doneTab.frame
        let appFrame = app.frame
        let doneCoord = app.coordinate(withNormalizedOffset: CGVector(
            dx: (doneFrame.midX - appFrame.minX) / appFrame.width,
            dy: (doneFrame.midY - appFrame.minY) / appFrame.height
        ))

        doneCoord.tap()
        rowCoord.tap()

        XCTAssertTrue(app.element("chatComposer").waitForExistence(timeout: 3), "First tap after switching to Done must open task")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Summarize this week’s support tickets"))
            .firstMatch.waitForExistence(timeout: 2), "Opened task should be done0")

        let summary = waitForProbe(app, timeout: 3, matching: "label BEGINSWITH 'moving=0|'")
        NSLog("HOME_PAGER_PROBE_TEST4 %@", summary)
        let opensMatch = summary.contains("opens=overlay:done0|") || summary.contains("opens=list:done0|")
        XCTAssertTrue(opensMatch, "Expected exactly one open of done0; got: \(summary)")
    }
}
