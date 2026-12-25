import AppKit
import CUShared
import os
import SwiftUI
import XCTest
@testable import CommaComputerUseDaemon

/// The windows of each page as measured on macOS 27.3 (26C62).
final class PermissionGuideProgressTests: XCTestCase {
    private typealias Step = PermissionGuideProgress.Step

    private static func settings(_ width: CGFloat, _ height: CGFloat, layer: Int = 0) -> GuideWindow {
        GuideWindow(owner: "com.apple.systempreferences", layer: layer, size: CGSize(width: width, height: height))
    }

    private let list = settings(740, 625)
    private let menu = GuideWindow(
        owner: "com.apple.settings.PrivacySecurity.extension", layer: 101, size: CGSize(width: 292, height: 267)
    )
    private let picker = settings(880, 448, layer: 8)
    private let choice = settings(540, 302)
    private let warnings = settings(540, 651)
    private let password = settings(260, 370)
    private let chosenApps = settings(460, 327)
    private let quit = settings(260, 190)
    private let hint = settings(240, 74, layer: 102)
    private let message = GuideWindow(
        owner: "com.apple.accessibility.universalAccessAuthWarn", size: CGSize(width: 461, height: 181)
    )

    /// A guide that looks at the windows 30 times a second, on its own clock.
    private struct Walk {
        var progress: PermissionGuideProgress
        var now = 0.0

        init(_ pane: PermissionPane, chosenAppsOnly: Bool = false) {
            progress = PermissionGuideProgress(pane: pane, chosenAppsOnly: chosenAppsOnly)
        }

        @discardableResult
        mutating func see(_ windows: [GuideWindow], for seconds: Double = 1) -> Step {
            for _ in 0 ..< Int(seconds * 30) {
                now += 1.0 / 30
                progress.follow(windows, at: now)
            }
            return progress.current
        }

        mutating func check(_ granted: Bool) { progress.checked(granted: granted, start: now) }
    }

    func testAccessibilityStepsFollowTheDialogs() {
        var walk = Walk(.accessibility)
        XCTAssertEqual(walk.see([list]), .add)
        XCTAssertEqual(walk.see([menu, list]), .add)
        XCTAssertEqual(walk.see([picker, list]), .add)
        walk.see([list], for: 0.3)
        XCTAssertEqual(walk.see([choice, list]), .override)
        XCTAssertEqual(walk.see([list], for: 0.3), .override, "between two dialogs")
        XCTAssertEqual(walk.see([warnings, list]), .allow)
        XCTAssertEqual(walk.see([password, warnings, list]), .allow)
        XCTAssertEqual(walk.see([list], for: 3), .allow, "no check since the password")
        XCTAssertFalse(walk.progress.isDone)
        walk.check(true)
        walk.see([list], for: 0.1)
        XCTAssertTrue(walk.progress.isDone)
        XCTAssertTrue(walk.progress.isFinishing(at: walk.now))
        walk.see([list])
        XCTAssertFalse(walk.progress.isFinishing(at: walk.now))
    }

    /// A low screen makes the warnings lower: 502 at 1024 x 768, 475 at 1024 x 640, 390 with the largest Dock.
    func testLowWarningsAreStillTheWarnings() {
        for height: CGFloat in [502, 475, 390] {
            var walk = Walk(.accessibility)
            for _ in 0 ..< 2 {
                walk.see([list])
                XCTAssertEqual(walk.see([choice, list]), .override)
                XCTAssertEqual(walk.see([Self.settings(540, 305), list], for: 0.1), .override, "it starts to grow")
                XCTAssertEqual(walk.see([Self.settings(540, height), list]), .allow, "\(height)")
                XCTAssertEqual(walk.see([password, Self.settings(540, height), list]), .allow, "\(height)")
                XCTAssertEqual(walk.see([Self.settings(540, height), list]), .allow, "\(height)")
                walk.see([list])
                walk.check(false)
            }
        }
    }

