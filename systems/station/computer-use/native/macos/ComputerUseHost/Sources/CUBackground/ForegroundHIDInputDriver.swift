import AppKit
import Carbon.HIToolbox
import CoreGraphics
import CUShared
import Darwin
import Foundation

/// Policy identifying apps (such as Mac WeChat 4.x and its helper processes) that must never
/// receive per-PID background synthetic events (`CGEventPostToPid` / `SLEventPostToPid`) because
/// doing so triggers forced account logout.
public enum ForegroundHIDGuardPolicy {
    private static let guardedBundlePrefix = "com.tencent.xinwechat"
    private static let guardedAppNames: Set<String> = [
        "wechat",
        "微信",
    ]

    public static func requiresForegroundHIDInput(bundleID: String?, appName: String?) -> Bool {
        let normalizedBundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !normalizedBundleID.isEmpty {
            return normalizedBundleID == guardedBundlePrefix
                || normalizedBundleID.hasPrefix(guardedBundlePrefix + ".")
        }
        var normalizedName = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if normalizedName.hasSuffix(".app") {
            normalizedName = String(normalizedName.dropLast(4))
        }
        return guardedAppNames.contains(normalizedName)
    }

    /// Always resolves the live process identity without caching negative results so PID reuse or
    /// brief process-registration races can never bypass the foreground HID guard.
    public static func requiresForegroundHIDInput(
        pid: pid_t,
        lookup: (pid_t) -> (bundleID: String?, appName: String?)? = { pid in
            guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
            return (app.bundleIdentifier, app.localizedName)
        }
    ) -> Bool {
        guard pid > 0, let info = lookup(pid) else { return false }
        return requiresForegroundHIDInput(bundleID: info.bundleID, appName: info.appName)
    }
}

public enum ForegroundOcclusionResult: Equatable, Sendable {
    case clear
    case occluded
    case blockedVault
}

/// Abstraction over `NSPasteboard` so tests can verify lossless save/restore and paste
/// consumption confirmation without touching the user's real general pasteboard.
public protocol ForegroundPasteboardProtocol: Sendable {
    var changeCount: Int { get }
    func snapshotItems() -> [[(NSPasteboard.PasteboardType, Data)]]
    func writeTransientString(_ string: String) -> (changeCount: Int, waitConsumed: @Sendable (Int) -> Bool)
    func restoreItems(_ items: [[(NSPasteboard.PasteboardType, Data)]])
}

private final class TransientStringPasteboardProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let text: String
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var consumed = false

    init(text: String) {
        self.text = text
    }

    var isConsumed: Bool {
        lock.withLock { consumed }
    }

    func pasteboard(_: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        item.setString(text, forType: type)
        let shouldSignal = lock.withLock { () -> Bool in
            if consumed { return false }
            consumed = true
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }

    func waitConsumed(timeoutMs: Int) -> Bool {
        if isConsumed { return true }
        let boundedMs = max(0, timeoutMs)
        if Thread.isMainThread {
            let deadline = CFAbsoluteTimeGetCurrent() + Double(boundedMs) / 1000.0
            while !isConsumed && CFAbsoluteTimeGetCurrent() < deadline {
                let remaining = deadline - CFAbsoluteTimeGetCurrent()
                guard remaining > 0 else { break }
                _ = CFRunLoopRunInMode(.defaultMode, min(0.01, remaining), false)
            }
            return isConsumed
        }
        _ = semaphore.wait(timeout: .now() + .milliseconds(boundedMs))
        return isConsumed
    }
}

