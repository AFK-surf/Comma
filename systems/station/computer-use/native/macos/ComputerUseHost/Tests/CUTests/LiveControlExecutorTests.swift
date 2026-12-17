import AppKit
import CoreGraphics
@testable import CUShared
import Darwin
import Foundation
@preconcurrency import ScreenCaptureKit
import XCTest
@testable import CUBackground
@testable import CUStream
@testable import CommaComputerUseDaemon

private final class MockFrameSource: LiveControlFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    var frames: [LiveControlFrame] = []
    var capturedMaxWidths: [Int] = []
    var capturedMinSeq: [UInt64?] = []
    var capturedMinTs: [Int64?] = []
    var graceWindows: [Int] = []
    var capturedTimeouts: [Int] = []
    var latestFrameSeq: UInt64 = 0
    var captureClockMs: Int64?
    var stopCount = 0
    private(set) var warmed: [(CGRect, Int)] = []
    var onWarmUp: (@Sendable () async -> Void)?
    var onCapture: (() -> Void)?
    var effectiveCrop: (CGRect) -> CGRect = { $0 }

    func captureFrame(
        cropRect: CGRect, maxWidth: Int, quality _: Double,
        minFrameSeq: UInt64?, minCaptureTsMs: Int64?, timeoutMs: Int, idleGraceMs: Int
    ) async throws -> LiveControlFrame {
        try lock.withLock {
            onCapture?()
            graceWindows.append(idleGraceMs)
            capturedTimeouts.append(timeoutMs)
            capturedMaxWidths.append(maxWidth); capturedMinSeq.append(minFrameSeq); capturedMinTs.append(minCaptureTsMs)
            if let m = frames.first(where: { (minFrameSeq == nil || $0.frameSeq >= minFrameSeq!) && (minCaptureTsMs == nil || $0.captureTsMs >= minCaptureTsMs!) }) {
                let capturedRect = effectiveCrop(cropRect)
                return LiveControlFrame(
                    jpegData: m.jpegData, imageWidth: m.imageWidth, imageHeight: m.imageHeight,
                    captureTsMs: m.captureTsMs, frameSeq: m.frameSeq, displayID: m.displayID,
                    cropOriginPt: capturedRect.origin, cropSizePt: capturedRect.size
                )
            }
            throw LiveControlRejectedError("capture_failed")
        }
    }
    func stopCapture() { lock.withLock { stopCount += 1 } }
    func warmUp(cropRect: CGRect, maxWidth: Int) async {
        let callback = lock.withLock { warmed.append((cropRect, maxWidth)); return onWarmUp }
        await callback?()
    }
}

private final class MockWindowResolver: LiveControlWindowResolver, @unchecked Sendable {
    private let lock = NSLock()
    var active: LiveControlWindowInfo?
    var windowsByID: [Int: LiveControlWindowInfo] = [:]
    var displayRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var displayIDValue: UInt32 = 1
    var geomGen = 1
    var hitAt: ((CGPoint) -> LiveControlWindowHit)?
    var visible: [LiveControlWindowInfo]?
    func visibleWindows() -> [LiveControlWindowInfo] { lock.withLock { visible ?? active.map { [$0] } ?? [] } }
    func windowAt(point: CGPoint) -> LiveControlWindowHit {
        if let hitAt { return hitAt(point) }
        guard let active, active.bounds.contains(point) else { return .none }
        return .window(active)
    }
    func activeWindow() -> LiveControlWindowInfo? { lock.withLock { active } }
    func window(id: Int) -> LiveControlWindowInfo? { lock.withLock { windowsByID[id] } }
    func displayBounds(containing _: CGRect?) -> CGRect { lock.withLock { displayRect } }
    func displayID(containing _: CGRect?) -> UInt32 { lock.withLock { displayIDValue } }
    func currentGeomGen() -> Int { lock.withLock { geomGen } }
}

private final class MockAXSnapper: LiveControlAXSnapper, @unchecked Sendable {
    private let lock = NSLock(); var directElement: LiveControlAXCandidate?
    func elementAt(point _: CGPoint, timeoutMs _: Int) -> LiveControlAXCandidate? { lock.withLock { directElement } }
}

private final class MockInputSink: LiveControlInputSink, @unchecked Sendable {
    private let lock = NSLock()
    var log: [String] = []
    var throwOnClick: Error?
    var onClickBeforePress: (() -> Void)?
    var onClickAfterFirstPress: (() -> Void)?
    var onClick: (() -> Void)?
    var onTypeStep: ((Int) -> Void)?

    func click(window: LiveControlWindowInfo, point: CGPoint, button: MouseButton, clicks: Int, shouldContinue: @escaping () -> String?) throws {
        if let err = lock.withLock({ throwOnClick }) { throw err }
        if let cb = lock.withLock({ onClickBeforePress }) { cb() }
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        for c in 1...clicks {
            if c > 1, let r = shouldContinue() { throw LiveControlPartialExecutionError(r) }
            lock.withLock { log.append("click:\(window.windowID):\(Int(point.x)),\(Int(point.y)):\(button.rawValue):\(c)/\(clicks)") }
            if c == 1, let cb = lock.withLock({ onClickAfterFirstPress }) { cb() }
        }
        if let cb = lock.withLock({ onClick }) { cb() }
    }
    func drag(window: LiveControlWindowInfo, from: CGPoint, to: CGPoint, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        lock.withLock { log.append("drag_down:\(window.windowID):\(Int(from.x)),\(Int(from.y))") }
        if let r = shouldContinue() { throw LiveControlPartialExecutionError(r) }
        lock.withLock { log.append("drag:\(window.windowID):\(Int(from.x)),\(Int(from.y))->\(Int(to.x)),\(Int(to.y))") }
    }
    func scroll(window: LiveControlWindowInfo, point: CGPoint, dx: Int32, dy: Int32, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        lock.withLock { log.append("scroll:\(window.windowID):\(Int(point.x)),\(Int(point.y)):\(dx),\(dy)") }
    }
    func typeText(window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool, shouldContinue: @escaping () -> String?) throws {
        var posted = false
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        if let point { lock.withLock { log.append("type_click:\(window.windowID):\(Int(point.x)),\(Int(point.y))") }; posted = true }
        for (idx, ch) in text.enumerated() {
            if let r = shouldContinue() { throw posted ? (LiveControlPartialExecutionError(r) as Error) : LiveControlRejectedError(r) }
            lock.withLock { log.append("type_char:\(ch)") }; posted = true
            lock.withLock { onTypeStep }?(idx)
        }
        if submit {
            if let r = shouldContinue() { throw posted ? (LiveControlPartialExecutionError(r) as Error) : LiveControlRejectedError(r) }
            lock.withLock { log.append("type_submit:\(window.windowID)") }
        }
    }
    func pressKey(window: LiveControlWindowInfo, combo: String, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        lock.withLock { log.append("key:\(window.windowID):\(combo)") }
    }
    func openApp(_ nameOrBundle: String) throws { lock.withLock { log.append("open_app:\(nameOrBundle)") } }
    func openURL(_ url: URL) throws { lock.withLock { log.append("open_url:\(url.absoluteString)") } }
}

private final class MockCursorSink: LiveControlCursorSink, @unchecked Sendable {
    private let lock = NSLock()
    var glides: [(point: CGPoint, kind: ActionOverlayKind)] = []
    var drags: [(from: CGPoint, to: CGPoint)] = []
    var resetCount = 0
    var cursor: CGPoint?
    var onReset: (() -> Void)?
    func glide(to point: CGPoint, kind: ActionOverlayKind, window _: LiveControlWindowInfo?) {
        lock.withLock { glides.append((point, kind)); cursor = point }
    }
    func drag(from: CGPoint, to: CGPoint, window _: LiveControlWindowInfo?) {
        lock.withLock { drags.append((from, to)); cursor = to }
    }
    func currentPoint() -> CGPoint? { lock.withLock { cursor } }
    func reset() {
        let cb = lock.withLock { resetCount += 1; cursor = nil; return onReset }
        cb?()
    }
}

private final class MockClock: LiveControlClock, @unchecked Sendable {
    private let lock = NSLock(); var currentMs: Int64 = 10_000; var sleptMs: [Int] = []
    private var nextRead: (() -> Void)?
    func onNextRead(_ callback: @escaping () -> Void) { lock.withLock { nextRead = callback } }
    func nowMs() -> Int64 {
        let callback = lock.withLock { let callback = nextRead; nextRead = nil; return callback }
        callback?()
        return lock.withLock { currentMs }
    }
    func sleep(ms: Int) async { lock.withLock { sleptMs.append(ms); currentMs += Int64(ms) } }
}

@MainActor
private final class StubRuntime: ModeRuntime {
    var onActivate: (() async throws -> Void)?
    func activate(payload _: SessionControl) async throws { if let onActivate { try await onActivate() } }
    func dispatch(args _: [String]) async -> DaemonResponse { .success("ok") }
    func deactivate() {}
}

private struct UnexpectedInputError: Error {}
private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock(); private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock(); private var opened = false; private var waiters: [CheckedContinuation<Void, Never>] = []
    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true; let w = waiters; waiters.removeAll(); return w
        }
        for c in pending { c.resume() }
    }
    func wait() async {
        await withCheckedContinuation { c in
            let ready = lock.withLock { () -> Bool in if opened { return true }; waiters.append(c); return false }
            if ready { c.resume() }
        }
    }
}

final class LiveControlExecutorTests: XCTestCase {
    private let slackWin = LiveControlWindowInfo(
        windowID: 101, pid: 4001, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap",
        bounds: CGRect(x: 100, y: 80, width: 1200, height: 800)
    )
    private let dummyFrame = LiveControlFrame(
        jpegData: Data([0xFF, 0xD8]), imageWidth: 1280, imageHeight: 800,
        captureTsMs: 5000, frameSeq: 1, displayID: 1, cropOriginPt: .zero, cropSizePt: .zero
    )

