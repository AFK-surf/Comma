import SwiftUI
import UIKit
import XCTest
import CommaCore
@testable import Comma

/// Regression tests for TaskDock browser dismissal (#01), fast header swipe (#05), and asymmetric side safe areas (#12).
@MainActor
final class TaskDockInteractionTests: XCTestCase {
    func testBottomBrowserDismissalDoesNotRelayoutSynchronously() async throws {
        let harness = try StoreHarness()
        PhoneMigrationFixtures.configure(harness.core)
        await harness.start()
        harness.store.tasks = [.listed("browser-dismiss-task", title: "Browser dismiss")]
        let pane = ConversationPane(kind: .task("browser-dismiss-task"), workspace: try XCTUnwrap(harness.store.workspace),
                                    conversationID: "browser-dismiss-task", store: harness.store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0, placement: .bottom, onExpand: {})
        window.rootViewController = container
        container.addChild(dock)
        container.view.addSubview(dock.view)
        dock.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer {
            container.dismiss(animated: false)
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        try await Task.sleep(for: .milliseconds(300))
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)

        dock.openBrowser()
        let presented = ContinuousClock.now + .seconds(3)
        while container.presentedViewController == nil, ContinuousClock.now < presented {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(container.presentedViewController, "Portrait presents the remote browser as a sheet")

        let spy = LayoutSpyView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        dock.view.addSubview(spy)
        dock.view.layoutIfNeeded()
        spy.layoutCount = 0
        spy.setNeedsLayout()

        // Interactive sheet dismissal sets state.browser = nil inside SwiftUI's SheetBridge write lock.
        // Calling layoutIfNeeded() synchronously here causes a Swift exclusivity SIGABRT.
        dock.state.browser = nil
        XCTAssertEqual(spy.layoutCount, 0,
                       "Dismissing the bottom browser sheet must not trigger synchronous layoutIfNeeded()")

        let dismissed = ContinuousClock.now + .seconds(3)
        while container.presentedViewController != nil, ContinuousClock.now < dismissed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(container.presentedViewController)
    }

    func testLeadingBrowserToggleResizesAsynchronouslyWithoutSyncLayout() async throws {
        let harness = try StoreHarness()
        PhoneMigrationFixtures.configure(harness.core)
        await harness.start()
        harness.store.tasks = [.listed("leading-browser-task", title: "Leading browser")]
        let pane = ConversationPane(kind: .task("leading-browser-task"), workspace: try XCTUnwrap(harness.store.workspace),
                                    conversationID: "leading-browser-task", store: harness.store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0,
                                          placement: .leading(width: 480), onExpand: {})
        window.rootViewController = container
        container.addChild(dock)
        container.view.addSubview(dock.view)
        dock.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer {
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 1024, height: 700)
        try await Task.sleep(for: .milliseconds(300))
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)

        dock.openBrowser()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(dock.panel.bounds.width, 1024, accuracy: 1)

        let spy = LayoutSpyView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        dock.view.addSubview(spy)
        dock.view.layoutIfNeeded()
        spy.layoutCount = 0
        spy.setNeedsLayout()

        dock.state.browser = nil
        XCTAssertEqual(spy.layoutCount, 0,
                       "Closing the inline browser must not call layoutIfNeeded() synchronously inside the state setter")

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(dock.panel.bounds.width, 480, accuracy: 1,
                       "Inline browser resize must still complete asynchronously on the main queue")
    }