public final class SystemForegroundPasteboard: ForegroundPasteboardProtocol, @unchecked Sendable {
    public static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    public static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    private func runOnMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread {
            return body()
        }
        return DispatchQueue.main.sync(execute: body)
    }

    public var changeCount: Int {
        runOnMain { pasteboard.changeCount }
    }

    public func snapshotItems() -> [[(NSPasteboard.PasteboardType, Data)]] {
        runOnMain {
            guard let items = pasteboard.pasteboardItems else { return [] }
            return items.map { item in
                item.types.compactMap { type in
                    guard let data = item.data(forType: type) else { return nil }
                    return (type, data)
                }
            }
        }
    }

    public func writeTransientString(_ string: String) -> (changeCount: Int, waitConsumed: @Sendable (Int) -> Bool) {
        let provider = TransientStringPasteboardProvider(text: string)
        let writtenChangeCount = runOnMain { () -> Int in
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string])
            item.setData(Data(), forType: Self.transientType)
            item.setData(Data(), forType: Self.concealedType)
            pasteboard.writeObjects([item])
            return pasteboard.changeCount
        }
        return (writtenChangeCount, { timeoutMs in
            provider.waitConsumed(timeoutMs: timeoutMs)
        })
    }

    public func restoreItems(_ items: [[(NSPasteboard.PasteboardType, Data)]]) {
        runOnMain {
            pasteboard.clearContents()
            guard !items.isEmpty else { return }
            let restored: [NSPasteboardItem] = items.compactMap { pairs in
                guard !pairs.isEmpty else { return nil }
                let item = NSPasteboardItem()
                for (type, data) in pairs {
                    item.setData(data, forType: type)
                }
                return item
            }
            if !restored.isEmpty {
                pasteboard.writeObjects(restored)
            }
        }
    }
}

/// Native Swift foreground HID input driver for apps protected by `ForegroundHIDGuardPolicy`.
/// Brings the target app to the foreground, verifies frontmost status and pointer occlusion
/// before every HID event, uses lossless pasteboard save/restore + `⌘V` with consumption
/// confirmation for text input, tags synthetic events so global takeover monitors ignore them,
/// and restores the previous frontmost app and cursor position only when the user has not
/// taken over and the target is still frontmost.
public final class ForegroundHIDInputDriver: @unchecked Sendable {
    public static let syntheticEventUserDataTag: Int64 = 0x434F_4D4D_415F_4849

    private final class ActiveSessionCounter: @unchecked Sendable {
        static let shared = ActiveSessionCounter()
        private let lock = NSLock()
        private var count = 0

        var isActive: Bool {
            lock.withLock { count > 0 }
        }

        func increment() {
            lock.withLock { count += 1 }
        }

        func decrement() {
            lock.withLock { count = max(0, count - 1) }
        }
    }

    public static var hasActiveForegroundSession: Bool {
        ActiveSessionCounter.shared.isActive
    }

    public struct WindowOcclusionRow: Sendable {
        public let ownerPID: pid_t
        public let windowID: Int
        public let layer: Int
        public let alpha: Double
        public let bounds: CGRect
        public let bundleID: String?
        public let appName: String?
        public let isRegularApp: Bool

        public init(
            ownerPID: pid_t,
            windowID: Int = 0,
            layer: Int,
            alpha: Double,
            bounds: CGRect,
            bundleID: String? = nil,
            appName: String? = nil,
            isRegularApp: Bool = false
        ) {
            self.ownerPID = ownerPID
            self.windowID = windowID
            self.layer = layer
            self.alpha = alpha
            self.bounds = bounds
            self.bundleID = bundleID
            self.appName = appName
            self.isRegularApp = isRegularApp
        }
    }

    public struct Deps: Sendable {
        public var frontmostPID: @Sendable () -> pid_t?
        public var activateApp: @Sendable (pid_t) -> Bool
        public var pointerLocation: @Sendable () -> CGPoint?
        public var warpPointer: @Sendable (CGPoint) -> Void
        public var checkPointOcclusion: @Sendable (CGPoint, LiveControlWindowInfo) -> ForegroundOcclusionResult
        public var postHIDEvent: @Sendable (CGEvent) -> Void
        public var pasteboard: ForegroundPasteboardProtocol
        public var sleepUs: @Sendable (useconds_t) -> Void
        public var nowMs: @Sendable () -> Int64
        public var activateTimeoutMs: Int
        public var activatePollUs: useconds_t
        public var prePasteDelayUs: useconds_t
        public var postPasteDelayUs: useconds_t
        public var pasteConsumeTimeoutMs: Int
        public var unconfirmedPasteClearDelayUs: useconds_t

