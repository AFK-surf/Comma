import SwiftUI
import UIKit
import XCTest
import CommaCore
@testable import Comma

@MainActor
final class HomeTaskPagerTests: XCTestCase {
    private struct ObservedPager: View {
        let pager: HomeTaskPager
        var body: some View {
            Color.clear
                .frame(width: 200, height: 200)
                .offset(x: -(pager.base + pager.slack) * 200)
        }
    }

    private final class DummyTouch {}

    private final class HitSentinelView: UIView {}

    private struct HitSentinelBackground: UIViewRepresentable {
        let view: HitSentinelView
        func makeUIView(context: Context) -> HitSentinelView { view }
        func updateUIView(_ uiView: HitSentinelView, context: Context) {}
    }

    func testRestClearsMovingOnNextTurnWithoutBlockingTaps() async {
        let pager = HomeTaskPager()
        XCTAssertTrue(pager.turn(from: .needsReview, to: .done))
        XCTAssertTrue(pager.moving)
        XCTAssertEqual(pager.pending, .done)
        XCTAssertEqual(pager.displayed, .needsReview)

        pager.rest()
        // Still moving synchronously so HomeView's filter swap suppresses its crossfade animation.
        XCTAssertTrue(pager.moving)

        // Clears on the next MainActor turn rather than sleeping 120ms.
        for _ in 0..<10 where pager.moving {
            await Task.yield()
        }
        XCTAssertFalse(pager.moving)
        XCTAssertNil(pager.pending)
        XCTAssertNil(pager.displayed)
    }

    func testRestIgnoresStaleSettleWhenNewScrubStarts() async {
        let pager = HomeTaskPager()
        XCTAssertTrue(pager.turn(from: .needsReview, to: .done))
        pager.rest()

        // Starting a scrub invalidates the prior settle so rest() must not dismiss the active strip.
        pager.track(1.0, from: .done)
        for _ in 0..<10 {
            await Task.yield()
        }
        XCTAssertTrue(pager.moving)
    }

    func testRestDefersWhileOverlayTouchIsHeldAndClearsOnRelease() async {
        // Order A: beginOverlayTouch before rest().
        do {
            let pager = HomeTaskPager()
            let touch = DummyTouch()
            let id = ObjectIdentifier(touch)
            XCTAssertTrue(pager.turn(from: .needsReview, to: .done))
            pager.beginOverlayTouch(id)
            XCTAssertTrue(pager.isHoldingOverlayTouch)

            pager.rest()
            for _ in 0..<10 {
                await Task.yield()
            }
            XCTAssertTrue(pager.moving, "Overlay must stay mounted while touch is held")

            pager.endOverlayTouch(id)
            XCTAssertFalse(pager.isHoldingOverlayTouch)
            // Synchronously still moving so the button's touchesEnded fires in the same UIEvent turn.
            XCTAssertTrue(pager.moving)

            for _ in 0..<10 where pager.moving {
                await Task.yield()
            }
            XCTAssertFalse(pager.moving)
            XCTAssertNil(pager.pending)
            XCTAssertNil(pager.displayed)
        }

        // Order B: rest() queues its Task first, then beginOverlayTouch arrives synchronously before the Task runs.
        do {
            let pager = HomeTaskPager()
            let touch = DummyTouch()
            let id = ObjectIdentifier(touch)
            XCTAssertTrue(pager.turn(from: .needsReview, to: .done))

            pager.rest()
            pager.beginOverlayTouch(id)
            for _ in 0..<10 {
                await Task.yield()
            }
            XCTAssertTrue(pager.moving, "Queued rest() Task must re-check activeOverlayTouches and defer")

            pager.endOverlayTouch(id)
            XCTAssertTrue(pager.moving)
            for _ in 0..<10 where pager.moving {
                await Task.yield()
            }
            XCTAssertFalse(pager.moving)
            XCTAssertNil(pager.pending)
            XCTAssertNil(pager.displayed)
        }
    }

