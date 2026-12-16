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
    var stopCount = 0
    var onCapture: (() -> Void)?

    func captureFrame(
        cropRect: CGRect, maxWidth: Int, quality _: Double,
        minFrameSeq: UInt64?, minCaptureTsMs: Int64?, timeoutMs _: Int
    ) async throws -> LiveControlFrame {
        try lock.withLock {
            onCapture?()
            capturedMaxWidths.append(maxWidth); capturedMinSeq.append(minFrameSeq); capturedMinTs.append(minCaptureTsMs)
            if let m = frames.first(where: { (minFrameSeq == nil || $0.frameSeq >= minFrameSeq!) && (minCaptureTsMs == nil || $0.captureTsMs >= minCaptureTsMs!) }) {
                return LiveControlFrame(
                    jpegData: m.jpegData, imageWidth: m.imageWidth, imageHeight: m.imageHeight,
                    captureTsMs: m.captureTsMs, frameSeq: m.frameSeq, displayID: m.displayID,
                    cropOriginPt: cropRect.origin, cropSizePt: cropRect.size
                )
            }
            throw LiveControlRejectedError("capture_failed")
        }
    }
    func stopCapture() { lock.withLock { stopCount += 1 } }
}

private final class MockWindowResolver: LiveControlWindowResolver, @unchecked Sendable {
    private let lock = NSLock()
    var active: LiveControlWindowInfo?
    var windowsByID: [Int: LiveControlWindowInfo] = [:]
    var displayRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var geomGen = 1
    func activeWindow() -> LiveControlWindowInfo? { lock.withLock { active } }
    func window(id: Int) -> LiveControlWindowInfo? { lock.withLock { windowsByID[id] } }
    func displayBounds(containing _: CGRect?) -> CGRect { lock.withLock { displayRect } }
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
    func glide(to point: CGPoint, kind: ActionOverlayKind, window _: LiveControlWindowInfo?) {
        lock.withLock { glides.append((point, kind)); cursor = point }
    }
    func drag(from: CGPoint, to: CGPoint, window _: LiveControlWindowInfo?) {
        lock.withLock { drags.append((from, to)); cursor = to }
    }
    func currentPoint() -> CGPoint? { lock.withLock { cursor } }
    func reset() { lock.withLock { resetCount += 1; cursor = nil } }
}

private final class MockClock: LiveControlClock, @unchecked Sendable {
    private let lock = NSLock(); var currentMs: Int64 = 10_000; var sleptMs: [Int] = []
    func nowMs() -> Int64 { lock.withLock { currentMs } }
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
        seedObserved: Bool = true
    ) async -> (LiveControlExecutor, MockFrameSource, MockWindowResolver, MockAXSnapper, MockInputSink, MockCursorSink, MockClock) {
        let frames = MockFrameSource(); frames.frames = [dummyFrame]
        let windows = MockWindowResolver(); windows.active = slackWin; windows.windowsByID[slackWin.windowID] = slackWin
        let ax = MockAXSnapper(); let input = MockInputSink(); let cursor = MockCursorSink(); let clock = MockClock()
        let exec = LiveControlExecutor(
            frameSource: frames, windowResolver: windows, axSnapper: ax, inputSink: input, cursorSink: cursor,
            clock: clock, isSecureInput: secure, isLeaseValid: leaseValid, isScreenLocked: locked, defaultCrop: defaultCrop, defaultMaxWidth: defaultMaxWidth
        )
        if seedObserved { _ = await exec.requestFrame(LiveControlFrameRequest()) }
        return (exec, frames, windows, ax, input, cursor, clock)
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
        func plan(_ current: Source.CaptureGeometry?, _ pids: Set<pid_t> = [10]) -> Source.StreamAction {
            Source.planStreamTransition(current: current, next: full, currentPIDs: [10], checkedPIDs: [10], excludedPIDs: pids, onScreenExcludedPIDs: [])
        }
        XCTAssertEqual(plan(nil), .rebuild)
        XCTAssertEqual(plan(.init(displayID: 1, displayFrame: display, cropRect: display, maxWidth: 960)), .reuse)
        XCTAssertEqual(plan(full, [10, 20]), .updateFilter)
        XCTAssertEqual(plan(full, []), .updateFilter)
        XCTAssertEqual(plan(.init(displayID: 2, displayFrame: display, cropRect: display, maxWidth: 960)), .rebuild)
        XCTAssertEqual(plan(.init(displayID: 1, displayFrame: display.insetBy(dx: -5, dy: 0), cropRect: display, maxWidth: 960)), .rebuild)
        XCTAssertEqual(plan(.init(displayID: 1, displayFrame: display, cropRect: display.insetBy(dx: 5, dy: 0), maxWidth: 960)), .rebuild)
        XCTAssertEqual(plan(.init(displayID: 1, displayFrame: display, cropRect: display, maxWidth: 1280)), .rebuild)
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
    func testObservedFrameBindingGeomGenAndNoLiveFallback() async {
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

        // When obs.activeWindow == nil, even if live activeWindow != nil, window-scoped click rejects stale_target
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
        XCTAssertEqual(r.outcome, .posted); XCTAssertEqual(r.postActionTsMs, 2000); XCTAssertEqual(clock.sleptMs, [80])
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
}