    /// Another language can need more lines for the choice.
    func testHigherChoiceIsStillTheChoice() {
        var walk = Walk(.accessibility)
        walk.see([list])
        XCTAssertEqual(walk.see([Self.settings(540, 400), list]), .override)
        XCTAssertEqual(walk.see([warnings, list]), .allow)
    }

    func testGuideCanStartAtTheWarnings() {
        var walk = Walk(.accessibility)
        XCTAssertEqual(walk.see([Self.settings(540, 475), list]), .allow)
    }

    func testCancelGoesBackToTheList() {
        for open in [[choice, list], [warnings, list], [password, warnings, list]] {
            var walk = Walk(.accessibility)
            walk.see([list])
            XCTAssertNotEqual(walk.see(open), .add)
            walk.see([list])
            walk.check(false)
            XCTAssertEqual(walk.see([list], for: 0.1), .add)
        }
    }

    func testScreenRecordingStepsFollowTheMessageAndTheQuestionToQuit() {
        var walk = Walk(.screenRecording)
        XCTAssertEqual(walk.see([message, list]), .answer)
        XCTAssertEqual(walk.see([list, message], for: 0.1), .turnOn, "the message stays behind System Settings")
        XCTAssertEqual(walk.see([password, list, message]), .turnOn)
        XCTAssertEqual(walk.see([quit, list, message]), .later)
        walk.check(true)
        XCTAssertFalse(walk.progress.isDone, "still asked to quit")
        XCTAssertTrue(walk.progress.isFinishing(at: walk.now))
        walk.see([list, message])
        XCTAssertTrue(walk.progress.isDone)
        walk.check(false)
        XCTAssertFalse(walk.progress.isDone, "turned off again")
        XCTAssertFalse(walk.progress.isFinishing(at: walk.now))
    }

    func testScreenRecordingGoesOnWhenNoMessageComes() {
        var walk = Walk(.screenRecording)
        XCTAssertEqual(walk.see([list], for: 5), .answer)
        walk.progress.requested(at: walk.now)
        XCTAssertEqual(walk.see([list], for: 1.5), .answer)
        XCTAssertEqual(walk.see([list]), .turnOn)
    }

    /// The dialogs of a grant can belong to another app.
    func testOnlyACheckShowsTheStepsAsDone() {
        var walk = Walk(.accessibility)
        for open in [[list], [menu, list], [choice, list], [warnings, list], [password, warnings, list], [list]] {
            walk.see(open)
            XCTAssertFalse(walk.progress.isDone)
        }
        walk.check(false)
        XCTAssertEqual(walk.see([list]), .add)
        XCTAssertFalse(walk.progress.isDone)
    }

    func testPickedStepStaysUntilAnotherDialogOpens() {
        var walk = Walk(.accessibility)
        walk.see([list])
        walk.progress.pick(.allow)
        XCTAssertEqual(walk.see([list], for: 5), .allow)
        XCTAssertFalse(walk.progress.isPassed(.add), "skipped, not done")
        XCTAssertEqual(walk.see([choice, list]), .override)
        XCTAssertTrue(walk.progress.isPassed(.add))
        walk.progress.pick(.add)
        XCTAssertEqual(walk.see([choice, list], for: 5), .add)
        XCTAssertEqual(walk.see([warnings, list]), .allow)
        walk.progress.pick(.remove)
        XCTAssertEqual(walk.progress.current, .allow, "not one of the steps")
    }

