import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import XCTest
@testable import CommaComputerUseDaemon
@testable import CUBackground
@testable import CUShared

private final class LockedList<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func append(_ item: T) {
        lock.withLock { items.append(item) }
    }

    func snapshot() -> [T] {
        lock.withLock { items }
    }
}

private final class LockedState<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.withLock { value }
    }

    func set(_ next: T) {
        lock.withLock { value = next }
    }
}

private final class MockAXActionHandler: LiveControlAXActionHandling, @unchecked Sendable {
    private let lock = NSLock()
    var clickOutcome: LiveControlAXActionOutcome = .unsupported
    var scrollOutcome: LiveControlAXActionOutcome = .unsupported
    var clickCalls: [(CGPoint, Int, MouseButton, Int)] = []
    var scrollCalls: [(CGPoint, Int, Int32, Int32)] = []

    func performClick(
        at point: CGPoint,
        window: LiveControlWindowInfo,
        button: MouseButton,
        clicks: Int,
        shouldContinue _: @escaping () -> String?
    ) -> LiveControlAXActionOutcome {
        lock.withLock {
            clickCalls.append((point, window.windowID, button, clicks))
            return clickOutcome
        }
    }

    func performScroll(
        at point: CGPoint,
        window: LiveControlWindowInfo,
        dx: Int32,
        dy: Int32,
        shouldContinue _: @escaping () -> String?
    ) -> LiveControlAXActionOutcome {
        lock.withLock {
            scrollCalls.append((point, window.windowID, dx, dy))
            return scrollOutcome
        }
    }
}

private final class MockPasteboard: ForegroundPasteboardProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _changeCount = 1
    var items: [[(NSPasteboard.PasteboardType, Data)]] = []
    var restoreCallCount = 0
    var restoreHistory: [[[(NSPasteboard.PasteboardType, Data)]]] = []
    var onRestore: ((Int) -> Void)?
    var consumeResult = true

    var changeCount: Int {
        lock.withLock { _changeCount }
    }

    func snapshotItems() -> [[(NSPasteboard.PasteboardType, Data)]] {
        lock.withLock { items }
    }

    func writeTransientString(_ string: String) -> (changeCount: Int, waitConsumed: @Sendable (Int) -> Bool) {
        let (cc, result) = lock.withLock { () -> (Int, Bool) in
            items = [[(.string, Data(string.utf8))]]
            _changeCount += 1
            return (_changeCount, consumeResult)
        }
        return (cc, { _ in result })
    }

    func restoreItems(_ restored: [[(NSPasteboard.PasteboardType, Data)]]) {
        let callback = lock.withLock { () -> ((Int) -> Void)? in
            restoreCallCount += 1
            restoreHistory.append(restored)
            items = restored
            _changeCount += 1
            return onRestore
        }
        callback?(restored.count)
    }
}

private final class CleanupTrackingInputSink: LiveControlInputSink, @unchecked Sendable {
    private let lock = NSLock()
    var cleanupCount = 0

    func click(window _: LiveControlWindowInfo, point _: CGPoint, button _: MouseButton, clicks _: Int, shouldContinue _: @escaping () -> String?) throws {}
    func drag(window _: LiveControlWindowInfo, from _: CGPoint, to _: CGPoint, shouldContinue _: @escaping () -> String?) throws {}
    func scroll(window _: LiveControlWindowInfo, point _: CGPoint, dx _: Int32, dy _: Int32, shouldContinue _: @escaping () -> String?) throws {}
    func typeText(window _: LiveControlWindowInfo, point _: CGPoint?, text _: String, submit _: Bool, shouldContinue _: @escaping () -> String?) throws {}
    func pressKey(window _: LiveControlWindowInfo, combo _: String, shouldContinue _: @escaping () -> String?) throws {}
    func openApp(_: String) throws {}
    func openURL(_: URL) throws {}
    func cleanupOnStop() {
        lock.withLock { cleanupCount += 1 }
    }
}

private final class DummyFrameSource: LiveControlFrameSource, @unchecked Sendable {
    func captureFrame(
        cropRect _: CGRect, maxWidth _: Int, quality _: Double,
        minFrameSeq _: UInt64?, minCaptureTsMs _: Int64?, timeoutMs _: Int, idleGraceMs _: Int
    ) async throws -> LiveControlFrame {
        throw LiveControlRejectedError("capture_failed")
    }
    func stopCapture() {}
}

private final class DummyWindowResolver: LiveControlWindowResolver, @unchecked Sendable {
    func activeWindow() -> LiveControlWindowInfo? { nil }
    func window(id _: Int) -> LiveControlWindowInfo? { nil }
    func displayBounds(containing _: CGRect?) -> CGRect { CGRect(x: 0, y: 0, width: 1440, height: 900) }
    func currentGeomGen() -> Int { 1 }
}

private final class DummyAXSnapper: LiveControlAXSnapper, @unchecked Sendable {
    func elementAt(point _: CGPoint, timeoutMs _: Int) -> LiveControlAXCandidate? { nil }
}

private final class DummyCursorSink: LiveControlCursorSink, @unchecked Sendable {
    func glide(to _: CGPoint, kind _: ActionOverlayKind, window _: LiveControlWindowInfo?) {}
    func currentPoint() -> CGPoint? { nil }
    func reset() {}
}

final class MacOSDaemonHardeningTests: XCTestCase {
    // MARK: - 1. BackgroundSkyLight byte builders & Electron background typing

    func testSkyLightActivationAndMakeKeyRecordBytes() {
        let wid: CGWindowID = 0x1234_5678

        let active = BackgroundSkyLight.buildActivationRecord(windowID: wid, active: true)
        XCTAssertEqual(active.count, 0xF8)
        XCTAssertEqual(active[0x04], 0xF8)
        XCTAssertEqual(active[0x08], 0x0D)
        XCTAssertEqual(Array(active[0x3C ..< 0x40]), [0x78, 0x56, 0x34, 0x12])
        XCTAssertEqual(active[0x8A], 0x01)

        let inactive = BackgroundSkyLight.buildActivationRecord(windowID: wid, active: false)
        XCTAssertEqual(inactive.count, 0xF8)
        XCTAssertEqual(inactive[0x04], 0xF8)
        XCTAssertEqual(inactive[0x08], 0x0D)
        XCTAssertEqual(Array(inactive[0x3C ..< 0x40]), [0x78, 0x56, 0x34, 0x12])
        XCTAssertEqual(inactive[0x8A], 0x02)

        for kind: UInt8 in [0x01, 0x02] {
            let record = BackgroundSkyLight.buildMakeKeyRecord(windowID: wid, kind: kind)
            XCTAssertEqual(record.count, 0xF8)
            XCTAssertEqual(record[0x04], 0xF8)
            XCTAssertEqual(record[0x08], kind)
            XCTAssertEqual(record[0x3A], 0x10)
            XCTAssertEqual(Array(record[0x20 ..< 0x30]), [UInt8](repeating: 0xFF, count: 16))
            XCTAssertEqual(Array(record[0x3C ..< 0x40]), [0x78, 0x56, 0x34, 0x12])
        }
    }