    func testCommitCancelsInFlightSettleAndClearsOnNextTurn() async throws {
        let pager = HomeTaskPager()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ObservedPager(pager: pager))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; original?.makeKeyAndVisible() }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(pager.turn(from: .needsReview, to: .done))
        pager.turn()
        XCTAssertTrue(pager.moving)
        XCTAssertEqual(pager.pending, .done)
        XCTAssertEqual(pager.displayed, .done)
        XCTAssertEqual(pager.arrivals, 0, "In-flight spring settle has not arrived yet")

        pager.commit()
        // Synchronously keeps moving == true so query.select suppresses crossfade, while snapping to target page.
        XCTAssertTrue(pager.moving)
        XCTAssertFalse(pager.tracking)
        XCTAssertEqual(pager.base, CGFloat(try XCTUnwrap(HomeTaskPager.order.firstIndex(of: .done))))
        XCTAssertEqual(pager.slack, 0)
        XCTAssertEqual(pager.arrivals, 0)

        for _ in 0..<10 where pager.moving {
            await Task.yield()
        }
        XCTAssertFalse(pager.moving)
        XCTAssertNil(pager.pending)
        XCTAssertNil(pager.displayed)

        // Wait past the ~0.47s spring logicallyComplete tail to confirm the cancelled settle never bumps arrivals.
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(pager.arrivals, 0)
    }

    func testPageInteractivePredicate() {
        XCTAssertTrue(HomeTaskPages.isPageInteractive(
            moving: true, tracking: false, rowsY: 120, bucket: .done, pending: .done, displayed: .done
        ))
        XCTAssertTrue(HomeTaskPages.isPageInteractive(
            moving: true, tracking: false, rowsY: -0.5, bucket: .done, pending: .done, displayed: .done
        ))
        // Not moving
        XCTAssertFalse(HomeTaskPages.isPageInteractive(
            moving: false, tracking: false, rowsY: 120, bucket: .done, pending: .done, displayed: .done
        ))
        // Scrubbing with finger down
        XCTAssertFalse(HomeTaskPages.isPageInteractive(
            moving: true, tracking: true, rowsY: 120, bucket: .done, pending: .done, displayed: .done
        ))
        // Scrolled above top chrome
        XCTAssertFalse(HomeTaskPages.isPageInteractive(
            moving: true, tracking: false, rowsY: -0.6, bucket: .done, pending: .done, displayed: .done
        ))
        // Non-target page
        XCTAssertFalse(HomeTaskPages.isPageInteractive(
            moving: true, tracking: false, rowsY: 120, bucket: .needsReview, pending: .done, displayed: .done
        ))
        // Before turn() flips displayed from old bucket to pending bucket
        XCTAssertFalse(HomeTaskPages.isPageInteractive(
            moving: true, tracking: false, rowsY: 120, bucket: .done, pending: .done, displayed: .needsReview
        ))
    }

    func testMountedHomeTaskPagesHitTestsTargetRowOnlyWhileMovingAndNotTracking() async throws {
        let harness = try StoreHarness()
        await harness.start()
        harness.core.publish("tasks", matching: ["workspace": "w1"], [
            "source": "live-sync", "activeWorkspaceId": "w1", "hasMore": false,
            "items": [
                ["conversationId": "done-1", "groupId": "g1", "title": "Summarize support tickets",
                 "status": "completed", "statusBucket": "done", "kind": "agent_task", "updatedAt": 100],
            ],
            "workspaces": [["id": "w1", "group_id": "g1", "name": "Mine"]],
        ])
        await until { harness.store.tasksLoaded }

        let query = HomeTaskQuery()
        let pager = HomeTaskPager()
        let rowsTop: CGFloat = 180
        pager.updateRowsTop(rowsTop)

        let sentinel = HitSentinelView()
        let root = ZStack {
            HitSentinelBackground(view: sentinel)
            HomeTaskPages(store: harness.store, query: query, pager: pager, emptyHeight: 300) { _, _ in }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; original?.makeKeyAndVisible() }
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        let rowPoint = CGPoint(x: host.view.bounds.midX, y: rowsTop + 28)
        let headerPoint = CGPoint(x: host.view.bounds.midX, y: rowsTop - 60)

        // Start tap transition to Done -> moving == true, tracking == false.
        XCTAssertTrue(pager.turn(from: .needsReview, to: .done))
        pager.turn()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertTrue(host.view.hitTest(rowPoint, with: nil) !== sentinel,
                      "Target row on HomeTaskPages must intercept hits above underlying list while moving && !tracking")
        XCTAssertIdentical(host.view.hitTest(headerPoint, with: nil), sentinel,
                           "Header region above rowsY must pass touches through to underlying content")

        // Mid-scrub (tracking == true): HomeTaskPages must pass touches through.
        pager.track(2.0, from: .done)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertIdentical(host.view.hitTest(rowPoint, with: nil), sentinel,
                           "HomeTaskPages must not intercept hits while scrubbing (tracking == true)")

        // End scrub and clear moving via rest(): HomeTaskPages must pass touches through.
        pager.release()
        pager.rest()
        for _ in 0..<10 where pager.moving {
            await Task.yield()
        }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(pager.moving)
        XCTAssertIdentical(host.view.hitTest(rowPoint, with: nil), sentinel,
                           "HomeTaskPages must not intercept hits once moving == false")
    }
}