        public init(
            frontmostPID: @escaping @Sendable () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            activateApp: @escaping @Sendable (pid_t) -> Bool = { pid in
                NSRunningApplication(processIdentifier: pid)?.activate(options: []) ?? false
            },
            pointerLocation: @escaping @Sendable () -> CGPoint? = { CGEvent(source: nil)?.location },
            warpPointer: @escaping @Sendable (CGPoint) -> Void = { point in
                _ = CGWarpMouseCursorPosition(point)
            },
            checkPointOcclusion: @escaping @Sendable (CGPoint, LiveControlWindowInfo) -> ForegroundOcclusionResult = ForegroundHIDInputDriver.liveCheckPointOcclusion,
            postHIDEvent: @escaping @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
            pasteboard: ForegroundPasteboardProtocol = SystemForegroundPasteboard(),
            sleepUs: @escaping @Sendable (useconds_t) -> Void = { usleep($0) },
            nowMs: @escaping @Sendable () -> Int64 = { LiveControlMonotonicClock().nowMs() },
            activateTimeoutMs: Int = 400,
            activatePollUs: useconds_t = 20_000,
            prePasteDelayUs: useconds_t = 60_000,
            postPasteDelayUs: useconds_t = 120_000,
            pasteConsumeTimeoutMs: Int = 400,
            unconfirmedPasteClearDelayUs: useconds_t = 150_000
        ) {
            self.frontmostPID = frontmostPID
            self.activateApp = activateApp
            self.pointerLocation = pointerLocation
            self.warpPointer = warpPointer
            self.checkPointOcclusion = checkPointOcclusion
            self.postHIDEvent = postHIDEvent
            self.pasteboard = pasteboard
            self.sleepUs = sleepUs
            self.nowMs = nowMs
            self.activateTimeoutMs = activateTimeoutMs
            self.activatePollUs = activatePollUs
            self.prePasteDelayUs = prePasteDelayUs
            self.postPasteDelayUs = postPasteDelayUs
            self.pasteConsumeTimeoutMs = pasteConsumeTimeoutMs
            self.unconfirmedPasteClearDelayUs = unconfirmedPasteClearDelayUs
        }
    }

    public var deps: Deps

    public init(deps: Deps = Deps()) {
        self.deps = deps
    }

