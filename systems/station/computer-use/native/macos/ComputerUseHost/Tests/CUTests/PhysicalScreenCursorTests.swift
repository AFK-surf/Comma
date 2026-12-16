import AppKit
import CoreGraphics
import Foundation
import Testing

@testable import CUBackground
@testable import CUShared

/// The agent's cursor and window glow when a session works on the person's own screens (in the suite CI runs).
extension CursorActionEffectTests {
    @Test func onThePersonsScreensTheCursorFirstLandsInTheMiddleOfTheScreen() {
        let screen = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let window = CGPoint(x: 1600, y: 300)
        #expect(
            DaemonCursor.firstLanding(windowCenter: window, screen: screen, confinementAppKitBounds: nil)
                == CGPoint(x: 2400, y: 540)
        )
        // Odd screen dimensions round locally to match QuickCuaController (including negative-origin displays).
        let oddScreen = CGRect(x: 0, y: 0, width: 1513, height: 983)
        #expect(
            DaemonCursor.firstLanding(windowCenter: window, screen: oddScreen, confinementAppKitBounds: nil)
                == CGPoint(x: 757, y: 492)
        )
        let leftNegativeScreen = CGRect(x: -1513, y: 0, width: 1513, height: 982)
        #expect(
            DaemonCursor.firstLanding(windowCenter: window, screen: leftNegativeScreen, confinementAppKitBounds: nil)
                == CGPoint(x: -756, y: 491)
        )
        // On an isolated virtual display it lands on its window, as before.
        let display = CGRect(x: 5000, y: 0, width: 1440, height: 900)
        #expect(
            DaemonCursor.firstLanding(windowCenter: window, screen: screen, confinementAppKitBounds: display)
                == window
        )
    }

    @Test func onlyASessionThatAsksForThePhysicalScreenDropsTheWindowGlow() {
        #expect(!BackgroundModeRuntime.shouldShowBorderOverlay(explicitVirtualDesktop: false))
        #expect(BackgroundModeRuntime.shouldShowBorderOverlay(explicitVirtualDesktop: true))
        #expect(BackgroundModeRuntime.shouldShowBorderOverlay(explicitVirtualDesktop: nil))
    }

    @Test func onlyExplicitPhysicalScreenForegroundsTargetApps() {
        #expect(BackgroundModeRuntime.shouldForegroundTargetApp(explicitVirtualDesktop: false))
        #expect(!BackgroundModeRuntime.shouldForegroundTargetApp(explicitVirtualDesktop: nil))
        #expect(!BackgroundModeRuntime.shouldForegroundTargetApp(explicitVirtualDesktop: true))
    }

    @Test func theCursorIsTenPercentOverItsEarlierSize() {
        #expect(ActionOverlayCursorGeometry.renderSize == 30.8)
    }

    @Test func computerUseSnapshotMetadataRoundTripsWindowLayerAndDefaultsNilForLegacyJSON() throws {
        let meta = ComputerUseSnapshotMetadata(
            id: "snap-layer-1",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            appName: "Finder",
            bundleID: "com.apple.finder",
            pid: 123,
            windowTitle: "Desktop",
            windowID: 456,
            windowLayer: 25,
            windowFrame: CGRectCodable(CGRect(x: 10, y: 20, width: 800, height: 600)),
            screenshotPath: nil,
            screenshotSize: nil,
            fingerprint: "fp-1",
            nodeSignatures: [],
            epoch: 2
        )
        let encoded = try JSONEncoder().encode(meta)
        let decoded = try JSONDecoder().decode(ComputerUseSnapshotMetadata.self, from: encoded)
        #expect(decoded.windowLayer == 25)
        #expect(decoded == meta)

        // Legacy JSON without `windowLayer` decodes cleanly with nil.
        var jsonObject = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        jsonObject.removeValue(forKey: "windowLayer")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)
        let legacyDecoded = try JSONDecoder().decode(ComputerUseSnapshotMetadata.self, from: legacyData)
        #expect(legacyDecoded.windowLayer == nil)
        #expect(legacyDecoded.windowID == 456)
    }

    @Test func physicalScreenSessionSuppressesBadgeAndPlacesCursorInPlaceWithoutFlyIn() async throws {
        let cursor = DaemonCursor.shared
        let ripple = VirtualDesktopClickRipple.shared
        cursor.tearDown()
        defer {
            cursor.tearDown()
            ripple.tearDown()
        }

        // Pre-show a stale badge to verify activation clears it immediately.
        _ = ActionOverlayRuntime.prepareAppKit()
        ripple.updateCursorBadge(at: CGPoint(x: 300, y: 300), label: "Comma AI")
        #expect(ripple.hasCursorBadge)

        let runtime = BackgroundModeRuntime()
        defer { runtime.deactivate() }
        let control = SessionControl(
            op: .start,
            mode: .background,
            background: BackgroundStartArgs(virtualDesktop: false),
            sessionId: "qcc-physical-test"
        )
        try await runtime.activate(payload: control)

        #expect(cursor.onPoseApplied == nil)
        #expect(cursor.emitClickRipples)
        #expect(!ripple.hasCursorBadge)

        let windowFrame = CGRect(x: 100, y: 120, width: 600, height: 400)
        var fakeNow: CFTimeInterval = CACurrentMediaTime()
        cursor.clock = { fakeNow }
        defer { cursor.clock = { CACurrentMediaTime() } }
        cursor.ensureVisibleInWindow(number: 0, layer: 0, frame: windowFrame, flyIn: false)

        let centerAppKit = appKitScreenPoint(from: Point<AXScreenSpace>(x: windowFrame.midX, y: windowFrame.midY)).cgPoint
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.frame
            ?? NSScreen.screens.first(where: { $0.frame.contains(centerAppKit) })?.frame
            ?? NSScreen.main?.frame
            ?? CGRect(origin: .zero, size: CGSize(width: 1, height: 1))
        let expectedLandingAppKit = DaemonCursor.firstLanding(
            windowCenter: centerAppKit,
            screen: screen,
            confinementAppKitBounds: nil
        )
        let expectedAX = axScreenPoint(from: Point<AppKitScreenSpace>(expectedLandingAppKit)).cgPoint

        let shouldGlideToWindow = hypot(centerAppKit.x - expectedLandingAppKit.x, centerAppKit.y - expectedLandingAppKit.y) > 4
        #expect(cursor.isMoving == shouldGlideToWindow)
        #expect(cursor.debugHasActiveCAAnimation == shouldGlideToWindow)
        let visibleAX = try #require(cursor.visibleAXScreenPoint)
        #expect(abs(visibleAX.x - expectedAX.x) < 0.5)
        #expect(abs(visibleAX.y - expectedAX.y) < 0.5)
        #expect(!ripple.hasCursorBadge)
    }

    @Test func ensureVisibleInWindowWithoutFlyInRespectsSuspension() {
        let cursor = DaemonCursor.shared
        cursor.tearDown()
        defer { cursor.tearDown() }

        cursor.setSuspended(true)
        cursor.ensureVisibleInWindow(number: 0, layer: 0, frame: CGRect(x: 100, y: 120, width: 400, height: 300), flyIn: false)

        #expect(cursor.visibleAXScreenPoint == nil)
        #expect(!cursor.isMoving)
    }

    @Test func hidePanelClearsCursorBadgeSynchronously() {
        let cursor = DaemonCursor.shared
        let ripple = VirtualDesktopClickRipple.shared
        cursor.tearDown()
        defer {
            cursor.tearDown()
            ripple.tearDown()
        }

        _ = ActionOverlayRuntime.prepareAppKit()
        cursor.ensureVisibleInWindow(number: 0, layer: 0, frame: CGRect(x: 100, y: 100, width: 400, height: 300), flyIn: false)
        ripple.updateCursorBadge(at: CGPoint(x: 240, y: 240), label: "Comma AI")
        #expect(ripple.hasCursorBadge)

        cursor.hidePanel()
        #expect(!ripple.hasCursorBadge)
    }

    @Test func ensureVisibleInWindowReanchorsDuringActiveGlideWithoutSnappingBack() throws {
        let cursor = DaemonCursor.shared
        let ripple = VirtualDesktopClickRipple.shared
        cursor.tearDown()
        defer {
            cursor.tearDown()
            ripple.tearDown()
        }

        _ = ActionOverlayRuntime.prepareAppKit()
        let frameA = CGRect(x: 100, y: 100, width: 500, height: 360)
        let frameB = CGRect(x: 160, y: 140, width: 640, height: 420)

        // Materialize on screen first so poseScreen is inside a physical screen, then start an on-screen glide.
        cursor.ensureVisibleInWindow(number: 100, layer: 0, frame: frameA, flyIn: false)
        let startPt = cursor.currentPoseAppKitScreenPoint
        let glideTarget = CGPoint(x: startPt.x + 180, y: startPt.y + 80)
        try cursor.runApproachThenAction(
            kind: .hover,
            target: .window(number: 100, layer: 0),
            fallbackScreenPoint: glideTarget,
            fallbackWindowFrame: frameA,
            tracking: ActionOverlayTracking { nil },
            nonBlocking: true,
            perform: {}
        )
        #expect(cursor.isMoving)
        #expect(cursor.debugCurrentAnchor == .window(number: 100, layer: 0))

        // Switch to Window B (layer 25) while the glide is in flight: glide stays moving and anchor updates.
        cursor.ensureVisibleInWindow(number: 200, layer: 25, frame: frameB, flyIn: false)
        #expect(cursor.isMoving)
        #expect(cursor.debugCurrentAnchor == .window(number: 200, layer: 25))
        #expect(ripple.windowAnchor == .window(number: 200, layer: 25))

        // Advance one frame of the active glide: motionAnchor must not snap back to Window A.
        cursor.stepMotionFrameForTesting()
        #expect(cursor.debugCurrentAnchor == .window(number: 200, layer: 25))
        #expect(ripple.windowAnchor == .window(number: 200, layer: 25))

        // Unhiding while switching to Window C also applies the new anchor.
        cursor.hidePanel()
        cursor.ensureVisibleInWindow(number: 300, layer: 3, frame: frameB, flyIn: false)
        #expect(cursor.debugCurrentAnchor == .window(number: 300, layer: 3))
        #expect(ripple.windowAnchor == .window(number: 300, layer: 3))
    }

    @Test func ensureVisibleInWindowRelocatesWhenHiddenByVirtualDesktopReConfinement() {
        let cursor = DaemonCursor.shared
        cursor.tearDown()
        defer { cursor.tearDown() }

        _ = ActionOverlayRuntime.prepareAppKit()
        cursor.ensureVisibleInWindow(number: 100, layer: 0, frame: CGRect(x: 100, y: 100, width: 400, height: 300), flyIn: false)
        #expect(cursor.visibleAXScreenPoint != nil)

        // Confine to an isolated virtual display far from the current pose so hiddenByConfinement flips true.
        let vdAppKit = CGRect(x: 5000, y: 0, width: 1440, height: 900)
        cursor.confinementAppKitBounds = vdAppKit
        #expect(cursor.visibleAXScreenPoint == nil)

        // Calling ensureVisibleInWindow with a window inside the virtual display relocates the cursor inside it.
        let vdWindowAX = axScreenPoint(from: Point<AppKitScreenSpace>(x: 5720, y: 450)).cgPoint
        let vdWindowFrame = CGRect(x: vdWindowAX.x - 200, y: vdWindowAX.y - 150, width: 400, height: 300)
        cursor.ensureVisibleInWindow(number: 200, layer: 0, frame: vdWindowFrame, flyIn: false)
        #expect(cursor.visibleAXScreenPoint != nil)
        #expect(vdAppKit.contains(cursor.currentPoseAppKitScreenPoint))
    }

    @Test(.timeLimit(.minutes(1)))
    func sessionRegistryIdleTimerExpiresAbandonedSessionWithoutFurtherRPC() async throws {
        @MainActor
        final class IdleSpyRuntime: ModeRuntime {
            var deactivations = 0
            var onDeactivate: (() -> Void)?
            func activate(payload _: SessionControl) async throws {}
            func deactivate() {
                deactivations += 1
                let cb = onDeactivate
                onDeactivate = nil
                cb?()
            }
            func dispatch(args _: [String]) async -> DaemonResponse { .success("ok") }
        }

        let registry = SessionRegistry(idleTimeout: 0.04)
        var runtime: IdleSpyRuntime?
        registry.registerBackground {
            let rt = IdleSpyRuntime()
            runtime = rt
            return rt
        }

        let start = await registry.handle(session: SessionControl(op: .start, sessionId: "abandoned-qcc"))
        #expect(start.ok)
        let spy = try #require(runtime)
        #expect(spy.deactivations == 0)
        #expect(registry.active != nil)
        #expect(registry.hasActiveIdleTimerForTesting)

        if spy.deactivations == 0 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                spy.onDeactivate = {
                    continuation.resume()
                }
            }
        }

        #expect(registry.active == nil)
        #expect(spy.deactivations == 1)
        #expect(!registry.hasActiveIdleTimerForTesting)
    }

    @Test(.timeLimit(.minutes(1)))
    func sessionRegistryIdleTimerPausesDuringUserPauseRemoteHoldAndInFlightDispatch() async throws {
        @MainActor
        final class GatedRuntime: ModeRuntime {
            var deactivations = 0
            var onDeactivate: (() -> Void)?
            var onDispatchEntered: (() -> Void)?
            private var dispatchResume: CheckedContinuation<Void, Never>?

            func activate(payload _: SessionControl) async throws {}
            func deactivate() {
                deactivations += 1
                let cb = onDeactivate
                onDeactivate = nil
                cb?()
            }

            func dispatch(args _: [String]) async -> DaemonResponse {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    dispatchResume = cont
                    let entered = onDispatchEntered
                    onDispatchEntered = nil
                    entered?()
                }
                return .success("done")
            }

            func finishDispatch() {
                let cont = dispatchResume
                dispatchResume = nil
                cont?.resume()
            }
        }

        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let registry = SessionRegistry(now: { clock }, idleTimeout: 0.05)
        var created: GatedRuntime?
        registry.registerBackground {
            let rt = GatedRuntime()
            created = rt
            return rt
        }

        let start = await registry.handle(session: SessionControl(op: .start, sessionId: "guarded-qcc"))
        #expect(start.ok)
        let spy = try #require(created)
        #expect(registry.hasActiveIdleTimerForTesting)

        // (a) Local user pause cancels idle timer and blocks expiry past 3x timeout.
        #expect(registry.pauseByUser(spy))
        #expect(!registry.hasActiveIdleTimerForTesting)
        clock = clock.addingTimeInterval(0.20)
        _ = registry.sessionStatusJSON(for: "guarded-qcc")
        #expect(spy.deactivations == 0)
        #expect(registry.active != nil)

        #expect(registry.resumeByUser(spy))
        #expect(registry.hasActiveIdleTimerForTesting)

        // (b) Remote user hold + syncIdleTimerForHoldState cancels timer and blocks expiry past 3x timeout.
        registry.setRemoteUserHold(true)
        registry.syncIdleTimerForHoldState()
        #expect(!registry.hasActiveIdleTimerForTesting)
        clock = clock.addingTimeInterval(0.20)
        _ = registry.sessionStatusJSON(for: "guarded-qcc")
        #expect(spy.deactivations == 0)
        #expect(registry.active != nil)

        registry.setRemoteUserHold(false)
        registry.syncIdleTimerForHoldState()
        #expect(registry.hasActiveIdleTimerForTesting)

        // (c) In-flight dispatch cancels timer and blocks expiry past 3x timeout.
        var dispatchTask: Task<Bool, Never>?
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            spy.onDispatchEntered = { entered.resume() }
            dispatchTask = Task { @MainActor in
                let response = await registry.handle(action: ["click"], sessionId: "guarded-qcc")
                return response.ok
            }
        }
        #expect(!registry.hasActiveIdleTimerForTesting)
        clock = clock.addingTimeInterval(0.20)
        _ = registry.sessionStatusJSON(for: "guarded-qcc")
        #expect(spy.deactivations == 0)
        #expect(registry.active != nil)

        spy.finishDispatch()
        let ok = await dispatchTask?.value
        #expect(ok == true)
        #expect(registry.hasActiveIdleTimerForTesting)

        // Once idle again and past timeout, timer fires and deactivates cleanly.
        clock = clock.addingTimeInterval(0.06)
        if spy.deactivations == 0 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                spy.onDeactivate = { done.resume() }
            }
        }
        #expect(registry.active == nil)
        #expect(spy.deactivations == 1)
        #expect(!registry.hasActiveIdleTimerForTesting)
    }

    @Test(.timeLimit(.minutes(1)))
    func sessionRegistryResetsInFlightDispatchesAcrossGenerationsSoNewSessionStillExpires() async throws {
        @MainActor
        final class CrossGenRuntime: ModeRuntime {
            var deactivations = 0
            var onDeactivate: (() -> Void)?
            var onDispatchEntered: (() -> Void)?
            private var dispatchResume: CheckedContinuation<Void, Never>?

            func activate(payload _: SessionControl) async throws {}
            func deactivate() {
                deactivations += 1
                let cb = onDeactivate
                onDeactivate = nil
                cb?()
            }

            func dispatch(args _: [String]) async -> DaemonResponse {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    dispatchResume = cont
                    let entered = onDispatchEntered
                    onDispatchEntered = nil
                    entered?()
                }
                return .success("done")
            }

            func finishDispatch() {
                let cont = dispatchResume
                dispatchResume = nil
                cont?.resume()
            }
        }

        let registry = SessionRegistry(idleTimeout: 10.0)
        var created: [CrossGenRuntime] = []
        registry.registerBackground {
            let rt = CrossGenRuntime()
            created.append(rt)
            return rt
        }

        // Start Session A and park it inside an in-flight dispatch.
        #expect((await registry.handle(session: SessionControl(op: .start, sessionId: "gen-a"))).ok)
        let rtA = try #require(created.last)
        var taskA: Task<Bool, Never>?
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            rtA.onDispatchEntered = { entered.resume() }
            taskA = Task { @MainActor in
                (await registry.handle(action: ["click"], sessionId: "gen-a")).ok
            }
        }

        // Stop Session A while its dispatch is still suspended, then start Session B immediately.
        #expect((await registry.handle(session: SessionControl(op: .stop, sessionId: "gen-a"))).ok)
        #expect((await registry.handle(session: SessionControl(op: .start, sessionId: "gen-b"))).ok)
        let rtB = try #require(created.last)
        #expect(rtB !== rtA)
        #expect(registry.hasActiveIdleTimerForTesting)

        // Release Session A's old dispatch; its defer must not corrupt Session B's idle timer.
        rtA.finishDispatch()
        _ = await taskA?.value
        #expect(registry.hasActiveIdleTimerForTesting)

        // Shorten idleTimeout now that B is active; B must auto-expire cleanly.
        registry.idleTimeout = 0.04
        if rtB.deactivations == 0 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                rtB.onDeactivate = { done.resume() }
            }
        }
        #expect(registry.active == nil)
        #expect(rtB.deactivations == 1)
    }

    @Test func sessionRegistryTombstonesStoppedDirectScreenUUIDWithoutAffectingNewUUIDOrNotch() async {
        @MainActor
        final class NoopRuntime: ModeRuntime {
            func activate(payload _: SessionControl) async throws {}
            func deactivate() {}
            func dispatch(args _: [String]) async -> DaemonResponse { .success("ok") }
        }

        let registry = SessionRegistry(idleTimeout: 600)
        registry.registerBackground { NoopRuntime() }

        let scopedU1 = "agt_1:direct-screen:ses_1:\(UUID().uuidString.lowercased())"
        let scopedU2 = "agt_1:direct-screen:ses_1:\(UUID().uuidString.lowercased())"
        let nonUUIDScoped = "agt_1:direct-screen:ses_1:not-a-uuid"
        let fallbackScoped = "agt_1:direct-screen:ses_1"
        let plainNotch = "agt_1"

        // Stop arrives on an idle registry before a late start: tombstones u1.
        let earlyStop = await registry.handle(session: SessionControl(op: .stop, sessionId: scopedU1))
        #expect(earlyStop.ok)

        let lateStart = await registry.handle(session: SessionControl(op: .start, sessionId: scopedU1))
        #expect(!lateStart.ok)
        #expect(lateStart.error == SessionRegistry.sessionAlreadyEndedMessage)

        let lateAction = await registry.handle(action: ["click"], sessionId: scopedU1)
        #expect(!lateAction.ok)
        #expect(lateAction.error == SessionRegistry.sessionAlreadyEndedMessage)

        // Fresh UUID u2 starts cleanly.
        let startU2 = await registry.handle(session: SessionControl(op: .start, sessionId: scopedU2))
        #expect(startU2.ok)
        #expect((await registry.handle(session: SessionControl(op: .stop, sessionId: scopedU2))).ok)

        // Non-UUID and fallback direct-screen scopes are never tombstoned.
        for nonFenced in [nonUUIDScoped, fallbackScoped, plainNotch] {
            #expect((await registry.handle(session: SessionControl(op: .stop, sessionId: nonFenced))).ok)
            let restart = await registry.handle(session: SessionControl(op: .start, sessionId: nonFenced))
            #expect(restart.ok)
            #expect((await registry.handle(session: SessionControl(op: .stop, sessionId: nonFenced))).ok)
        }
    }

    @Test func sessionRegistryRemoteHoldReleaseDoesNotExpireBeforeMainActorRefresh() async throws {
        @MainActor
        final class SpyRuntime: ModeRuntime {
            var deactivations = 0
            func activate(payload _: SessionControl) async throws {}
            func deactivate() { deactivations += 1 }
            func dispatch(args _: [String]) async -> DaemonResponse { .success("ok") }
        }

        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let registry = SessionRegistry(now: { clock }, idleTimeout: 900)
        var created: SpyRuntime?
        registry.registerBackground {
            let rt = SpyRuntime()
            created = rt
            return rt
        }

        #expect((await registry.handle(session: SessionControl(op: .start, sessionId: "remote-hold-test"))).ok)
        let spy = try #require(created)

        // Remote user holds control for 1000s (> 900s idleTimeout).
        registry.setRemoteUserHold(true)
        registry.syncIdleTimerForHoldState()
        clock = clock.addingTimeInterval(1_000)

        // Socket queue clears remote hold BEFORE @MainActor runs syncIdleTimerForHoldState().
        registry.setRemoteUserHold(false)
        _ = registry.sessionStatusJSON(for: "remote-hold-test")
        #expect(registry.active != nil)
        #expect(spy.deactivations == 0)

        // Now @MainActor refreshes idle clock; 899s later still alive, 2s later expires.
        registry.syncIdleTimerForHoldState()
        clock = clock.addingTimeInterval(899)
        _ = registry.sessionStatusJSON(for: "remote-hold-test")
        #expect(registry.active != nil)
        #expect(spy.deactivations == 0)

        clock = clock.addingTimeInterval(2)
        _ = registry.sessionStatusJSON(for: "remote-hold-test")
        #expect(registry.active == nil)
        #expect(spy.deactivations == 1)
    }

    @Test func daemonCursorCAGlideAnimatesLivePoseRetargetsAndStopsCleanly() throws {
        let cursor = DaemonCursor.shared
        cursor.tearDown()
        var fakeNow: CFTimeInterval = CACurrentMediaTime()
        cursor.clock = { fakeNow }
        defer {
            cursor.clock = { CACurrentMediaTime() }
            cursor.tearDown()
        }

        _ = ActionOverlayRuntime.prepareAppKit()
        let frameA = CGRect(x: 100, y: 100, width: 500, height: 360)
        cursor.ensureVisibleInWindow(number: 100, layer: 0, frame: frameA, flyIn: false)
        let start = cursor.currentPoseAppKitScreenPoint
        let target1 = CGPoint(x: start.x + 320, y: start.y + 120)

        try cursor.runApproachThenAction(
            kind: .click(button: .left),
            target: .window(number: 100, layer: 0),
            fallbackScreenPoint: target1,
            fallbackWindowFrame: frameA,
            tracking: ActionOverlayTracking { nil },
            nonBlocking: true,
            perform: {}
        )
        #expect(cursor.isMoving)
        #expect(cursor.debugHasActiveCAAnimation)

        // Same-value confinement rewrite (nil -> nil) must not cancel an active CA glide.
        cursor.confinementAppKitBounds = nil
        #expect(cursor.debugHasActiveCAAnimation)

        // Advance deterministic clock by 60ms without stepping frame(): live pose advances along closed-form spring.
        fakeNow += 0.06
        let midPose = cursor.currentPoseAppKitScreenPoint
        #expect(midPose.x > start.x + 5)
        #expect(cursor.visibleAXScreenPoint != nil)

        // Continuous retarget mid-glide keeps CA animation active without jumping back to start.
        let target2 = CGPoint(x: start.x + 480, y: start.y - 80)
        try cursor.runApproachThenAction(
            kind: .hover,
            target: .window(number: 100, layer: 0),
            fallbackScreenPoint: target2,
            fallbackWindowFrame: frameA,
            tracking: ActionOverlayTracking { nil },
            nonBlocking: true,
            perform: {}
        )
        #expect(cursor.debugHasActiveCAAnimation)
        #expect(cursor.currentPoseAppKitScreenPoint.x >= midPose.x - 1)

        // requestStopAnimation immediately clears CA animation and lands cleanly.
        cursor.requestStopAnimation()
        #expect(!cursor.debugHasActiveCAAnimation)
        #expect(!cursor.isMoving)

        // Switching to a different window while materialized and at rest glides into the new window center.
        let frameB = CGRect(x: 420, y: 240, width: 600, height: 420)
        cursor.ensureVisibleInWindow(number: 200, layer: 0, frame: frameB, flyIn: false)
        #expect(cursor.isMoving)
        #expect(cursor.debugHasActiveCAAnimation)
        #expect(cursor.debugCurrentAnchor == .window(number: 200, layer: 0))

        // setSuspended(true) and hidePanel() remove CA animations immediately.
        cursor.setSuspended(true)
        #expect(!cursor.debugHasActiveCAAnimation)
        #expect(!cursor.isMoving)
        #expect(cursor.visibleAXScreenPoint == nil)

        // Continuous angle unwrapping prevents 350-degree spin across +/-pi.
        let unwrapped = ActionOverlayCursorView.unwrapAngles([3.1, -3.1])
        #expect(unwrapped.count == 2)
        #expect(abs(unwrapped[1] - unwrapped[0]) < 0.1)

        // Early cursor guard blocks when interrupted, deactivated, or missing screen recording for screenshot reads.
        #expect(BackgroundModeRuntime.shouldShowCursorBeforeGetAppState(
            virtualDesktopActive: false, isDeactivated: false, interrupted: false,
            pausedOrStopped: false, wantsScreenshot: true, hasScreenRecording: true
        ))
        #expect(!BackgroundModeRuntime.shouldShowCursorBeforeGetAppState(
            virtualDesktopActive: false, isDeactivated: false, interrupted: false,
            pausedOrStopped: false, wantsScreenshot: true, hasScreenRecording: false
        ))
        #expect(BackgroundModeRuntime.shouldShowCursorBeforeGetAppState(
            virtualDesktopActive: false, isDeactivated: false, interrupted: false,
            pausedOrStopped: false, wantsScreenshot: false, hasScreenRecording: false
        ))
        #expect(!BackgroundModeRuntime.shouldShowCursorBeforeGetAppState(
            virtualDesktopActive: false, isDeactivated: false, interrupted: true,
            pausedOrStopped: false, wantsScreenshot: false, hasScreenRecording: true
        ))
    }

    @Test func daemonCursorStaticCanvasAvoidsPanelResizeUsesCGPathAndClipsVirtualDisplay() throws {
        // Pure canvasFrame geometry: single screen, multi-screen union, AX top-edge y == maxY, vertical stack, virtual confinement, headless fallback.
        let screenA = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screenB = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let leftSecondary = CGRect(x: -1440, y: -180, width: 1440, height: 1080)
        let bottomStacked = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 200, y: 300), extraPoints: [CGPoint(x: 800, y: 500)],
            confinementAppKitBounds: nil, screens: [screenA, screenB], mainScreen: screenA
        ) == screenA)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 1200, y: 400), extraPoints: [CGPoint(x: 1600, y: 500)],
            confinementAppKitBounds: nil, screens: [screenA, screenB], mainScreen: screenA
        ) == screenA.union(screenB))
        // Left secondary top edge (AX y=0 -> AppKit y=maxY=900) and pixel-snapped edge belong to leftSecondary, not primary.
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: -720, y: 900),
            confinementAppKitBounds: nil, screens: [screenA, leftSecondary], mainScreen: screenA
        ) == leftSecondary)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: -0.5, y: 900),
            confinementAppKitBounds: nil, screens: [screenA, leftSecondary], mainScreen: screenA
        ) == leftSecondary)
        // Closed-interval fallback handles exact bottom-left/right edges where half-open misses.
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: -1440, y: -180),
            confinementAppKitBounds: nil, screens: [screenA, leftSecondary], mainScreen: screenA
        ) == leftSecondary)
        // Vertically stacked displays: y == 0 is the top edge of bottomStacked, y == 900 is top edge of screenA, y == -1080 falls back to bottomStacked.
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 500, y: 0),
            confinementAppKitBounds: nil, screens: [screenA, bottomStacked], mainScreen: screenA
        ) == bottomStacked)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 500, y: 900),
            confinementAppKitBounds: nil, screens: [screenA, bottomStacked], mainScreen: screenA
        ) == screenA)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 500, y: -1080),
            confinementAppKitBounds: nil, screens: [screenA, bottomStacked], mainScreen: screenA
        ) == bottomStacked)
        let vd = CGRect(x: 5000, y: 0, width: 1440, height: 900)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 5200, y: 400), confinementAppKitBounds: vd, screens: [screenA], mainScreen: screenA
        ) == vd)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 400, y: 400), confinementAppKitBounds: vd, screens: [screenA], mainScreen: screenA
        ) == nil)
        #expect(DaemonCursor.canvasFrame(
            for: CGPoint(x: 4944, y: 450), extraPoints: [CGPoint(x: 5720, y: 450)],
            confinementAppKitBounds: vd, screens: [screenA], mainScreen: screenA
        ) == vd)
        let headless = try #require(DaemonCursor.canvasFrame(
            for: CGPoint(x: 200, y: 300), confinementAppKitBounds: nil, screens: [], mainScreen: nil
        ))
        #expect(headless == CGRect(x: 0, y: 0, width: 1440, height: 900))

        // Live DaemonCursor: same-screen glides and poses do ZERO panel.setFrame and attach a CGPath CAKeyframeAnimation.
        let cursor = DaemonCursor.shared
        cursor.tearDown()
        var fakeNow: CFTimeInterval = CACurrentMediaTime()
        cursor.clock = { fakeNow }
        defer {
            cursor.clock = { CACurrentMediaTime() }
            cursor.tearDown()
        }

        _ = ActionOverlayRuntime.prepareAppKit()
        let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.frame
            ?? NSScreen.main?.frame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let offCenterAppKit = CGPoint(x: mouseScreen.minX + 150, y: mouseScreen.minY + 130)
        let offCenterAX = axScreenPoint(from: Point<AppKitScreenSpace>(offCenterAppKit)).cgPoint
        let offCenterFrame = CGRect(x: offCenterAX.x - 110, y: offCenterAX.y - 90, width: 220, height: 180)
        cursor.ensureVisibleInWindow(number: 100, layer: 0, frame: offCenterFrame, flyIn: false)
        #expect(cursor.isMoving)
        #expect(cursor.debugHasActiveCAAnimation)
        let firstAnim = try #require(cursor.debugGlidePositionAnimation)
        #expect(firstAnim.path != nil)
        #expect(firstAnim.calculationMode == .linear)

        let initialPanelFrame = try #require(cursor.debugPanelFrame)
        let initialResizes = cursor.debugPanelResizeCount

        // Two same-screen glides inside mouseScreen must not resize the panel.
        let p1 = CGPoint(x: mouseScreen.minX + 180, y: mouseScreen.minY + 140)
        let p2 = CGPoint(x: mouseScreen.minX + 420, y: mouseScreen.minY + 310)
        for pt in [p1, p2] {
            try cursor.runApproachThenAction(
                kind: .click(button: .left),
                target: .window(number: 100, layer: 0),
                fallbackScreenPoint: pt,
                fallbackWindowFrame: offCenterFrame,
                tracking: ActionOverlayTracking { nil },
                nonBlocking: true,
                perform: {}
            )
            let anim = try #require(cursor.debugGlidePositionAnimation)
            #expect(anim.path != nil)
            #expect(cursor.debugPanelFrame == initialPanelFrame)
            #expect(cursor.debugPanelResizeCount == initialResizes)
        }

        // requestStopAnimation parks tipLayer at the live local point (not bounds.midX/midY) with zero panel resize.
        fakeNow += 0.05
        let expectedLive = cursor.currentPoseAppKitScreenPoint
        cursor.requestStopAnimation()
        #expect(!cursor.debugHasActiveCAAnimation)
        #expect(!cursor.isMoving)
        #expect(cursor.debugPanelResizeCount == initialResizes)
        let stoppedLocal = try #require(cursor.debugTipLocalPosition)
        #expect(abs(stoppedLocal.x - (expectedLive.x - initialPanelFrame.minX)) <= 1.0)
        #expect(abs(stoppedLocal.y - (expectedLive.y - initialPanelFrame.minY)) <= 1.0)

        // Virtual display confinement clips strictly to vd and keeps zero resizes for glides inside vd.
        cursor.confinementAppKitBounds = vd
        #expect(cursor.visibleAXScreenPoint == nil)
        let vdWinAX = axScreenPoint(from: Point<AppKitScreenSpace>(x: 5600, y: 400)).cgPoint
        let vdWinFrame = CGRect(x: vdWinAX.x - 150, y: vdWinAX.y - 100, width: 300, height: 200)
        cursor.ensureVisibleInWindow(number: 200, layer: 0, frame: vdWinFrame, flyIn: false)
        #expect(cursor.visibleAXScreenPoint != nil)
        #expect(cursor.debugPanelFrame == vd)
        let vdResizes = cursor.debugPanelResizeCount
        try cursor.runApproachThenAction(
            kind: .hover,
            target: .window(number: 200, layer: 0),
            fallbackScreenPoint: CGPoint(x: 5800, y: 520),
            fallbackWindowFrame: vdWinFrame,
            tracking: ActionOverlayTracking { nil },
            nonBlocking: true,
            perform: {}
        )
        #expect(cursor.debugPanelFrame == vd)
        #expect(cursor.debugPanelResizeCount == vdResizes)
    }
}