    func testBrowserChangeFollowedByImmediateDismissCompletesDismissal() async throws {
        let harness = try StoreHarness()
        PhoneMigrationFixtures.configure(harness.core)
        await harness.start()
        await harness.store.openTask(id: "dismiss-race-task")
        let pane = try XCTUnwrap(harness.store.task)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0,
                                          placement: .leading(width: 480), onExpand: {})
        var didStartDismissing = false
        dock.onDismissing = { didStartDismissing = true }
        window.rootViewController = container
        container.addChild(dock)
        container.view.addSubview(dock.view)
        dock.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer {
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 1024, height: 700)
        try await Task.sleep(for: .milliseconds(300))
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)

        // Same main-queue turn: open browser (enqueues async performBrowserResize) then immediately dismiss.
        dock.openBrowser()
        dock.dismiss()
        XCTAssertTrue(didStartDismissing)
        XCTAssertTrue(dock.dismissing)

        let deadline = ContinuousClock.now + .seconds(2)
        while harness.store.task != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(harness.store.task,
                     "Queued browser resize must not interrupt an in-flight dismiss() animation")
        if UIAccessibility.isReduceMotionEnabled {
            XCTAssertEqual(dock.panel.alpha, 0, accuracy: 0.01)
        } else {
            XCTAssertLessThan(dock.panel.frame.maxX, 0)
        }
    }

    func testDismissThenSwitchPaneInLeadingModeShrinksPanelBackToColumnWidth() async throws {
        let harness = try StoreHarness()
        PhoneMigrationFixtures.configure(harness.core)
        await harness.start()
        await harness.store.openTask(id: "dismiss-switch-a")
        let pane = try XCTUnwrap(harness.store.task)
        let next = ConversationPane(kind: .task("dismiss-switch-b"), workspace: pane.workspace,
                                    conversationID: "dismiss-switch-b", store: harness.store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0,
                                          placement: .leading(width: 480), onExpand: {})
        window.rootViewController = container
        container.addChild(dock)
        container.view.addSubview(dock.view)
        dock.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer {
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 1024, height: 700)
        try await Task.sleep(for: .milliseconds(300))
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)

        dock.openBrowser()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(dock.panel.bounds.width, 1024, accuracy: 1)

        // Start dismissing, then immediately reuse the dock for a new Task.
        dock.dismiss()
        dock.update(pane: next, revealRequest: 1, placement: .leading(width: 480))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(dock.state.browser)
        XCTAssertFalse(dock.dismissing)
        XCTAssertEqual(dock.panel.bounds.width, 480, accuracy: 1,
                       "Switching to another Task during dismissal must still shrink the panel back to column width")
        XCTAssertNil(dock.view.hitTest(CGPoint(x: 900, y: 350), with: nil),
                     "Adjacent app area must receive touches again after panel shrinks")
    }

    func testClearingBrowserDuringDismissalThenCancellingDismissShrinksPanel() async throws {
        let harness = try StoreHarness()
        PhoneMigrationFixtures.configure(harness.core)
        await harness.start()
        await harness.store.openTask(id: "dismiss-cancel-task")
        let pane = try XCTUnwrap(harness.store.task)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0,
                                          placement: .leading(width: 480), onExpand: {})
        window.rootViewController = container
        container.addChild(dock)
        container.view.addSubview(dock.view)
        dock.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer {
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 1024, height: 700)
        try await Task.sleep(for: .milliseconds(300))
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)

        dock.openBrowser()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(dock.panel.bounds.width, 1024, accuracy: 1)

        // Clear browser while dismissing (deferred), then reveal the same Task to cancel dismissal.
        dock.dismiss()
        dock.state.browser = nil
        dock.update(pane: pane, revealRequest: 1, placement: .leading(width: 480))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(dock.dismissing)
        XCTAssertEqual(dock.panel.bounds.width, 480, accuracy: 1,
                       "Cancelling dismissal must replay any deferred browser resize")
        XCTAssertNil(dock.view.hitTest(CGPoint(x: 900, y: 350), with: nil),
                     "Adjacent app area must receive touches again after deferred shrink completes")
    }

    func testFastDownwardSwipeFromSubtitleBeginsPanGesture() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let pane = ConversationPane(kind: .task("swipe-task"), workspace: try XCTUnwrap(harness.store.workspace),
                                    conversationID: "swipe-task", store: harness.store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0, placement: .bottom, onExpand: {})
        window.rootViewController = dock
        window.makeKeyAndVisible()
        defer {
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        dock.view.layoutIfNeeded()
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)

        // Finger landed on status subtitle at y = 50 (<= 60), moved 25pt down before shouldBegin fired (y = 75 > 60).
        let fastSubtitlePan = StubTaskDockPan(
            stubLocation: CGPoint(x: 195, y: 75),
            stubTranslation: CGPoint(x: 0, y: 25),
            stubVelocity: CGPoint(x: 0, y: 900)
        )
        XCTAssertTrue(dock.gestureRecognizerShouldBegin(fastSubtitlePan),
                      "Fast downward swipe starting on the header subtitle must begin the dock pan gesture")

        // Finger landed in the transcript at y = 85 (> 60) and moved 25pt down (y = 110).
        let transcriptPan = StubTaskDockPan(
            stubLocation: CGPoint(x: 195, y: 110),
            stubTranslation: CGPoint(x: 0, y: 25),
            stubVelocity: CGPoint(x: 0, y: 900)
        )
        XCTAssertFalse(dock.gestureRecognizerShouldBegin(transcriptPan),
                       "Downward swipe starting in the transcript must not be claimed by the dock header pan")
    }

    func testRealPanGestureUsesRecordedFirstTouchAndIgnoresSecondFingerOverride() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let pane = ConversationPane(kind: .task("real-pan-task"), workspace: try XCTUnwrap(harness.store.workspace),
                                    conversationID: "real-pan-task", store: harness.store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0, placement: .bottom, onExpand: {})
        window.rootViewController = dock
        window.makeKeyAndVisible()
        defer {
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        dock.view.layoutIfNeeded()
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)

        let pan = try XCTUnwrap(dock.panGesture)
        // Without a live UIKit touch, pan.location(in: panel) - pan.translation(in: panel) == (0, 0) (<= 60).
        // Recording a transcript touch via shouldReceive MUST cause gestureRecognizerShouldBegin(pan) to return false.
        let transcriptTouch = StubTouch(location: CGPoint(x: 195, y: 95), phase: .began)
        XCTAssertTrue(dock.gestureRecognizer(pan, shouldReceive: transcriptTouch))
        XCTAssertEqual(dock.panStartLocation, CGPoint(x: 195, y: 95))
        XCTAssertFalse(dock.gestureRecognizerShouldBegin(pan),
                       "Real panGesture must evaluate the recorded touch-down origin rather than falling back to (0, 0)")

        // End previous touch and start a header touch; a second finger landing in the transcript must not overwrite it.
        transcriptTouch.stubPhase = .ended
        let headerTouch = StubTouch(location: CGPoint(x: 195, y: 50), phase: .began)
        XCTAssertTrue(dock.gestureRecognizer(pan, shouldReceive: headerTouch))
        XCTAssertEqual(dock.panStartLocation, CGPoint(x: 195, y: 50))

        headerTouch.stubPhase = .moved
        let secondFinger = StubTouch(location: CGPoint(x: 195, y: 240), phase: .began)
        XCTAssertTrue(dock.gestureRecognizer(pan, shouldReceive: secondFinger))
        XCTAssertEqual(dock.panStartLocation, CGPoint(x: 195, y: 50),
                       "A second finger arriving during .possible must not overwrite the first finger's touch-down origin")
        XCTAssertTrue(dock.gestureRecognizerShouldBegin(pan))

        // After the first finger lifts, a new single-finger touch refreshes panStartLocation.
        headerTouch.stubPhase = .ended
        let nextTouch = StubTouch(location: CGPoint(x: 195, y: 120), phase: .began)
        XCTAssertTrue(dock.gestureRecognizer(pan, shouldReceive: nextTouch))
        XCTAssertEqual(dock.panStartLocation, CGPoint(x: 195, y: 120))
        XCTAssertFalse(dock.gestureRecognizerShouldBegin(pan))
    }

    func testLeadingPlacementHeaderPanIncludesTopInset() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let pane = ConversationPane(kind: .task("leading-swipe-task"), workspace: try XCTUnwrap(harness.store.workspace),
                                    conversationID: "leading-swipe-task", store: harness.store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let dock = TaskDockViewController(store: harness.store, pane: pane, revealRequest: 0,
                                          placement: .leading(width: 480), onExpand: {})
        window.rootViewController = dock
        window.makeKeyAndVisible()
        defer {
            dock.animator?.stopAnimation(true)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        dock.view.frame = CGRect(x: 0, y: 0, width: 1024, height: 700)
        dock.view.layoutIfNeeded()
        dock.animator?.stopAnimation(true)
        dock.animator = nil
        dock.apply(1)
        dock.state.topInset = 24

        // Header spans y in [24, 84]. Horizontal swipe at y = 74 must be accepted.
        let headerPan = StubTaskDockPan(
            stubLocation: CGPoint(x: 200, y: 74),
            stubTranslation: CGPoint(x: -20, y: 0),
            stubVelocity: CGPoint(x: -600, y: 0)
        )
        XCTAssertTrue(dock.gestureRecognizerShouldBegin(headerPan),
                      "Leading dock header pan must include state.topInset in the header hit band")

        let belowHeaderPan = StubTaskDockPan(
            stubLocation: CGPoint(x: 200, y: 94),
            stubTranslation: CGPoint(x: -20, y: 0),
            stubVelocity: CGPoint(x: -600, y: 0)
        )
        XCTAssertFalse(dock.gestureRecognizerShouldBegin(belowHeaderPan),
                       "Leading dock pan below barHeight + topInset must not begin")
    }

    func testResolveSideInsetsPreservesDuoAsymmetricVerticalBarLeadingPriorityAndRTL() {
        // Duo outer screen (.bottom, LTR) with right-edge 84pt vertical status bar: keep real right inset, no left mirror.
        let duoRight = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84),
            usesVerticalBar: true,
            placement: .bottom,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(duoRight.leading, 0)
        XCTAssertEqual(duoRight.trailing, 84)

        // Duo outer screen (.bottom, LTR) with left-edge 84pt vertical status bar.
        let duoLeft = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 84, bottom: 20, right: 0),
            usesVerticalBar: true,
            placement: .bottom,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(duoLeft.leading, 84)
        XCTAssertEqual(duoLeft.trailing, 0)

        // Duo unfolded dual-column (.leading, LTR): placement.isLeading takes precedence over usesVerticalBar,
        // so the interior trailing edge of the left column does not double-deduct a right vertical bar.
        let duoUnfoldedRightBar = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84),
            usesVerticalBar: true,
            placement: .leading(width: 480),
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(duoUnfoldedRightBar.leading, 0)
        XCTAssertEqual(duoUnfoldedRightBar.trailing, 0)

        let duoUnfoldedLeftBar = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 84, bottom: 20, right: 0),
            usesVerticalBar: true,
            placement: .leading(width: 480),
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(duoUnfoldedLeftBar.leading, 84)
        XCTAssertEqual(duoUnfoldedLeftBar.trailing, 0)

        // RTL (.bottom, usesVerticalBar): physical right 84pt maps to semantic .leading (which stays on physical right).
        let duoRightRTL = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84),
            usesVerticalBar: true,
            placement: .bottom,
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(duoRightRTL.leading, 84)
        XCTAssertEqual(duoRightRTL.trailing, 0)

        let duoLeftRTL = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 84, bottom: 20, right: 0),
            usesVerticalBar: true,
            placement: .bottom,
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(duoLeftRTL.leading, 0)
        XCTAssertEqual(duoLeftRTL.trailing, 84)

        // RTL (.leading): the conversation column is still physically at x = 0, so physicalLeft = safeInsets.left,
        // physicalRight = 0 -> in RTL, semantic (leading, trailing) = (0, safeInsets.left).
        let duoUnfoldedLeftBarRTL = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 84, bottom: 20, right: 0),
            usesVerticalBar: true,
            placement: .leading(width: 480),
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(duoUnfoldedLeftBarRTL.leading, 0)
        XCTAssertEqual(duoUnfoldedLeftBarRTL.trailing, 84)

        let duoUnfoldedRightBarRTL = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84),
            usesVerticalBar: true,
            placement: .leading(width: 480),
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(duoUnfoldedRightBarRTL.leading, 0)
        XCTAssertEqual(duoUnfoldedRightBarRTL.trailing, 0)

        // Inline browser is fixed on the physical right [browserStart, width]:
        // LTR -> (0, safeInsets.right); RTL -> (safeInsets.right, 0).
        let browserLTR = TaskDockViewController.resolveBrowserSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 84, bottom: 20, right: 59),
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(browserLTR.leading, 0)
        XCTAssertEqual(browserLTR.trailing, 59)

        let browserRTL = TaskDockViewController.resolveBrowserSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 84, bottom: 20, right: 59),
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(browserRTL.leading, 59)
        XCTAssertEqual(browserRTL.trailing, 0)

        // Standard Dynamic Island landscape (.bottom): mirror max(left, right) symmetrically.
        let landscapeBottom = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 0),
            usesVerticalBar: false,
            placement: .bottom,
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(landscapeBottom.leading, 59)
        XCTAssertEqual(landscapeBottom.trailing, 59)

        // Wide leading column (non-vertical-bar): only inset the leading edge.
        let wideLeading = TaskDockViewController.resolveSideInsets(
            safeInsets: UIEdgeInsets(top: 24, left: 59, bottom: 20, right: 20),
            usesVerticalBar: false,
            placement: .leading(width: 480),
            layoutDirection: .leftToRight
        )
        XCTAssertEqual(wideLeading.leading, 59)
        XCTAssertEqual(wideLeading.trailing, 0)
    }

    func testAsymmetricTrailingInsetKeepsTaskRepliesClearOfRightVerticalBar() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let selfID = harness.store.session?.user.id ?? "current"
        harness.core.serve("chatView") { topic in
            let conversation = topic["conversation"] as? String ?? ""
            return ["revision": 1, "state": [
                "status": "ready", "loaded": true,
                "conversation": ["id": conversation, "kind": "task"],
                "serverMessages": [
                    ["messageId": "m1", "role": "user", "actorType": "user", "createdBy": selfID, "text": "one"],
                    ["messageId": "m2", "role": "user", "actorType": "user", "createdBy": selfID, "text": "two"],
                    ["messageId": "m3", "role": "user", "actorType": "user", "createdBy": selfID, "text": "three"],
                    ["messageId": "m4", "role": "user", "actorType": "user", "createdBy": selfID, "text": "four"],
                    ["messageId": "m5", "role": "assistant", "actorType": "agent",
                     "text": "The deployment completed cleanly and clears the right vertical status bar."],
                ],
                "pending": [], "messages": [],
            ]]
        }
        harness.store.tasks = [.listed("duo-inset-task", title: "Duo safe area")]
        let pane = ConversationPane(kind: .task("duo-inset-task"), workspace: try XCTUnwrap(harness.store.workspace),
                                    conversationID: "duo-inset-task", store: harness.store)
        pane.open()
        defer { pane.close() }
        let ready = ContinuousClock.now + .seconds(3)
        while pane.messages.count < 5, ContinuousClock.now < ready {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(pane.messages.count, 5)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let state = TaskDockState()
        state.leadingInset = 0
        state.trailingInset = 0
        state.keyboardOverlap = 240
        state.bottomInset = 240
        state.actionsByComposer = true
        let host = UIHostingController(rootView: TaskDockContent(store: harness.store, pane: pane, state: state))
        host.safeAreaRegions = []
        host.view.backgroundColor = UIColor(CommaTheme.bgPrimary)
        let container = UIViewController()
        container.view.backgroundColor = UIColor(CommaTheme.bgPrimary)
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        // Duo outer screen dimensions (466 x 678)
        let bounds = CGRect(x: 0, y: 0, width: 466, height: 678)
        host.view.frame = bounds
        try await Task.sleep(for: .milliseconds(450))
        host.view.layoutIfNeeded()

        let scroll = try XCTUnwrap(findScrollView(in: host.view))
        let transcriptYRange: ClosedRange<CGFloat> = TaskDockViewController.barHeight...(bounds.height - state.bottomInset - 72)

        // Before fix (trailingInset = 0): right-aligned blue outgoing user bubble intrudes into the right 84pt vertical bar.
        let beforeImage = renderSnapshot(of: host.view)
        let beforeBlueMaxX = try XCTUnwrap(
            blueBubbleMaxX(in: beforeImage, yRange: transcriptYRange),
            "Outgoing user bubbles for current user must render in brand blue"
        )
        XCTAssertGreaterThan(beforeBlueMaxX, bounds.width - 84,
                             "With trailingInset = 0, the right-aligned user bubble intrudes under the 84pt vertical status bar")
        if let shotDir = ProcessInfo.processInfo.environment["COMMA_PR1_SHOT_DIR"], let data = beforeImage.pngData() {
            try? data.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("duo-before.png"))
        }

        // After fix (leadingInset = 0, trailingInset = 84): right-aligned blue user bubble clears the 84pt right bar,
        // while the left edge keeps no mirrored 84pt gutter.
        state.trailingInset = 84
        try await Task.sleep(for: .milliseconds(450))
        host.view.layoutIfNeeded()

        XCTAssertEqual(scroll.safeAreaInsets.left, 0, accuracy: 1,
                       "Leading safe area must stay 0 (not mirrored from right vertical bar)")
        XCTAssertEqual(scroll.safeAreaInsets.right, 84, accuracy: 1,
                       "Trailing safe area must preserve the 84pt vertical status bar inset")

        let afterImage = renderSnapshot(of: host.view)
        let afterBlueMaxX = try XCTUnwrap(
            blueBubbleMaxX(in: afterImage, yRange: transcriptYRange),
            "Outgoing user bubbles must still render in brand blue after trailingInset is applied"
        )
        XCTAssertLessThanOrEqual(afterBlueMaxX, bounds.width - 84,
                                 "Right-aligned outgoing user bubble must clear the 84pt vertical status bar")
        let afterContentMinX = try XCTUnwrap(
            nonBackgroundMinX(in: afterImage, yRange: transcriptYRange),
            "Left-aligned assistant bubble must be visible in the transcript"
        )
        XCTAssertLessThan(afterContentMinX, 84,
                          "Left-aligned assistant bubble must not be pushed right by a mirrored 84pt gutter")
        if let shotDir = ProcessInfo.processInfo.environment["COMMA_PR1_SHOT_DIR"], let data = afterImage.pngData() {
            try? data.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("duo-after.png"))
        }
    }

    private func renderSnapshot(of view: UIView) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }

    private func findScrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.bounds.height > 150 {
            return scroll
        }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) { return found }
        }
        return nil
    }

    private func blueBubbleMaxX(in image: UIImage, yRange: ClosedRange<CGFloat>) -> CGFloat? {
        scanPixels(in: image, yRange: yRange) { r, _, b in b > r + 80 && b > 150 }?.maxX
    }

    private func nonBackgroundMinX(in image: UIImage, yRange: ClosedRange<CGFloat>) -> CGFloat? {
        scanPixels(in: image, yRange: yRange) { r, g, b in r < 245 || g < 245 || b < 245 }?.minX
    }

    private func scanPixels(in image: UIImage, yRange: ClosedRange<CGFloat>,
                            predicate: (Int, Int, Int) -> Bool) -> (minX: CGFloat, maxX: CGFloat)? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        let scale = image.scale
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &buffer, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let minRow = max(0, Int(floor(yRange.lowerBound * scale)))
        let maxRow = min(height - 1, Int(ceil(yRange.upperBound * scale)))
        var minPX = width
        var maxPX = -1
        for y in minRow...maxRow {
            let rowOffset = y * bytesPerRow
            for x in 0..<width {
                let i = rowOffset + x * 4
                if predicate(Int(buffer[i]), Int(buffer[i + 1]), Int(buffer[i + 2])) {
                    if x < minPX { minPX = x }
                    if x > maxPX { maxPX = x }
                }
            }
        }
        guard maxPX >= minPX else { return nil }
        return (CGFloat(minPX) / scale, CGFloat(maxPX) / scale)
    }
}

private final class LayoutSpyView: UIView {
    var layoutCount = 0
    override func layoutSubviews() {
        super.layoutSubviews()
        layoutCount += 1
    }
}

private final class StubTaskDockPan: UIPanGestureRecognizer {
    let stubLocation: CGPoint
    let stubTranslation: CGPoint
    let stubVelocity: CGPoint

    init(stubLocation: CGPoint, stubTranslation: CGPoint, stubVelocity: CGPoint) {
        self.stubLocation = stubLocation
        self.stubTranslation = stubTranslation
        self.stubVelocity = stubVelocity
        super.init(target: nil, action: nil)
    }

    override func location(in view: UIView?) -> CGPoint { stubLocation }
    override func translation(in view: UIView?) -> CGPoint { stubTranslation }
    override func velocity(in view: UIView?) -> CGPoint { stubVelocity }
}

private final class StubTouch: UITouch {
    let stubLocation: CGPoint
    var stubPhase: UITouch.Phase

    init(location: CGPoint, phase: UITouch.Phase) {
        self.stubLocation = location
        self.stubPhase = phase
        super.init()
    }

    override var phase: UITouch.Phase { stubPhase }
    override func location(in view: UIView?) -> CGPoint { stubLocation }
}