    private func postEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserDataTag)
        deps.postHIDEvent(event)
    }

    public func click(
        window: LiveControlWindowInfo,
        point: CGPoint,
        button: MouseButton,
        clicks: Int,
        shouldContinue: @escaping () -> String?
    ) throws {
        guard (1 ... 3).contains(clicks) else {
            throw LiveControlRejectedError("unsupported_action")
        }
        try withForegroundSession(window: window, movesPointer: true, shouldContinue: shouldContinue) {
            var posted = false
            try performClick(window: window, point: point, button: button, clicks: clicks, posted: &posted, shouldContinue: shouldContinue)
        }
    }

    public func drag(
        window: LiveControlWindowInfo,
        from: CGPoint,
        to: CGPoint,
        shouldContinue: @escaping () -> String?
    ) throws {
        try withForegroundSession(window: window, movesPointer: true, shouldContinue: shouldContinue) {
            let source = makeHIDSource()
            var posted = false
            try guardForeground(window: window, point: from, posted: posted, shouldContinue: shouldContinue)

            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left) {
                postEvent(move)
            }
            try guardForeground(window: window, point: from, posted: posted, shouldContinue: shouldContinue)
            guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left) else {
                throw LiveControlRejectedError("transport_error")
            }
            postEvent(down)
            posted = true

            do {
                for step in 1 ... 6 {
                    let t = CGFloat(step) / 6.0
                    let current = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                    try guardForeground(window: window, point: current, posted: posted, shouldContinue: shouldContinue)
                    if let dragEvent = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: current, mouseButton: .left) {
                        postEvent(dragEvent)
                    }
                    deps.sleepUs(8_000)
                }
                if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left) {
                    postEvent(up)
                }
            } catch {
                if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: from, mouseButton: .left) {
                    postEvent(up)
                }
                throw error
            }
        }
    }

    public func scroll(
        window: LiveControlWindowInfo,
        point: CGPoint,
        dx: Int32,
        dy: Int32,
        shouldContinue: @escaping () -> String?
    ) throws {
        try withForegroundSession(window: window, movesPointer: true, shouldContinue: shouldContinue) {
            let source = makeHIDSource()
            let posted = false
            try guardForeground(window: window, point: point, posted: posted, shouldContinue: shouldContinue)
            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
                postEvent(move)
            }
            try guardForeground(window: window, point: point, posted: posted, shouldContinue: shouldContinue)
            guard let wheel = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: -dy,
                wheel2: -dx,
                wheel3: 0
            ) else {
                throw LiveControlRejectedError("transport_error")
            }
            wheel.location = point
            postEvent(wheel)
        }
    }

    public func typeText(
        window: LiveControlWindowInfo,
        point: CGPoint?,
        text: String,
        submit: Bool,
        shouldContinue: @escaping () -> String?,
        verifyFocus: (() -> String?)? = nil
    ) throws {
        try withForegroundSession(window: window, movesPointer: point != nil, shouldContinue: shouldContinue) {
            var posted = false
            if let point {
                try performClick(window: window, point: point, button: .left, clicks: 1, posted: &posted, shouldContinue: shouldContinue)
                if let reason = verifyFocus?() {
                    throw LiveControlPartialExecutionError(reason)
                }
            }

            if !text.isEmpty {
                try guardForeground(window: window, point: nil, posted: posted, shouldContinue: shouldContinue)
                let savedItems = deps.pasteboard.snapshotItems()
                let (writtenChangeCount, waitConsumed) = deps.pasteboard.writeTransientString(text)
                var pasteUnconfirmed = false
                do {
                    defer {
                        if deps.pasteboard.changeCount == writtenChangeCount {
                            if pasteUnconfirmed {
                                // Clear transient text first and wait briefly before restoring the user's
                                // clipboard so a delayed ⌘V read cannot paste the user's original clipboard.
                                deps.pasteboard.restoreItems([])
                                let clearedChangeCount = deps.pasteboard.changeCount
                                deps.sleepUs(deps.unconfirmedPasteClearDelayUs)
                                if deps.pasteboard.changeCount == clearedChangeCount {
                                    deps.pasteboard.restoreItems(savedItems)
                                }
                            } else {
                                deps.pasteboard.restoreItems(savedItems)
                            }
                        }
                    }
                    deps.sleepUs(deps.prePasteDelayUs)
                    try guardForeground(window: window, point: nil, posted: posted, shouldContinue: shouldContinue)
                    try postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
                    posted = true
                    guard waitConsumed(deps.pasteConsumeTimeoutMs) else {
                        pasteUnconfirmed = true
                        throw LiveControlPartialExecutionError("paste_unconfirmed")
                    }
                    deps.sleepUs(deps.postPasteDelayUs)
                }
            }

            if submit {
                try guardForeground(window: window, point: nil, posted: posted, shouldContinue: shouldContinue)
                try postKeyStroke(keyCode: CGKeyCode(kVK_Return), flags: [])
                posted = true
            }
        }
    }

    public func pressKey(
        window: LiveControlWindowInfo,
        combo: String,
        shouldContinue: @escaping () -> String?
    ) throws {
        let parsed: KeyCombination
        do {
            parsed = try KeyCombination.parse(combo)
        } catch {
            throw LiveControlRejectedError("unsupported_action")
        }

        try withForegroundSession(window: window, movesPointer: false, shouldContinue: shouldContinue) {
            let source = makeHIDSource()
            var pressedMods: [KeyModifier] = []
            var combinedFlags = CGEventFlags()

            func releasePressedModifiers() {
                var remaining = combinedFlags
                for modifier in pressedMods.reversed() {
                    remaining.subtract(modifier.flags)
                    if let up = CGEvent(keyboardEventSource: source, virtualKey: modifier.virtualKey, keyDown: false) {
                        up.flags = remaining
                        postEvent(up)
                    }
                }
                pressedMods.removeAll()
                combinedFlags = []
            }

            func checkBeforeKey() throws {
                do {
                    try guardForeground(window: window, point: nil, posted: !pressedMods.isEmpty, shouldContinue: shouldContinue)
                } catch {
                    releasePressedModifiers()
                    throw error
                }
            }

            for modifier in parsed.modifiers {
                try checkBeforeKey()
                combinedFlags.formUnion(modifier.flags)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: modifier.virtualKey, keyDown: true) else {
                    releasePressedModifiers()
                    throw LiveControlRejectedError("transport_error")
                }
                down.flags = combinedFlags
                postEvent(down)
                pressedMods.append(modifier)
            }

            try checkBeforeKey()
            guard
                let keyDown = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: true),
                let keyUp = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: false)
            else {
                releasePressedModifiers()
                throw LiveControlRejectedError("transport_error")
            }
            keyDown.flags = combinedFlags
            keyUp.flags = combinedFlags
            postEvent(keyDown)
            postEvent(keyUp)
            releasePressedModifiers()
        }
    }

    func withForegroundSession<T>(
        window: LiveControlWindowInfo,
        movesPointer: Bool = true,
        shouldContinue: @escaping () -> String?,
        body: () throws -> T
    ) throws -> T {
        if let reason = shouldContinue() {
            throw LiveControlRejectedError(reason)
        }

        ActiveSessionCounter.shared.increment()
        defer { ActiveSessionCounter.shared.decrement() }

        let previousFrontmostPID = deps.frontmostPID()
        let savedPointer = deps.pointerLocation()

        if previousFrontmostPID != window.pid {
            _ = deps.activateApp(window.pid)
            let deadlineMs = deps.nowMs() + Int64(max(0, deps.activateTimeoutMs))
            while deps.frontmostPID() != window.pid {
                if let reason = shouldContinue() {
                    throw LiveControlRejectedError(reason)
                }
                if deps.nowMs() >= deadlineMs {
                    break
                }
                deps.sleepUs(deps.activatePollUs)
            }
            if let reason = shouldContinue() {
                throw LiveControlRejectedError(reason)
            }
            guard deps.frontmostPID() == window.pid else {
                throw LiveControlRejectedError("stale_target")
            }
        }

        defer {
            // Only restore pointer and previous frontmost app if the user did not take over
            // AND the target is still frontmost (never steal focus back if the user switched
            // to another app externally). Pointer restoration runs whenever the pointer moved
            // (even if the target was already frontmost) or when we switched apps.
            if shouldContinue() == nil,
               deps.frontmostPID() == window.pid
            {
                let switchedApp = previousFrontmostPID != window.pid
                if (movesPointer || switchedApp), let savedPointer {
                    deps.warpPointer(savedPointer)
                }
                if switchedApp, let previousFrontmostPID {
                    _ = deps.activateApp(previousFrontmostPID)
                }
            }
        }

        return try body()
    }

    private func performClick(
        window: LiveControlWindowInfo,
        point: CGPoint,
        button: MouseButton,
        clicks: Int,
        posted: inout Bool,
        shouldContinue: @escaping () -> String?
    ) throws {
        let source = makeHIDSource()
        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) = switch button {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }

        try guardForeground(window: window, point: point, posted: posted, shouldContinue: shouldContinue)
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: cgButton) {
            postEvent(move)
        }

        for clickCount in 1 ... clicks {
            try guardForeground(window: window, point: point, posted: posted, shouldContinue: shouldContinue)
            guard
                let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton)
            else {
                throw posted ? (LiveControlPartialExecutionError("transport_error") as Error) : LiveControlRejectedError("transport_error")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
            postEvent(down)
            posted = true
            deps.sleepUs(1_000)
            postEvent(up)
            if clickCount < clicks {
                deps.sleepUs(15_000)
            }
        }
    }

    private func postKeyStroke(keyCode: CGKeyCode, flags: CGEventFlags) throws {
        let source = makeHIDSource()
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else {
            throw LiveControlRejectedError("transport_error")
        }
        down.flags = flags
        up.flags = flags
        postEvent(down)
        deps.sleepUs(15_000)
        postEvent(up)
    }

    private func guardForeground(
        window: LiveControlWindowInfo,
        point: CGPoint?,
        posted: Bool,
        shouldContinue: () -> String?
    ) throws {
        if let reason = shouldContinue() {
            throw posted ? (LiveControlPartialExecutionError(reason) as Error) : LiveControlRejectedError(reason)
        }
        guard deps.frontmostPID() == window.pid else {
            throw posted ? (LiveControlPartialExecutionError("stale_target") as Error) : LiveControlRejectedError("stale_target")
        }
        if let point {
            switch deps.checkPointOcclusion(point, window) {
            case .clear:
                break
            case .blockedVault:
                throw posted ? (LiveControlPartialExecutionError("permission_denied") as Error) : LiveControlRejectedError("permission_denied")
            case .occluded:
                throw posted ? (LiveControlPartialExecutionError("stale_target") as Error) : LiveControlRejectedError("stale_target")
            }
        }
    }

    private func makeHIDSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        return source
    }

    public static func checkPointOcclusion(
        _ point: CGPoint,
        targetWindow: LiveControlWindowInfo,
        windows: [WindowOcclusionRow],
        screenRects: [CGRect]
    ) -> ForegroundOcclusionResult {
        func isExactFullscreenOverlay(_ bounds: CGRect) -> Bool {
            screenRects.contains { screen in
                abs(bounds.minX - screen.minX) < 1
                    && abs(bounds.minY - screen.minY) < 1
                    && abs(bounds.width - screen.width) < 1
                    && abs(bounds.height - screen.height) < 1
            }
        }

        for row in windows {
            guard row.layer >= 0, row.alpha > 0, row.bounds.contains(point) else { continue }
            // 1. Always block sensitive vault apps regardless of window layer (e.g. 1Password Quick Access).
            if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: row.bundleID, appName: row.appName) {
                return .blockedVault
            }
            // 2. Hit target window.
            if row.ownerPID == targetWindow.pid,
               targetWindow.windowID == 0 || row.windowID == 0 || row.windowID == targetWindow.windowID
            {
                return .clear
            }
            // 3. Skip Comma's own non-vault overlay windows.
            if LiveControlPrivacyPolicy.shouldExclude(bundleID: row.bundleID, appName: row.appName) {
                continue
            }
            // 4. Any normal layer-0 window of another app occludes the point (never exempt fullscreen apps).
            if row.layer == 0 {
                return .occluded
            }
            // 5. Floating/modal windows of regular apps occlude unless exact fullscreen click-through overlays.
            if (1 ... 101).contains(row.layer), row.isRegularApp, !isExactFullscreenOverlay(row.bounds) {
                return .occluded
            }
        }
        return .occluded
    }

    public static func liveCheckPointOcclusion(
        _ point: CGPoint,
        targetWindow: LiveControlWindowInfo
    ) -> ForegroundOcclusionResult {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else {
            return .occluded
        }
        let apps = Dictionary(uniqueKeysWithValues: NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) })
        let rows: [WindowOcclusionRow] = raw.compactMap { entry in
            guard
                let layer = (entry[kCGWindowLayer] as? NSNumber)?.intValue,
                let pid = (entry[kCGWindowOwnerPID] as? NSNumber)?.int32Value,
                let boundsDict = entry[kCGWindowBounds],
                let rect = CGRect(dictionaryRepresentation: boundsDict as! CFDictionary)
            else {
                return nil
            }
            let wid = (entry[kCGWindowNumber] as? NSNumber)?.intValue ?? 0
            let alpha = (entry[kCGWindowAlpha] as? NSNumber)?.doubleValue ?? 1.0
            let app = apps[pid]
            let appName = (entry[kCGWindowOwnerName] as? String) ?? app?.localizedName
            return WindowOcclusionRow(
                ownerPID: pid,
                windowID: wid,
                layer: layer,
                alpha: alpha,
                bounds: rect,
                bundleID: app?.bundleIdentifier,
                appName: appName,
                isRegularApp: app?.activationPolicy == .regular
            )
        }
        var displayCount: UInt32 = 0
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        let screenRects: [CGRect]
        if CGGetActiveDisplayList(16, &displayIDs, &displayCount) == .success {
            screenRects = displayIDs.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
        } else {
            screenRects = [CGDisplayBounds(CGMainDisplayID())]
        }
        return checkPointOcclusion(point, targetWindow: targetWindow, windows: rows, screenRects: screenRects)
    }
}