    func testBackgroundPartialLandingEvaluatesAllOutcomes() {
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "abc", after: "abc", wanted: ""), .complete)
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "abc", after: "abc", wanted: "def"), .unchanged)
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "abc", after: "abcdef", wanted: "def"), .complete)
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "", after: "hello", wanted: "hello"), .complete)
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "", after: "hel", wanted: "hello"), .sendSuffix("lo"))
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "pre:", after: "pre:he", wanted: "hello"), .sendSuffix("llo"))
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "pre:", after: "pre:hxl", wanted: "hello"), .corrupted(inserted: "hxl"))
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "hello world", after: "hxllo world", wanted: "foo"), .corrupted(inserted: "hxllo world"))
        XCTAssertEqual(BackgroundPartialLanding.evaluate(before: "", after: "line1\r\nline2\rline3", wanted: "line1\nline2\nline3"), .complete)
        XCTAssertEqual(
            BackgroundPartialLanding.evaluate(before: "", after: "if true {\n    print(1)\n}", wanted: "if true {\nprint(1)\n}"),
            .complete
        )
        XCTAssertEqual(
            BackgroundPartialLanding.evaluate(before: "hello world", after: "hello brave new world", wanted: "brave new "),
            .complete
        )
    }

    func testElectronTargetDetectorBundleAndStubResolution() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("electron-detect-\(UUID().uuidString)")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let outerStub = tempRoot.appendingPathComponent("Discord.app")
        let innerApp = tempRoot.appendingPathComponent("Versions/1.0/Discord.app")
        let innerExe = innerApp.appendingPathComponent("Contents/MacOS/Discord")
        let electronFw = innerApp.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        try fm.createDirectory(at: electronFw, withIntermediateDirectories: true)

        let roots = ElectronTargetDetector.appRoots(bundleURL: outerStub, executableURL: innerExe)
        XCTAssertEqual(roots.map(\.standardizedFileURL.path), [outerStub.standardizedFileURL.path, innerApp.standardizedFileURL.path])
        XCTAssertTrue(ElectronTargetDetector.hasElectronFramework(in: roots, fileManager: fm))

        let plainApp = tempRoot.appendingPathComponent("Plain.app")
        try fm.createDirectory(at: plainApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        XCTAssertFalse(ElectronTargetDetector.hasElectronFramework(in: [plainApp], fileManager: fm))

        let cefApp = tempRoot.appendingPathComponent("CEF.app")
        try fm.createDirectory(
            at: cefApp.appendingPathComponent("Contents/Frameworks/Chromium Embedded Framework.framework"),
            withIntermediateDirectories: true
        )
        XCTAssertTrue(ElectronTargetDetector.hasElectronFramework(in: [cefApp], fileManager: fm))
    }

    func testBackgroundKeyboardDispatcherRoutesThroughEventSinkAndReleasesModifiersOnInterrupt() throws {
        let events = LockedList<CGEvent>()
        let dispatcher = BackgroundKeyboardDispatcher(
            targetPID: 9999,
            useSkyLightAuth: true,
            eventSink: { events.append($0) }
        )
        try dispatcher.typeText("ab")
        XCTAssertEqual(events.snapshot().count, 4)
        XCTAssertEqual(events.snapshot().map(\.type), [.keyDown, .keyUp, .keyDown, .keyUp])

        let interruptEvents = LockedList<CGEvent>()
        let interruptDispatcher = BackgroundKeyboardDispatcher(
            targetPID: 9999,
            useSkyLightAuth: true,
            eventSink: { interruptEvents.append($0) }
        )
        let checks = LockedState(0)
        XCTAssertThrowsError(try interruptDispatcher.press(keyCombination: "cmd+shift+a", shouldContinue: {
            let n = checks.get()
            checks.set(n + 1)
            return n == 2 ? "user_takeover" : nil
        })) { error in
            XCTAssertEqual((error as? LiveControlPartialExecutionError)?.reason, "user_takeover")
        }
        let keyCodes = interruptEvents.snapshot().map { CGKeyCode($0.getIntegerValueField(.keyboardEventKeycode)) }
        XCTAssertEqual(keyCodes, [CGKeyCode(kVK_Command), CGKeyCode(kVK_Shift), CGKeyCode(kVK_Shift), CGKeyCode(kVK_Command)])
        XCTAssertEqual(interruptEvents.snapshot().last?.flags, [])
    }

    func testElectronBackgroundTypingMakeKeyDeactivatePartialLandingReadAfterNilAndFrontmostGuard() throws {
        let electronWin = LiveControlWindowInfo(
            windowID: 555, pid: 7001, appName: "Code", bundleID: "com.microsoft.VSCode",
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 700)
        )

        // 1) Partial landing throws LiveControlPartialExecutionError("partial_text_landing") and never resends
        let adapter = LiveControlMacAdapters()
        let trace = LockedList<String>()
        let keyEvents = LockedList<CGEvent>()
        adapter.isElectronDetector = { $0 == electronWin.pid }
        adapter.isWindowFrontmost = { _ in false }
        adapter.keyboardEventSink = { keyEvents.append($0) }
        adapter.enableManualAccessibility = { trace.append("ax:\($0)") }
        adapter.makeKeyWindow = { pid, wid in trace.append("makeKey:\(pid):\(wid)"); return true }
        adapter.deactivateWindow = { pid, wid in trace.append("deactivate:\(pid):\(wid)"); return true }
        adapter.electronAXReadback = .init(
            prepareAndReadBefore: { _ in (before: "", readAfter: { "he" }) },
            timeoutMs: 0,
            pollIntervalUs: 0,
            focusSettleUs: 0,
            sleepUs: { _ in },
            nowMs: { 100 }
        )

        XCTAssertThrowsError(
            try adapter.typeText(window: electronWin, point: nil, text: "hello", submit: false, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlPartialExecutionError)?.reason, "partial_text_landing")
        }
        XCTAssertEqual(trace.snapshot(), ["ax:7001", "makeKey:7001:555", "deactivate:7001:555"])
        XCTAssertEqual(keyEvents.snapshot().count, 10)

        // 2) readAfter == nil (transient AX failure) must NOT falsely report partial_text_landing
        let nilReadAdapter = LiveControlMacAdapters()
        nilReadAdapter.isElectronDetector = { $0 == electronWin.pid }
        nilReadAdapter.isWindowFrontmost = { _ in false }
        nilReadAdapter.keyboardEventSink = { _ in }
        nilReadAdapter.enableManualAccessibility = { _ in }
        nilReadAdapter.makeKeyWindow = { _, _ in true }
        nilReadAdapter.deactivateWindow = { _, _ in true }
        nilReadAdapter.electronAXReadback = .init(
            prepareAndReadBefore: { _ in (before: "hello", readAfter: { nil }) },
            timeoutMs: 0,
            pollIntervalUs: 0,
            focusSettleUs: 0,
            sleepUs: { _ in },
            nowMs: { 100 }
        )
        XCTAssertNoThrow(
            try nilReadAdapter.typeText(window: electronWin, point: nil, text: " world", submit: false, shouldContinue: { nil })
        )

        // 3) If user switched the Electron window to frontmost mid-typing, defer must NOT deactivate it
        let becameFrontmost = LockedState(false)
        let frontTrace = LockedList<String>()
        let frontAdapter = LiveControlMacAdapters()
        frontAdapter.isElectronDetector = { $0 == electronWin.pid }
        frontAdapter.isWindowFrontmost = { _ in becameFrontmost.get() }
        frontAdapter.keyboardEventSink = { _ in becameFrontmost.set(true) }
        frontAdapter.enableManualAccessibility = { frontTrace.append("ax:\($0)") }
        frontAdapter.makeKeyWindow = { pid, wid in frontTrace.append("makeKey:\(pid):\(wid)"); return true }
        frontAdapter.deactivateWindow = { pid, wid in frontTrace.append("deactivate:\(pid):\(wid)"); return true }
        frontAdapter.electronAXReadback = .init(
            prepareAndReadBefore: { _ in nil },
            timeoutMs: 0,
            pollIntervalUs: 0,
            focusSettleUs: 0,
            sleepUs: { _ in },
            nowMs: { 100 }
        )
        try frontAdapter.typeText(window: electronWin, point: nil, text: "ok", submit: false, shouldContinue: { nil })
        XCTAssertEqual(frontTrace.snapshot(), ["ax:7001", "makeKey:7001:555"])
    }

    // MARK: - 2. macOS 27 Session Lock Probe (IOConsoleLocked + IOConsoleUsers)

    func testSessionLockedAndScreenLockFlagHandleMacOS27IOKitSignals() {
        let onConsole = kCGSessionOnConsoleKey as String
        let loginDone = kCGSessionLoginDoneKey as String
        let baseSession: [String: Any] = [onConsole: true, loginDone: true]

        XCTAssertFalse(LiveControlMacAdapters.isSessionLocked(baseSession, consoleLocked: false, consoleUsers: nil, uid: 501))
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked(baseSession, consoleLocked: true, consoleUsers: nil, uid: 501))

        let switchedOut: [[String: Any]] = [
            ["kCGSSessionUserIDKey": 501, "kCGSSessionOnConsoleKey": false, "CGSSessionScreenIsLocked": false],
            ["kCGSSessionUserIDKey": 502, "kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": false],
        ]
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked(baseSession, consoleLocked: false, consoleUsers: switchedOut, uid: 501))
        XCTAssertFalse(LiveControlMacAdapters.isSessionLocked(baseSession, consoleLocked: false, consoleUsers: switchedOut, uid: 502))

        let userLocked: [[String: Any]] = [
            ["kCGSSessionUserIDKey": NSNumber(value: 501), "kCGSSessionOnConsoleKey": NSNumber(value: 1), "CGSSessionScreenIsLocked": NSNumber(value: 1)],
        ]
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked(baseSession, consoleLocked: nil, consoleUsers: userLocked, uid: 501))
        XCTAssertFalse(LiveControlMacAdapters.isSessionLocked(baseSession, consoleLocked: nil, consoleUsers: userLocked, uid: 502))

        // Nil session: isSessionLocked treats as locked (LiveControl), isScreenLockFlagSet does NOT (headless ComputerUseCore compatibility)
        XCTAssertTrue(LiveControlMacAdapters.isSessionLocked(nil, consoleLocked: false, consoleUsers: nil, uid: 501))
        XCTAssertFalse(LiveControlMacAdapters.isScreenLockFlagSet(nil, consoleLocked: false, consoleUsers: nil, uid: 501))
        XCTAssertTrue(LiveControlMacAdapters.isScreenLockFlagSet(nil, consoleLocked: true, consoleUsers: nil, uid: 501))
        XCTAssertTrue(LiveControlMacAdapters.isScreenLockFlagSet(nil, consoleLocked: false, consoleUsers: userLocked, uid: 501))
    }

    // MARK: - 3. Mac WeChat 4.x Foreground HID Guard & Global Event Monitor

    func testForegroundHIDGuardPolicyMatchesWeChatAndHelperPrefix() {
        XCTAssertTrue(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: "com.tencent.xinWeChat", appName: "WeChat"))
        XCTAssertTrue(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: "COM.TENCENT.XINWECHAT", appName: nil))
        XCTAssertTrue(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: "com.tencent.xinWeChat.helper", appName: "WeChat Helper"))
        XCTAssertTrue(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: nil, appName: "WeChat"))
        XCTAssertTrue(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: "", appName: "微信"))
        XCTAssertTrue(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: nil, appName: "WeChat.app"))
        XCTAssertFalse(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: "com.example.other", appName: "WeChat"))
        XCTAssertFalse(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack"))
    }

    func testGlobalEventMonitorIgnoresSyntheticHIDTagAndTakesOverOnPhysicalKeyDuringForegroundSession() {
        let executor = LiveControlExecutor(
            frameSource: DummyFrameSource(),
            windowResolver: DummyWindowResolver(),
            axSnapper: DummyAXSnapper(),
            inputSink: CleanupTrackingInputSink(),
            cursorSink: DummyCursorSink(),
            isScreenLocked: { false }
        )
        let takeoverCount = LockedState(0)
        let token = LiveControlTakeoverHub.shared.register {
            takeoverCount.set(takeoverCount.get() + 1)
            executor.triggerUserTakeover()
        }
        defer { LiveControlTakeoverHub.shared.unregister(token) }

        // 1) Self-emitted synthetic HID mouse/key events are ignored even during active foreground session
        LiveControlConnection.handleGlobalEvent(
            type: .leftMouseDown,
            keyCode: 0,
            eventUserData: ForegroundHIDInputDriver.syntheticEventUserDataTag,
            foregroundSessionActive: true,
            executor: executor
        )
        LiveControlConnection.handleGlobalEvent(
            type: .keyDown,
            keyCode: 53,
            eventUserData: ForegroundHIDInputDriver.syntheticEventUserDataTag,
            foregroundSessionActive: true,
            executor: executor
        )
        XCTAssertEqual(takeoverCount.get(), 0)
        XCTAssertFalse(executor.isUserTakenOver)

        // 2) Normal non-Esc keyDown outside foreground session does NOT trigger takeover
        LiveControlConnection.handleGlobalEvent(
            type: .keyDown,
            keyCode: UInt16(kVK_ANSI_A),
            eventUserData: 0,
            foregroundSessionActive: false,
            executor: executor
        )
        XCTAssertEqual(takeoverCount.get(), 0)

        // 3) Physical non-Esc keyDown DURING foreground session immediately triggers takeover
        LiveControlConnection.handleGlobalEvent(
            type: .keyDown,
            keyCode: UInt16(kVK_ANSI_A),
            eventUserData: 0,
            foregroundSessionActive: true,
            executor: executor
        )
        XCTAssertEqual(takeoverCount.get(), 1)
        XCTAssertTrue(executor.isUserTakenOver)
    }

    func testWeChatRoutesAllActionsThroughForegroundHIDTagsEventsAndNeverBackground() throws {
        let wechatWin = LiveControlWindowInfo(
            windowID: 801, pid: 8888, appName: "WeChat", bundleID: "com.tencent.xinWeChat",
            bounds: CGRect(x: 100, y: 100, width: 900, height: 650)
        )
        let frontPID = LockedState<pid_t?>(1001)
        let warped = LockedList<CGPoint>()
        let hidTags = LockedList<Int64>()
        let sawActiveSession = LockedState(false)
        let bgMouseEvents = LockedList<CGEvent>()
        let bgKeyEvents = LockedList<CGEvent>()
        let pb = MockPasteboard()
        let rtfData = Data("{\\rtf1 hello}".utf8)
        let customType = NSPasteboard.PasteboardType("com.example.custom")
        let customData = Data([0xDE, 0xAD, 0xBE, 0xEF])
        pb.items = [[(.string, Data("original".utf8)), (.rtf, rtfData), (customType, customData)]]

        let driver = ForegroundHIDInputDriver(deps: .init(
            frontmostPID: { frontPID.get() },
            activateApp: { pid in
                frontPID.set(pid)
                return true
            },
            pointerLocation: { CGPoint(x: 15, y: 25) },
            warpPointer: { warped.append($0) },
            checkPointOcclusion: { _, _ in .clear },
            postHIDEvent: { event in
                if ForegroundHIDInputDriver.hasActiveForegroundSession {
                    sawActiveSession.set(true)
                }
                hidTags.append(event.getIntegerValueField(.eventSourceUserData))
            },
            pasteboard: pb,
            sleepUs: { _ in },
            nowMs: { 1000 }
        ))

        let adapter = LiveControlMacAdapters()
        adapter.foregroundHIDDriver = driver
        adapter.mouseEventSink = { bgMouseEvents.append($0) }
        adapter.keyboardEventSink = { bgKeyEvents.append($0) }

        XCTAssertFalse(ForegroundHIDInputDriver.hasActiveForegroundSession)
        try adapter.click(window: wechatWin, point: CGPoint(x: 200, y: 200), button: .left, clicks: 1, shouldContinue: { nil })
        try adapter.scroll(window: wechatWin, point: CGPoint(x: 200, y: 200), dx: 0, dy: 40, shouldContinue: { nil })
        try adapter.drag(window: wechatWin, from: CGPoint(x: 200, y: 200), to: CGPoint(x: 260, y: 260), shouldContinue: { nil })
        try adapter.typeText(window: wechatWin, point: CGPoint(x: 220, y: 220), text: "你好", submit: true, shouldContinue: { nil })
        try adapter.pressKey(window: wechatWin, combo: "cmd+a", shouldContinue: { nil })
        XCTAssertFalse(ForegroundHIDInputDriver.hasActiveForegroundSession)

        XCTAssertTrue(sawActiveSession.get())
        XCTAssertTrue(bgMouseEvents.snapshot().isEmpty)
        XCTAssertTrue(bgKeyEvents.snapshot().isEmpty)
        XCTAssertFalse(hidTags.snapshot().isEmpty)
        XCTAssertTrue(hidTags.snapshot().allSatisfy { $0 == ForegroundHIDInputDriver.syntheticEventUserDataTag })
        XCTAssertEqual(frontPID.get(), 1001)
        XCTAssertEqual(warped.snapshot().count, 5)
        XCTAssertEqual(pb.restoreCallCount, 1)
        XCTAssertEqual(pb.items[0].count, 3)
        XCTAssertEqual(pb.items[0][0].1, Data("original".utf8))
        XCTAssertEqual(pb.items[0][1].1, rtfData)
        XCTAssertEqual(pb.items[0][2].1, customData)
    }

    func testForegroundHIDPasteUnconfirmedAbortsBeforeReturnAndVaultOcclusionRejectsPermissionDenied() {
        let wechatWin = LiveControlWindowInfo(
            windowID: 802, pid: 8889, appName: "WeChat", bundleID: "com.tencent.xinWeChat",
            bounds: CGRect(x: 100, y: 100, width: 900, height: 650)
        )

        // 1) paste_unconfirmed: waitConsumed returns false -> MUST NOT send Return, clears pasteboard,
        // waits unconfirmedPasteClearDelayUs, then restores original pasteboard
        let pb = MockPasteboard()
        pb.items = [[(.string, Data("keep".utf8))]]
        pb.consumeResult = false
        let pasteTrace = LockedList<String>()
        pb.onRestore = { count in pasteTrace.append("restore:\(count)") }
        let postedKeys = LockedList<CGKeyCode>()
        let pasteDriver = ForegroundHIDInputDriver(deps: .init(
            frontmostPID: { wechatWin.pid },
            activateApp: { _ in true },
            pointerLocation: { .zero },
            warpPointer: { _ in },
            checkPointOcclusion: { _, _ in .clear },
            postHIDEvent: { event in
                if event.type == .keyDown {
                    postedKeys.append(CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)))
                }
            },
            pasteboard: pb,
            sleepUs: { us in pasteTrace.append("sleep:\(us)") },
            nowMs: { 1000 }
        ))
        XCTAssertThrowsError(
            try pasteDriver.typeText(window: wechatWin, point: nil, text: "hello", submit: true, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlPartialExecutionError)?.reason, "paste_unconfirmed")
        }
        XCTAssertEqual(postedKeys.snapshot(), [CGKeyCode(kVK_ANSI_V)]) // Return was NEVER sent
        XCTAssertEqual(pb.restoreCallCount, 2)
        XCTAssertTrue(pb.restoreHistory[0].isEmpty)
        XCTAssertEqual(pb.items[0][0].1, Data("keep".utf8))
        let traceSnapshot = pasteTrace.snapshot()
        let clearIdx = traceSnapshot.firstIndex(of: "restore:0")
        let waitIdx = traceSnapshot.firstIndex(of: "sleep:150000")
        let restoreIdx = traceSnapshot.firstIndex(of: "restore:1")
        XCTAssertNotNil(clearIdx)
        XCTAssertNotNil(waitIdx)
        XCTAssertNotNil(restoreIdx)
        XCTAssertLessThan(clearIdx!, waitIdx!)
        XCTAssertLessThan(waitIdx!, restoreIdx!)

        // 2) Vault occlusion rejects with permission_denied and posts zero events
        let vaultEvents = LockedList<CGEventType>()
        let vaultDriver = ForegroundHIDInputDriver(deps: .init(
            frontmostPID: { wechatWin.pid },
            activateApp: { _ in true },
            pointerLocation: { .zero },
            warpPointer: { _ in },
            checkPointOcclusion: { _, _ in .blockedVault },
            postHIDEvent: { vaultEvents.append($0.type) },
            pasteboard: MockPasteboard(),
            sleepUs: { _ in },
            nowMs: { 1000 }
        ))
        XCTAssertThrowsError(
            try vaultDriver.click(window: wechatWin, point: CGPoint(x: 150, y: 150), button: .left, clicks: 1, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlRejectedError)?.reason, "permission_denied")
        }
        XCTAssertTrue(vaultEvents.snapshot().isEmpty)

        // 3) External focus loss mid-session must NOT steal focus back in defer
        let activePID = LockedState<pid_t?>(1001)
        let activatedPIDs = LockedList<pid_t>()
        let warpedPts = LockedList<CGPoint>()
        let externalSwitchDriver = ForegroundHIDInputDriver(deps: .init(
            frontmostPID: { activePID.get() },
            activateApp: { pid in
                activatedPIDs.append(pid)
                activePID.set(pid)
                return true
            },
            pointerLocation: { CGPoint(x: 10, y: 20) },
            warpPointer: { warpedPts.append($0) },
            checkPointOcclusion: { _, _ in .clear },
            postHIDEvent: { event in
                if event.type == .mouseMoved {
                    activePID.set(5555) // User switched to another app externally
                }
            },
            pasteboard: MockPasteboard(),
            sleepUs: { _ in },
            nowMs: { 1000 }
        ))
        XCTAssertThrowsError(
            try externalSwitchDriver.click(window: wechatWin, point: CGPoint(x: 150, y: 150), button: .left, clicks: 1, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlRejectedError)?.reason, "stale_target")
        }
        XCTAssertEqual(activatedPIDs.snapshot(), [wechatWin.pid]) // Never restored 1001 over 5555
        XCTAssertTrue(warpedPts.snapshot().isEmpty)
    }

    func testCheckPointOcclusionBlocksVaultAtAnyLayerAndFullscreenOtherApps() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let pt = CGPoint(x: 300, y: 300)
        let wechatWin = LiveControlWindowInfo(
            windowID: 801, pid: 8888, appName: "WeChat", bundleID: "com.tencent.xinWeChat",
            bounds: CGRect(x: 100, y: 100, width: 800, height: 600)
        )
        let ownOverlay = ForegroundHIDInputDriver.WindowOcclusionRow(
            ownerPID: 10, windowID: 11, layer: 0, alpha: 1, bounds: CGRect(x: 200, y: 200, width: 400, height: 400),
            bundleID: "surf.comma.desktop", appName: "Comma"
        )
        let systemFullscreenOverlay = ForegroundHIDInputDriver.WindowOcclusionRow(
            ownerPID: 20, windowID: 21, layer: 25, alpha: 1, bounds: screen,
            bundleID: "com.other.hud", appName: "HUD", isRegularApp: true
        )
        let targetRow = ForegroundHIDInputDriver.WindowOcclusionRow(
            ownerPID: 8888, windowID: 801, layer: 0, alpha: 1, bounds: wechatWin.bounds,
            bundleID: "com.tencent.xinWeChat", appName: "WeChat", isRegularApp: true
        )
        let vaultFloating = ForegroundHIDInputDriver.WindowOcclusionRow(
            ownerPID: 40, windowID: 41, layer: 1000, alpha: 1, bounds: CGRect(x: 250, y: 250, width: 300, height: 200),
            bundleID: "com.1password.1password", appName: "1Password", isRegularApp: true
        )
        let otherFullscreenLayer0 = ForegroundHIDInputDriver.WindowOcclusionRow(
            ownerPID: 50, windowID: 51, layer: 0, alpha: 1, bounds: screen,
            bundleID: "com.apple.Safari", appName: "Safari", isRegularApp: true
        )
        let otherModalPopup = ForegroundHIDInputDriver.WindowOcclusionRow(
            ownerPID: 60, windowID: 61, layer: 25, alpha: 1, bounds: CGRect(x: 250, y: 250, width: 300, height: 200),
            bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", isRegularApp: true
        )

        XCTAssertEqual(
            ForegroundHIDInputDriver.checkPointOcclusion(pt, targetWindow: wechatWin, windows: [ownOverlay, systemFullscreenOverlay, targetRow], screenRects: [screen]),
            .clear
        )
        XCTAssertEqual(
            ForegroundHIDInputDriver.checkPointOcclusion(pt, targetWindow: wechatWin, windows: [vaultFloating, targetRow], screenRects: [screen]),
            .blockedVault
        )
        XCTAssertEqual(
            ForegroundHIDInputDriver.checkPointOcclusion(pt, targetWindow: wechatWin, windows: [otherFullscreenLayer0, targetRow], screenRects: [screen]),
            .occluded
        )
        XCTAssertEqual(
            ForegroundHIDInputDriver.checkPointOcclusion(pt, targetWindow: wechatWin, windows: [otherModalPopup, targetRow], screenRects: [screen]),
            .occluded
        )
    }

    // MARK: - 4a. LiveControlScrollPick & AXActionOutcome.uncertain

    func testScrollPickPrefersStrictOffscreenThenPartialAndSkipsFullViewportWrappers() {
        let viewport = LiveControlScrollRect(minX: 0, minY: 0, maxX: 400, maxY: 300)
        let wrapper = LiveControlScrollRect(minX: -10, minY: -10, maxX: 420, maxY: 600)
        let partialDown = LiveControlScrollRect(minX: 10, minY: 250, maxX: 390, maxY: 360)
        let strictDownNear = LiveControlScrollRect(minX: 10, minY: 310, maxX: 390, maxY: 350)
        let strictDownFar = LiveControlScrollRect(minX: 10, minY: 420, maxX: 390, maxY: 460)

        XCTAssertEqual(
            LiveControlScrollPick.nextOffscreen(viewport: viewport, candidates: [wrapper, partialDown, strictDownFar, strictDownNear], direction: .down),
            3
        )
        XCTAssertEqual(
            LiveControlScrollPick.nextOffscreen(viewport: viewport, candidates: [wrapper, partialDown], direction: .down),
            1
        )
        XCTAssertNil(LiveControlScrollPick.nextOffscreen(viewport: viewport, candidates: [wrapper], direction: .down))

        let strictUpNear = LiveControlScrollRect(minX: 10, minY: -40, maxX: 390, maxY: -5)
        let strictUpFar = LiveControlScrollRect(minX: 10, minY: -150, maxX: 390, maxY: -100)
        XCTAssertEqual(
            LiveControlScrollPick.nextOffscreen(viewport: viewport, candidates: [wrapper, strictUpFar, strictUpNear], direction: .up),
            2
        )

        let strictRight = LiveControlScrollRect(minX: 410, minY: 10, maxX: 500, maxY: 100)
        let strictLeft = LiveControlScrollRect(minX: -90, minY: 10, maxX: -10, maxY: 100)
        XCTAssertEqual(LiveControlScrollPick.nextOffscreen(viewport: viewport, candidates: [wrapper, strictRight], direction: .right), 1)
        XCTAssertEqual(LiveControlScrollPick.nextOffscreen(viewport: viewport, candidates: [wrapper, strictLeft], direction: .left), 1)
    }

    func testAXClickPerformedAndUncertainNeverFallBackToSkyLight() throws {
        XCTAssertEqual(LiveControlAXActions.classifyAXError(.success), .performed)
        XCTAssertEqual(LiveControlAXActions.classifyAXError(.actionUnsupported), .unsupported)
        XCTAssertEqual(LiveControlAXActions.classifyAXError(.invalidUIElement), .unsupported)
        XCTAssertEqual(LiveControlAXActions.classifyAXError(.cannotComplete), .uncertain)

        let nativeWin = LiveControlWindowInfo(
            windowID: 901, pid: 9001, appName: "Notes", bundleID: "com.apple.Notes",
            bounds: CGRect(x: 100, y: 100, width: 600, height: 500)
        )
        let adapter = LiveControlMacAdapters()
        let axMock = MockAXActionHandler()
        axMock.clickOutcome = .performed
        adapter.axActionHandler = axMock
        adapter.isElectronDetector = { _ in false }
        adapter.isWindowFrontmost = { _ in false }

        try adapter.click(window: nativeWin, point: CGPoint(x: 200, y: 200), button: .left, clicks: 1, shouldContinue: { nil })
        XCTAssertEqual(axMock.clickCalls.count, 1)

        // When AX returns .uncertain (e.g. .cannotComplete timeout), MUST throw partial error and never fall back to SkyLight
        axMock.clickOutcome = .uncertain
        XCTAssertThrowsError(
            try adapter.click(window: nativeWin, point: CGPoint(x: 200, y: 200), button: .left, clicks: 1, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlPartialExecutionError)?.reason, "ax_action_uncertain")
        }
    }

    // MARK: - 4b. LiveControlMenuGuard & Executor cleanupOnStop

    func testMenuGuardCancelsOnlyRecordedOwnersDispatchesAsyncAndTriggersOnStopAndTakeover() {
        XCTAssertTrue(LiveControlMenuGuard.shouldRefuseAXClick(role: "AXMenuBarItem"))
        XCTAssertFalse(LiveControlMenuGuard.shouldRefuseAXClick(role: "AXButton"))

        struct FakeNode {
            let id: String
            let role: String
        }
        let hostMenu = FakeNode(id: "host-menu", role: "AXMenu")
        let staleMenu = FakeNode(id: "stale-menu", role: "AXStaticText")

        var cancelled: [String] = []
        let closed = LiveControlMenuGuard.cancelOpenMenus(
            menus: [hostMenu, staleMenu],
            role: \.role,
            cancel: { node in
                cancelled.append(node.id)
                return true
            }
        )
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(cancelled, ["host-menu"])

        // closeAllOpenMenusAsync snapshots & clears synchronously, dispatches work via cleanupDispatch
        let guardObj = LiveControlMenuGuard()
        let closedPIDs = LockedList<pid_t>()
        let dispatchedCount = LockedState(0)
        guardObj.closePIDHandler = { pid, _ in
            closedPIDs.append(pid)
            return 1
        }
        guardObj.cleanupDispatch = { work in
            dispatchedCount.set(dispatchedCount.get() + 1)
            work()
        }
        let dummyEl = AXUIElementCreateApplication(42)
        guardObj.recordDirectMenu(dummyEl, pid: 42)
        guardObj.closeAllOpenMenusAsync()
        XCTAssertEqual(dispatchedCount.get(), 1)
        XCTAssertEqual(closedPIDs.snapshot(), [42])
        XCTAssertTrue(guardObj.trackedPIDs().isEmpty)

        // Calling again with no recorded owners does NOT dispatch any AX IPC
        guardObj.closeAllOpenMenusAsync()
        XCTAssertEqual(dispatchedCount.get(), 1)

        // Executor stop() and triggerUserTakeover() both invoke inputSink.cleanupOnStop()
        let sink = CleanupTrackingInputSink()
        let executor = LiveControlExecutor(
            frameSource: DummyFrameSource(),
            windowResolver: DummyWindowResolver(),
            axSnapper: DummyAXSnapper(),
            inputSink: sink,
            cursorSink: DummyCursorSink(),
            isScreenLocked: { false }
        )
        executor.triggerUserTakeover()
        XCTAssertEqual(sink.cleanupCount, 1)
        executor.stop()
        XCTAssertEqual(sink.cleanupCount, 2)
    }

    // MARK: - 4c. openApp Multi-process .regular Main Window Selection & Partial Match Safety

    func testSelectBestRunningAppIndexAndPartialMatchSafety() {
        let trayHelper = LiveControlAppInstanceCandidate(pid: 101, regular: false, registered: true, hasWindow: false, hidden: false, prohibited: false)
        let prohibitedService = LiveControlAppInstanceCandidate(pid: 102, regular: true, registered: true, hasWindow: true, hidden: false, prohibited: true)
        let mainHidden = LiveControlAppInstanceCandidate(pid: 103, regular: true, registered: true, hasWindow: true, hidden: true, prohibited: false)
        let mainVisible = LiveControlAppInstanceCandidate(pid: 104, regular: true, registered: true, hasWindow: true, hidden: false, prohibited: false)
        let unregisteredCopy = LiveControlAppInstanceCandidate(pid: 105, regular: true, registered: false, hasWindow: true, hidden: false, prohibited: false)

        XCTAssertEqual(
            LiveControlMacAdapters.selectBestRunningAppIndex([trayHelper, prohibitedService, unregisteredCopy, mainHidden, mainVisible]),
            4
        )
        XCTAssertEqual(
            LiveControlMacAdapters.selectBestRunningAppIndex([prohibitedService, trayHelper]),
            1
        )
        XCTAssertEqual(
            LiveControlMacAdapters.selectBestRunningAppIndex([prohibitedService]),
            0
        )
        XCTAssertNil(LiveControlMacAdapters.selectBestRunningAppIndex([]))

        struct FakeRunningApp {
            let name: String
            let bundleName: String
            let bundleID: String
            let regular: Bool
            let prohibited: Bool
        }
        let apps = [
            FakeRunningApp(name: "剪映专业版", bundleName: "VideoFusion-macOS", bundleID: "com.lemon.lvpro", regular: true, prohibited: false),
            FakeRunningApp(name: "ThemeWidgetControlViewService (剪映专业版)", bundleName: "ThemeWidget", bundleID: "com.lemon.widget", regular: false, prohibited: true),
            FakeRunningApp(name: "Mailspring", bundleName: "Mailspring", bundleID: "com.mailspring.mailspring", regular: true, prohibited: false),
            FakeRunningApp(name: "MailMate", bundleName: "MailMate", bundleID: "com.freron.MailMate", regular: true, prohibited: false),
            FakeRunningApp(name: "Xcode", bundleName: "Xcode", bundleID: "com.apple.dt.Xcode", regular: true, prohibited: false),
            FakeRunningApp(name: "Visual Studio Code", bundleName: "Visual Studio Code", bundleID: "com.microsoft.VSCode", regular: true, prohibited: false),
        ]
        // Single-bundle Chinese partial match succeeds ("剪映" -> "剪映专业版", skipping prohibited widget)
        XCTAssertEqual(
            LiveControlMacAdapters.matchPartialAppIndices(
                "剪映",
                in: apps,
                displayNames: { [$0.name, $0.bundleName] },
                bundleID: \.bundleID,
                isRegular: \.regular,
                isProhibited: \.prohibited
            ),
            [0]
        )
        // Ambiguous multi-bundle partial match ("Mail" matches Mailspring + MailMate) returns empty
        XCTAssertEqual(
            LiveControlMacAdapters.matchPartialAppIndices(
                "Mail",
                in: apps,
                displayNames: { [$0.name, $0.bundleName] },
                bundleID: \.bundleID,
                isRegular: \.regular,
                isProhibited: \.prohibited
            ),
            []
        )
        // Ambiguous "Code" (Xcode + Visual Studio Code) returns empty instead of hijacking Xcode
        XCTAssertEqual(
            LiveControlMacAdapters.matchPartialAppIndices(
                "Code",
                in: apps,
                displayNames: { [$0.name, $0.bundleName] },
                bundleID: \.bundleID,
                isRegular: \.regular,
                isProhibited: \.prohibited
            ),
            []
        )
    }

    // MARK: - 5. ForegroundHIDGuardPolicy negative lookup not cached

    func testForegroundHIDGuardPolicyDoesNotCacheNegativePIDResult() {
        let reusedPID: pid_t = 42424
        var currentInfo: (bundleID: String?, appName: String?)? = nil

        XCTAssertFalse(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: reusedPID, lookup: { _ in currentInfo }))

        currentInfo = ("com.tinyspeck.slackmacgap", "Slack")
        XCTAssertFalse(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: reusedPID, lookup: { _ in currentInfo }))

        // Same PID later resolves to WeChat (e.g. PID reuse or delayed NSRunningApplication registration)
        currentInfo = ("com.tencent.xinWeChat", "WeChat")
        XCTAssertTrue(ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: reusedPID, lookup: { _ in currentInfo }))
    }

    // MARK: - 6. AX Actions Pre-Side-Effect Guard, No Fallback on Aborted, Right-Click Menu Attribution

    func testAXActionsAbortBeforeSideEffectsNeverFallbackAndRightClickTracksMenuGuard() throws {
        let nativeWin = LiveControlWindowInfo(
            windowID: 910, pid: 9010, appName: "Notes", bundleID: "com.apple.Notes",
            bounds: CGRect(x: 100, y: 100, width: 600, height: 500)
        )
        // (a) performClick: shouldContinue flips to "user_takeover" after AX queries, right before AXPress
        let menuGuard = LiveControlMenuGuard()
        let axActions = LiveControlAXActions(menuGuard: menuGuard, nowMs: { 1000 })
        let clickTakeover = LockedState<String?>(nil)
        let performActionCalls = LockedState(0)
        let setAttrCalls = LockedState(0)
        let targetPID = nativeWin.pid
        axActions.axOps = .init(
            isProcessTrusted: { true },
            elementAt: { _, _ in AXUIElementCreateApplication(targetPID) },
            axString: { _, attr in attr == kAXRoleAttribute ? "AXButton" : nil },
            axNumber: { _, attr in attr == kAXValueAttribute ? NSNumber(value: 0.2) : nil },
            axElement: { _, attr in attr == kAXVerticalScrollBarAttribute ? AXUIElementCreateApplication(targetPID) : nil },
            axChildren: { _ in [] },
            axActionNames: { _ in
                clickTakeover.set("user_takeover")
                return ["AXPress"]
            },
            axFrame: { _ in nil },
            setMessagingTimeout: { _, _ in },
            performAction: { _, _ in
                performActionCalls.set(performActionCalls.get() + 1)
                return .success
            },
            setAttributeValue: { _, _, _ in
                setAttrCalls.set(setAttrCalls.get() + 1)
                return .success
            }
        )

        let clickOutcome = axActions.performClick(
            at: CGPoint(x: 200, y: 200),
            window: nativeWin,
            button: .left,
            clicks: 1,
            shouldContinue: { clickTakeover.get() }
        )
        XCTAssertEqual(clickOutcome, .aborted("user_takeover"))
        XCTAssertEqual(performActionCalls.get(), 0)

        // (b) performScroll: shouldContinue flips to "user_takeover" right after reading scrollbar AXValue, before AXSetAttributeValue
        let scrollTakeover = LockedState<String?>(nil)
        axActions.axOps.axActionNames = { _ in [] }
        axActions.axOps.axNumber = { _, attr in
            if attr == kAXValueAttribute {
                scrollTakeover.set("user_takeover")
                return NSNumber(value: 0.2)
            }
            return nil
        }
        let scrollOutcome = axActions.performScroll(
            at: CGPoint(x: 200, y: 200),
            window: nativeWin,
            dx: 0,
            dy: 80,
            shouldContinue: { scrollTakeover.get() }
        )
        XCTAssertEqual(scrollOutcome, .aborted("user_takeover"))
        XCTAssertEqual(setAttrCalls.get(), 0)
        XCTAssertEqual(performActionCalls.get(), 0)

        // (c) performScroll: scrollBar == nil, !preferPageAction (dy = 80), pageAction returns .cannotComplete
        //     -> MUST call performAction strictly ONCE and return .uncertain (never retry pageAction or fall back)
        let uncertainPageCalls = LockedState(0)
        axActions.axOps = .init(
            isProcessTrusted: { true },
            elementAt: { _, _ in AXUIElementCreateApplication(targetPID) },
            axString: { _, _ in nil },
            axNumber: { _, _ in nil },
            axElement: { _, _ in nil },
            axChildren: { _ in [] },
            axActionNames: { _ in ["AXScrollDownByPage"] },
            axFrame: { _ in nil },
            setMessagingTimeout: { _, _ in },
            performAction: { _, _ in
                uncertainPageCalls.set(uncertainPageCalls.get() + 1)
                return .cannotComplete
            },
            setAttributeValue: { _, _, _ in .success }
        )
        let scrollUncertain = axActions.performScroll(
            at: CGPoint(x: 200, y: 200),
            window: nativeWin,
            dx: 0,
            dy: 80,
            shouldContinue: { nil }
        )
        XCTAssertEqual(scrollUncertain, .uncertain)
        XCTAssertEqual(uncertainPageCalls.get(), 1)

        // (d) LiveControlMacAdapters.click & .scroll throw LiveControlRejectedError("user_takeover") on .aborted
        //     and throw LiveControlPartialExecutionError("ax_action_uncertain") on .uncertain with zero SkyLight fallback
        let adapter = LiveControlMacAdapters()
        let axMock = MockAXActionHandler()
        axMock.clickOutcome = .aborted("user_takeover")
        axMock.scrollOutcome = .aborted("user_takeover")
        adapter.axActionHandler = axMock
        adapter.isElectronDetector = { _ in false }
        adapter.isWindowFrontmost = { _ in false }
        adapter.canPostSkyLightEvents = { false }

        XCTAssertThrowsError(
            try adapter.click(window: nativeWin, point: CGPoint(x: 200, y: 200), button: .left, clicks: 1, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlRejectedError)?.reason, "user_takeover")
        }
        XCTAssertEqual(axMock.clickCalls.count, 1)

        XCTAssertThrowsError(
            try adapter.scroll(window: nativeWin, point: CGPoint(x: 200, y: 200), dx: 0, dy: 80, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlRejectedError)?.reason, "user_takeover")
        }
        XCTAssertEqual(axMock.scrollCalls.count, 1)

        axMock.scrollOutcome = .uncertain
        XCTAssertThrowsError(
            try adapter.scroll(window: nativeWin, point: CGPoint(x: 200, y: 200), dx: 0, dy: 80, shouldContinue: { nil })
        ) { error in
            XCTAssertEqual((error as? LiveControlPartialExecutionError)?.reason, "ax_action_uncertain")
        }
        XCTAssertEqual(axMock.scrollCalls.count, 2)

        // (e) Unified snapshot-diff menu attribution:
        //     1. Failed/incomplete before-snapshot (children == nil or role == nil) NEVER guesses ownership (0 menus cancelled)
        //     2. Same owner opening hostMenu then closing and user opening laterUserMenu -> stop() cancels 0 (laterUserMenu intact)
        //     3. Deep app -> window -> owner -> hostMenu right-click captures and cancels ONLY hostMenu (priorUserMenu & laterUserMenu untouched)
        final class FakeAXNode: Equatable {
            let id: String
            var role: String?
            var children: [FakeAXNode]?
            init(id: String, role: String?, children: [FakeAXNode]? = []) {
                self.id = id
                self.role = role
                self.children = children
            }
            static func == (lhs: FakeAXNode, rhs: FakeAXNode) -> Bool { lhs === rhs }
        }

        // Case 1a: before snapshot fails on AXChildren (returns nil)
        let priorUserMenu = FakeAXNode(id: "prior-user-menu", role: "AXMenu")
        let hostMenu1 = FakeAXNode(id: "host-menu-1", role: "AXMenu")
        let brokenAppBefore = FakeAXNode(id: "app", role: "AXApplication", children: nil)
        let appAfter1 = FakeAXNode(id: "app", role: "AXApplication", children: [priorUserMenu, hostMenu1])
        let snapBeforeFailChildren = LiveControlMenuGuard.collectMenus(
            roots: [brokenAppBefore], children: \.children, role: \.role
        )
        let snapAfter1 = LiveControlMenuGuard.collectMenus(
            roots: [appAfter1], children: \.children, role: \.role
        )
        XCTAssertNil(snapBeforeFailChildren)
        XCTAssertEqual(snapAfter1?.map(\.id), ["prior-user-menu", "host-menu-1"])
        let diffFailChildren = LiveControlMenuGuard.newlyOpenedMenus(
            before: snapBeforeFailChildren, after: snapAfter1, equal: ==
        )
        XCTAssertTrue(diffFailChildren.isEmpty)
        XCTAssertEqual(LiveControlMenuGuard.cancelOpenMenus(menus: diffFailChildren, role: \.role, cancel: { _ in true }), 0)

        // Case 1b: before snapshot fails on child role (returns nil)
        let unreadableChild = FakeAXNode(id: "unreadable", role: nil)
        let appBeforeBadRole = FakeAXNode(id: "app", role: "AXApplication", children: [unreadableChild])
        let snapBeforeFailRole = LiveControlMenuGuard.collectMenus(
            roots: [appBeforeBadRole], children: \.children, role: \.role
        )
        XCTAssertNil(snapBeforeFailRole)
        let diffFailRole = LiveControlMenuGuard.newlyOpenedMenus(
            before: snapBeforeFailRole, after: snapAfter1, equal: ==
        )
        XCTAssertTrue(diffFailRole.isEmpty)
        XCTAssertEqual(LiveControlMenuGuard.cancelOpenMenus(menus: diffFailRole, role: \.role, cancel: { _ in true }), 0)

        // Case 2: same owner opens hostMenu, hostMenu later closes (becomes invalid/non-menu),
        // user opens laterUserMenu under the SAME owner -> stop() cancels 0 and leaves laterUserMenu untouched
        let ownerBtn = FakeAXNode(id: "popup-owner", role: "AXPopUpButton", children: [])
        let beforeOwner = LiveControlMenuGuard.collectMenus(roots: [ownerBtn], children: \.children, role: \.role)
        let hostMenu2 = FakeAXNode(id: "host-menu-2", role: "AXMenu")
        ownerBtn.children = [hostMenu2]
        let afterOwner = LiveControlMenuGuard.collectMenus(roots: [ownerBtn], children: \.children, role: \.role)
        let recordedForOwner = LiveControlMenuGuard.newlyOpenedMenus(before: beforeOwner, after: afterOwner, equal: ==)
        XCTAssertEqual(recordedForOwner.map(\.id), ["host-menu-2"])

        // hostMenu2 closes (invalidated in AX) and user opens laterUserMenu on the exact same ownerBtn
        hostMenu2.role = nil
        let laterUserMenu = FakeAXNode(id: "later-user-menu", role: "AXMenu")
        ownerBtn.children = [laterUserMenu]
        var cancelledCase2: [String] = []
        let closedCase2 = LiveControlMenuGuard.cancelOpenMenus(
            menus: recordedForOwner,
            role: \.role,
            cancel: { node in cancelledCase2.append(node.id); return true }
        )
        XCTAssertEqual(closedCase2, 0)
        XCTAssertTrue(cancelledCase2.isEmpty)
        XCTAssertEqual(laterUserMenu.role, "AXMenu")

        // Case 3: deep app -> window -> owner -> hostMenu right-click captures and cancels ONLY hostMenu
        let deepPriorMenu = FakeAXNode(id: "prior-user-menu", role: "AXMenu")
        let deepOwner = FakeAXNode(id: "context-owner", role: "AXGroup", children: [deepPriorMenu])
        let deepWindow = FakeAXNode(id: "win", role: "AXWindow", children: [deepOwner])
        let deepApp = FakeAXNode(id: "app", role: "AXApplication", children: [deepWindow])
        let beforeDeep = LiveControlMenuGuard.collectMenus(roots: [deepApp], children: \.children, role: \.role)
        XCTAssertEqual(beforeDeep?.map(\.id), ["prior-user-menu"])

        let deepHostMenu = FakeAXNode(id: "host-menu-deep", role: "AXMenu")
        deepOwner.children = [deepPriorMenu, deepHostMenu]
        let afterDeep = LiveControlMenuGuard.collectMenus(roots: [deepApp], children: \.children, role: \.role)
        let recordedDeep = LiveControlMenuGuard.newlyOpenedMenus(before: beforeDeep, after: afterDeep, equal: ==)
        XCTAssertEqual(recordedDeep.map(\.id), ["host-menu-deep"])

        // User also opens a later menu on the same tree; stop() cancels ONLY host-menu-deep
        let deepLaterUserMenu = FakeAXNode(id: "later-user-menu", role: "AXMenu")
        deepOwner.children = [deepPriorMenu, deepHostMenu, deepLaterUserMenu]
        var cancelledDeep: [String] = []
        let closedDeep = LiveControlMenuGuard.cancelOpenMenus(
            menus: recordedDeep,
            role: \.role,
            cancel: { node in cancelledDeep.append(node.id); return true }
        )
        XCTAssertEqual(closedDeep, 1)
        XCTAssertEqual(cancelledDeep, ["host-menu-deep"])
        XCTAssertFalse(cancelledDeep.contains("prior-user-menu"))
        XCTAssertFalse(cancelledDeep.contains("later-user-menu"))

        // Case 4: LiveControlMacAdapters.click right-click path uses captureMenusForPID snapshot diff (nil before -> 0 recorded)
        let clickAdapter = LiveControlMacAdapters()
        let mouseEvents = LockedList<CGEvent>()
        clickAdapter.mouseEventSink = { mouseEvents.append($0) }
        let snapCall = LockedState(0)
        clickAdapter.captureMenusForPID = { pid in
            let n = snapCall.get() + 1
            snapCall.set(n)
            return n == 1 ? nil : [AXUIElementCreateApplication(pid)]
        }
        try clickAdapter.click(window: nativeWin, point: CGPoint(x: 200, y: 200), button: .right, clicks: 1, shouldContinue: { nil })
        XCTAssertTrue(clickAdapter.menuGuard.trackedPIDs().isEmpty)
        XCTAssertEqual(snapCall.get(), 2)
        XCTAssertFalse(mouseEvents.snapshot().isEmpty)
    }

    // MARK: - 7. ForegroundHIDInputDriver pointer restore when WeChat is already frontmost

    func testForegroundHIDRestoresPointerWhenWeChatAlreadyFrontmostWithoutRedundantActivate() throws {
        let wechatWin = LiveControlWindowInfo(
            windowID: 803, pid: 8890, appName: "WeChat", bundleID: "com.tencent.xinWeChat",
            bounds: CGRect(x: 100, y: 100, width: 900, height: 650)
        )
        let activatedPIDs = LockedList<pid_t>()
        let warpedPts = LockedList<CGPoint>()
        let driver = ForegroundHIDInputDriver(deps: .init(
            frontmostPID: { wechatWin.pid },
            activateApp: { pid in
                activatedPIDs.append(pid)
                return true
            },
            pointerLocation: { CGPoint(x: 50, y: 50) },
            warpPointer: { warpedPts.append($0) },
            checkPointOcclusion: { _, _ in .clear },
            postHIDEvent: { _ in },
            pasteboard: MockPasteboard(),
            sleepUs: { _ in },
            nowMs: { 1000 }
        ))

        try driver.click(window: wechatWin, point: CGPoint(x: 200, y: 200), button: .left, clicks: 1, shouldContinue: { nil })
        XCTAssertEqual(warpedPts.snapshot(), [CGPoint(x: 50, y: 50)])
        XCTAssertTrue(activatedPIDs.snapshot().isEmpty)

        // Keyboard-only action when already frontmost does not warp pointer or activate
        try driver.pressKey(window: wechatWin, combo: "return", shouldContinue: { nil })
        XCTAssertEqual(warpedPts.snapshot(), [CGPoint(x: 50, y: 50)])
        XCTAssertTrue(activatedPIDs.snapshot().isEmpty)
    }
}