    /// The blue button. First the way out of its list of apps, then the removal, never both.
    func testChooseAppsAsksToCloseItsListAndThenToRemoveTheApp() {
        let three: [Step] = [.add, .override, .allow]
        var walk = Walk(.accessibility)
        walk.see([list])
        walk.see([choice, list])
        XCTAssertFalse(walk.progress.isAstray)
        XCTAssertEqual(walk.see([chosenApps, list]), .override)
        XCTAssertTrue(walk.progress.isAstray)
        // An app is added, and a new process says so while the list is still open.
        walk.see([password, chosenApps, list])
        walk.progress.chosenAppsOnly = true
        for open in [[password, chosenApps, list], [picker, chosenApps, list], [hint, chosenApps, list], [chosenApps, list]] {
            XCTAssertEqual(walk.see(open), .override)
            XCTAssertTrue(walk.progress.isAstray)
            XCTAssertEqual(walk.progress.steps, three)
        }
        XCTAssertEqual(walk.see([list]), .remove)
        XCTAssertFalse(walk.progress.isAstray)
        XCTAssertEqual(walk.progress.steps, [.remove] + three)
        XCTAssertEqual(walk.see([menu, list]), .remove, "macOS does not offer full access again")
        XCTAssertEqual(walk.see([password, list]), .remove)
        walk.progress.chosenAppsOnly = false
        XCTAssertEqual(walk.see([list]), .add)
        XCTAssertEqual(walk.progress.steps, three)
        XCTAssertEqual(walk.see([choice, list]), .override)
        XCTAssertFalse(walk.progress.isAstray)
    }

    func testChooseAppsWithoutAnyAppGoesBackToTheList() {
        var walk = Walk(.accessibility)
        for open in [[choice, list], [chosenApps, list]] { walk.see(open) }
        walk.see([list], for: 0.2)
        XCTAssertEqual(walk.see([Self.settings(260, 354), list]), .override, "macOS asks to remove the app")
        XCTAssertTrue(walk.progress.isAstray)
        XCTAssertEqual(walk.see([list]), .add)
        XCTAssertFalse(walk.progress.isAstray)
    }

    func testAnAppWithChosenAppsStartsWithTheRemoval() {
        var walk = Walk(.accessibility, chosenAppsOnly: true)
        XCTAssertEqual(walk.see([list]), .remove)
        XCTAssertEqual(walk.see([chosenApps, list]), .remove, "its list of apps, opened from the page")
        XCTAssertFalse(walk.progress.isAstray)
    }

    func testUnknownWindowsChangeNothing() {
        var walk = Walk(.accessibility)
        walk.see([list])
        let unknown = [[password, list], [Self.settings(620, 500), list], [Self.settings(300, 150), list], [], [message, list]]
        for open in unknown + [[chosenApps, list]] {
            XCTAssertEqual(walk.see(open), .add)
            XCTAssertFalse(walk.progress.isAstray)
        }
        walk.see([choice, list])
        for open in [[password, list], [hint, choice, list], []] { XCTAssertEqual(walk.see(open), .override) }
    }

    func testOwnerThatIsNotKnownYetIsAskedAgain() {
        var asked = 0
        var answer: String?
        var owners = WindowOwners { _ in
            asked += 1
            return answer
        }
        XCTAssertNil(owners.owner(of: 7))
        answer = "com.apple.systempreferences"
        XCTAssertEqual(owners.owner(of: 7), answer)
        XCTAssertEqual(owners.owner(of: 7), answer)
        XCTAssertEqual(asked, 2)
    }

    // MARK: - The panel

    @MainActor
    private func guide(_ locale: String, _ pane: PermissionPane, now: @escaping () -> TimeInterval = { 0 }) -> PermissionGuideController {
        let controller = PermissionGuideController(
            targetAppURL: URL(fileURLWithPath: "/Users/example/Applications/Comma Computer Use.app"),
            localeIdentifier: locale,
            variant: .steps,
            now: now
        )
        controller.openSettings = { _ in }
        controller.requestScreenRecording = {}
        // Ends only when the guide closes.
        controller.waitForSettings = { for await _ in AsyncStream<Void>(Void.self, { _ in }) {} }
        controller.authorize(pane: pane)
        return controller
    }