    private func makeHarness(
        secure: @escaping @Sendable () -> Bool = { false },
        leaseValid: @escaping @Sendable () -> Bool = { true },
        locked: @escaping @Sendable () -> Bool = { false },
        defaultCrop: String = "active_window", defaultMaxWidth: Int = 1280,
        axDiff: LiveControlAXDiff? = nil, seedObserved: Bool = true
    ) async -> (LiveControlExecutor, MockFrameSource, MockWindowResolver, MockAXSnapper, MockInputSink, MockCursorSink, MockClock) {
        let frames = MockFrameSource(); frames.frames = [dummyFrame]
        let windows = MockWindowResolver(); windows.active = slackWin; windows.windowsByID[slackWin.windowID] = slackWin
        let ax = MockAXSnapper(); let input = MockInputSink(); let cursor = MockCursorSink(); let clock = MockClock()
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: windows, axSnapper: ax, inputSink: input, cursorSink: cursor,
            clock: clock, isSecureInput: secure, isLeaseValid: leaseValid, isScreenLocked: locked, defaultCrop: defaultCrop, defaultMaxWidth: defaultMaxWidth,
            axMode: axDiff == nil ? .off : .snapshot, axDiff: axDiff
        )
        if seedObserved { _ = await exec.requestFrame(LiveControlFrameRequest()) }
        return (exec, frames, windows, ax, input, cursor, clock)
    }

    func testClickGlidesBeforePostingAtSnappedPoint() async throws {
        let provider = MockAXProvider()
        let bounds = CGRect(x: 200, y: 194, width: 24, height: 12)
        provider.handler = { _, _, _, _, _ in .elements([.init(key: .token("control"), role: "AXButton", frame: bounds)], truncated: false) }
        let diff = LiveControlAXDiff(provider: provider, schedule: { $0() })
        let (exec, _, _, ax, sink, cursor, _) = await makeHarness(axDiff: diff, seedObserved: false)
        guard case let .frame(frame) = await exec.requestFrame(.init()) else { return XCTFail() }
        let id = try XCTUnwrap(frame.ax?.upsert.first?.id)
        ax.directElement = .init(role: "AXButton", label: "Next", frame: bounds, interactive: true, windowID: 101)
        for (index, kind) in ["click", "double_click", "right_click", "click"].enumerated() {
            let hint: Any = index == 3 ? "stale" as Any : id
            sink.onClickBeforePress = {
                XCTAssertEqual(cursor.glides.count, index + 1)
                XCTAssertEqual(cursor.currentPoint(), CGPoint(x: 212, y: 200))
            }
            let reply = await LiveControlConnection.handleMessage([
                "op": "act", "action_id": "click-\(index)", "expected_frame_seq": 1, "expected_geom_gen": 1, "anchor_window_id": 101,
                "action": ["type": kind, "x": 200, "y": 200, "ax_id": hint]
            ], executor: exec).reply
            XCTAssertEqual(reply["outcome"] as? String, "posted")
        }
        XCTAssertEqual(sink.log, ["click:101:212,200:left:1/1", "click:101:212,200:left:1/2",
                                  "click:101:212,200:left:2/2", "click:101:212,200:right:1/1", "click:101:212,200:left:1/1"])
    }

    @MainActor
    func testLiveCursorAndRippleSharingFollowsOwnership() async throws {
        let cursor = DaemonCursor.shared
        let ripple = VirtualDesktopClickRipple.shared
        cursor.tearDown()
        defer { cursor.tearDown() }
        let adapter = LiveControlMacAdapters()
        adapter.isVirtualDesktopCursorActive = { false }
        let point = CGPoint(x: 320, y: 240)
        let kind = ActionOverlayKind.click(button: .left, clicks: 1)
        await adapter.scheduleCursor(to: point, kind: kind, window: slackWin)?.value
        let panel = try XCTUnwrap(NSApplication.shared.window(withWindowNumber: ripple.cursorWindowNumber))
        let number = ripple.emit(.click(button: .left, clicks: 1), at: point)
        let effect = try XCTUnwrap(NSApplication.shared.window(withWindowNumber: number))
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertEqual(effect.sharingType, .none)
        cursor.parkOnVirtualDesktop(displayID: CGMainDisplayID(), bounds: slackWin.bounds)
        XCTAssertEqual(panel.sharingType, .readOnly)
        XCTAssertEqual(effect.sharingType, .readOnly)
        await adapter.scheduleCursor(to: point, kind: kind, window: slackWin)?.value
        XCTAssertEqual(panel.sharingType, .none)
        await adapter.resetTask().value
        XCTAssertEqual(panel.sharingType, .readOnly)
    }

    func testMouseTakeoverOnlyDuringDispatch() async {
        let (exec, frames, _, _, input, _, _) = await makeHarness()
        let hub = LiveControlTakeoverHub.shared
        let token = hub.register { exec.triggerUserTakeover() }
        defer { hub.unregister(token) }
        func mouseDown() { LiveControlConnection.handleLocalInput(isEscapeKey: false, executor: exec) }
        mouseDown()
        XCTAssertFalse(exec.isUserTakenOver)
        input.onClickBeforePress = { XCTAssertTrue(exec.isActing) }
        frames.onCapture = { XCTAssertFalse(exec.isActing) }
        let action = LiveControlAction.click(x: 200, y: 200, button: .left, clicks: 1)
        let first = await exec.execute(act: .init(actionID: "first", action: action, expectedFrameSeq: 1, expectedGeomGen: 1, returnFrameAfterMs: 0))
        XCTAssertEqual(first.outcome, .posted)
        XCTAssertEqual(frames.graceWindows.count, 2)
        XCTAssertFalse(exec.isActing)
        let invalid = await exec.execute(act: .init(actionID: "invalid", action: .invalid("unsupported_action")))
        XCTAssertEqual(invalid.reason, "unsupported_action")
        XCTAssertFalse(exec.isActing)
        input.onClickBeforePress = mouseDown
        let interrupted = await exec.execute(act: .init(actionID: "second", action: action, expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(interrupted.reason, "user_takeover")
        XCTAssertTrue(exec.isUserTakenOver)
        XCTAssertFalse(exec.isActing)
        XCTAssertEqual(input.log.count, 1)
    }

    func testEscapeTakesOverIdleAndActiveSessions() async {
        let (idle, _, _, _, _, _, _) = await makeHarness()
        let (active, _, _, _, input, _, _) = await makeHarness()
        let hub = LiveControlTakeoverHub.shared
        let tokens = [idle, active].map { executor in hub.register { executor.triggerUserTakeover() } }
        defer { tokens.forEach(hub.unregister) }
        input.onClickBeforePress = { LiveControlConnection.handleLocalInput(isEscapeKey: true, executor: idle) }
        let result = await active.execute(act: .init(actionID: "esc", action: .click(x: 200, y: 200, button: .left, clicks: 1),
                                                     expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(result.reason, "user_takeover")
        XCTAssertTrue(idle.isUserTakenOver)
        XCTAssertTrue(active.isUserTakenOver)
        XCTAssertFalse(active.isActing)
    }

    func testOnlyUnsharedDaemonWindowsCanSkipCaptureCoverage() throws {
        let daemon = getpid(), vault = daemon + 1, comma = daemon + 2
        XCTAssertTrue(LiveControlPrivacyFilter.excludedPIDs().contains(daemon))
        let excluded: Set<pid_t> = [daemon, vault, comma]
        let privateRows: [[CFString: Any]] = excluded.map { [kCGWindowOwnerPID: $0, kCGWindowSharingState: 0] }
        let visible = LiveControlPrivacyFilter.onScreenExcludedPIDs(excluded, rows: privateRows)
        XCTAssertEqual(visible, [vault, comma])
        XCTAssertThrowsError(try LiveControlPrivacyFilter.requireCoverage(of: visible, by: [comma]))
        XCTAssertThrowsError(try LiveControlPrivacyFilter.requireCoverage(of: visible, by: [vault]))
        XCTAssertNoThrow(try LiveControlPrivacyFilter.requireCoverage(of: visible, by: [vault, comma]))
        for row: [CFString: Any] in [
            [kCGWindowOwnerPID: daemon, kCGWindowSharingState: 1], [kCGWindowOwnerPID: daemon],
            [kCGWindowOwnerPID: daemon, kCGWindowSharingState: false], [kCGWindowOwnerPID: daemon, kCGWindowSharingState: 1 << 32],
        ] {
            XCTAssertEqual(LiveControlPrivacyFilter.onScreenExcludedPIDs(excluded, rows: privateRows + [row]), excluded)
        }
    }

    func testSettledFrameStartsAXAfterCapture() async throws {
        let events = LockedBox<[String]>([]), provider = MockAXProvider()
        provider.handler = { _, _, _, _, _ in
            events.set(events.get() + ["ax_scan_start"])
            return .elements([], truncated: false)
        }
        let diff = LiveControlAXDiff(provider: provider, schedule: { $0() })
        let (exec, frames, _, _, _, _, clock) = await makeHarness(axDiff: diff)
        frames.captureClockMs = 3000
        frames.frames = [.init(jpegData: Data(), imageWidth: 32, imageHeight: 32, captureTsMs: 3015,
                               frameSeq: 2, cropOriginPt: .zero, cropSizePt: slackWin.bounds.size)]
        frames.onCapture = { events.set(events.get() + ["capture_done"]) }
        events.set([])
        let result = await exec.execute(act: .init(actionID: "settle", action: .click(x: 200, y: 200, button: .left, clicks: 1),
                                                   expectedFrameSeq: 1, expectedGeomGen: 1, returnFrameAfterMs: 80))
        XCTAssertEqual(result.nextFrame?.captureTsMs, 3015)
        XCTAssertEqual(result.postActionTsMs, 3000)
        XCTAssertEqual(frames.graceWindows, [0, 80])
        XCTAssertEqual(events.get(), ["capture_done", "ax_scan_start"])
        XCTAssertEqual(clock.sleptMs, [])
    }

    func testSettledFrameAcceptsDisplayFallbackForUnchangedEdgeCrop() async throws {
        let (exec, frames, windows, _, _, _, _) = await makeHarness(seedObserved: false)
        let display = CGRect(x: 0, y: 0, width: 5120, height: 2880)
        let window = LiveControlWindowInfo(windowID: 104, pid: 4002, appName: "Editor", bundleID: "",
                                           bounds: CGRect(x: 5119, y: 100, width: 800, height: 600))
        windows.displayRect = display
        windows.active = window
        frames.captureClockMs = 5000
        frames.frames = [1, 2].map { seq in
            .init(jpegData: Data(), imageWidth: 1280, imageHeight: 720, captureTsMs: 5000 + Int64(seq),
                  frameSeq: seq, cropOriginPt: .zero, cropSizePt: .zero)
        }
        frames.effectiveCrop = { crop in
            XCTAssertEqual(crop, window.bounds.intersection(display))
            return LiveControlSCKFrameSource.CaptureGeometry(displayID: 1, displayFrame: display, cropRect: crop, maxWidth: 1280).effectiveRect
        }
        let receipt = await exec.execute(act: .init(actionID: "edge-crop", action: .wait(ms: 0), returnFrameAfterMs: 80))
        XCTAssertEqual(frames.graceWindows, [80])
        let frame = try XCTUnwrap(receipt.nextFrame)
        XCTAssertEqual(frame.frameSeq, 1)
        XCTAssertEqual(frame.activeWindow, window)
        XCTAssertEqual(CGRect(origin: frame.cropOriginPt, size: frame.cropSizePt), display)
    }

    func testSettledFrameRefreshesWindowCropAndVisiblePopupsAfterAction() async throws {
        let doc = LiveControlWindowInfo(windowID: 104, pid: 4002, appName: "Editor", bundleID: "", bounds: CGRect(x: 200, y: 150, width: 800, height: 600))
        let menu = LiveControlWindowInfo(windowID: 105, pid: doc.pid, appName: doc.appName, bundleID: "", bounds: CGRect(x: 230, y: 170, width: 90, height: 60), windowLayer: 1)
        for target in [doc, nil] {
            let scans = LockedBox<[Int]>([]), provider = MockAXProvider()
            provider.handler = { win, _, _, _, _ in
                scans.set(scans.get() + [win.windowID])
                return .elements([.init(key: .token("b"), role: "button", frame: win.bounds)], truncated: false)
            }
            let diff = LiveControlAXDiff(provider: provider, schedule: { $0() })
            let (exec, frames, windows, _, input, _, _) = await makeHarness(axDiff: diff, seedObserved: false)
            windows.displayRect = CGRect(x: 0, y: 0, width: 3840, height: 2160)
            windows.windowsByID[doc.windowID] = doc
            windows.windowsByID[menu.windowID] = menu
            guard case let .frame(before) = await exec.requestFrame(.init()) else { return XCTFail() }
            frames.captureClockMs = 5000
            frames.frames = [2, 3].map { seq in
                .init(jpegData: Data(), imageWidth: 32, imageHeight: 32, captureTsMs: 5000 + Int64(seq), frameSeq: seq, cropOriginPt: .zero, cropSizePt: .zero)
            }
            frames.onCapture = {
                windows.active = target
                windows.visible = target.map { frames.graceWindows.last == 80 ? [menu, $0] : [$0] } ?? []
            }
            let receipt = await exec.execute(act: .init(actionID: "switch", action: .click(x: 190, y: 180, button: .left, clicks: 1),
                                                        expectedFrameSeq: before.frameSeq, expectedGeomGen: before.geomGen, returnFrameAfterMs: 80))
            let frame = try XCTUnwrap(receipt.nextFrame)
            XCTAssertEqual(frame.activeWindow, target)
            XCTAssertEqual(CGRect(origin: frame.cropOriginPt, size: frame.cropSizePt), target?.bounds ?? windows.displayRect)
            XCTAssertGreaterThan(frame.geomGen, before.geomGen)
            XCTAssertEqual(frame.frameSeq, 3)
            XCTAssertEqual(frames.graceWindows, [0, 80, 0])
            XCTAssertEqual(frames.capturedMinSeq, [nil, 2, 3])
            XCTAssertEqual(frames.capturedMinTs.suffix(2), [5000, 5002])
            XCTAssertEqual(frame.ax?.mode, target == nil ? .clear : .full)
            XCTAssertEqual(scans.get(), target.map { [slackWin.windowID, $0.windowID] } ?? [slackWin.windowID])
            windows.hitAt = { _ in target == nil ? .none : .window(menu) }
            input.log.removeAll()
            let follow = await exec.execute(act: .init(actionID: "follow", action: .click(x: 240, y: 185, button: .left, clicks: 1),
                                                       expectedFrameSeq: frame.frameSeq, expectedGeomGen: frame.geomGen, anchorWindowID: target?.windowID))
            XCTAssertEqual(follow.outcome, target == nil ? .rejected : .posted)
            XCTAssertEqual(input.log, target == nil ? [] : ["click:105:240,185:left:1/1"])
        }
    }

    func testActionExcludesAlreadyDeliveredStreamFramesAtSameTimestamp() async throws {
        let (exec, frames, _, _, _, _, _) = await makeHarness()
        frames.captureClockMs = 2002
        frames.latestFrameSeq = 4
        frames.frames = [4, 5].map { seq in
            .init(jpegData: Data(), imageWidth: 32, imageHeight: 32, captureTsMs: 2002, frameSeq: seq, cropOriginPt: .zero, cropSizePt: .zero)
        }
        let result = await exec.execute(act: .init(actionID: "seq", action: .wait(ms: 0), returnFrameAfterMs: 80))
        XCTAssertEqual(result.nextFrame?.frameSeq, 5)
        XCTAssertEqual(frames.capturedMinSeq.last!, 5)
    }

    func testStillReplacesPreActionFrameWithLaterPredictedTimestamp() async throws {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        let buffer = LockedBox(try XCTUnwrap(pixel))
        let sb = try sampleAtOneSecond()
        let ticks = UInt64(2_012_000_000) * UInt64(HostClock.timebase.denom) / UInt64(HostClock.timebase.numer)
        let receivedAt = try XCTUnwrap(LiveControlSCKFrameSource.sampleTsMs(sb, displayTime: ticks, nowMs: 2000, slept: 0))
        XCTAssertEqual(receivedAt, 2000)
        let bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
        let geometry = LiveControlSCKFrameSource.CaptureGeometry(displayID: 1, displayFrame: bounds, cropRect: bounds, maxWidth: 16)
        for stillTs: Int64 in [2000, 2014] {
            let source = LiveControlSCKFrameSource { _, _ in (buffer.get(), stillTs) }
            source.recordSample(status: .complete, buffer: buffer.get(), tsMs: receivedAt)
            XCTAssertEqual(source.latestFrameSeq, 1)
            let result = try await source.encodeOutcome(.idleAt(2080), geometry: geometry, quality: 0.75, minSeq: 2, minTsMs: 2000, requireComplete: true)
            XCTAssertEqual(result.frameSeq, 2)
            XCTAssertEqual(result.captureTsMs, stillTs)
            XCTAssertEqual(source.latestFrameSeq, 2)
        }
    }

    func testActionUsesStillCaptureBudgetForItsNextFrame() async {
        let (exec, frames, _, _, _, _, _) = await makeHarness()
        _ = await exec.execute(act: .init(actionID: "piggyback-budget", action: .wait(ms: 0), returnFrameAfterMs: 0))
        XCTAssertEqual(frames.capturedTimeouts, [250, 220])
    }

    func testHotFrameKeepsAXThatFinishesDuringCollection() async {
        let frames = MockFrameSource(), windows = MockWindowResolver(), clock = MockClock()
        let scheduled = LockedBox<(@Sendable () -> Void)?>(nil), provider = MockAXProvider()
        frames.frames = [dummyFrame]; windows.active = slackWin
        let control = LiveControlAXRawElement(key: .token("ok"), role: "AXButton", frame: slackWin.bounds)
        provider.handler = { _, _, _, _, _ in .elements([control], truncated: false) }
        frames.onCapture = { clock.onNextRead { scheduled.get()?() } }
        let diff = LiveControlAXDiff(provider: provider, clock: clock, schedule: { scheduled.set($0) })
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: windows, axSnapper: MockAXSnapper(), inputSink: MockInputSink(),
            cursorSink: MockCursorSink(), clock: clock, isScreenLocked: { false }, axMode: .snapshot, axDiff: diff
        )
        guard case let .frame(frame) = await exec.requestFrame(.init()) else { return XCTFail() }
        XCTAssertEqual(frame.ax?.upsert.map(\.role), ["button"])
    }

    func testDisplayFrameWithoutActiveWindowCannotTargetAnUnobservedWindow() async {
        let (exec, _, windows, _, input, _, _) = await makeHarness(seedObserved: false)
        windows.active = nil
        guard case let .frame(frame) = await exec.requestFrame(.init(crop: "display")) else { return XCTFail() }
        windows.active = slackWin
        let result = await exec.execute(act: .init(
            actionID: "visible-window", action: .click(x: 200, y: 200, button: .left, clicks: 1),
            expectedFrameSeq: frame.frameSeq, expectedGeomGen: frame.geomGen
        ))
        XCTAssertEqual(result.reason, "stale_target")
        XCTAssertTrue(input.log.isEmpty)
    }

    func testCaptureConfigUsesBackingScaleAndSplitsStillBudget() {
        let display = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let crop = CGRect(x: -1337, y: 101, width: 301, height: 199)
        let standard = LiveControlSCKFrameSource.CaptureGeometry(displayID: 1, displayFrame: display, cropRect: crop, maxWidth: 1280, displayBackingScale: 1)
        let retina = LiveControlSCKFrameSource.CaptureGeometry(displayID: 1, displayFrame: display, cropRect: crop, maxWidth: 1280)
        let config = LiveControlSCKFrameSource.makeStreamConfiguration(for: standard)
        XCTAssertEqual(config.sourceRect, CGRect(x: 103, y: 101, width: 301, height: 199))
        XCTAssertEqual(config.width, 300); XCTAssertEqual(config.height, 198)
        XCTAssertEqual(retina.pixelWidth, 602); XCTAssertEqual(retina.pixelHeight, 398)
        XCTAssertTrue(config.scalesToFit); XCTAssertFalse(config.preservesAspectRatio)
        XCTAssertEqual(config.minimumFrameInterval, CMTime(value: 1, timescale: 60))
        XCTAssertEqual(LiveControlSCKFrameSource.streamWaitBudget(180, idleGraceMs: 100), 70)
        XCTAssertEqual(LiveControlSCKFrameSource.streamWaitBudget(500, idleGraceMs: 80), 80)
        XCTAssertEqual(
            [59, 60, 124, 125, 130, 135, 150, 160, 250, 500].map { LiveControlSCKFrameSource.streamWaitBudget($0, idleGraceMs: 0) },
            [59, 15, 15, 15, 20, 25, 25, 25, 25, 25]
        )
    }

    func testWarmUpUsesDefaultCropAndStopsWithExecutor() async {
        let (exec, frames, windows, _, _, _, _) = await makeHarness(defaultMaxWidth: 1500, seedObserved: false)
        windows.displayRect.size.width = 1920
        let entered = AsyncGate(), release = AsyncGate()
        frames.onWarmUp = { entered.open(); await release.wait() }
        let warm = Task { await exec.warmUp() }
        await entered.wait()
        XCTAssertEqual(frames.warmed.first?.0, slackWin.bounds)
        XCTAssertEqual(frames.warmed.first?.1, 1500)
        XCTAssertTrue(frames.capturedMaxWidths.isEmpty)
        exec.stop()
        release.open()
        await warm.value
        await exec.warmUp()
        XCTAssertEqual(frames.warmed.count, 1)
        XCTAssertEqual(frames.stopCount, 1)
    }

    func testWindowHitUsesZOrderAndDoesNotSeeThroughVault() {
        let point = CGPoint(x: 200, y: 200), screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let popup = LiveControlWindowInfo(windowID: 204, pid: slackWin.pid, appName: "Slack", bundleID: slackWin.bundleID, bounds: slackWin.bounds, windowLayer: 101)
        let ghost = LiveControlWindowInfo(windowID: 205, pid: 2, appName: "Ghost", bundleID: "", bounds: CGRect(origin: point, size: CGSize(width: 39, height: 40)))
        let notice = LiveControlWindowInfo(windowID: 206, pid: 3, appName: "Notification Center", bundleID: "com.apple.notificationcenterui", bounds: screen, windowLayer: 21)
        let dock = LiveControlWindowInfo(windowID: 10, pid: 7, appName: "Dock", bundleID: "com.apple.dock", bounds: screen, windowLayer: 20)
        let vault = LiveControlWindowInfo(windowID: 207, pid: 4, appName: "1Password", bundleID: "com.1password", bounds: CGRect(origin: point, size: CGSize(width: 8, height: 8)), windowLayer: 1000)
        let own = LiveControlWindowInfo(windowID: 208, pid: 5, appName: "Comma", bundleID: "surf.comma", bounds: screen)
        let overlay = LiveControlWindowInfo(windowID: 209, pid: 6, appName: "Overlay", bundleID: "", bounds: screen)
        func resolve(_ windows: [LiveControlMacAdapters.WindowRow]?, frontmost: String? = nil) -> LiveControlWindowHit {
            LiveControlMacAdapters.resolveWindowAt(point: point, frontmostBundleID: nil, frontmostName: frontmost, windows: windows)
        }
        let background: [LiveControlMacAdapters.WindowRow] = [(notice, 1, false), (ghost, 1, true), (own, 1, true), (overlay, 0, true)]
        XCTAssertEqual(resolve(background + [(slackWin, 1, true)]), .window(slackWin))
        XCTAssertEqual(resolve([(dock, 1, false), (slackWin, 1, true)]), .window(slackWin))
        XCTAssertEqual(resolve([(dock, 1, false), (vault, 1, false), (slackWin, 1, true)]), .blockedVault)
        XCTAssertEqual(resolve(background + [(popup, 1, true), (slackWin, 1, true)]), .window(popup))
        XCTAssertEqual(resolve([(notice, 1, false), (vault, 1, false), (slackWin, 1, true)]), .blockedVault)
        XCTAssertEqual(resolve([(slackWin, 1, true), (vault, 1, false)]), .blockedVault)
        XCTAssertEqual(resolve(background, frontmost: "1Password"), .blockedVault)
        XCTAssertEqual(resolve(nil), .blockedVault)
    }

    func testObservedWindowDriftDoesNotRetargetToNewlyExposedTerminal() async {
        let (exec, _, windows, _, input, _, _) = await makeHarness(seedObserved: false)
        let terminal = LiveControlWindowInfo(windowID: 202, pid: 4002, appName: "Terminal", bundleID: "com.apple.Terminal", bounds: slackWin.bounds)
        windows.visible = [slackWin, terminal]
        guard case let .frame(frame) = await exec.requestFrame(.init()) else { return XCTFail() }
        let moved = LiveControlWindowInfo(windowID: 101, pid: slackWin.pid, appName: "Slack", bundleID: slackWin.bundleID, bounds: slackWin.bounds.offsetBy(dx: 120, dy: 0))
        windows.windowsByID = [moved.windowID: moved, terminal.windowID: terminal]
        windows.hitAt = { moved.bounds.contains($0) ? .window(moved) : .window(terminal) }
        let click = await exec.execute(act: .init(actionID: "drift", action: .click(x: 170, y: 200, button: .left, clicks: 1),
                                                   expectedFrameSeq: frame.frameSeq, expectedGeomGen: frame.geomGen, anchorWindowID: slackWin.windowID))
        XCTAssertEqual(click.outcome, .posted)
        XCTAssertEqual(input.log, ["click:101:290,200:left:1/1"])
    }

    func testUnobservedOccluderAndLostAnchorRejectWithoutPosting() async {
        let (exec, _, windows, _, input, _, _) = await makeHarness(seedObserved: false)
        guard case let .frame(frame) = await exec.requestFrame(.init()) else { return XCTFail() }
        let terminal = LiveControlWindowInfo(windowID: 202, pid: 4002, appName: "Terminal", bundleID: "com.apple.Terminal", bounds: slackWin.bounds)
        windows.active = terminal
        windows.hitAt = { _ in .window(terminal) }
        let click = LiveControlAction.click(x: 200, y: 200, button: .left, clicks: 1)
        func act(_ id: String, _ action: LiveControlAction) async -> LiveControlActionReceipt {
            await exec.execute(act: .init(actionID: id, action: action, expectedFrameSeq: frame.frameSeq,
                                          expectedGeomGen: frame.geomGen, anchorWindowID: slackWin.windowID))
        }
        let occluded = await act("occluded", click)
        XCTAssertEqual(occluded.reason, "stale_target")
        windows.windowsByID.removeValue(forKey: slackWin.windowID)
        let closed = await act("closed", click)
        XCTAssertEqual(closed.reason, "stale_target")
        let key = await act("key", .key("return"))
        XCTAssertEqual(key.reason, "stale_target")
        let type = await act("type", .type(x: nil, y: nil, text: "hello", submit: false))
        XCTAssertEqual(type.reason, "stale_target")
        XCTAssertTrue(input.log.isEmpty)
    }

    func testFirstFrameReusesWarmCaptureOnlyForTheSameVisibleWindows() async {
        for changed in [false, true] {
            let (exec, frames, windows, _, _, _, _) = await makeHarness(seedObserved: false)
            frames.captureClockMs = 5_099
            frames.frames.append(.init(jpegData: dummyFrame.jpegData, imageWidth: 1280, imageHeight: 800,
                                       captureTsMs: 5_100, frameSeq: 2, displayID: 1, cropOriginPt: .zero, cropSizePt: .zero))
            windows.visible = [] // The resolver reports the active window separately.
            await exec.warmUp()
            if changed {
                windows.visible = [.init(windowID: 303, pid: slackWin.pid, appName: "Slack", bundleID: slackWin.bundleID,
                                         bounds: slackWin.bounds, windowLayer: 101)]
            }
            guard case let .frame(first) = await exec.requestFrame(.init()) else { return XCTFail() }
            XCTAssertEqual(first.frameSeq, changed ? 2 : 1)
            XCTAssertEqual(frames.capturedMinTs, [changed ? 5_100 : nil])
        }
    }

    private func assertFreshCapture(_ exec: LiveControlExecutor, _ frames: MockFrameSource, file: StaticString = #filePath, line: UInt = #line) async {
        frames.captureClockMs = 5_099
        frames.frames.append(.init(jpegData: dummyFrame.jpegData, imageWidth: 1280, imageHeight: 800,
                                   captureTsMs: 5_100, frameSeq: 2, displayID: 1, cropOriginPt: .zero, cropSizePt: .zero))
        guard case let .frame(frame) = await exec.requestFrame(.init()) else { return XCTFail(file: file, line: line) }
        XCTAssertEqual(frame.frameSeq, 2, file: file, line: line)
        XCTAssertEqual(frames.capturedMinTs.last ?? nil, 5_100, file: file, line: line)
    }

    func testLateWarmUpCannotRelabelCachedFrameAfterFailedCapture() async {
        let (exec, frames, windows, _, _, _, _) = await makeHarness(seedObserved: false)
        frames.captureClockMs = 5_099
        let first = await exec.requestFrame(.init())
        XCTAssertEqual(first, .rejected(reason: "capture_failed"))
        windows.visible = [.init(windowID: 303, pid: slackWin.pid, appName: "Slack", bundleID: slackWin.bundleID,
                                 bounds: slackWin.bounds, windowLayer: 101), slackWin]
        await exec.warmUp()
        XCTAssertTrue(frames.warmed.isEmpty)
        await assertFreshCapture(exec, frames)
    }

    func testRepeatedWarmUpCannotReplaceTheOriginalWindowList() async {
        let (exec, frames, windows, _, _, _, _) = await makeHarness(seedObserved: false)
        await exec.warmUp()
        windows.active = nil
        await exec.warmUp()
        XCTAssertEqual(frames.warmed.count, 1)
        await assertFreshCapture(exec, frames)
    }

    func testWarmUpIsConsumedEvenWhenFirstCaptureFails() async {
        let (exec, frames, _, _, _, _, _) = await makeHarness(seedObserved: false)
        await exec.warmUp()
        let first = await exec.requestFrame(.init(minFrameSeq: 2))
        XCTAssertEqual(first, .rejected(reason: "capture_failed"))
        await assertFreshCapture(exec, frames)
    }

    func testWarmUpDiscardsCaptureIfWindowListChangesAndThenReverts() async {
        let (exec, frames, windows, _, _, _, _) = await makeHarness(seedObserved: false)
        frames.onWarmUp = { windows.active = nil }
        await exec.warmUp()
        windows.active = slackWin
        await assertFreshCapture(exec, frames)
    }

    func testChangedWindowInventoryWaitsForANewerFrameThanTheCache() async {
        let (exec, frames, windows, _, _, _, _) = await makeHarness(seedObserved: false)
        func frame(_ seq: UInt64, at time: Int64) -> LiveControlFrame {
            .init(jpegData: dummyFrame.jpegData, imageWidth: 1280, imageHeight: 800, captureTsMs: time, frameSeq: seq,
                  displayID: 1, cropOriginPt: .zero, cropSizePt: .zero)
        }
        frames.captureClockMs = 5_099
        let fresh = frame(2, at: 5_100)
        frames.frames = [dummyFrame, fresh]
        guard case let .frame(first) = await exec.requestFrame(.init()) else { return XCTFail() }
        XCTAssertEqual(first.frameSeq, 2)
        frames.captureClockMs = 5_299; frames.frames = [fresh]
        guard case let .frame(reused) = await exec.requestFrame(.init()) else { return XCTFail() }
        XCTAssertEqual(reused.frameSeq, first.frameSeq)
        windows.visible = [.init(windowID: 303, pid: slackWin.pid, appName: "Slack", bundleID: slackWin.bundleID, bounds: slackWin.bounds, windowLayer: 101), slackWin]
        frames.frames.append(frame(3, at: 5_300))
        guard case let .frame(changed) = await exec.requestFrame(.init()) else { return XCTFail() }
        XCTAssertEqual(changed.frameSeq, 3)
        XCTAssertEqual(frames.capturedMinTs, [5_100, nil, 5_300])
    }

    func testObservedSecondWindowIsHitUsingItsOwnDrift() async {
        let (exec, _, windows, _, input, _, _) = await makeHarness(seedObserved: false)
        let bounds = CGRect(x: 25, y: 25, width: 60, height: 250)
        let terminal = LiveControlWindowInfo(windowID: 202, pid: 4002, appName: "Terminal", bundleID: "com.apple.Terminal", bounds: bounds)
        windows.visible = [slackWin, terminal]
        guard case let .frame(frame) = await exec.requestFrame(.init()) else { return XCTFail() }
        let moved = LiveControlWindowInfo(windowID: 202, pid: 4002, appName: "Terminal", bundleID: "com.apple.Terminal", bounds: bounds.offsetBy(dx: 10, dy: 0))
        windows.windowsByID[moved.windowID] = moved
        windows.hitAt = { moved.bounds.contains($0) ? .window(moved) : .none }
        let result = await exec.execute(act: .init(actionID: "second-window", action: .click(x: 30, y: 100, button: .left, clicks: 1),
                                                    expectedFrameSeq: frame.frameSeq, expectedGeomGen: frame.geomGen, anchorWindowID: slackWin.windowID))
        XCTAssertEqual(result.outcome, .posted)
        XCTAssertEqual(input.log, ["click:202:40,100:left:1/1"])
    }

    func testPopupClickSkipsOffscreenPrimer() throws {
        let win = LiveControlWindowInfo(windowID: 204, pid: getpid(), appName: "Demo", bundleID: "", bounds: slackWin.bounds, windowLayer: 101)
        var mouse = LiveControlMacAdapters().mouse(win, { nil }, .init())
        XCTAssertEqual(mouse.windowLayer, 101)
        XCTAssertTrue(mouse.isFrontmostFocused?() == true)
        XCTAssertTrue(mouse.skipPrimerWhenFrontmostFocused)
        var events: [CGEvent] = []
        mouse.eventSink = { events.append($0) }
        let local = CGPoint(x: 25, y: 35)
        let screen = axScreenPoint(fromWindowLocal: Point(local), windowFrame: win.bounds).cgPoint
        try mouse.click(at: local)
        XCTAssertEqual(events.map { $0.type }, [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(events.map { $0.location }, [screen, screen])
        let windowNumber = try XCTUnwrap(CGEventField(rawValue: 91))
        XCTAssertEqual(events.map { $0.getIntegerValueField(windowNumber) }, [Int64(win.windowID), Int64(win.windowID)])
    }

    func testPopupActionsUseObservedCropAndProtectDragDestination() async {
        let (exec, _, windows, ax, input, _, _) = await makeHarness(seedObserved: false)
        let popup = LiveControlWindowInfo(windowID: 204, pid: slackWin.pid, appName: "Slack", bundleID: slackWin.bundleID, bounds: slackWin.bounds, windowLayer: 101)
        windows.visible = [popup, slackWin]
        windows.windowsByID[popup.windowID] = popup
        windows.hitAt = { $0.x == 300 ? .blockedVault : .window(popup) }
        ax.directElement = .init(role: "AXMenuItem", label: "", frame: CGRect(x: 199, y: 198, width: 10, height: 10), interactive: true, windowID: 204)
        guard case let .frame(frame) = await exec.requestFrame(.init(zoomRect: CGRect(x: 170, y: 170, width: 200, height: 200))) else { return XCTFail() }
        func act(_ id: String, _ action: LiveControlAction) async -> LiveControlActionReceipt {
            await exec.execute(act: .init(actionID: id, action: action, expectedFrameSeq: frame.frameSeq, expectedGeomGen: frame.geomGen, anchorWindowID: 101))
        }
        let click = await act("popup", .click(x: 200, y: 200, button: .left, clicks: 1))
        XCTAssertEqual(click.snappedAX?.pt, CGPoint(x: 204, y: 203))
        let scroll = await act("popup-scroll", .scroll(x: 210, y: 200, dx: 0, dy: 10))
        XCTAssertEqual(scroll.outcome, .posted)
        let type = await act("popup-type", .type(x: 200, y: 200, text: "a", submit: false))
        XCTAssertEqual(type.outcome, .posted)
        let unseen = await act("off-crop", .click(x: 400, y: 200, button: .left, clicks: 1))
        XCTAssertEqual(unseen.reason, "stale_target")
        let vault = await act("vault", .click(x: 300, y: 200, button: .left, clicks: 1))
        XCTAssertEqual(vault.reason, "permission_denied")
        let drag = await act("vault-drop", .drag(x: 200, y: 200, x2: 300, y2: 200))
        XCTAssertEqual(drag.reason, "permission_denied")
        XCTAssertEqual(input.log, ["click:204:204,203:left:1/1", "scroll:204:210,200:0,10", "type_click:204:204,203", "type_char:a"])
    }

    func testOpenAppResolvesFinderAliasAndDeniesSettingsAlias() {
        let adapter = LiveControlMacAdapters()
        XCTAssertThrowsError(try adapter.openApp("访达", shouldContinue: { "user_takeover" })) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "user_takeover")
        }
        XCTAssertThrowsError(try adapter.openApp("设置", shouldContinue: { "user_takeover" })) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "permission_denied")
        }
    }

    func testAXTraversalReachesDeepAndWideControls() {
        struct Node { let id: Int; let children: [Node] }
        let nested = (0..<10).reversed().reduce(Node(id: 10, children: [])) { Node(id: $1, children: [$0]) }
        let root = Node(id: -1, children: [nested] + (11...29).map { Node(id: $0, children: []) })
        let result = LiveControlMacAXProvider.walkBoundedBFS(root: root, inspect: { node in
            guard node.id == 10 || node.id == 29 else { return (nil, false) }
            return (.init(key: .token(String(node.id)), role: "button", frame: self.slackWin.bounds), false)
        }, children: { $0.children })
        guard case let .elements(elements, truncated) = result else { return XCTFail() }
        XCTAssertEqual(elements.map { $0.key }, [.token("29"), .token("10")])
        XCTAssertFalse(truncated)
    }

    // B6: Privacy filter aligned with ProactivitySensorCore
    func testPrivacyFilterExcludesCommaAndPasswordManagersButKeepsNormalApps() {
        let excluded: [(String?, String?)] = [
            ("surf.comma.desktop", "Comma"), ("com.comma.helper", "Helper"), (nil, "QuickChatHost"),
            (nil, "NotchHost"), (nil, "CommaMenuBarHost"), (nil, "Comma Quick Chat"), (nil, "Comma Computer Use"),
            ("com.apple.securityagent", nil), ("TEAM.com.1password.helper", nil), ("TEAM.com.agilebits.onepassword7", nil),
            (nil, "CommaComputerUseDaemon"), (nil, "ProactiveFileCardHost"), ("com.1password.1password", "1Password"),
            ("com.agilebits.onepassword7", "1Password"), ("com.bitwarden.desktop", "Bitwarden"),
            ("com.apple.Passwords", "Passwords"), ("com.apple.keychainaccess", "Keychain Access"),
            ("com.apple.systempreferences", "System Settings"), ("com.apple.Settings", "Settings"),
            ("com.lastpass.LastPass", "LastPass"), ("com.dashlane.Dashlane", "Dashlane"), ("org.keepassxc.keepassxc", "KeePassXC"),
        ]
        for (bid, name) in excluded { XCTAssertTrue(LiveControlPrivacyFilter.shouldExclude(bundleID: bid, appName: name)) }
        for (bid, name) in [("com.tinyspeck.slackmacgap", "Slack"), ("company.thebrowser.Browser", "Arc")] {
            XCTAssertFalse(LiveControlPrivacyFilter.shouldExclude(bundleID: bid, appName: name))
        }
    }

    func testCaptureClipsToNegativeOriginDisplayAndReportsGlobalCoordinates() {
        let display = CGRect(x: -1920, y: -100, width: 1920, height: 1080)
        func geometry(_ crop: CGRect) -> LiveControlSCKFrameSource.CaptureGeometry {
            .init(displayID: 2, displayFrame: display, cropRect: crop, maxWidth: 1280)
        }
        let crop = geometry(CGRect(x: -800, y: -150, width: 1200, height: 550))
        XCTAssertEqual(crop.effectiveRect, CGRect(x: -800, y: -100, width: 800, height: 500))
        XCTAssertEqual(crop.sourceRect, CGRect(x: 1120, y: 0, width: 800, height: 500))
        XCTAssertEqual(crop.pixelWidth, 1280)
        XCTAssertEqual(crop.pixelHeight, 800)
        for rect in [CGRect.zero, CGRect(x: 20, y: 20, width: 80, height: 80), CGRect(x: -1, y: 0, width: 100, height: 40)] {
            XCTAssertEqual(geometry(rect).effectiveRect, display)
            XCTAssertEqual(geometry(rect).sourceRect, CGRect(origin: .zero, size: display.size))
        }
    }

    func testStreamTransitionsUseEffectiveGeometryAndExcludedProcesses() {
        typealias Source = LiveControlSCKFrameSource
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let full = Source.CaptureGeometry(displayID: 1, displayFrame: display, cropRect: .zero, maxWidth: 960)
        func plan(_ current: Source.CaptureGeometry?, _ pids: Set<pid_t> = [10], visible: Set<pid_t> = []) -> Source.StreamAction {
            Source.planStreamTransition(current: current, next: full, currentPIDs: [10], checkedPIDs: [10], excludedPIDs: pids, onScreenExcludedPIDs: visible)
        }
        XCTAssertEqual(plan(nil), .rebuild)
        XCTAssertEqual(plan(.init(displayID: 1, displayFrame: display, cropRect: display, maxWidth: 960)), .reuse)
        XCTAssertEqual(plan(full, [10, 20]), .updateFilter)
        XCTAssertEqual(plan(full, []), .updateFilter)
        XCTAssertEqual(plan(.init(displayID: 2, displayFrame: display, cropRect: display, maxWidth: 960)), .rebuild)
        XCTAssertEqual(plan(.init(displayID: 1, displayFrame: display.insetBy(dx: -5, dy: 0), cropRect: display, maxWidth: 960)), .rebuild)
        let cropped = Source.CaptureGeometry(displayID: 1, displayFrame: display, cropRect: display.insetBy(dx: 5, dy: 0), maxWidth: 960)
        let wider = Source.CaptureGeometry(displayID: 1, displayFrame: display, cropRect: display, maxWidth: 1280)
        XCTAssertEqual(plan(cropped), .updateConfig)
        XCTAssertEqual(plan(wider), .updateConfig)
        XCTAssertEqual(plan(cropped, [10, 20]), .rebuild)
        XCTAssertEqual(plan(wider, []), .rebuild)
        XCTAssertEqual(plan(cropped, [10], visible: [10, 20]), .rebuild)
    }

    func testInPlaceConfigUpdateDiscardsStaleFrameAndAdvancesGenAndValidFrom() async throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        let source = LiveControlSCKFrameSource { _, _ in throw LiveControlRejectedError("capture_failed") }
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let nextGeometry = LiveControlSCKFrameSource.CaptureGeometry(
            displayID: 1, displayFrame: display, cropRect: CGRect(x: 40, y: 50, width: 600, height: 400), maxWidth: 1280
        )
        source.recordSample(status: .complete, buffer: buffer, tsMs: .max)
        let beforeValidFrom = source.filterValidFromMs
        let newCfg = SCStreamConfiguration()
        let gen = try await source.applyInPlaceConfigUpdate(newCfg, to: nil, geometry: nextGeometry)
        XCTAssertEqual(gen, 1)
        XCTAssertGreaterThan(source.filterValidFromMs, beforeValidFrom)
        XCTAssertEqual(source.currentGeometry, nextGeometry)
        XCTAssertTrue(source.activeCfg === newCfg)
        // Old frame from gen 0 must be discarded and never returned for gen 1 (activeFilter is nil so timeout throws)
        XCTAssertThrowsError(try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: gen, deadline: .now())) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "capture_failed")
        }
        // Frame stamped before filterValidFromMs must not satisfy minTsMs = filterValidFromMs
        source.recordSample(status: .complete, buffer: buffer, tsMs: source.filterValidFromMs - 1)
        XCTAssertThrowsError(try source.waitForFrame(minSeq: nil, minTsMs: source.filterValidFromMs, expectedGen: gen, deadline: .now())) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "capture_failed")
        }
        // Fresh frame at >= filterValidFromMs under gen 1 succeeds
        source.recordSample(status: .complete, buffer: buffer, tsMs: source.filterValidFromMs)
        guard case let .complete(fresh) = try source.waitForFrame(minSeq: nil, minTsMs: source.filterValidFromMs, expectedGen: gen, deadline: .now()) else {
            return XCTFail("Expected fresh complete frame after config update")
        }
        XCTAssertEqual(fresh.cfgGen, gen)
        XCTAssertEqual(fresh.tsMs, source.filterValidFromMs)
        source.stopCapture()
        do {
            _ = try await source.applyInPlaceConfigUpdate(newCfg, to: nil, geometry: nextGeometry)
            XCTFail("Expected user_takeover after stopCapture")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "user_takeover") }
    }

    func testSettlingIgnoresEarlyIdleButAcceptsCompleteOrMatureIdle() throws {
        let source = LiveControlSCKFrameSource()
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        func wait(_ status: SCFrameStatus?, ts: Int64) throws -> LiveControlSCKFrameSource.WaitOutcome {
            source.onWaiterRegistered = { source.recordSample(status: status, buffer: pixel, tsMs: ts) }
            return try source.waitForFrame(minSeq: 1, minTsMs: 1000, minIdleTsMs: 1080, expectedGen: 0, deadline: .now(), allowStillOnTimeout: false)
        }
        XCTAssertThrowsError(try wait(nil, ts: 1010))
        XCTAssertThrowsError(try wait(.idle, ts: 1079))
        guard case .idleAt(1080) = try wait(.idle, ts: 1080) else { return XCTFail() }
        guard case let .complete(frame) = try wait(.complete, ts: 1015) else { return XCTFail() }
        XCTAssertEqual(frame.tsMs, 1015)
    }

    private func sampleAtOneSecond() throws -> CMSampleBuffer {
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: 1, timescale: 1), decodeTimeStamp: .invalid)
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: nil, dataBuffer: nil, formatDescription: nil, sampleCount: 1,
                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    func testDisplayTimeChoosesPhysicalFrameTimeAndFallsBackForFutureTicks() throws {
        let sb = try sampleAtOneSecond()
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true)) as NSArray
        let data = try XCTUnwrap(attachments[0] as? NSMutableDictionary)
        let ticksPerSecond = UInt64(1_000_000_000) * UInt64(HostClock.timebase.denom) / UInt64(HostClock.timebase.numer)
        let pts = try XCTUnwrap(LiveControlSCKFrameSource.sampleTsMs(sb))
        data[SCStreamFrameInfo.displayTime] = NSNumber(value: ticksPerSecond * 2)
        XCTAssertEqual(try XCTUnwrap(LiveControlSCKFrameSource.sampleTsMs(sb)), pts + 1000, accuracy: 1)
        XCTAssertEqual(LiveControlSCKFrameSource.sampleTsMs(sb, displayTime: ticksPerSecond * 2, nowMs: pts + 960), pts)
        XCTAssertEqual(LiveControlSCKFrameSource.sampleTsMs(sb, displayTime: ticksPerSecond * 2, nowMs: pts + 988), pts + 988)
        XCTAssertEqual(LiveControlSCKFrameSource.sampleTsMs(sb, displayTime: nil, nowMs: pts - 12), pts - 12)
        data[SCStreamFrameInfo.displayTime] = NSNumber(value: true)
        XCTAssertEqual(LiveControlSCKFrameSource.sampleTsMs(sb), pts)
        data[SCStreamFrameInfo.displayTime] = NSNumber(value: UInt64.max)
        XCTAssertEqual(LiveControlSCKFrameSource.sampleTsMs(sb), pts)
    }

    func testStaticScreenTimeoutFallsBackToStillCaptureWhenStreamActive() async throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = LockedBox(try XCTUnwrap(pixelBuffer))
        let stillCalls = LockedBox(0)
        let source = LiveControlSCKFrameSource { filter, cfg in
            XCTAssertNotNil(filter); XCTAssertNotNil(cfg)
            stillCalls.set(stillCalls.get() + 1)
            return (buffer.get(), 2500)
        }
        let geometry = LiveControlSCKFrameSource.CaptureGeometry(
            displayID: 1, displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            cropRect: CGRect(x: 100, y: 80, width: 800, height: 600), maxWidth: 960
        )
        // 1) Inactive stream (missing filter/cfg) still fails closed with capture_failed on timeout
        XCTAssertThrowsError(try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: 0, deadline: .now())) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "capture_failed")
        }
        _ = try await source.applyInPlaceFilterUpdate(SCContentFilter(), to: nil, actual: [], checked: [])
        XCTAssertThrowsError(try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: 0, deadline: .now())) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "capture_failed")
        }

        // 2) Active stream (both filter and cfg set): timeout without .complete/.idle degrades to .idleAt -> captureStill
        let gen = try await source.applyInPlaceConfigUpdate(SCStreamConfiguration(), to: nil, geometry: geometry)
        XCTAssertEqual(gen, 1)
        source.recordSample(status: .complete, buffer: buffer.get(), tsMs: 1000)
        let outcome = try source.waitForFrame(minSeq: 2, minTsMs: 2000, expectedGen: gen, deadline: .now())
        guard case let .idleAt(idleTs) = outcome else { return XCTFail("Expected static-screen timeout to return .idleAt") }
        XCTAssertGreaterThan(idleTs, 0)
        let frame = try await source.encodeOutcome(outcome, geometry: geometry, quality: 0.75, expectedGen: gen, minSeq: 2, minTsMs: 2000)
        XCTAssertEqual(stillCalls.get(), 1)
        XCTAssertEqual(frame.captureTsMs, 2500)
        XCTAssertEqual(frame.frameSeq, 2)
        XCTAssertEqual(frame.displayID, geometry.displayID)
        XCTAssertEqual(frame.cropOriginPt, geometry.effectiveRect.origin)
        XCTAssertEqual(frame.cropSizePt, geometry.effectiveRect.size)

        // 3) Stale generation still rejects capture_failed
        XCTAssertThrowsError(try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: 0, deadline: .now())) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "capture_failed")
        }

        // 4) User takeover during wait rejects user_takeover instead of falling back to .idleAt
        source.onWaiterRegistered = { [weak source] in source?.stopCapture() }
        XCTAssertThrowsError(try source.waitForFrame(minSeq: 3, minTsMs: 3000, expectedGen: gen, deadline: .now() + 5.0)) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "user_takeover")
        }
        XCTAssertThrowsError(try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: gen, deadline: .now())) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "user_takeover")
        }
    }

    func testStillCapturePreservesUserTakeoverBeforeDuringReturnAndError() async throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = LockedBox(try XCTUnwrap(pixelBuffer))
        let geometry = LiveControlSCKFrameSource.CaptureGeometry(
            displayID: 1, displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900), cropRect: .zero, maxWidth: 960
        )

        // 1) stopCapture() during captureStill that returns normally (even past deadlineMs) -> user_takeover
        let clock1 = LockedBox<Int64>(1000)
        let sourceRef1 = LockedBox<LiveControlSCKFrameSource?>(nil)
        let src1 = LiveControlSCKFrameSource { _, _ in
            clock1.set(1080)
            sourceRef1.get()?.stopCapture()
            return (buffer.get(), 2500)
        }
        src1.nowMs = { clock1.get() }
        sourceRef1.set(src1)
        do {
            _ = try await src1.encodeOutcome(.idleAt(1000), geometry: geometry, quality: 0.75, expectedGen: 0, deadlineMs: 1040)
            XCTFail("Expected user_takeover when stopCapture fires during returning captureStill")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "user_takeover") }

        // 2) stopCapture() during captureStill that throws -> user_takeover (never swallowed as capture_failed)
        let sourceRef2 = LockedBox<LiveControlSCKFrameSource?>(nil)
        let src2 = LiveControlSCKFrameSource { _, _ in
            sourceRef2.get()?.stopCapture()
            throw UnexpectedInputError()
        }
        sourceRef2.set(src2)
        do {
            _ = try await src2.encodeOutcome(.idleAt(1000), geometry: geometry, quality: 0.75, expectedGen: 0)
            XCTFail("Expected user_takeover when stopCapture fires before captureStill throws")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "user_takeover") }

        // 3) Already stopped before encodeOutcome(.idleAt) -> user_takeover without invoking captureStill
        let calls3 = LockedBox(0)
        let src3 = LiveControlSCKFrameSource { _, _ in calls3.set(calls3.get() + 1); return (buffer.get(), 2500) }
        src3.nowMs = { 5000 }
        src3.stopCapture()
        do {
            _ = try await src3.encodeOutcome(.idleAt(1000), geometry: geometry, quality: 0.75, expectedGen: 0, deadlineMs: 1000)
            XCTFail("Expected user_takeover before captureStill when already stopped")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "user_takeover") }
        XCTAssertEqual(calls3.get(), 0)
    }

    func testStillCaptureEnforcesDeadlineBudgetAndShortTimeoutDisablesFallback() async throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = LockedBox(try XCTUnwrap(pixelBuffer))
        let clock = LockedBox<Int64>(1000)
        let stillAdvanceMs = LockedBox<Int64>(0)
        let stillCalls = LockedBox(0)
        let source = LiveControlSCKFrameSource { _, _ in
            stillCalls.set(stillCalls.get() + 1)
            clock.set(clock.get() + stillAdvanceMs.get())
            return (buffer.get(), 2500)
        }
        source.nowMs = { clock.get() }
        let geometry = LiveControlSCKFrameSource.CaptureGeometry(
            displayID: 1, displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900), cropRect: .zero, maxWidth: 960
        )
        _ = try await source.applyInPlaceFilterUpdate(SCContentFilter(), to: nil, actual: [], checked: [])
        let gen = try await source.applyInPlaceConfigUpdate(SCStreamConfiguration(), to: nil, geometry: geometry)

        // 1) Short-budget waitForFrame (allowStillOnTimeout: false) still throws capture_failed on timeout
        XCTAssertThrowsError(try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: gen, deadline: .now(), allowStillOnTimeout: false)) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "capture_failed")
        }

        // 2) Expired deadlineMs before captureStill -> throws capture_failed without invoking captureStill
        do {
            _ = try await source.encodeOutcome(.idleAt(1000), geometry: geometry, quality: 0.75, expectedGen: gen, deadlineMs: 1000)
            XCTFail("Expected expired deadlineMs to reject before captureStill")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "capture_failed") }
        XCTAssertEqual(stillCalls.get(), 0)

        // 3) captureStill finishes after deadlineMs -> throws capture_failed
        stillAdvanceMs.set(50)
        do {
            _ = try await source.encodeOutcome(.idleAt(1000), geometry: geometry, quality: 0.75, expectedGen: gen, deadlineMs: 1040)
            XCTFail("Expected post-captureStill overrun past deadlineMs to reject")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "capture_failed") }
        XCTAssertEqual(stillCalls.get(), 1)

        // 4) Under-budget deadlineMs -> calls captureStill and returns fresh frame
        clock.set(1000); stillAdvanceMs.set(30)
        let fresh = try await source.encodeOutcome(.idleAt(1000), geometry: geometry, quality: 0.75, expectedGen: gen, deadlineMs: 1040)
        XCTAssertEqual(stillCalls.get(), 2)
        XCTAssertEqual(fresh.captureTsMs, 2500)
        XCTAssertEqual(fresh.frameSeq, 1)
    }

    func testBackgroundVaultNeedsCoverageWhenItsWindowAppears() throws {
        typealias Source = LiveControlSCKFrameSource
        let geometry = Source.CaptureGeometry(displayID: 1, displayFrame: slackWin.bounds, cropRect: .zero, maxWidth: 960)
        func transition(_ visible: Set<pid_t>, actual: Set<pid_t>) -> Source.StreamAction {
            Source.planStreamTransition(current: geometry, next: geometry, currentPIDs: actual, checkedPIDs: [10, 20],
                                        excludedPIDs: [10, 20], onScreenExcludedPIDs: visible)
        }
        XCTAssertEqual(transition([10], actual: [10]), .reuse)
        XCTAssertEqual(transition([10, 20], actual: [10]), .updateFilter)
        XCTAssertThrowsError(try LiveControlPrivacyFilter.requireCoverage(of: [10, 20], by: [10])) {
            XCTAssertEqual(($0 as? LiveControlRejectedError)?.reason, "capture_failed")
        }
        try LiveControlPrivacyFilter.requireCoverage(of: [10, 20], by: [10, 20])
        XCTAssertEqual(transition([10, 20], actual: [10, 20]), .reuse)
    }

    func testTighterFilterDiscardsFutureDatedFrameBeforeIdleCapture() async throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = LockedBox(try XCTUnwrap(pixelBuffer))
        let source = LiveControlSCKFrameSource { _, _ in (buffer.get(), 2000) }
        source.recordSample(status: .complete, buffer: buffer.get(), tsMs: .max)
        let gen = try await source.applyInPlaceFilterUpdate(nil, to: nil, actual: [20], checked: [20])
        XCTAssertEqual(gen, 1)
        source.onWaiterRegistered = { [weak source] in source?.recordSample(status: .idle, buffer: nil, tsMs: 1900) }
        let outcome = try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: gen, deadline: .now())
        guard case .idleAt = outcome else { return XCTFail("Returned a frame from before the filter change") }
        let geometry = LiveControlSCKFrameSource.CaptureGeometry(displayID: 1, displayFrame: slackWin.bounds, cropRect: .zero, maxWidth: 960)
        let fresh = try await source.encodeOutcome(outcome, geometry: geometry, quality: 0.75, expectedGen: gen)
        XCTAssertEqual(fresh.captureTsMs, 2000)
        XCTAssertEqual(fresh.frameSeq, 2)
        let relaxed = try await source.applyInPlaceFilterUpdate(nil, to: nil, actual: [], checked: [])
        XCTAssertEqual(relaxed, gen)
        guard case let .complete(cached) = try source.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: relaxed, deadline: .now()) else {
            return XCTFail("A less restrictive filter can keep the last safe frame")
        }
        XCTAssertEqual(cached.seq, fresh.frameSeq)
    }

    func testSessionLockIncludesLoginAndFastUserSwitch() {
        let console = kCGSessionOnConsoleKey as String, login = kCGSessionLoginDoneKey as String
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked(nil))
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked(["CGSSessionScreenIsLocked": true]))
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked(["CGSSessionScreenIsLocked": NSNumber(value: 1)]))
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked([console: false, login: true]))
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked([console: true, login: false]))
        XCTAssertFalse(LiveControlMacAdapters.isSessionLocked([console: true, login: true, "CGSSessionScreenIsLocked": false]))
    }

    func testLockedLiveConnectionRejectsBeforePermissionProbe() throws {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return XCTFail("socketpair failed") }
        defer { close(pair[0]); close(pair[1]) }
        ScreenAccess.$isScreenLocked.withValue({ true }) {
            LiveControlConnection(socket: pair[0]).run(options: [:], restart: { XCTFail("Unexpected restart") })
        }
        shutdown(pair[0], SHUT_WR)
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = read(pair[1], &bytes, bytes.count)
        let reply = try JSONSerialization.jsonObject(with: Data(bytes.prefix(max(0, count)))) as? [String: Any]
        XCTAssertEqual(reply?["code"] as? String, "screen_locked")
    }

    func testPrivateWindowsAreNeverTargetsAndOnlyCommaAllowsFallback() {
        let own = LiveControlWindowInfo(windowID: 1, pid: 1, appName: "QuickChatHost", bundleID: "", bounds: slackWin.bounds)
        let vault = LiveControlWindowInfo(windowID: 2, pid: 2, appName: "1Password", bundleID: "com.1password.1password", bounds: slackWin.bounds)
        let windows = [own, vault, slackWin]
        func active(_ pid: pid_t, _ id: String?, _ name: String? = nil) -> LiveControlWindowInfo? {
            LiveControlMacAdapters.resolveActiveWindow(frontmostPID: pid, frontmostBundleID: id, frontmostName: name, windows: windows)
        }
        XCTAssertEqual(active(1, nil, own.appName), slackWin)
        XCTAssertEqual(active(1, "surf.comma.desktop"), slackWin)
        XCTAssertEqual(active(1, nil, "CommaComputerUseDaemon"), slackWin)
        XCTAssertEqual(active(slackWin.pid, slackWin.bundleID), slackWin)
        XCTAssertNil(active(9, "com.example.no-window"))
        XCTAssertNil(active(2, nil, "Bitwarden"))
        for id in [vault.bundleID, "com.bitwarden.desktop", "com.apple.Passwords", "com.apple.KeychainAccess", "com.apple.systempreferences"] {
            XCTAssertNil(active(2, id))
            XCTAssertNil(LiveControlMacAdapters.resolveWindow(id: slackWin.windowID, frontmostBundleID: id, frontmostName: nil, windows: windows))
        }
        for blocked in [own, vault] {
            XCTAssertNil(LiveControlMacAdapters.resolveWindow(id: blocked.windowID, frontmostBundleID: slackWin.bundleID, frontmostName: nil, windows: windows))
        }
    }

    func testScreenLockRejectsFramesBeforeAndAfterCaptureAndBlocksActions() async {
        let locked = LockedBox(true)
        let (exec, frames, _, _, input, _, _) = await makeHarness(locked: { locked.get() }, seedObserved: false)
        let before = await exec.requestFrame(.init())
        XCTAssertEqual(before, .rejected(reason: "screen_locked"))
        XCTAssertTrue(frames.capturedMaxWidths.isEmpty)
        let action = await exec.execute(act: .init(actionID: "locked", action: .openApp("Example")))
        XCTAssertEqual(action.outcome, .rejected)
        XCTAssertEqual(action.reason, "screen_locked")
        XCTAssertTrue(input.log.isEmpty)
        locked.set(false)
        frames.onCapture = { locked.set(true) }
        let after = await exec.requestFrame(.init())
        XCTAssertEqual(after, .rejected(reason: "screen_locked"))
        XCTAssertEqual(frames.capturedMaxWidths.count, 1)
    }

    func testLockInterruptsTypingAndSuppressesPiggybackAfterClick() async {
        let locked = LockedBox(false)
        let (exec, frames, _, _, input, _, _) = await makeHarness(locked: { locked.get() })
        input.onTypeStep = { _ in locked.set(true) }
        let typing = await exec.execute(act: .init(actionID: "typing", action: .type(x: nil, y: nil, text: "abc", submit: true), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(typing.outcome, .unknown)
        XCTAssertEqual(typing.reason, "screen_locked")
        XCTAssertEqual(input.log, ["type_char:a"])
        locked.set(false)
        input.onClick = { locked.set(true) }
        let click = await exec.execute(act: .init(actionID: "click", action: .click(x: 200, y: 200, button: .left, clicks: 1),
                                                 expectedFrameSeq: 1, expectedGeomGen: 1, returnFrameAfterMs: 0))
        XCTAssertEqual(click.outcome, .posted)
        XCTAssertNil(click.nextFrame)
        XCTAssertEqual(frames.capturedMaxWidths.count, 1)
    }

    // B2: Strict observed-frame binding, JS-safe geom_gen, mismatched anchor & nil observed activeWindow rejection
    func testObservedFrameBindingAndGeomGen() async {
        let (exec, frames, windows, _, input, _, _) = await makeHarness(seedObserved: false)
        windows.geomGen = 7
        frames.frames = [LiveControlFrame(jpegData: Data([0xFF, 0xD8]), imageWidth: 1280, imageHeight: 800, captureTsMs: 5000, frameSeq: 10, displayID: 1, cropOriginPt: .zero, cropSizePt: .zero)]
        // Before any frame observed, window-scoped click (even WITH anchorWindowID!) MUST reject stale_target
        let beforeObs = await exec.execute(act: LiveControlActionRequest(actionID: "b-0", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 10, expectedGeomGen: 1))
        XCTAssertEqual(beforeObs.outcome, .rejected); XCTAssertEqual(beforeObs.reason, "stale_target")
        let beforeObsAnchor = await exec.execute(act: LiveControlActionRequest(
            actionID: "b-0a", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 10, expectedGeomGen: 1, anchorWindowID: 101
        ))
        XCTAssertEqual(beforeObsAnchor.outcome, .rejected); XCTAssertEqual(beforeObsAnchor.reason, "stale_target")

        guard case let .frame(f) = await exec.requestFrame(LiveControlFrameRequest()) else { return XCTFail() }
        XCTAssertEqual(Int(Double(f.geomGen)), f.geomGen); XCTAssertLessThan(f.geomGen, 1 << 53)

        // Missing expectedFrameSeq -> stale_target; missing expectedGeomGen -> geom_changed
        let missingSeq = await exec.execute(act: LiveControlActionRequest(actionID: "b-mseq", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedGeomGen: f.geomGen))
        XCTAssertEqual(missingSeq.reason, "stale_target")
        let missingGen = await exec.execute(act: LiveControlActionRequest(actionID: "b-mgen", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 10))
        XCTAssertEqual(missingGen.reason, "geom_changed")

        // expected_frame_seq mismatch -> stale_target
        let seqBad = await exec.execute(act: LiveControlActionRequest(actionID: "b-seq", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 9, expectedGeomGen: f.geomGen))
        XCTAssertEqual(seqBad.reason, "stale_target")
        // obs.geomGen != expectedGeomGen or live resolver geomGen changed -> geom_changed
        windows.geomGen = 8
        let genBad = await exec.execute(act: LiveControlActionRequest(actionID: "b-gen", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 10, expectedGeomGen: f.geomGen))
        XCTAssertEqual(genBad.reason, "geom_changed")
        windows.geomGen = 7

        // anchorWindowID != obs.activeWindow.windowID -> stale_target
        windows.windowsByID[202] = LiveControlWindowInfo(windowID: 202, pid: 4002, appName: "Arc", bundleID: "company.thebrowser.Browser", bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        let wrongAnchor = await exec.execute(act: LiveControlActionRequest(
            actionID: "b-anc", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 10, expectedGeomGen: f.geomGen, anchorWindowID: 202
        ))
        XCTAssertEqual(wrongAnchor.reason, "stale_target")

        // Moved window translates via saved obs.activeWindow without caller anchorWindowBounds
        windows.windowsByID[101] = LiveControlWindowInfo(windowID: 101, pid: 4001, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap", bounds: slackWin.bounds.offsetBy(dx: 50, dy: 30))
        let moved = await exec.execute(act: LiveControlActionRequest(
            actionID: "b-mv", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 10, expectedGeomGen: f.geomGen, anchorWindowID: 101
        ))
        XCTAssertEqual(moved.outcome, .posted); XCTAssertEqual(input.log.last, "click:101:250,230:left:1/1")

        // Zoom/crop change drives monotonic effectiveGeomGen increment even with constant resolver geomGen
        guard case let .frame(fZoom) = await exec.requestFrame(LiveControlFrameRequest(zoomRect: CGRect(x: 10, y: 20, width: 400, height: 300))) else { return XCTFail() }
        XCTAssertGreaterThan(fZoom.geomGen, f.geomGen)
        let staleGenAfterZoom = await exec.execute(act: LiveControlActionRequest(
            actionID: "b-zm", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: fZoom.frameSeq, expectedGeomGen: f.geomGen
        ))
        XCTAssertEqual(staleGenAfterZoom.reason, "geom_changed")

        // A live window that was absent from the observed frame cannot receive the click.
        windows.active = nil
        guard case let .frame(fNil) = await exec.requestFrame(LiveControlFrameRequest()) else { return XCTFail() }
        windows.active = slackWin
        let nilObsWin = await exec.execute(act: LiveControlActionRequest(
            actionID: "b-nil", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: fNil.frameSeq, expectedGeomGen: fNil.geomGen
        ))
        XCTAssertEqual(nilObsWin.reason, "stale_target")
    }

    // B7: AX snap requires confirmed same windowID (nil windowID never snaps), <= 12pt, non-ambiguous
    func testSinglePointAXSnapRequiresWindowIDAndMax12Pt() async {
        let (exec, _, _, ax, input, _, _) = await makeHarness()
        ax.directElement = LiveControlAXCandidate(role: "AXButton", label: "Send", frame: CGRect(x: 298, y: 200, width: 20, height: 24), interactive: true, windowID: 101)
        let ok = await exec.execute(act: LiveControlActionRequest(actionID: "ax-1", action: .click(x: 300, y: 212, button: .left, clicks: 1), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(ok.snappedAX, LiveControlSnappedAX(role: "AXButton", label: "Send", pt: CGPoint(x: 308, y: 212)))

        // c.windowID == nil -> MUST NOT snap
        ax.directElement = LiveControlAXCandidate(role: "AXButton", label: "NoWin", frame: CGRect(x: 298, y: 200, width: 20, height: 24), interactive: true, windowID: nil)
        let noWid = await exec.execute(act: LiveControlActionRequest(actionID: "ax-2", action: .click(x: 300, y: 212, button: .left, clicks: 1), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertNil(noWid.snappedAX); XCTAssertEqual(input.log.last, "click:101:300,212:left:1/1")

        // > 12pt displacement & ambiguous -> MUST NOT snap
        ax.directElement = LiveControlAXCandidate(role: "AXButton", label: "Wide", frame: CGRect(x: 298, y: 200, width: 60, height: 24), interactive: true, windowID: 101)
        let r3 = await exec.execute(act: LiveControlActionRequest(actionID: "ax-3", action: .click(x: 300, y: 212, button: .left, clicks: 1), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertNil(r3.snappedAX)
        ax.directElement = LiveControlAXCandidate(role: "AXButton", label: "Amb", frame: CGRect(x: 298, y: 200, width: 20, height: 24), interactive: true, windowID: 101, ambiguous: true)
        let r4 = await exec.execute(act: LiveControlActionRequest(actionID: "ax-4", action: .click(x: 300, y: 212, button: .left, clicks: 1), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertNil(r4.snappedAX)

        // Direct fail-closed lazy sibling ambiguity checks: nil read -> true, >64 -> 0 reads + true, distant -> false, <=12pt -> true
        let pt = CGPoint(x: 300, y: 212)
        XCTAssertTrue(LiveControlMacAdapters.isAmbiguousSibling([(role: String, frame: CGRect)?](arrayLiteral: nil), point: pt) { $0 })
        var readCalls = 0
        let many = Array(repeating: ("AXButton", CGRect(x: 0, y: 0, width: 10, height: 10)), count: 65)
        XCTAssertTrue(LiveControlMacAdapters.isAmbiguousSibling(many, point: pt) { readCalls += 1; return $0 })
        XCTAssertEqual(readCalls, 0)
        XCTAssertFalse(LiveControlMacAdapters.isAmbiguousSibling([("AXButton", CGRect(x: 400, y: 400, width: 20, height: 20))], point: pt) { $0 })
        XCTAssertTrue(LiveControlMacAdapters.isAmbiguousSibling([("AXButton", CGRect(x: 310, y: 210, width: 20, height: 20))], point: pt) { $0 })
    }

    // B5 & B8: Per-event interruption on click, double_click (after 1st press -> unknown), type, pressKey + RFD §4.3 codes
    func testPerEventInterruptionAllActionsAndRFDErrorCodes() async {
        // 1) click interrupted after focus wait before press -> rejected
        let (exec1, _, _, _, input1, _, _) = await makeHarness()
        input1.onClickBeforePress = { exec1.triggerUserTakeover() }
        let clkRej = await exec1.execute(act: LiveControlActionRequest(actionID: "i-1", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(clkRej.outcome, .rejected); XCTAssertEqual(clkRej.reason, "user_takeover"); XCTAssertNil(clkRej.postActionTsMs); XCTAssertTrue(input1.log.isEmpty)

        // 2) double_click interrupted after 1st click -> unknown, never posts 2nd click
        let (exec2, _, _, _, input2, _, _) = await makeHarness()
        input2.onClickAfterFirstPress = { exec2.triggerUserTakeover() }
        let dblUnk = await exec2.execute(act: LiveControlActionRequest(actionID: "i-2", action: .click(x: 200, y: 200, button: .left, clicks: 2), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(dblUnk.outcome, .unknown); XCTAssertEqual(dblUnk.reason, "user_takeover"); XCTAssertNil(dblUnk.postActionTsMs)
        XCTAssertEqual(input2.log, ["click:101:200,200:left:1/2"])

        // 3) pressKey after takeover -> rejected, never posts
        let keyRej = await exec2.execute(act: LiveControlActionRequest(actionID: "i-3", action: .key("cmd+k"), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(keyRej.outcome, .rejected); XCTAssertEqual(keyRej.reason, "user_takeover")

        // 4) type mid-flight interruption -> unknown, stops after 1st char
        let (exec3, _, _, _, input3, _, _) = await makeHarness()
        input3.onTypeStep = { if $0 == 0 { exec3.triggerUserTakeover() } }
        let typUnk = await exec3.execute(act: LiveControlActionRequest(actionID: "i-4", action: .type(x: 200, y: 200, text: "abc", submit: true), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(typUnk.outcome, .unknown); XCTAssertEqual(typUnk.reason, "user_takeover"); XCTAssertNil(typUnk.postActionTsMs)
        XCTAssertEqual(input3.log, ["type_click:101:200,200", "type_char:a"])

        // 5) RFD §4.3 codes + real BackgroundKeyboardDispatcher invalid key, multi-modifier interruption, and typeText submit interruption
        let (exec4, _, _, _, input4, _, _) = await makeHarness()
        let badURL = await exec4.execute(act: LiveControlActionRequest(actionID: "i-5", action: .openURL("file:///etc/passwd")))
        XCTAssertEqual(badURL.outcome, .rejected); XCTAssertEqual(badURL.reason, "unsupported_action")
        input4.throwOnClick = UnexpectedInputError()
        let txErr = await exec4.execute(act: LiveControlActionRequest(actionID: "i-6", action: .click(x: 150, y: 150, button: .left, clicks: 1), expectedFrameSeq: 1, expectedGeomGen: 1))
        XCTAssertEqual(txErr.outcome, .unknown); XCTAssertEqual(txErr.reason, "transport_error"); XCTAssertNil(txErr.postActionTsMs)

        let selfWin = LiveControlWindowInfo(windowID: 0, pid: getpid(), appName: "Test", bundleID: "com.example.test", bounds: CGRect(x: 0, y: 0, width: 400, height: 300))
        let realAdapters = LiveControlMacAdapters()
        do {
            try realAdapters.pressKey(window: selfWin, combo: "not-a-valid-key-xyz", shouldContinue: { nil })
            XCTFail("Expected invalid key to throw LiveControlRejectedError")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "unsupported_action") }
        catch { XCTFail("Unexpected error: \(error)") }

        var modChecks = 0
        do {
            try realAdapters.pressKey(window: selfWin, combo: "cmd+shift+k", shouldContinue: { modChecks += 1; return modChecks == 2 ? "user_takeover" : nil })
            XCTFail("Expected partial execution error between modifiers")
        } catch let e as LiveControlPartialExecutionError { XCTAssertEqual(e.reason, "user_takeover") }
        catch { XCTFail("Unexpected error: \(error)") }

        var submitChecks = 0
        do {
            // Check 1: initial, Check 2: char 'a', Check 3: pre-submit, Check 4: inside kb.press("return") -> MUST upgrade rejected to PartialExecutionError (unknown)!
            try realAdapters.typeText(window: selfWin, point: nil, text: "a", submit: true, shouldContinue: { submitChecks += 1; return submitChecks >= 4 ? "user_takeover" : nil })
            XCTFail("Expected partial execution error during submit return")
        } catch let e as LiveControlPartialExecutionError { XCTAssertEqual(e.reason, "user_takeover") }
        catch { XCTFail("Unexpected error: \(error)") }
    }

    // B1 & B3: Monotonic clock + return_frame_after_ms causal piggyback + 64-slot ring
    func testMonotonicClockCausalPiggybackAndIdempotencyRing() async throws {
        let mono = LiveControlMonotonicClock().nowMs()
        XCTAssertGreaterThan(mono, 0); XCTAssertLessThan(mono, 1_500_000_000_000)

        let secureFlag = LockedBox(false)
        let (exec, frames, windows, _, input, _, clock) = await makeHarness(secure: { secureFlag.get() }, defaultMaxWidth: 960, seedObserved: false)
        windows.displayRect = CGRect(x: 0, y: 0, width: 2560, height: 1440); clock.currentMs = 2000
        frames.frames = [
            LiveControlFrame(jpegData: Data([0xFF, 0xD8]), imageWidth: 960, imageHeight: 600, captureTsMs: 1900, frameSeq: 5, displayID: 1, cropOriginPt: .zero, cropSizePt: .zero),
            LiveControlFrame(jpegData: Data([0xFF, 0xD8, 0xFF]), imageWidth: 960, imageHeight: 600, captureTsMs: 2080, frameSeq: 6, displayID: 1, cropOriginPt: .zero, cropSizePt: .zero),
        ]
        guard case let .frame(f0) = await exec.requestFrame(LiveControlFrameRequest(maxWidth: 960)) else { return XCTFail() }
        let r = await exec.execute(act: LiveControlActionRequest(
            actionID: "p-1", action: .click(x: 200, y: 200, button: .left, clicks: 1), expectedFrameSeq: f0.frameSeq, expectedGeomGen: f0.geomGen, returnFrameAfterMs: 80
        ))
        XCTAssertEqual(r.outcome, .posted); XCTAssertEqual(r.postActionTsMs, 2000); XCTAssertEqual(clock.sleptMs, [])
        XCTAssertGreaterThan(r.nextFrame?.frameSeq ?? 0, f0.frameSeq); XCTAssertGreaterThanOrEqual(r.nextFrame?.captureTsMs ?? 0, 2000)

        // Duplicate action_id rejected
        let dup = await exec.execute(act: LiveControlActionRequest(actionID: "p-1", action: .wait(ms: 0)))
        XCTAssertEqual(dup.reason, "duplicate_action_id")

        // Secure input flips during click -> outcome stays posted, nextFrame is nil
        input.onClick = { secureFlag.set(true) }
        let f1 = try XCTUnwrap(r.nextFrame)
        let r2 = await exec.execute(act: LiveControlActionRequest(
            actionID: "p-2", action: .click(x: 210, y: 210, button: .left, clicks: 1), expectedFrameSeq: f1.frameSeq, expectedGeomGen: f1.geomGen, returnFrameAfterMs: 80
        ))
        XCTAssertEqual(r2.outcome, .posted); XCTAssertNil(r2.nextFrame)
    }

    // B4: Isolated SessionRegistry(preferencesURL:) physical-screen mutex + late-finishing cancelled A never releases B's lease
    @MainActor
    func testSessionRegistrySingleOwnerPhysicalMutex() async {
        let prefURL = FileManager.default.temporaryDirectory.appendingPathComponent("lc-pref-\(UUID().uuidString).json")
        let reg = SessionRegistry(preferencesURL: prefURL)
        defer { try? FileManager.default.removeItem(at: prefURL); reg.deactivateIfActive() }

        // (a) virtualDesktop == nil + preference showInNotch = false -> physical session blocks live.control & vice versa
        try? ComputerUsePreferences.write(showInNotch: false, to: prefURL)
        let stub = StubRuntime(); reg.registerBackground(factory: { stub }, help: "help")
        guard let tok = SessionRegistry.acquireLiveControl() else { return XCTFail() }
        let blocked = await reg.handle(session: SessionControl(op: .start, mode: .background, background: BackgroundStartArgs(apps: [], title: nil, virtualDesktop: nil), sessionId: "pref-1"))
        XCTAssertFalse(blocked.ok)
        SessionRegistry.releaseLiveControl(id: tok)

        // (b) During async activatingRuntime -> active transition, concurrent acquireLiveControl() MUST be rejected
        let midBlocked = LockedBox(false)
        stub.onActivate = {
            if let leaked = SessionRegistry.acquireLiveControl() { SessionRegistry.releaseLiveControl(id: leaked) }
            else { midBlocked.set(true) }
        }
        let started = await reg.handle(session: SessionControl(op: .start, mode: .background, background: BackgroundStartArgs(apps: [], title: nil, virtualDesktop: nil), sessionId: "pref-2"))
        XCTAssertTrue(started.ok); XCTAssertTrue(midBlocked.get())
        if let leaked = SessionRegistry.acquireLiveControl() { SessionRegistry.releaseLiveControl(id: leaked); XCTFail("Expected mutex held after activate") }
        reg.deactivateIfActive()

        // (c) Virtual desktop running (virtualDesktop: true) + live.control acquires lease -> ensurePhysicalScreenLeaseForActiveSession() returns false!
        stub.onActivate = nil
        let vdStarted = await reg.handle(session: SessionControl(op: .start, mode: .background, background: BackgroundStartArgs(apps: [], title: nil, virtualDesktop: true), sessionId: "vd-1"))
        XCTAssertTrue(vdStarted.ok)
        guard let lcTok = SessionRegistry.acquireLiveControl() else { return XCTFail("live.control should coexist with virtual desktop") }
        XCTAssertFalse(reg.ensurePhysicalScreenLeaseForActiveSession(for: stub))
        SessionRegistry.releaseLiveControl(id: lcTok)
        XCTAssertTrue(reg.ensurePhysicalScreenLeaseForActiveSession(for: stub))
        reg.deactivateIfActive()

        // (d) A suspended in activate(), stopped by user, B acquires new physical lease, A finishes late -> MUST NOT release B's lease!
        let stubA = StubRuntime(); let stubB = StubRuntime()
        var resumeA: CheckedContinuation<Void, Never>?
        var enterA: CheckedContinuation<Void, Never>?
        stubA.onActivate = {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                resumeA = c; enterA?.resume(); enterA = nil
            }
        }
        var nextIsA = true
        reg.registerBackground(factory: { defer { nextIsA = false }; return nextIsA ? stubA : stubB }, help: "help")
        let entered = Task { @MainActor in await withCheckedContinuation { enterA = $0 } }
        let taskA = Task { @MainActor in
            await reg.handle(session: SessionControl(op: .start, mode: .background, background: BackgroundStartArgs(apps: [], title: nil, virtualDesktop: false), sessionId: "race-a")).ok
        }
        await entered.value
        XCTAssertTrue(reg.stopByUser(stubA))
        let resB = await reg.handle(session: SessionControl(op: .start, mode: .background, background: BackgroundStartArgs(apps: [], title: nil, virtualDesktop: false), sessionId: "race-b"))
        XCTAssertTrue(resB.ok)
        resumeA?.resume()
        let resAOk = await taskA.value
        XCTAssertFalse(resAOk)
        if let leaked = SessionRegistry.acquireLiveControl() { SessionRegistry.releaseLiveControl(id: leaked); XCTFail("Late A must not release B's physical lease") }
        reg.deactivateIfActive()
    }

    // CI Determinism + B5 + B8: Zero-wait deterministic watchdog trigger + pipelined trailing NDJSON
    func testDeterministicWatchdogPipeliningAndValidation() async throws {
        let (exec, frames, _, _, _, cursor, _) = await makeHarness()
        let badScroll = await LiveControlConnection.handleMessage(["id": "s1", "op": "act", "action_id": "bs-1", "action": ["type": "scroll", "x": 100, "y": 100]], executor: exec)
        XCTAssertEqual(badScroll.reply["reason"] as? String, "unsupported_action"); XCTAssertTrue(badScroll.reply["post_action_ts_ms"] is NSNull)
        let badType = await LiveControlConnection.handleMessage(["id": "t1", "op": "act", "action_id": "bt-1", "action": ["type": "type", "x": 100, "text": "hi"]], executor: exec)
        XCTAssertEqual(badType.reply["reason"] as? String, "unsupported_action")

        var fds: [Int32] = [-1, -1]; XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverFd = fds[0], clientFd = fds[1]
        let savedFire = LockedBox<(@Sendable () -> Void)?>(nil)
        let runTask = Task.detached {
            LiveControlConnection(socket: serverFd).run(
                options: ["crop": "full", "max_width": 960], sessionId: "s-wd",
                initialPending: Data("{\"id\":\"hb1\",\"op\":\"heartbeat\"}\n".utf8),
                executor: exec, skipPermissionCheck: true,
                watchdogArm: { fire in savedFire.set(fire); return {} }
            )
            close(serverFd)
        }
        var collected = Data(); var buf = [UInt8](repeating: 0, count: 4096)
        while collected.filter({ $0 == 10 }).count < 2 {
            let n = read(clientFd, &buf, buf.count)
            if n <= 0 { break }
            collected.append(contentsOf: buf[0..<n])
        }
        savedFire.get()?()
        await runTask.value
        close(clientFd)
        let lines = String(decoding: collected, as: UTF8.self).split(separator: "\n")
        XCTAssertGreaterThanOrEqual(lines.count, 2)
        let ack1 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(ack1["id"] as? String, "hb1"); XCTAssertEqual(ack1["type"] as? String, "ack")
        XCTAssertGreaterThanOrEqual(frames.stopCount, 1); XCTAssertGreaterThanOrEqual(cursor.resetCount, 1)
        XCTAssertFalse(SessionRegistry.hasActiveLiveControl)

        // MonitorHandle: normal close removes once; late attach after close removes once immediately
        let normalRemovals = LockedBox(0)
        let h1 = MonitorHandle(remove: { _ in normalRemovals.set(normalRemovals.get() + 1) })
        XCTAssertTrue(h1.attach("tok-1")); h1.close(); h1.close()
        XCTAssertEqual(normalRemovals.get(), 1)
        let lateRemovals = LockedBox(0)
        let h2 = MonitorHandle(remove: { _ in lateRemovals.set(lateRemovals.get() + 1) })
        h2.close(); XCTAssertFalse(h2.attach("tok-2")); h2.close()
        XCTAssertEqual(lateRemovals.get(), 1)
    }

    // CI Determinism + B3: .idle fresh sampleBuffer PTS (1300) vs idle (1250) vs intervening complete frame (1350)
    func testSCKIdleTriggersFreshCaptureWithoutRelabelingOldBuffer() async throws {
        var pb1: CVPixelBuffer?, pb2: CVPixelBuffer?, pb3: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb1), kCVReturnSuccess)
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb2), kCVReturnSuccess)
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb3), kCVReturnSuccess)
        let oldBuf = try XCTUnwrap(pb1), stillBox = LockedBox(try XCTUnwrap(pb2)), newerBox = LockedBox(try XCTUnwrap(pb3))
        let freshCalls = LockedBox(0), injectNewer = LockedBox<(@Sendable () -> Void)?>(nil)
        let src = LiveControlSCKFrameSource(captureStill: { _, _ in
            freshCalls.set(freshCalls.get() + 1)
            injectNewer.get()?()
            return (stillBox.get(), 1300)
        })
        src.recordSample(status: .complete, buffer: oldBuf, tsMs: 1000)

        // 1) No intervening complete frame: idle=1250 triggers still=1300 -> commits (seq=2, ts=1300)
        src.onWaiterRegistered = { src.recordSample(status: .idle, buffer: nil, tsMs: 1250) }
        let outcome = try src.waitForFrame(minSeq: 2, minTsMs: 1200, expectedGen: 0, deadline: .now() + 5.0)
        guard case let .idleAt(idleTs) = outcome else { return XCTFail("Expected .idleAt") }
        XCTAssertEqual(idleTs, 1250)
        let geometry = LiveControlSCKFrameSource.CaptureGeometry(
            displayID: 2, displayFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            cropRect: CGRect(x: -16, y: 10, width: 32, height: 16), maxWidth: 16
        )
        let frame = try await src.encodeOutcome(outcome, geometry: geometry, quality: 0.75, expectedGen: 0, minSeq: 2, minTsMs: 1200)
        XCTAssertEqual(frame.displayID, 2)
        XCTAssertEqual(frame.cropOriginPt, CGPoint(x: -16, y: 10))
        XCTAssertEqual(frame.cropSizePt, CGSize(width: 16, height: 16))
        XCTAssertEqual(freshCalls.get(), 1); XCTAssertEqual(frame.frameSeq, 2); XCTAssertEqual(frame.captureTsMs, 1300)
        let latestOut = try src.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: 0, deadline: .now() + 1.0)
        guard case let .complete(snap) = latestOut else { return XCTFail() }
        XCTAssertEqual(snap.seq, 2); XCTAssertEqual(snap.tsMs, 1300)

        // 2) Intervening complete frame (ts=1350) arrives during captureStill (ts=1300) -> preserves 1350, never overwrites with 1300!
        injectNewer.set { src.recordSample(status: .complete, buffer: newerBox.get(), tsMs: 1350) }
        let preserved = try await src.encodeOutcome(.idleAt(1260), geometry: geometry, quality: 0.75, expectedGen: 0, minSeq: 3, minTsMs: 1250)
        XCTAssertEqual(preserved.frameSeq, 3); XCTAssertEqual(preserved.captureTsMs, 1350)
        let afterPreserved = try src.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: 0, deadline: .now() + 1.0)
        guard case let .complete(snap3) = afterPreserved else { return XCTFail() }
        XCTAssertEqual(snap3.seq, 3); XCTAssertEqual(snap3.tsMs, 1350)

        // 3) Counterexamples: latest=(3,1350), stillTs=1300
        //    (a) minSeq=3, minTsMs=1400 -> capture_failed; (b) minSeq=4, minTsMs=1200 -> capture_failed & latest stays (3,1350)!
        injectNewer.set(nil)
        do {
            _ = try await src.encodeOutcome(.idleAt(1260), geometry: geometry, quality: 0.75, expectedGen: 0, minSeq: 3, minTsMs: 1400)
            XCTFail("Expected minTsMs=1400 > latest.tsMs=1350 to throw capture_failed")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "capture_failed") }
        do {
            _ = try await src.encodeOutcome(.idleAt(1260), geometry: geometry, quality: 0.75, expectedGen: 0, minSeq: 4, minTsMs: 1200)
            XCTFail("Expected minSeq=4 with older stillTs=1300 to throw capture_failed without overwriting (3,1350)")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "capture_failed") }
        let still3 = try src.waitForFrame(minSeq: nil, minTsMs: nil, expectedGen: 0, deadline: .now() + 1.0)
        guard case let .complete(check3) = still3 else { return XCTFail() }
        XCTAssertEqual(check3.seq, 3); XCTAssertEqual(check3.tsMs, 1350)

        src.stopCapture()
        do {
            _ = try await src.captureFrame(cropRect: CGRect(x: 0, y: 0, width: 16, height: 16), maxWidth: 1280, quality: 0.75, minFrameSeq: nil, minCaptureTsMs: nil, timeoutMs: 50)
            XCTFail("Expected captureFrame after stopCapture to reject")
        } catch let e as LiveControlRejectedError { XCTAssertEqual(e.reason, "user_takeover") }
    }

    func testFrontmostFocusedClickSkipsPrimerAndLightMove() throws {
        let frame = CGRect(x: 100, y: 80, width: 800, height: 600)
        let localPt = CGPoint(x: 120, y: 140)

        // 1) skipPrimerWhenFrontmostFocused=true + isFrontmostFocused=true -> only down/up, 0 mouseMoved, 0 (-1,-1), never pollutes primerCache
        let cache1 = BackgroundClickPrimerCache(ttl: 5.0, now: { 100.0 })
        var posted1: [CGEvent] = []
        var d1 = BackgroundMouseDispatcher(targetPID: 4242, windowNumber: 777, windowLayer: 0, windowFrame: frame, modifierFlags: [])
        d1.primerCache = cache1
        d1.pause = { _ in }
        d1.eventSink = { posted1.append($0) }
        d1.skipPrimerWhenFrontmostFocused = true
        d1.isFrontmostFocused = { true }
        try d1.click(at: localPt, button: .left, clicks: 1)

        XCTAssertEqual(posted1.map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertFalse(posted1.contains { $0.location == CGPoint(x: -1, y: -1) })
        XCTAssertTrue(cache1.needsPrime(pid: 4242, windowNumber: 777, now: 100.5))

        // 2) skipPrimerWhenFrontmostFocused=true + isFrontmostFocused=false -> falls back to full primeClick
        let cache2 = BackgroundClickPrimerCache(ttl: 5.0, now: { 100.0 })
        var posted2: [CGEvent] = []
        var d2 = BackgroundMouseDispatcher(targetPID: 4242, windowNumber: 778, windowLayer: 0, windowFrame: frame, modifierFlags: [])
        d2.primerCache = cache2
        d2.pause = { _ in }
        d2.eventSink = { posted2.append($0) }
        d2.skipPrimerWhenFrontmostFocused = true
        d2.isFrontmostFocused = { false }
        try d2.click(at: localPt, button: .left, clicks: 1)

        XCTAssertEqual(posted2.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        XCTAssertEqual(posted2[1].location, CGPoint(x: -1, y: -1))
        XCTAssertEqual(posted2[2].location, CGPoint(x: -1, y: -1))

        // 3) skipPrimerWhenFrontmostFocused=false (default) -> preserves original primeClick behavior
        let cache3 = BackgroundClickPrimerCache(ttl: 5.0, now: { 100.0 })
        var posted3: [CGEvent] = []
        var d3 = BackgroundMouseDispatcher(targetPID: 4242, windowNumber: 779, windowLayer: 0, windowFrame: frame, modifierFlags: [])
        d3.primerCache = cache3
        d3.pause = { _ in }
        d3.eventSink = { posted3.append($0) }
        d3.isFrontmostFocused = { true }
        try d3.click(at: localPt, button: .left, clicks: 1)

        XCTAssertEqual(posted3.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        XCTAssertEqual(posted3[1].location, CGPoint(x: -1, y: -1))
    }

    @MainActor
    func testMacAdaptersCursorLifecycleOwnershipAndCoexistence() async {
        let cursor = DaemonCursor.shared
        let ripple = VirtualDesktopClickRipple.shared
        cursor.tearDown()
        ripple.tearDown()
        defer {
            cursor.tearDown()
            ripple.tearDown()
        }

        // (a) Materialized & VISIBLE stale confinement + stale onPoseApplied (no active VD): onPoseApplied cleared FIRST (0 calls from didSet)
        let onPoseCalls = LockedBox(0)
        let staleBounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        cursor.syncPose(toScreenPoint: CGPoint(x: 400, y: 350))
        cursor.confinementAppKitBounds = staleBounds
        ripple.confinementAppKitBounds = staleBounds
        cursor.showPanel()
        XCTAssertNotNil(cursor.visibleAXScreenPoint)
        cursor.onPoseApplied = { _ in onPoseCalls.set(onPoseCalls.get() + 1) }

        let connA = LiveControlMacAdapters()
        connA.isVirtualDesktopCursorActive = { false }
        await connA.scheduleCursor(to: CGPoint(x: 320, y: 240), kind: .click(button: .left, clicks: 1), window: slackWin)?.value

        XCTAssertEqual(onPoseCalls.get(), 0)
        XCTAssertNil(cursor.onPoseApplied)
        XCTAssertNil(cursor.confinementAppKitBounds)
        XCTAssertNil(ripple.confinementAppKitBounds)
        XCTAssertTrue(cursor.emitClickRipples)
        XCTAssertNotNil(cursor.visibleAXScreenPoint)
        XCTAssertNotNil(cursor.ownerToken)
        if case .display = cursor.debugCurrentAnchor {
        } else {
            XCTFail("Expected .display anchor, got \(String(describing: cursor.debugCurrentAnchor))")
        }

        // (b) New connection takes ownership; old connection reset() does NOT tear down new connection's cursor
        let connB = LiveControlMacAdapters()
        connB.isVirtualDesktopCursorActive = { false }
        await connB.scheduleCursor(to: CGPoint(x: 420, y: 280), kind: .click(button: .left, clicks: 1), window: slackWin)?.value
        let staleGenB = connB.currentCursorGenerationForTesting()

        await connA.resetTask().value
        XCTAssertNotNil(cursor.visibleAXScreenPoint)

        // (c) Deallocated adapter's reset() still tears down its owned cursor; remote hold release (setSuspended(false)) NEVER resurrects it!
        var ephemeral: LiveControlMacAdapters? = LiveControlMacAdapters()
        ephemeral?.isVirtualDesktopCursorActive = { false }
        await ephemeral?.scheduleCursor(to: CGPoint(x: 360, y: 260), kind: .click(button: .left, clicks: 1), window: slackWin)?.value
        XCTAssertNotNil(cursor.visibleAXScreenPoint)
        let deallocReset = ephemeral?.resetTask()
        ephemeral = nil
        await deallocReset?.value
        XCTAssertNil(cursor.visibleAXScreenPoint)
        XCTAssertNil(cursor.ownerToken)

        // Regression B: remote hold ends -> setSuspended(false) must NOT resurrect torn-down LiveControl cursor
        cursor.setSuspended(false)
        XCTAssertNil(cursor.visibleAXScreenPoint)

        // Post-reset glide & stale-generation glide never re-show
        await connB.resetTask().value
        XCTAssertNil(connB.scheduleCursor(to: CGPoint(x: 430, y: 290), kind: .click(button: .left, clicks: 1), window: slackWin))
        connB.applyCursorGlide(to: CGPoint(x: 440, y: 300), kind: .click(button: .left, clicks: 1), window: slackWin, generation: staleGenB)
        XCTAssertNil(cursor.visibleAXScreenPoint)

        // (d) Regression A: LiveControl owns cursor -> virtual desktop starts & parks -> old LiveControl reset() does NOT hide VD cursor
        let connD = LiveControlMacAdapters()
        connD.isVirtualDesktopCursorActive = { false }
        await connD.scheduleCursor(to: CGPoint(x: 300, y: 250), kind: .click(button: .left, clicks: 1), window: slackWin)?.value
        XCTAssertNotNil(cursor.ownerToken)

        let vdBoundsAX = CGRect(x: 100, y: 100, width: 800, height: 600)
        let vdBounds = VirtualDesktopClickRipple.appKitRect(fromScreenRect: vdBoundsAX)
        cursor.confinementAppKitBounds = vdBounds
        cursor.parkOnVirtualDesktop(displayID: CGMainDisplayID(), bounds: vdBoundsAX)
        XCTAssertNil(cursor.ownerToken)
        XCTAssertNotNil(cursor.visibleAXScreenPoint)

        await connD.resetTask().value
        XCTAssertNil(cursor.ownerToken)
        XCTAssertEqual(cursor.confinementAppKitBounds, vdBounds)
        XCTAssertNotNil(cursor.visibleAXScreenPoint)

        // (e) Coexisting active virtual desktop: glide does NOT steal/clear confinement, and reset() does NOT hide virtual desktop cursor
        let connC = LiveControlMacAdapters()
        connC.isVirtualDesktopCursorActive = { true }
        await connC.scheduleCursor(to: CGPoint(x: 200, y: 200), kind: .click(button: .left, clicks: 1), window: slackWin)?.value
        XCTAssertEqual(cursor.confinementAppKitBounds, vdBounds)
        XCTAssertNil(cursor.ownerToken)

        await connC.resetTask().value
        XCTAssertEqual(cursor.confinementAppKitBounds, vdBounds)
        XCTAssertNotNil(cursor.visibleAXScreenPoint)
    }

    func testExecutorForwardsActionKindsAndDragTargetToCursorSink() async {
        let (exec, _, _, _, _, cursor, _) = await makeHarness()

        let rDbl = await exec.execute(act: LiveControlActionRequest(
            actionID: "ck-1", action: .click(x: 200, y: 200, button: .left, clicks: 2), expectedFrameSeq: 1, expectedGeomGen: 1
        ))
        XCTAssertEqual(rDbl.outcome, .posted)
        let rRight = await exec.execute(act: LiveControlActionRequest(
            actionID: "ck-2", action: .click(x: 220, y: 210, button: .right, clicks: 1), expectedFrameSeq: 1, expectedGeomGen: 1
        ))
        XCTAssertEqual(rRight.outcome, .posted)
        let rScroll = await exec.execute(act: LiveControlActionRequest(
            actionID: "ck-3", action: .scroll(x: 240, y: 220, dx: 0, dy: 120), expectedFrameSeq: 1, expectedGeomGen: 1
        ))
        XCTAssertEqual(rScroll.outcome, .posted)
        let rDrag = await exec.execute(act: LiveControlActionRequest(
            actionID: "ck-4", action: .drag(x: 250, y: 230, x2: 350, y2: 330), expectedFrameSeq: 1, expectedGeomGen: 1
        ))
        XCTAssertEqual(rDrag.outcome, .posted)

        XCTAssertEqual(cursor.glides.count, 3)
        XCTAssertEqual(cursor.glides[0].kind, .click(button: .left, clicks: 2))
        XCTAssertEqual(cursor.glides[1].kind, .click(button: .right, clicks: 1))
        XCTAssertEqual(cursor.glides[2].kind, .scroll(direction: "down"))
        XCTAssertEqual(cursor.drags.count, 1)
        XCTAssertEqual(cursor.drags[0].from, CGPoint(x: 250, y: 230))
        XCTAssertEqual(cursor.drags[0].to, CGPoint(x: 350, y: 330))
    }

    func testStopReleasesPhysicalLeaseBeforeSendingAck() async throws {
        let (exec, _, _, _, _, _, _) = await makeHarness()
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverFd = fds[0], clientFd = fds[1]
        let armCount = LockedBox(0)
        let releaseDefer = DispatchSemaphore(value: 0)
        var clientClosed = false
        defer {
            releaseDefer.signal()
            if !clientClosed { close(clientFd) }
        }
        let runTask = Task.detached {
            LiveControlConnection(socket: serverFd).run(
                options: [:], sessionId: "s-stop", executor: exec, skipPermissionCheck: true,
                watchdogArm: { _ in
                    let n = armCount.get() + 1; armCount.set(n)
                    return n >= 2 ? { releaseDefer.wait() } : {}
                }
            )
            close(serverFd)
        }
        var collected = Data(); var buf = [UInt8](repeating: 0, count: 4096)
        func readUntilLines(_ target: Int) {
            while collected.filter({ $0 == 10 }).count < target {
                let n = read(clientFd, &buf, buf.count)
                if n <= 0 { break }
                collected.append(contentsOf: buf[0..<n])
            }
        }
        readUntilLines(1)
        XCTAssertTrue(SessionRegistry.hasActiveLiveControl)
        let stopMsg = Data("{\"id\":\"s1\",\"op\":\"stop\"}\n".utf8)
        _ = stopMsg.withUnsafeBytes { Darwin.write(clientFd, $0.baseAddress!, stopMsg.count) }
        readUntilLines(2)
        let lines = String(decoding: collected, as: UTF8.self).split(separator: "\n")
        XCTAssertGreaterThanOrEqual(lines.count, 2)
        let ack = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(ack["id"] as? String, "s1")
        XCTAssertEqual(ack["type"] as? String, "ack")
        XCTAssertEqual(ack["ok"] as? Bool, true)
        XCTAssertFalse(SessionRegistry.hasActiveLiveControl)
        // Acquire a new physical session BEFORE defer runs to prove release happened before sendJSON.
        let newLease = try XCTUnwrap(SessionRegistry.acquirePhysicalSession())
        defer { SessionRegistry.releasePhysicalSession(id: newLease) }
        releaseDefer.signal()
        close(clientFd); clientClosed = true
        await runTask.value
        // After defer finishes, the newly acquired physical lease must still be held (not released by old defer).
        if let leaked = SessionRegistry.acquireLiveControl() {
            SessionRegistry.releaseLiveControl(id: leaked)
            XCTFail("Old connection defer released the new physical session lease")
        }
    }

    func testHeartbeatAckedImmediatelyDuringBlockedInFlightActAndRenewsWatchdog() async throws {
        let (exec, frames, _, _, input, _, _) = await makeHarness()
        let actStarted = AsyncGate()
        let releaseAct = DispatchSemaphore(value: 0)
        input.onClick = {
            actStarted.open()
            releaseAct.wait()
        }

        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverFd = fds[0], clientFd = fds[1]
        let armCount = LockedBox(0)
        let cancelCount = LockedBox(0)
        var clientClosed = false
        defer {
            releaseAct.signal()
            if !clientClosed { close(clientFd) }
        }
        let runTask = Task.detached {
            LiveControlConnection(socket: serverFd).run(
                options: [:], sessionId: "s-hb-blk", executor: exec, skipPermissionCheck: true,
                watchdogArm: { _ in
                    armCount.set(armCount.get() + 1)
                    return { cancelCount.set(cancelCount.get() + 1) }
                }
            )
            close(serverFd)
        }

        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        func readNextJSON() throws -> [String: Any]? {
            while true {
                if let nl = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<nl])
                    pending.removeSubrange(...nl)
                    return try JSONSerialization.jsonObject(with: line) as? [String: Any]
                }
                let n = read(clientFd, &buf, buf.count)
                if n <= 0 { return nil }
                pending.append(contentsOf: buf[0..<n])
            }
        }
        func writeJSON(_ obj: [String: Any]) throws {
            var d = try JSONSerialization.data(withJSONObject: obj)
            d.append(10)
            _ = d.withUnsafeBytes { Darwin.write(clientFd, $0.baseAddress!, d.count) }
        }

        let startup = try XCTUnwrap(try readNextJSON())
        XCTAssertEqual(startup["type"] as? String, "ack")

        try writeJSON([
            "id": "act-blk", "op": "act", "action_id": "a-blk",
            "expected_frame_seq": 1, "expected_geom_gen": 1,
            "action": ["type": "click", "x": 200, "y": 200],
        ])
        await actStarted.wait()

        // While act is deterministically blocked on semaphore, all 6 heartbeats ack and renew watchdog immediately.
        let armsBeforeHB = armCount.get()
        for i in 1...6 {
            try writeJSON(["id": "hb-\(i)", "op": "heartbeat"])
            let ack = try XCTUnwrap(try readNextJSON(), "Expected heartbeat ack \(i) while act in-flight")
            XCTAssertEqual(ack["id"] as? String, "hb-\(i)")
            XCTAssertEqual(ack["type"] as? String, "ack")
            XCTAssertEqual(ack["ok"] as? Bool, true)
            XCTAssertEqual(armCount.get(), armsBeforeHB + i)
        }
        XCTAssertGreaterThanOrEqual(cancelCount.get(), 6)
        XCTAssertEqual(frames.stopCount, 0)
        XCTAssertTrue(SessionRegistry.hasActiveLiveControl)

        releaseAct.signal()
        let receipt = try XCTUnwrap(try readNextJSON())
        XCTAssertEqual(receipt["id"] as? String, "act-blk")
        XCTAssertEqual(receipt["type"] as? String, "act_receipt")
        XCTAssertEqual(receipt["outcome"] as? String, "posted")

        try writeJSON(["id": "stop-1", "op": "stop"])
        let stopAck = try XCTUnwrap(try readNextJSON())
        XCTAssertEqual(stopAck["id"] as? String, "stop-1")
        XCTAssertEqual(stopAck["type"] as? String, "ack")
        close(clientFd); clientClosed = true
        await runTask.value
    }

    func testStopInterruptsSlowTypeTextAndReleasesLeaseBeforeAck() async throws {
        let (exec, _, _, _, input, cursor, _) = await makeHarness()
        let firstChar = AsyncGate()
        let waitStop = DispatchSemaphore(value: 0)
        cursor.onReset = { waitStop.signal() }
        input.onTypeStep = { idx in
            if idx == 0 {
                firstChar.open()
                waitStop.wait()
            }
        }

        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverFd = fds[0], clientFd = fds[1]
        let armCount = LockedBox(0)
        let releaseDefer = DispatchSemaphore(value: 0)
        var clientClosed = false
        defer {
            waitStop.signal()
            releaseDefer.signal()
            if !clientClosed { close(clientFd) }
        }
        let runTask = Task.detached {
            LiveControlConnection(socket: serverFd).run(
                options: [:], sessionId: "s-stop-type", executor: exec, skipPermissionCheck: true,
                watchdogArm: { _ in
                    let n = armCount.get() + 1; armCount.set(n)
                    return n >= 3 ? { releaseDefer.wait() } : {}
                }
            )
            close(serverFd)
        }

        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        func readNextJSON() throws -> [String: Any]? {
            while true {
                if let nl = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<nl])
                    pending.removeSubrange(...nl)
                    return try JSONSerialization.jsonObject(with: line) as? [String: Any]
                }
                let n = read(clientFd, &buf, buf.count)
                if n <= 0 { return nil }
                pending.append(contentsOf: buf[0..<n])
            }
        }
        func writeJSON(_ obj: [String: Any]) throws {
            var d = try JSONSerialization.data(withJSONObject: obj)
            d.append(10)
            _ = d.withUnsafeBytes { Darwin.write(clientFd, $0.baseAddress!, d.count) }
        }

        _ = try XCTUnwrap(try readNextJSON())
        let longText = String(repeating: "x", count: 150)
        try writeJSON([
            "id": "type-1", "op": "act", "action_id": "t-slow",
            "expected_frame_seq": 1, "expected_geom_gen": 1,
            "action": ["type": "type", "text": longText, "submit": true],
        ])
        await firstChar.wait()

        try writeJSON(["id": "stop-2", "op": "stop"])
        let stopAck = try XCTUnwrap(try readNextJSON())
        XCTAssertEqual(stopAck["id"] as? String, "stop-2")
        XCTAssertEqual(stopAck["type"] as? String, "ack")
        XCTAssertEqual(stopAck["ok"] as? Bool, true)
        XCTAssertEqual(input.log, ["type_char:x"])
        XCTAssertFalse(SessionRegistry.hasActiveLiveControl)
        let newLease = try XCTUnwrap(SessionRegistry.acquirePhysicalSession())
        defer { SessionRegistry.releasePhysicalSession(id: newLease) }

        releaseDefer.signal()
        close(clientFd); clientClosed = true
        await runTask.value
    }

    func testStopFailsClosedWithTransportErrorWhenInFlightActBlocksAndPostsZeroInputsAfterUnblock() async throws {
        let (exec, _, _, _, input, _, _) = await makeHarness()
        let actEntered = AsyncGate()
        let unblockAct = DispatchSemaphore(value: 0)
        let leaseReleased = AsyncGate()
        input.onClickBeforePress = {
            actEntered.open()
            unblockAct.wait()
        }

        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverFd = fds[0], clientFd = fds[1]
        var clientClosed = false
        defer {
            unblockAct.signal()
            if !clientClosed { close(clientFd) }
        }
        let conn = LiveControlConnection(socket: serverFd)
        conn.stopDrainTimeoutMs = 20
        conn.onLeaseReleased = { leaseReleased.open() }
        let runTask = Task.detached {
            conn.run(options: [:], sessionId: "s-stop-stuck", executor: exec, skipPermissionCheck: true)
            close(serverFd)
        }

        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        func readNextJSON() throws -> [String: Any]? {
            while true {
                if let nl = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<nl])
                    pending.removeSubrange(...nl)
                    return try JSONSerialization.jsonObject(with: line) as? [String: Any]
                }
                let n = read(clientFd, &buf, buf.count)
                if n <= 0 { return nil }
                pending.append(contentsOf: buf[0..<n])
            }
        }
        func writeJSON(_ obj: [String: Any]) throws {
            var d = try JSONSerialization.data(withJSONObject: obj)
            d.append(10)
            _ = d.withUnsafeBytes { Darwin.write(clientFd, $0.baseAddress!, d.count) }
        }

        _ = try XCTUnwrap(try readNextJSON())
        try writeJSON([
            "id": "act-stuck", "op": "act", "action_id": "a-stuck",
            "expected_frame_seq": 1, "expected_geom_gen": 1,
            "action": ["type": "click", "x": 200, "y": 200],
        ])
        await actEntered.wait()

        try writeJSON(["id": "stop-stuck", "op": "stop"])
        let reply = try XCTUnwrap(try readNextJSON())
        XCTAssertEqual(reply["id"] as? String, "stop-stuck")
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertEqual(reply["type"] as? String, "error")
        XCTAssertEqual(reply["code"] as? String, "transport_error")
        XCTAssertTrue(SessionRegistry.hasActiveLiveControl, "Lease must stay held while blocked act is still running")

        close(clientFd); clientClosed = true
        await runTask.value
        unblockAct.signal()
        await leaseReleased.wait()
        XCTAssertTrue(input.log.isEmpty, "Unblocked act after stop must post zero inputs")
        XCTAssertFalse(SessionRegistry.hasActiveLiveControl)

        // Concurrent stop during isSecureInput() query must still be caught by post-query stateLock recheck on scroll/openApp/openURL
        for (idx, action) in [
            LiveControlAction.scroll(x: 200, y: 200, dx: 0, dy: 40),
            LiveControlAction.openApp("Slack"),
            LiveControlAction.openURL("https://example.com"),
        ].enumerated() {
            let execRef = LockedBox<LiveControlExecutor?>(nil)
            let stopDuringCheck = LockedBox(false)
            let (e, _, _, _, sink, _, _) = await makeHarness(secure: {
                if stopDuringCheck.get() { execRef.get()?.stop() }
                return false
            })
            execRef.set(e)
            stopDuringCheck.set(true)
            let r = await e.execute(act: LiveControlActionRequest(
                actionID: "race-\(idx)", action: action, expectedFrameSeq: 1, expectedGeomGen: 1
            ))
            XCTAssertEqual(r.outcome, .rejected)
            XCTAssertEqual(r.reason, "user_takeover")
            XCTAssertTrue(sink.log.isEmpty)
        }
    }

    func testReceiptStripsSnappedAXLabelAndOpenAppRejectsSensitiveVaults() async throws {
        let (exec, _, _, ax, input, _, _) = await makeHarness()
        ax.directElement = LiveControlAXCandidate(
            role: "AXButton", label: "Secret Payroll Password",
            frame: CGRect(x: 298, y: 200, width: 20, height: 24), interactive: true, windowID: 101
        )
        let res = await LiveControlConnection.handleMessage([
            "id": "snap-1", "op": "act", "action_id": "a-snap",
            "expected_frame_seq": 1, "expected_geom_gen": 1,
            "action": ["type": "click", "x": 300, "y": 212],
        ], executor: exec)
        let snapped = try XCTUnwrap(res.reply["snapped_ax"] as? [String: Any])
        XCTAssertEqual(snapped["role"] as? String, "AXButton")
        XCTAssertNil(snapped["label"], "snapped_ax must strip label per RFD privacy contract")
        XCTAssertEqual(Set(snapped.keys), ["role", "pt"])
        let pt = try XCTUnwrap(snapped["pt"] as? [String: Any])
        XCTAssertEqual((pt["x"] as? NSNumber)?.doubleValue, 308)
        XCTAssertEqual((pt["y"] as? NSNumber)?.doubleValue, 212)

        input.log.removeAll()
        for (idx, blocked) in ["1Password", "Keychain Access", "com.1password.1password", "1Password.app"].enumerated() {
            let r = await exec.execute(act: LiveControlActionRequest(actionID: "v-\(idx)", action: .openApp(blocked)))
            XCTAssertEqual(r.outcome, .rejected, "Expected \(blocked) to be rejected")
            XCTAssertEqual(r.reason, "permission_denied", "Expected permission_denied for \(blocked)")
        }
        XCTAssertTrue(input.log.isEmpty)

        let allowed = await exec.execute(act: LiveControlActionRequest(actionID: "v-ok", action: .openApp("Slack")))
        XCTAssertEqual(allowed.outcome, .posted)
        XCTAssertEqual(input.log, ["open_app:Slack"])
    }

    func testUnrelatedBackgroundWindowMoveStillPostsWhileCrossDisplayMoveDisplayChangeAndResizeReject() async throws {
        let adapters = LiveControlMacAdapters()
        let displayA = LiveControlMacAdapters.DisplayGeometry(
            id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), pixelWidth: 2880, pixelHeight: 1800
        )
        let displayB = LiveControlMacAdapters.DisplayGeometry(
            id: 2, bounds: CGRect(x: -1920, y: 0, width: 1920, height: 1080), pixelWidth: 1920, pixelHeight: 1080
        )
        let currentDisplays = LockedBox([displayA, displayB])
        adapters.displayProvider = { currentDisplays.get() }

        final class AdapterGeomResolver: LiveControlWindowResolver, @unchecked Sendable {
            private let lock = NSLock()
            let adapters: LiveControlMacAdapters
            var active: LiveControlWindowInfo?
            var windowsByID: [Int: LiveControlWindowInfo] = [:]
            init(adapters: LiveControlMacAdapters) { self.adapters = adapters }
            func activeWindow() -> LiveControlWindowInfo? { lock.withLock { active } }
            func window(id: Int) -> LiveControlWindowInfo? { lock.withLock { windowsByID[id] } }
            func displayBounds(containing _: CGRect?) -> CGRect { CGRect(x: 0, y: 0, width: 1440, height: 900) }
            func displayID(containing rect: CGRect?) -> UInt32 { adapters.displayID(containing: rect) }
            func currentGeomGen() -> Int { adapters.currentGeomGen() }
        }

        let frames = MockFrameSource(); frames.frames = [dummyFrame]
        let resolver = AdapterGeomResolver(adapters: adapters)
        let bgWin = LiveControlWindowInfo(
            windowID: 202, pid: 4002, appName: "Finder", bundleID: "com.apple.finder",
            bounds: CGRect(x: 50, y: 50, width: 600, height: 400)
        )
        resolver.active = slackWin
        resolver.windowsByID = [slackWin.windowID: slackWin, bgWin.windowID: bgWin]
        let input = MockInputSink(); let cursor = MockCursorSink()
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: resolver, axSnapper: MockAXSnapper(),
            inputSink: input, cursorSink: cursor, clock: MockClock(), isScreenLocked: { false }
        )

        guard case let .frame(f0) = await exec.requestFrame(LiveControlFrameRequest()) else { return XCTFail() }
        currentDisplays.set([displayB, displayA])
        XCTAssertEqual(adapters.currentGeomGen(), 1)

        // 1) Unrelated background window moves/resizes -> target window act still posts!
        resolver.windowsByID[bgWin.windowID] = LiveControlWindowInfo(
            windowID: 202, pid: 4002, appName: "Finder", bundleID: "com.apple.finder",
            bounds: CGRect(x: 420, y: 260, width: 900, height: 600)
        )
        let rBgMove = await exec.execute(act: LiveControlActionRequest(
            actionID: "n2-bg", action: .click(x: 200, y: 200, button: .left, clicks: 1),
            expectedFrameSeq: f0.frameSeq, expectedGeomGen: f0.geomGen, anchorWindowID: slackWin.windowID
        ))
        XCTAssertEqual(rBgMove.outcome, .posted)
        XCTAssertEqual(input.log.last, "click:101:200,200:left:1/1")

        // 2) Anchored window translates slightly on same display -> drift translation succeeds
        resolver.windowsByID[slackWin.windowID] = LiveControlWindowInfo(
            windowID: 101, pid: 4001, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap",
            bounds: slackWin.bounds.offsetBy(dx: 35, dy: 20)
        )
        let rDrift = await exec.execute(act: LiveControlActionRequest(
            actionID: "n2-drift", action: .click(x: 200, y: 200, button: .left, clicks: 1),
            expectedFrameSeq: f0.frameSeq, expectedGeomGen: f0.geomGen, anchorWindowID: slackWin.windowID
        ))
        XCTAssertEqual(rDrift.outcome, .posted)
        XCTAssertEqual(input.log.last, "click:101:235,220:left:1/1")

        // 3) Anchored window moves to negative-origin / different-scale secondary display (same size) -> rejected geom_changed
        resolver.windowsByID[slackWin.windowID] = LiveControlWindowInfo(
            windowID: 101, pid: 4001, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap",
            bounds: CGRect(x: -1600, y: 80, width: 1200, height: 800)
        )
        let rCrossDisplay = await exec.execute(act: LiveControlActionRequest(
            actionID: "n2-xdisp", action: .click(x: 200, y: 200, button: .left, clicks: 1),
            expectedFrameSeq: f0.frameSeq, expectedGeomGen: f0.geomGen, anchorWindowID: slackWin.windowID
        ))
        XCTAssertEqual(rCrossDisplay.outcome, .rejected)
        XCTAssertEqual(rCrossDisplay.reason, "geom_changed")

        // 4) Anchored window resizes > 25% on original display -> rejected stale_target
        resolver.windowsByID[slackWin.windowID] = LiveControlWindowInfo(
            windowID: 101, pid: 4001, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap",
            bounds: CGRect(x: 100, y: 80, width: 1600, height: 800)
        )
        let rResize = await exec.execute(act: LiveControlActionRequest(
            actionID: "n2-resize", action: .click(x: 200, y: 200, button: .left, clicks: 1),
            expectedFrameSeq: f0.frameSeq, expectedGeomGen: f0.geomGen, anchorWindowID: slackWin.windowID
        ))
        XCTAssertEqual(rResize.outcome, .rejected)
        XCTAssertEqual(rResize.reason, "stale_target")

        // 5) Anchored window disappears -> rejected stale_target
        resolver.windowsByID.removeValue(forKey: slackWin.windowID)
        let rGone = await exec.execute(act: LiveControlActionRequest(
            actionID: "n2-gone", action: .click(x: 200, y: 200, button: .left, clicks: 1),
            expectedFrameSeq: f0.frameSeq, expectedGeomGen: f0.geomGen, anchorWindowID: slackWin.windowID
        ))
        XCTAssertEqual(rGone.outcome, .rejected)
        XCTAssertEqual(rGone.reason, "stale_target")

        // 6) Display pixel mode / bounds change -> bumps geomGen and rejects geom_changed
        resolver.windowsByID[slackWin.windowID] = slackWin
        currentDisplays.set([
            LiveControlMacAdapters.DisplayGeometry(
                id: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), pixelWidth: 3024, pixelHeight: 1964
            ),
            displayB,
        ])
        let rDisp = await exec.execute(act: LiveControlActionRequest(
            actionID: "n2-disp", action: .click(x: 200, y: 200, button: .left, clicks: 1),
            expectedFrameSeq: f0.frameSeq, expectedGeomGen: f0.geomGen, anchorWindowID: slackWin.windowID
        ))
        XCTAssertEqual(rDisp.outcome, .rejected)
        XCTAssertEqual(rDisp.reason, "geom_changed")
    }

    func testFullDisplayRequestFrameBumpsGeomGenOnActiveWindowChangeNotBackgroundMove() async throws {
        let adapters = LiveControlMacAdapters()
        let displayA = LiveControlMacAdapters.DisplayGeometry(
            id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), pixelWidth: 2880, pixelHeight: 1800
        )
        adapters.displayProvider = { [displayA] }

        final class FullDisplayResolver: LiveControlWindowResolver, @unchecked Sendable {
            private let lock = NSLock()
            let adapters: LiveControlMacAdapters
            var active: LiveControlWindowInfo?
            var windowsByID: [Int: LiveControlWindowInfo] = [:]
            init(adapters: LiveControlMacAdapters) { self.adapters = adapters }
            func activeWindow() -> LiveControlWindowInfo? { lock.withLock { active } }
            func window(id: Int) -> LiveControlWindowInfo? { lock.withLock { windowsByID[id] } }
            func displayBounds(containing _: CGRect?) -> CGRect { CGRect(x: 0, y: 0, width: 1440, height: 900) }
            func displayID(containing rect: CGRect?) -> UInt32 { adapters.displayID(containing: rect) }
            func currentGeomGen() -> Int { adapters.currentGeomGen() }
        }

        let frames = MockFrameSource()
        frames.frames = (1...5).map { seq in
            LiveControlFrame(
                jpegData: Data([0xFF, 0xD8]), imageWidth: 1280, imageHeight: 800,
                captureTsMs: Int64(5000 + seq * 10), frameSeq: UInt64(seq), displayID: 1,
                cropOriginPt: .zero, cropSizePt: .zero
            )
        }
        let resolver = FullDisplayResolver(adapters: adapters)
        let bgWin = LiveControlWindowInfo(
            windowID: 202, pid: 4002, appName: "Finder", bundleID: "com.apple.finder",
            bounds: CGRect(x: 50, y: 50, width: 600, height: 400)
        )
        resolver.active = slackWin
        resolver.windowsByID = [slackWin.windowID: slackWin, bgWin.windowID: bgWin]
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: resolver, axSnapper: MockAXSnapper(),
            inputSink: MockInputSink(), cursorSink: MockCursorSink(), clock: MockClock(),
            isScreenLocked: { false }, defaultCrop: "display"
        )

        guard case let .frame(f1) = await exec.requestFrame(LiveControlFrameRequest(crop: "display", minFrameSeq: 1)) else {
            return XCTFail()
        }
        // Unrelated background window moves/resizes -> geom_gen stays constant on full-display frame
        resolver.windowsByID[bgWin.windowID] = LiveControlWindowInfo(
            windowID: 202, pid: 4002, appName: "Finder", bundleID: "com.apple.finder",
            bounds: CGRect(x: 300, y: 200, width: 800, height: 500)
        )
        guard case let .frame(f2) = await exec.requestFrame(LiveControlFrameRequest(crop: "display", minFrameSeq: 2)) else {
            return XCTFail()
        }
        XCTAssertEqual(f2.geomGen, f1.geomGen)

        // Target active window bounds change -> geom_gen strictly increments even when full display cropRect is unchanged
        let movedSlack = LiveControlWindowInfo(
            windowID: slackWin.windowID, pid: slackWin.pid, appName: slackWin.appName, bundleID: slackWin.bundleID,
            bounds: slackWin.bounds.offsetBy(dx: 40, dy: 20)
        )
        resolver.active = movedSlack
        resolver.windowsByID[slackWin.windowID] = movedSlack
        guard case let .frame(f3) = await exec.requestFrame(LiveControlFrameRequest(crop: "display", minFrameSeq: 3)) else {
            return XCTFail()
        }
        XCTAssertGreaterThan(f3.geomGen, f2.geomGen)

        // Target active window identity changes at same bounds -> geom_gen strictly increments
        let otherWin = LiveControlWindowInfo(
            windowID: 303, pid: 4003, appName: "Notes", bundleID: "com.apple.Notes", bounds: movedSlack.bounds
        )
        resolver.active = otherWin
        resolver.windowsByID[otherWin.windowID] = otherWin
        guard case let .frame(f4) = await exec.requestFrame(LiveControlFrameRequest(crop: "display", minFrameSeq: 4)) else {
            return XCTFail()
        }
        XCTAssertGreaterThan(f4.geomGen, f3.geomGen)
    }

    private final class MockAXProvider: LiveControlAXProvider, @unchecked Sendable {
        private let lock = NSLock()
        var calls = 0
        var handler: (@Sendable (LiveControlWindowInfo, CGRect, Int64, LiveControlClock, @escaping @Sendable () -> Bool) -> LiveControlAXScanResult)?
        func scanWindow(_ window: LiveControlWindowInfo, cropRect: CGRect, deadlineMs: Int64, clock: LiveControlClock,
                        isCancelled: @escaping @Sendable () -> Bool) -> LiveControlAXScanResult {
            let fn = lock.withLock { calls += 1; return handler }
            return fn?(window, cropRect, deadlineMs, clock, isCancelled) ?? .elements([], truncated: false)
        }
    }

    func testAXDiffBudgetCapsRolesLabelStrippingAndBoundedBFS() async throws {
        let provider = MockAXProvider(), clock = MockClock()
        let diff = LiveControlAXDiff(provider: provider, clock: clock, schedule: { $0() })
        let frames = MockFrameSource()
        frames.frames = [dummyFrame, LiveControlFrame(jpegData: Data([0xFF, 0xD8]), imageWidth: 1280, imageHeight: 800,
                                                      captureTsMs: 5010, frameSeq: 2, displayID: 1, cropOriginPt: .zero, cropSizePt: .zero)]
        let windows = MockWindowResolver(); windows.active = slackWin; windows.windowsByID[slackWin.windowID] = slackWin
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: windows, axSnapper: MockAXSnapper(), inputSink: MockInputSink(),
            cursorSink: MockCursorSink(), clock: clock, isScreenLocked: { false }, axMode: .snapshot, axDiff: diff
        )

        // 1) 60 controls with long UTF-8 labels + text_field/search_field + AXSecureTextField + offscreen + unknown role
        let longCJK = String(repeating: "设", count: 25) // 75 UTF-8 bytes -> must truncate <= 48B cleanly
        provider.handler = { _, _, _, _, _ in
            var raw: [LiveControlAXRawElement] = [
                .init(key: .token("sec1"), role: "AXSecureTextField", frame: CGRect(x: 110, y: 100, width: 100, height: 24), label: "secret-pw"),
                .init(key: .token("sec2"), role: "AXTextField", subrole: "AXSecureTextField", frame: CGRect(x: 110, y: 130, width: 100, height: 24), label: "secret-pw2"),
                .init(key: .token("tf1"), role: "AXTextField", frame: CGRect(x: 110.4, y: 160.6, width: 200.2, height: 28.4), label: "typed-secret"),
                .init(key: .token("sf1"), role: "AXTextField", subrole: "AXSearchField", frame: CGRect(x: 110, y: 200, width: 180, height: 26), label: "search-query"),
                .init(key: .token("off"), role: "AXButton", frame: CGRect(x: 5000, y: 5000, width: 80, height: 24), label: "Offscreen"),
                .init(key: .token("static"), role: "AXStaticText", frame: CGRect(x: 110, y: 240, width: 120, height: 20), label: "Free body text"),
            ]
            for i in 0..<60 {
                raw.append(.init(key: .token("b-\(i)"), role: "AXButton", frame: CGRect(x: 120 + i, y: 100, width: 80, height: 24), label: "\(longCJK)-\(i)"))
            }
            return .elements(raw, truncated: false)
        }
        guard case let .frame(f1) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 1)) else { return XCTFail() }
        let ax1 = try XCTUnwrap(f1.ax)
        XCTAssertEqual(ax1.mode, .full); XCTAssertNil(ax1.baseSeq); XCTAssertTrue(ax1.remove.isEmpty)
        XCTAssertTrue(ax1.truncated)
        XCTAssertLessThanOrEqual(ax1.upsert.count, 50)
        XCTAssertLessThanOrEqual(ax1.encodedUTF8Size(), 3_000)
        let tf = try XCTUnwrap(ax1.upsert.first { $0.role == "text_field" })
        XCTAssertNil(tf.label); XCTAssertNil(tf.jsonObject()["label"])
        XCTAssertEqual(tf.rectPt, LiveControlAXRect(x: 110, y: 161, width: 200, height: 28))
        let sf = try XCTUnwrap(ax1.upsert.first { $0.role == "search_field" })
        XCTAssertNil(sf.label); XCTAssertNil(sf.jsonObject()["label"])
        XCTAssertFalse(ax1.upsert.contains { $0.role.contains("Secure") || $0.role == "AXStaticText" || ($0.label ?? "").contains("Offscreen") })
        for node in ax1.upsert where node.label != nil {
            XCTAssertLessThanOrEqual(node.label!.utf8.count, 48)
        }

        // 2) Short labels: 60 controls -> capped at exactly 50 nodes
        provider.handler = { _, _, _, _, _ in
            let raw = (0..<60).map { i in
                LiveControlAXRawElement(key: .token("s-\(i)"), role: "AXButton", frame: CGRect(x: 120 + i, y: 100, width: 20, height: 20), label: "B")
            }
            return .elements(raw, truncated: false)
        }
        // Check 50 cap via short labels where 50 nodes fit under 3000B? Wait: 50 compact nodes might exceed 3000B (~50*100B), so assert <=50 AND <=3000B!
        guard case let .frame(f2) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 2)) else { return XCTFail() }
        let ax2 = try XCTUnwrap(f2.ax)
        XCTAssertLessThanOrEqual(ax2.upsert.count, 50)
        XCTAssertLessThanOrEqual(ax2.encodedUTF8Size(), 3_000)
        XCTAssertTrue(ax2.truncated)

        // 3) A tighter BFS budget honors its depth and child caps and skips secure subtrees.
        struct FakeNode { let id: String; let depth: Int; let secure: Bool; let children: [FakeNode] }
        let deepLeaf = FakeNode(id: "d5", depth: 5, secure: false, children: [])
        let d4 = FakeNode(id: "d4", depth: 4, secure: false, children: [deepLeaf])
        let d3 = FakeNode(id: "d3", depth: 3, secure: false, children: [d4])
        let d2 = FakeNode(id: "d2", depth: 2, secure: false, children: [d3])
        let secureBranch = FakeNode(id: "sec", depth: 1, secure: true, children: [FakeNode(id: "sec-child", depth: 2, secure: false, children: [])])
        let wideKids = (0..<15).map { FakeNode(id: "w\($0)", depth: 1, secure: false, children: []) }
        let root = FakeNode(id: "r", depth: 0, secure: false, children: [FakeNode(id: "d1", depth: 1, secure: false, children: [d2]), secureBranch] + wideKids)
        var visitedIDs: [String] = []
        let bfsRes = LiveControlMacAXProvider.walkBoundedBFS(
            root: root, maxDepth: 4, maxChildren: 12,
            inspect: { n in
                visitedIDs.append(n.id)
                if n.secure { return (nil, true) }
                return (LiveControlAXRawElement(key: .token(n.id), role: "button", frame: CGRect(x: 10, y: 10, width: 20, height: 20)), false)
            },
            children: { $0.children }
        )
        guard case let .elements(bfsEls, truncated: bfsTrunc) = bfsRes else { return XCTFail() }
        XCTAssertTrue(bfsTrunc)
        XCTAssertFalse(visitedIDs.contains("d5"), "depth > 4 must not be visited")
        XCTAssertFalse(visitedIDs.contains("sec-child"), "AXSecureTextField subtree must be skipped")
        XCTAssertFalse(visitedIDs.contains("w10"), "children beyond max 12 per parent must not be enqueued")
        XCTAssertTrue(visitedIDs.contains("d4"))
        XCTAssertFalse(bfsEls.contains { $0.key == .token("sec") })

        // 3b) Pure narrow deep tree d0->d1->d2->d3->d4->d5 (no wide siblings) marks truncated=true and forwards it through unchanged; shallow tree is false
        let narrowD5 = FakeNode(id: "nd5", depth: 5, secure: false, children: [])
        let narrowRoot = FakeNode(id: "nd0", depth: 0, secure: false, children: [
            FakeNode(id: "nd1", depth: 1, secure: false, children: [
                FakeNode(id: "nd2", depth: 2, secure: false, children: [
                    FakeNode(id: "nd3", depth: 3, secure: false, children: [
                        FakeNode(id: "nd4", depth: 4, secure: false, children: [narrowD5]),
                    ]),
                ]),
            ]),
        ])
        var narrowVisited: [String] = []
        let narrowRes = LiveControlMacAXProvider.walkBoundedBFS(
            root: narrowRoot, maxDepth: 4,
            inspect: { n in
                narrowVisited.append(n.id)
                return (LiveControlAXRawElement(key: .token(n.id), role: "button", frame: CGRect(x: 120, y: 100, width: 40, height: 20), label: n.id), false)
            },
            children: { $0.children }
        )
        guard case let .elements(narrowEls, truncated: narrowTrunc) = narrowRes else { return XCTFail() }
        XCTAssertTrue(narrowTrunc, "Narrow deep tree reaching maxDepth must report truncated=true")
        XCTAssertTrue(narrowVisited.contains("nd4"))
        XCTAssertFalse(narrowVisited.contains("nd5"))
        let narrowDiff = LiveControlAXDiff(provider: provider, clock: clock, schedule: { $0() })
        provider.handler = { _, _, _, _, _ in .elements(narrowEls, truncated: narrowTrunc) }
        let narrowP1 = narrowDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 1, axBaseSeq: nil)
        XCTAssertEqual(narrowP1?.mode, .full); XCTAssertEqual(narrowP1?.truncated, true)
        let narrowP2 = narrowDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 2, axBaseSeq: 1)
        XCTAssertEqual(narrowP2?.mode, .unchanged); XCTAssertEqual(narrowP2?.truncated, true)

        let shallowRoot = FakeNode(id: "sh0", depth: 0, secure: false, children: [
            FakeNode(id: "sh1", depth: 1, secure: false, children: [FakeNode(id: "sh2", depth: 2, secure: false, children: [])]),
        ])
        let shallowRes = LiveControlMacAXProvider.walkBoundedBFS(
            root: shallowRoot,
            inspect: { n in (LiveControlAXRawElement(key: .token(n.id), role: "button", frame: CGRect(x: 120, y: 100, width: 40, height: 20), label: n.id), false) },
            children: { $0.children }
        )
        guard case let .elements(_, truncated: shallowTrunc) = shallowRes else { return XCTFail() }
        XCTAssertFalse(shallowTrunc, "Shallow tree below maxDepth must report truncated=false")

        // 4) Strict 11-role whitelist verification
        let allowed: Set<String> = ["button", "text_field", "search_field", "link", "tab", "menu_item", "checkbox", "radio", "popup", "row", "cell"]
        for (r, sr) in [
            ("AXButton", nil), ("AXTextField", nil), ("AXTextArea", nil), ("AXTextField", "AXSearchField"), ("AXSearchField", nil),
            ("AXLink", nil), ("AXTab", nil), ("AXRadioButton", "AXTabButton"), ("AXMenuItem", nil), ("AXMenuBarItem", nil),
            ("AXCheckBox", nil), ("AXRadioButton", nil), ("AXPopUpButton", nil), ("AXComboBox", nil), ("AXRow", nil), ("AXCell", nil),
        ] as [(String, String?)] {
            let norm = try XCTUnwrap(LiveControlAXDiff.normalizeRole(r, subrole: sr))
            XCTAssertTrue(allowed.contains(norm), "Unexpected normalized role \(norm)")
        }
        for (r, sr) in [("AXSecureTextField", nil), ("AXTextField", "AXSecureTextField"), ("AXStaticText", nil), ("AXGroup", nil), ("AXWebArea", nil)] as [(String, String?)] {
            XCTAssertNil(LiveControlAXDiff.normalizeRole(r, subrole: sr))
        }
    }

    func testAXDiffPrivacyExclusionStateTransitionsAndActPiggyback() async throws {
        let provider = MockAXProvider(), clock = MockClock(); clock.currentMs = 5000
        let diff = LiveControlAXDiff(provider: provider, clock: clock, schedule: { $0() })
        let frames = MockFrameSource()
        frames.frames = (1...12).map { s in
            LiveControlFrame(jpegData: Data([0xFF, 0xD8]), imageWidth: 1280, imageHeight: 800,
                             captureTsMs: Int64(5000 + s * 10), frameSeq: UInt64(s), displayID: 1, cropOriginPt: .zero, cropSizePt: .zero)
        }
        let windows = MockWindowResolver(); windows.active = slackWin; windows.windowsByID[slackWin.windowID] = slackWin
        let secureBox = LockedBox(false), secureChecks = LockedBox(0)
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: windows, axSnapper: MockAXSnapper(), inputSink: MockInputSink(),
            cursorSink: MockCursorSink(), clock: clock,
            isSecureInput: { secureChecks.set(secureChecks.get() + 1); return secureBox.get() },
            isScreenLocked: { false }, axMode: .delta, axDiff: diff
        )

        let btnA = LiveControlAXRawElement(key: .token("a"), role: "AXButton", frame: CGRect(x: 120, y: 100, width: 80, height: 24), label: "Settings")
        let btnB = LiveControlAXRawElement(key: .token("b"), role: "AXButton", frame: CGRect(x: 220, y: 100, width: 80, height: 24), label: "Archive")
        let btnC = LiveControlAXRawElement(key: .token("c"), role: "AXButton", frame: CGRect(x: 320, y: 100, width: 80, height: 24), label: "Inbox")
        let btnD = LiveControlAXRawElement(key: .token("d"), role: "AXButton", frame: CGRect(x: 420, y: 100, width: 80, height: 24), label: "Reply")
        let btnAFocused = LiveControlAXRawElement(key: .token("a"), role: "AXButton", frame: CGRect(x: 120, y: 100, width: 80, height: 24), focused: true, label: "Settings")

        // 1) Initial frame (no ax_base_seq) -> full, and isSecureInput is only checked by requestFrame pre/post preconditions (2 calls, no redundant beginScan probe)
        provider.handler = { _, _, _, _, _ in .elements([btnA, btnB, btnC, btnD], truncated: false) }
        guard case let .frame(f1) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 1)) else { return XCTFail() }
        XCTAssertEqual(secureChecks.get(), 2, "beginScan must not run a redundant 3rd isSecureInput probe")
        let ax1 = try XCTUnwrap(f1.ax)
        XCTAssertEqual(ax1.mode, .full); XCTAssertNil(ax1.baseSeq); XCTAssertEqual(ax1.upsert.count, 4); XCTAssertTrue(ax1.remove.isEmpty)
        let idA = ax1.upsert[0].id, idD = ax1.upsert[3].id

        // 2) Same window + matching ax_base_seq=1 + 1 modified (a) + 1 removed (d) -> delta
        provider.handler = { _, _, _, _, _ in .elements([btnAFocused, btnB, btnC], truncated: false) }
        guard case let .frame(f2) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 2, axBaseSeq: 1)) else { return XCTFail() }
        let ax2 = try XCTUnwrap(f2.ax)
        XCTAssertEqual(ax2.mode, .delta); XCTAssertEqual(ax2.baseSeq, 1)
        XCTAssertEqual(ax2.upsert.map(\.id), [idA]); XCTAssertEqual(ax2.upsert.first?.focused, true)
        XCTAssertEqual(ax2.remove, [idD])

        // 3) Same window + matching ax_base_seq=2 + no change -> unchanged (truncated: false)
        guard case let .frame(f3) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 3, axBaseSeq: 2)) else { return XCTFail() }
        let ax3 = try XCTUnwrap(f3.ax)
        XCTAssertEqual(ax3.mode, .unchanged); XCTAssertEqual(ax3.baseSeq, 2)
        XCTAssertTrue(ax3.upsert.isEmpty); XCTAssertTrue(ax3.remove.isEmpty); XCTAssertFalse(ax3.truncated)

        // 3b) Same window + matching ax_base_seq=3 + no change in visible nodes, but scan was truncated (>50/BFS cap) -> unchanged MUST forward truncated: true
        provider.handler = { _, _, _, _, _ in .elements([btnAFocused, btnB, btnC], truncated: true) }
        guard case let .frame(f3b) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 4, axBaseSeq: 3)) else { return XCTFail() }
        let ax3b = try XCTUnwrap(f3b.ax)
        XCTAssertEqual(ax3b.mode, .unchanged); XCTAssertEqual(ax3b.baseSeq, 3)
        XCTAssertTrue(ax3b.upsert.isEmpty); XCTAssertTrue(ax3b.remove.isEmpty); XCTAssertTrue(ax3b.truncated)

        // 4) Stale ax_base_seq=1 (last published was 4) -> full
        provider.handler = { _, _, _, _, _ in .elements([btnAFocused, btnB, btnC], truncated: false) }
        guard case let .frame(f4) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 5, axBaseSeq: 1)) else { return XCTFail() }
        let ax4 = try XCTUnwrap(f4.ax)
        XCTAssertEqual(ax4.mode, .full); XCTAssertNil(ax4.baseSeq); XCTAssertTrue(ax4.remove.isEmpty); XCTAssertEqual(ax4.upsert.count, 3)

        // 4b) Delta serialized size >= full size (all elements replaced) -> falls back to full
        let btnX = LiveControlAXRawElement(key: .token("x"), role: "AXButton", frame: CGRect(x: 120, y: 100, width: 80, height: 24), label: "NewA")
        let btnY = LiveControlAXRawElement(key: .token("y"), role: "AXButton", frame: CGRect(x: 220, y: 100, width: 80, height: 24), label: "NewB")
        let btnZ = LiveControlAXRawElement(key: .token("z"), role: "AXButton", frame: CGRect(x: 320, y: 100, width: 80, height: 24), label: "NewC")
        provider.handler = { _, _, _, _, _ in .elements([btnX, btnY, btnZ], truncated: false) }
        guard case let .frame(f4b) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 6, axBaseSeq: 5)) else { return XCTFail() }
        let ax4b = try XCTUnwrap(f4b.ax)
        XCTAssertEqual(ax4b.mode, .full, "When delta bytes >= full bytes, must fall back to full")
        XCTAssertNil(ax4b.baseSeq); XCTAssertTrue(ax4b.remove.isEmpty)

        // 5) act with return_frame_after_ms + ax_base_seq=6 via LiveControlConnection.handleMessage -> next_frame carries ax (unchanged)
        let actReply = await LiveControlConnection.handleMessage([
            "id": "a-ax", "op": "act", "action_id": "a-ax", "expected_frame_seq": 6, "expected_geom_gen": f4b.geomGen,
            "action": ["type": "click", "x": 200, "y": 200], "return_frame_after_ms": 0, "ax_base_seq": 6,
        ], executor: exec)
        let nf = try XCTUnwrap(actReply.reply["next_frame"] as? [String: Any])
        let nfAX = try XCTUnwrap(nf["ax"] as? [String: Any])
        XCTAssertEqual(nfAX["mode"] as? String, "unchanged"); XCTAssertEqual((nfAX["base_seq"] as? NSNumber)?.uint64Value, 6)

        // 5b) zoomRect change clears baseline -> full
        guard case let .frame(fZoom) = await exec.requestFrame(LiveControlFrameRequest(
            zoomRect: CGRect(x: 100, y: 80, width: 500, height: 300), minFrameSeq: 8, axBaseSeq: 7
        )) else { return XCTFail() }
        XCTAssertEqual(fZoom.ax?.mode, .full); XCTAssertNil(fZoom.ax?.baseSeq)

        // 6) Switch to 1Password (privacy vault) -> 0 provider calls + mode: "clear"
        let callsBeforeVault = provider.calls
        windows.active = LiveControlWindowInfo(windowID: 999, pid: 9999, appName: "1Password", bundleID: "com.1password.1password", bounds: slackWin.bounds)
        guard case let .frame(f6) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 9, axBaseSeq: 8)) else { return XCTFail() }
        XCTAssertEqual(provider.calls, callsBeforeVault, "Vault app must trigger zero AX scans")
        let ax6 = try XCTUnwrap(f6.ax)
        XCTAssertEqual(ax6.mode, .clear); XCTAssertNil(ax6.baseSeq); XCTAssertTrue(ax6.upsert.isEmpty); XCTAssertTrue(ax6.remove.isEmpty)

        // 7) Window disappears (activeWindow == nil) -> 0 provider calls + mode: "clear"
        windows.active = nil
        guard case let .frame(f7) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 10, axBaseSeq: 9)) else { return XCTFail() }
        XCTAssertEqual(provider.calls, callsBeforeVault)
        XCTAssertEqual(f7.ax?.mode, .clear)

        // 7b) Secure input rejects frame and makes 0 provider calls
        windows.active = slackWin; secureBox.set(true)
        let secRes = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 11))
        XCTAssertEqual(secRes, .rejected(reason: "secure_input"))
        XCTAssertEqual(provider.calls, callsBeforeVault)
        secureBox.set(false)

        // 8) ax_mode == "off" omits ax completely (100% backwards compatible)
        let offExec = LiveControlExecutor(
            frameSource: frames, windowResolver: windows, axSnapper: MockAXSnapper(), inputSink: MockInputSink(),
            cursorSink: MockCursorSink(), clock: clock, isScreenLocked: { false }, axMode: .off, axDiff: diff
        )
        let offMsg = await LiveControlConnection.handleMessage(["id": "off-1", "op": "frame_req", "min_frame_seq": 11], executor: offExec)
        XCTAssertEqual(offMsg.reply["type"] as? String, "frame")
        XCTAssertNil(offMsg.reply["ax"])
    }

    func testAXWalkTimeoutKeepsCollectedControlsButCancellationDiscardsThem() {
        let button = LiveControlAXRawElement(key: .token("ok"), role: "AXButton", frame: slackWin.bounds)
        func walk(_ element: LiveControlAXRawElement?, abort: LiveControlMacAXProvider.Abort) -> LiveControlAXScanResult {
            LiveControlMacAXProvider.walkBoundedBFS(root: 0, inspect: { _ in (element, false) }, children: { _ in throw abort })
        }
        XCTAssertEqual(walk(button, abort: .timedOut), .elements([button], truncated: true))
        XCTAssertEqual(walk(nil, abort: .timedOut), .timedOut)
        XCTAssertEqual(walk(button, abort: .cancelled), .unavailable)
    }

    func testOnlyEmptyOverdueAXScansTriggerCooldown() {
        let provider = MockAXProvider(), clock = MockClock()
        let diff = LiveControlAXDiff(provider: provider, clock: clock, schedule: { $0() })
        func collect(_ seq: UInt64) -> LiveControlAXPayload? {
            diff.beginScan(window: slackWin, cropRect: slackWin.bounds)
                .collectNow(mode: .snapshot, geomGen: 1, zoomRect: nil, frameSeq: seq, axBaseSeq: nil)
        }
        provider.handler = { window, _, deadline, _, _ in
            clock.currentMs = deadline + 1
            return .elements([.init(key: .token("ok"), role: "AXButton", frame: window.bounds)], truncated: false)
        }
        for seq in 1...3 {
            let payload = collect(UInt64(seq))
            XCTAssertEqual(payload?.upsert.map(\.role), ["button"])
            XCTAssertEqual(payload?.truncated, true)
        }
        XCTAssertEqual(provider.calls, 3)
        provider.handler = { _, _, deadline, _, _ in
            clock.currentMs = deadline + 1
            return .elements([], truncated: false)
        }
        XCTAssertNil(collect(4))
        XCTAssertNil(collect(5))
        XCTAssertNil(collect(6))
        XCTAssertEqual(provider.calls, 5)
    }

    func testAXDiffPerPIDCircuitBreakerAndZeroWaitFailOpen() async throws {
        // 1) Per-PID circuit breaker: 2 consecutive timeouts -> 5s cooldown (injectable MockClock, 0 real sleep)
        let provider = MockAXProvider(), clock = MockClock(); clock.currentMs = 10_000
        let diff = LiveControlAXDiff(provider: provider, clock: clock, schedule: { $0() })
        let frames = MockFrameSource()
        frames.frames = (1...8).map { s in
            LiveControlFrame(jpegData: Data([0xFF, 0xD8]), imageWidth: 1280, imageHeight: 800,
                             captureTsMs: Int64(5000 + s * 10), frameSeq: UInt64(s), displayID: 1, cropOriginPt: .zero, cropSizePt: .zero)
        }
        let windows = MockWindowResolver(); windows.active = slackWin; windows.windowsByID[slackWin.windowID] = slackWin
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: windows, axSnapper: MockAXSnapper(), inputSink: MockInputSink(),
            cursorSink: MockCursorSink(), clock: clock, isScreenLocked: { false }, axMode: .delta, axDiff: diff
        )
        let okBtn = LiveControlAXRawElement(key: .token("ok"), role: "button", frame: CGRect(x: 120, y: 100, width: 60, height: 24), label: "OK")
        provider.handler = { _, _, _, _, _ in .timedOut }
        guard case let .frame(t1) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 1)) else { return XCTFail() }
        XCTAssertNil(t1.ax); XCTAssertEqual(provider.calls, 1)
        guard case let .frame(t2) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 2)) else { return XCTFail() }
        XCTAssertNil(t2.ax); XCTAssertEqual(provider.calls, 2)

        // During 5s cooldown (10_000..<15_000): PID 4001 makes 0 provider calls
        provider.handler = { _, _, _, _, _ in .elements([okBtn], truncated: false) }
        clock.currentMs = 14_999
        guard case let .frame(cd) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 3)) else { return XCTFail() }
        XCTAssertNil(cd.ax); XCTAssertEqual(provider.calls, 2, "PID in 5s cooldown must not invoke provider")

        // Another PID (4002) is NOT affected by PID 4001's cooldown
        let notesWin = LiveControlWindowInfo(windowID: 202, pid: 4002, appName: "Notes", bundleID: "com.apple.Notes", bounds: slackWin.bounds)
        windows.active = notesWin
        guard case let .frame(other) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 4)) else { return XCTFail() }
        XCTAssertEqual(other.ax?.mode, .full); XCTAssertEqual(provider.calls, 3)

        // At 15_000ms cooldown expires -> PID 4001 scans again and recovers
        windows.active = slackWin; clock.currentMs = 15_000
        guard case let .frame(rec) = await exec.requestFrame(LiveControlFrameRequest(minFrameSeq: 5)) else { return XCTFail() }
        XCTAssertEqual(rec.ax?.mode, .full); XCTAssertEqual(provider.calls, 4)

        // 2) An AX scan that exceeds the collection budget does not suppress its frame
        let asyncProvider = MockAXProvider(), scanEntered = DispatchSemaphore(value: 0), releaseScan = DispatchSemaphore(value: 0)
        defer { releaseScan.signal() }
        asyncProvider.handler = { _, _, _, _, _ in scanEntered.signal(); releaseScan.wait(); return .elements([okBtn], truncated: false) }
        let asyncFrames = MockFrameSource(); asyncFrames.frames = frames.frames
        asyncFrames.onCapture = { scanEntered.wait() }
        let asyncDiff = LiveControlAXDiff(provider: asyncProvider, clock: clock)
        let asyncExec = LiveControlExecutor(
            frameSource: asyncFrames, windowResolver: windows, axSnapper: MockAXSnapper(), inputSink: MockInputSink(),
            cursorSink: MockCursorSink(), clock: clock, isScreenLocked: { false }, axMode: .delta, axDiff: asyncDiff
        )
        guard case let .frame(fastFrame) = await asyncExec.requestFrame(LiveControlFrameRequest(minFrameSeq: 6)) else { return XCTFail() }
        XCTAssertNil(fastFrame.ax, "Slow AX scan must omit AX and preserve frame capture")
        // While first scan is still in-flight (busy), next frame fails-open immediately with 0 extra provider calls
        asyncFrames.onCapture = nil
        let callsWhileBusy = asyncProvider.calls
        guard case let .frame(busyFrame) = await asyncExec.requestFrame(LiveControlFrameRequest(minFrameSeq: 7)) else { return XCTFail() }
        XCTAssertNil(busyFrame.ax); XCTAssertEqual(asyncProvider.calls, callsWhileBusy)
        releaseScan.signal()

        // 3) Truncated delta (20 existing buttons lengthen labels past 3000B) MUST fall back to full and leave zero stale entries in baseline
        let truncProvider = MockAXProvider()
        let truncDiff = LiveControlAXDiff(provider: truncProvider, clock: clock, schedule: { $0() })
        let shortButtons = (0..<20).map { i in
            LiveControlAXRawElement(key: .token("k-\(i)"), role: "AXButton", frame: CGRect(x: 120 + i * 5, y: 100, width: 40, height: 24), label: "B\(i)")
        }
        truncProvider.handler = { _, _, _, _, _ in .elements(shortButtons, truncated: false) }
        let d1 = try XCTUnwrap(truncDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 1, axBaseSeq: nil))
        XCTAssertEqual(d1.mode, .full); XCTAssertEqual(d1.upsert.count, 20); XCTAssertFalse(d1.truncated)
        let longButtons = (0..<20).map { i in
            LiveControlAXRawElement(key: .token("k-\(i)"), role: "AXButton", frame: CGRect(x: 120 + i * 5, y: 100, width: 40, height: 24),
                                    label: String(format: "LongButtonLabel-%02d-XXXXXXXXXXXXXXXXXXXXXXXXXXXXX", i))
        }
        truncProvider.handler = { _, _, _, _, _ in .elements(longButtons, truncated: false) }
        let d2 = try XCTUnwrap(truncDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 2, axBaseSeq: 1))
        XCTAssertEqual(d2.mode, .full, "Truncated delta must fall back to full to avoid stale entries")
        XCTAssertNil(d2.baseSeq); XCTAssertTrue(d2.remove.isEmpty); XCTAssertTrue(d2.truncated)
        XCTAssertLessThan(d2.upsert.count, 20); XCTAssertLessThanOrEqual(d2.encodedUTF8Size(), 3_000)
        XCTAssertTrue(d2.upsert.allSatisfy { ($0.label ?? "").hasPrefix("LongButtonLabel-") })
        // Next frame emitting only the kept nodes from d2 must be unchanged (proving dropped IDs are not kept in baseline)
        let keptOnly = Array(longButtons.prefix(d2.upsert.count))
        truncProvider.handler = { _, _, _, _, _ in .elements(keptOnly, truncated: false) }
        let d3 = try XCTUnwrap(truncDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 3, axBaseSeq: 2))
        XCTAssertEqual(d3.mode, .unchanged); XCTAssertEqual(d3.baseSeq, 2); XCTAssertTrue(d3.remove.isEmpty)

        // 4) reset() generation fence discards stale pending scan and .unavailable resets consecutive PID timeout count
        let fenceProvider = MockAXProvider()
        let fenceDiff = LiveControlAXDiff(provider: fenceProvider, clock: clock, schedule: { $0() })
        fenceProvider.handler = { _, _, _, _, _ in .elements([okBtn], truncated: false) }
        let stalePending = fenceDiff.beginScan(window: slackWin, cropRect: slackWin.bounds)
        fenceDiff.reset()
        XCTAssertNil(stalePending.collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 1, axBaseSeq: nil))
        let afterFence = try XCTUnwrap(fenceDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 2, axBaseSeq: 1))
        XCTAssertEqual(afterFence.mode, .full, "Stale fenced scan must not seed baseline")
        fenceProvider.handler = { _, _, _, _, _ in .timedOut }
        _ = fenceDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 3, axBaseSeq: 2)
        fenceProvider.handler = { _, _, _, _, _ in .unavailable }
        _ = fenceDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 4, axBaseSeq: 2)
        fenceProvider.handler = { _, _, _, _, _ in .timedOut }
        _ = fenceDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 5, axBaseSeq: 2)
        let callsAfterReset = fenceProvider.calls
        fenceProvider.handler = { _, _, _, _, _ in .elements([okBtn], truncated: false) }
        let notCooled = fenceDiff.beginScan(window: slackWin, cropRect: slackWin.bounds).collectNow(mode: .delta, geomGen: 1, zoomRect: nil, frameSeq: 6, axBaseSeq: 2)
        XCTAssertNotNil(notCooled); XCTAssertEqual(fenceProvider.calls, callsAfterReset + 1)
    }

    func testOpenAckReturnsDeviceContextFilteringVaultsCommaAndNonRegularApps() async throws {
        // 1) Pure builder filtering, dedup, sort, 25-item cap, 48-byte UTF-8 cap, vault frontmost -> nil
        let longApp = String(repeating: "A", count: 60)
        var entries: [LiveControlAppEntry] = [
            .init(name: "1Password", bundleID: "com.1password.1password", isRegular: true),
            .init(name: "Keychain Access", bundleID: "com.apple.keychainaccess", isRegular: true),
            .init(name: "Comma", bundleID: "surf.comma.desktop", isRegular: true),
            .init(name: "Bitwarden", bundleID: "com.bitwarden.desktop", isRegular: true),
            .init(name: "HiddenAgent", bundleID: "com.example.agent", isRegular: false),
            .init(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", isRegular: true),
            .init(name: "Slack", bundleID: "com.tinyspeck.slackmacgap.helper", isRegular: true),
            .init(name: longApp, bundleID: "com.example.long", isRegular: true),
        ]
        for i in 0..<30 { entries.append(.init(name: String(format: "App%02d", i), bundleID: "com.example.a\(i)", isRegular: true)) }
        let vaultFront = LiveControlAppEntry(name: "1Password", bundleID: "com.1password.1password", isRegular: true)
        XCTAssertNil(LiveControlDeviceContext.build(frontmost: vaultFront, running: entries, displayCount: 0))
        XCTAssertNil(LiveControlDeviceContext.build(frontmost: vaultFront, running: entries, displayCount: -1))
        let ctx = try XCTUnwrap(LiveControlDeviceContext.build(frontmost: vaultFront, running: entries, displayCount: 2))
        XCTAssertNil(ctx.frontmostApp)
        XCTAssertEqual(ctx.displayCount, 2)
        XCTAssertEqual(ctx.runningApps.count, 25)
        XCTAssertEqual(ctx.runningApps, ctx.runningApps.sorted())
        XCTAssertTrue(ctx.runningApps.allSatisfy { $0.utf8.count <= 48 })
        for forbidden in ["1Password", "Keychain Access", "Comma", "Bitwarden", "HiddenAgent"] {
            XCTAssertFalse(ctx.runningApps.contains(forbidden))
        }

        // 2) LiveControlConnection open ack includes ax_mode and filtered device_context over wire, and omits device_context when displayCount == 0 (nil)
        let (exec, _, _, _, _, _, _) = await makeHarness()
        var fds: [Int32] = [-1, -1]; XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverFd = fds[0], clientFd = fds[1]
        defer { close(clientFd) }
        let wireCtx = LiveControlDeviceContext.build(
            frontmost: .init(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", isRegular: true),
            running: [
                .init(name: "1Password", bundleID: "com.1password.1password", isRegular: true),
                .init(name: "Notes", bundleID: "com.apple.Notes", isRegular: true),
                .init(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", isRegular: true),
            ],
            displayCount: 2
        )
        let runTask = Task.detached {
            LiveControlConnection(socket: serverFd).run(
                options: ["ax_mode": "delta"], sessionId: "s-ctx",
                initialPending: Data("{\"id\":\"st\",\"op\":\"stop\"}\n".utf8),
                executor: exec, skipPermissionCheck: true, deviceContextProvider: { wireCtx }
            )
            close(serverFd)
        }
        var data = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while data.filter({ $0 == 10 }).count < 1 {
            let n = read(clientFd, &buf, buf.count); if n <= 0 { break }; data.append(contentsOf: buf[0..<n])
        }
        let line0 = try XCTUnwrap(String(decoding: data, as: UTF8.self).split(separator: "\n").first)
        let ack = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line0.utf8)) as? [String: Any])
        XCTAssertEqual(ack["type"] as? String, "ack")
        XCTAssertEqual(ack["ax_mode"] as? String, "delta")
        let dc = try XCTUnwrap(ack["device_context"] as? [String: Any])
        XCTAssertEqual(dc["frontmost_app"] as? String, "Slack")
        XCTAssertEqual(dc["running_apps"] as? [String], ["Notes", "Slack"])
        XCTAssertEqual((dc["display_count"] as? NSNumber)?.intValue, 2)
        await runTask.value

        // Zero displays -> device_context omitted from open ack
        var fds0: [Int32] = [-1, -1]; XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds0), 0)
        let s0 = fds0[0], c0 = fds0[1]; defer { close(c0) }
        let runTask0 = Task.detached {
            LiveControlConnection(socket: s0).run(
                options: ["ax_mode": "off"], sessionId: "s-ctx0",
                initialPending: Data("{\"id\":\"st0\",\"op\":\"stop\"}\n".utf8),
                executor: exec, skipPermissionCheck: true, deviceContextProvider: { nil }
            )
            close(s0)
        }
        var data0 = Data()
        while data0.filter({ $0 == 10 }).count < 1 {
            let n = read(c0, &buf, buf.count); if n <= 0 { break }; data0.append(contentsOf: buf[0..<n])
        }
        let lineZ = try XCTUnwrap(String(decoding: data0, as: UTF8.self).split(separator: "\n").first)
        let ack0 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lineZ.utf8)) as? [String: Any])
        XCTAssertEqual(ack0["ax_mode"] as? String, "off")
        XCTAssertNil(ack0["device_context"], "device_context must be omitted when displayCount <= 0")
        await runTask0.value

        // 3) LiveControlDeviceContextCache: cold & expired never block or return stale values, and async cache sets frontmostApp = nil
        let cacheClock = MockClock(); cacheClock.currentMs = 10_000
        let f1Entered = AsyncGate(), f1Done = AsyncGate(), f1Release = DispatchSemaphore(value: 0)
        let f2Entered = AsyncGate(), f2Done = AsyncGate(), f2Release = DispatchSemaphore(value: 0)
        let fetchCount = LockedBox(0)
        defer { f1Release.signal(); f2Release.signal() }
        let ctxA = LiveControlDeviceContext.build(frontmost: .init(name: "AppA", bundleID: "com.example.a", isRegular: true),
                                                  running: [.init(name: "AppA", bundleID: "com.example.a", isRegular: true)], displayCount: 2)
        let ctxB = LiveControlDeviceContext.build(frontmost: .init(name: "AppB", bundleID: "com.example.b", isRegular: true),
                                                  running: [.init(name: "AppB", bundleID: "com.example.b", isRegular: true)], displayCount: 2)
        let cache = LiveControlDeviceContextCache(
            clock: cacheClock,
            schedule: { work in
                DispatchQueue.global(qos: .utility).async {
                    work()
                    let n = fetchCount.get()
                    if n == 1 { f1Done.open() } else if n == 2 { f2Done.open() }
                }
            },
            fetch: {
                let n = fetchCount.get() + 1; fetchCount.set(n)
                if n == 1 { f1Entered.open(); f1Release.wait(); return ctxA }
                f2Entered.open(); f2Release.wait(); return ctxB
            }
        )
        func runOpenAck(sessionId: String) async throws -> [String: Any] {
            var pair: [Int32] = [-1, -1]; XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
            let sfd = pair[0], cfd = pair[1]; defer { close(cfd) }
            let t = Task.detached {
                LiveControlConnection(socket: sfd).run(
                    options: ["ax_mode": "delta"], sessionId: sessionId,
                    initialPending: Data("{\"id\":\"st\",\"op\":\"stop\"}\n".utf8),
                    executor: exec, skipPermissionCheck: true, deviceContextProvider: { cache.snapshot() }
                )
                close(sfd)
            }
            var raw = Data(), rbuf = [UInt8](repeating: 0, count: 4096)
            while raw.filter({ $0 == 10 }).count < 1 {
                let n = read(cfd, &rbuf, rbuf.count); if n <= 0 { break }; raw.append(contentsOf: rbuf[0..<n])
            }
            let first = try XCTUnwrap(String(decoding: raw, as: UTF8.self).split(separator: "\n").first)
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
            await t.value; return parsed
        }

        // t=10000: cold cache blocks 1st fetch -> open returns ack immediately omitting device_context
        let ackC1 = try await runOpenAck(sessionId: "s-cache-1")
        XCTAssertEqual(ackC1["type"] as? String, "ack"); XCTAssertNil(ackC1["device_context"])
        await f1Entered.wait()
        XCTAssertNil(cache.snapshot()); XCTAssertEqual(fetchCount.get(), 1)

        // Release 1st fetch (AppA); t=14999 hits fresh cache with frontmost_app = null, running_apps = ["AppA"]
        f1Release.signal(); await f1Done.wait()
        cacheClock.currentMs = 14_999
        let ackC2 = try await runOpenAck(sessionId: "s-cache-2")
        let dc2 = try XCTUnwrap(ackC2["device_context"] as? [String: Any])
        XCTAssertTrue(dc2["frontmost_app"] is NSNull, "Async cached device_context must set frontmost_app to null")
        XCTAssertEqual(dc2["running_apps"] as? [String], ["AppA"])
        XCTAssertEqual((dc2["display_count"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(fetchCount.get(), 1)

        // t=15000: TTL expired while 2nd fetch is blocked -> two consecutive opens both omit device_context (never stale AppA) and trigger only 1 refresh
        cacheClock.currentMs = 15_000
        let ackExp1 = try await runOpenAck(sessionId: "s-cache-3")
        XCTAssertNil(ackExp1["device_context"], "Expired cache must not return stale AppA")
        await f2Entered.wait()
        let ackExp2 = try await runOpenAck(sessionId: "s-cache-4")
        XCTAssertNil(ackExp2["device_context"], "In-flight expired refresh must omit device_context without re-entry")
        XCTAssertEqual(fetchCount.get(), 2)

        // Release 2nd fetch (AppB) -> next open immediately returns AppB with frontmost_app = null
        f2Release.signal(); await f2Done.wait()
        let ackC5 = try await runOpenAck(sessionId: "s-cache-5")
        let dc5 = try XCTUnwrap(ackC5["device_context"] as? [String: Any])
        XCTAssertTrue(dc5["frontmost_app"] is NSNull)
        XCTAssertEqual(dc5["running_apps"] as? [String], ["AppB"])
        XCTAssertEqual((dc5["display_count"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(fetchCount.get(), 2)
    }
}