    @MainActor
    private func height(_ controller: PermissionGuideController, _ width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: PermissionGuidePanelView(controller: controller).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// Only the removal step changes the height of the panel.
    @MainActor
    func testStepsDoNotChangeThePanelHeight() {
        for locale in ["en", "zh-Hans", "zh-Hant-TW"] {
            for width in [250.0, 336] {
                var time = 0.0
                let controller = guide(locale, .accessibility, now: { time })
                defer { controller.closePanel() }
                func see(_ windows: [GuideWindow]) -> CGFloat {
                    for _ in 0 ..< 60 {
                        time += 1.0 / 30
                        controller.follow(windows)
                    }
                    return height(controller, width)
                }
                let first = see([list])
                for open in [[choice, list], [chosenApps, list], [choice, list], [warnings, list], [list]] {
                    XCTAssertEqual(see(open), first, accuracy: 0.5, "\(locale) \(width)")
                }
                controller.checked(.accessibility, granted: true, start: time)
                XCTAssertEqual(see([list]), first, accuracy: 0.5, "\(locale) \(width)")
                XCTAssertTrue(controller.progress.isDone)
            }
        }
    }

    /// Beside System Settings, each step is one line.
    @MainActor
    func testEachStepIsOneLine() {
        for locale in ["en", "zh-Hans", "zh-Hant-TW", "zh-Hant-HK"] {
            for pane in PermissionPane.allCases {
                let controller = guide(locale, pane)
                defer { controller.closePanel() }
                controller.chosenAppsOnly = true
                XCTAssertEqual(height(controller, 336), height(controller, 900), accuracy: 0.5, "\(locale) \(pane)")
            }
        }
    }

    /// A step that shows all steps as done comes before the next page. Without it the guide would jump.
    @MainActor
    func testNextPageWaitsUntilTheStepsShowAsDone() {
        var time = 0.0
        let controller = guide("en", .accessibility, now: { time })
        defer { controller.closePanel() }
        func see(_ windows: [GuideWindow], for seconds: Double) {
            for _ in 0 ..< Int(seconds * 30) {
                time += 1.0 / 30
                controller.follow(windows)
            }
        }
        see([warnings, list], for: 1)
        XCTAssertTrue(controller.canChangePage)
        controller.checked(.accessibility, granted: true, start: time)
        see([list], for: 0.2)
        XCTAssertFalse(controller.canChangePage)
        controller.checked(.screenRecording, granted: false, start: time)
        see([list], for: 1)
        XCTAssertTrue(controller.progress.isDone, "a check of the other pane does not count")
        see([list], for: 1)
        XCTAssertTrue(controller.canChangePage)
    }

    /// A guide and the model of its window, joined as the window joins them.
    @MainActor
    private func window(
        _ guide: PermissionGuideController, granted: @escaping @Sendable () -> Bool, onClose: @escaping () -> Void
    ) -> PermissionAuthViewModel {
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility },
            freshProbe: {
                FreshPermissions(grants: [.accessibility: true, .screenRecording: granted()], chosenAppsOnly: false)
            },
            showSuccess: {}
        )
        model.onAuthorize = { [weak guide] in guide?.authorize(pane: $0) }
        model.onChecked = { [weak guide] in guide?.checked($0, granted: $1, start: $2) }
        model.canAdvance = { [weak guide] in guide?.canChangePage ?? true }
        model.onAllGranted = onClose
        guide.onPanelClosed = { [weak model] in model?.guideDidClose() }
        model.beginAuthorization(.screenRecording)
        return model
    }

    @MainActor
    private func refresh(_ model: PermissionAuthViewModel) async {
        model.refresh()
        while let check = model.freshCheck { _ = await check.value }
        await model.autoCloseTask?.value
    }

    /// The user closes the guide after the grant is known, but before the steps showed as done.
    @MainActor
    func testWindowClosesWhenTheGuideIsClosedBeforeItsStepsShowAsDone() async {
        var closes = 0
        let controller = guide("en", .screenRecording)
        let model = window(controller, granted: { true }, onClose: { closes += 1 })
        defer { model.stopPolling() }
        controller.follow([quit, list])
        await refresh(model)
        XCTAssertTrue(model.allGranted)
        XCTAssertEqual(closes, 0, "the open guide still shows its steps")
        controller.closePanel()
        await refresh(model)
        XCTAssertEqual(closes, 1)
    }

    /// The user turns the switch on and closes the guide at once. The last check then finds the grant.
    @MainActor
    func testWindowClosesWhenTheGrantIsFoundAfterTheGuideIsClosed() async {
        let granted = OSAllocatedUnfairLock(initialState: false)
        var closes = 0
        let controller = guide("en", .screenRecording)
        let model = window(controller, granted: { granted.withLock { $0 } }, onClose: { closes += 1 })
        defer { model.stopPolling() }
        controller.follow([list])
        await refresh(model)
        XCTAssertFalse(model.allGranted)
        granted.withLock { $0 = true }
        controller.closePanel()
        await refresh(model)
        XCTAssertTrue(model.allGranted)
        XCTAssertEqual(closes, 1)
    }

    /// The guide opens again: its steps show as done before the next page, as the first time.
    @MainActor
    func testGuideOpenedAgainStillWaitsUntilItsStepsShowAsDone() {
        let controller = guide("en", .accessibility)
        defer { controller.closePanel() }
        controller.checked(.accessibility, granted: true, start: 0)
        XCTAssertFalse(controller.canChangePage)
        controller.closePanel()
        XCTAssertTrue(controller.canChangePage)
        controller.authorize(pane: .accessibility)
        XCTAssertTrue(controller.canChangePage)
        controller.checked(.accessibility, granted: true, start: 0)
        XCTAssertFalse(controller.canChangePage)
    }

    /// Where to paste the copied path would contradict a later step.
    @MainActor
    func testCopiedPathHintEndsWithItsStep() {
        var time = 0.0
        let controller = guide("en", .accessibility, now: { time })
        controller.copyPathToPasteboard = { _ in }
        defer { controller.closePanel() }
        func see(_ windows: [GuideWindow]) {
            for _ in 0 ..< 30 {
                time += 1.0 / 30
                controller.follow(windows)
            }
        }
        controller.chosenAppsOnly = true
        see([list])
        XCTAssertEqual(controller.progress.current, .remove)
        controller.revealAndCopyTargetApp()
        controller.chosenAppsOnly = false
        see([picker, list])
        XCTAssertEqual(controller.progress.current, .add)
        XCTAssertEqual(controller.actionFeedback, .copiedAndRevealed)
        see([choice, list])
        XCTAssertEqual(controller.progress.current, .override)
        XCTAssertNil(controller.actionFeedback)
    }

    /// Every check reaches the guide before the model can go to the next pane, also one that changes nothing.
    @MainActor
    func testChecksReachTheGuide() async {
        var trusted = false
        var time = 100.0
        var told: [(pane: PermissionPane, granted: Bool, start: TimeInterval)] = []
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility && trusted },
            freshProbe: { FreshPermissions(grants: [.accessibility: true, .screenRecording: false], chosenAppsOnly: false) },
            showSuccess: {},
            now: { time }
        )
        model.onChecked = { told.append(($0, $1, $2)) }
        model.beginAuthorization(.accessibility)
        model.refresh()
        XCTAssertEqual(told.map(\.pane), [.accessibility])
        XCTAssertEqual(told.map(\.granted), [false])
        XCTAssertLessThan(told.first?.start ?? time, time, "this process can be late")

        trusted = true
        told = []
        var toldBeforeNextPane = false
        model.canAdvance = {
            toldBeforeNextPane = told.contains { $0.pane == .accessibility && $0.granted && $0.start == 100 }
            return false
        }
        model.refresh()
        time = 105
        _ = await model.freshCheck?.value
        XCTAssertTrue(toldBeforeNextPane)
        model.stopPolling()
    }
}
