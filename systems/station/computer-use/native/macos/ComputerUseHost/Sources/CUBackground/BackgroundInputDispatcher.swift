import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CUShared
import Darwin
import Foundation

// AppKit reads the window number from field 51. Wheel events ignore mouse fields 91 and 92 on macOS 27.
private let windowNumberField = CGEventField(rawValue: 51)!

extension MouseButton {
    var cgButtonNumber: Int64 {
        switch self {
        case .left: 0
        case .right: 1
        case .middle: 2
        }
    }
}

/// Tracks the most recently primed `(pid, windowNumber)` so consecutive clicks on the
/// same window within `ttl` skip the 166ms `focusWithoutRaise` + offscreen primer click.
/// Cache hits never renew the TTL, and `generation` fences stale writes after `invalidate()`.
public final class BackgroundClickPrimerCache: @unchecked Sendable {
    public static let shared = BackgroundClickPrimerCache()
    /// LLM turns routinely span 3–10 seconds; `beginClick` already verifies
    /// live AX focus before honoring a cache hit, so 30s avoids paying a 166ms
    /// `primeClick` on every consecutive turn against the same window.
    public static let defaultTTL: TimeInterval = 30.0

    private struct Entry {
        let pid: pid_t
        let windowNumber: Int
        let primedAtUptime: TimeInterval
    }

    private let lock = NSLock()
    private let ttl: TimeInterval
    private let now: () -> TimeInterval
    private var generation: UInt64 = 0
    private var lastEntry: Entry?

    public init(
        ttl: TimeInterval = BackgroundClickPrimerCache.defaultTTL,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.ttl = ttl
        self.now = now
    }

    public func currentGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    /// Returns `nil` on a valid cache hit (skip full prime, no TTL renewal).
    /// On any miss (window mismatch, `windowNumber == 0`, expired TTL, or window no longer focused),
    /// clears `lastEntry`, bumps `generation`, and returns the new `generation` for `recordPrimed`.
    public func beginClick(
        pid: pid_t,
        windowNumber: Int,
        now overrideNow: TimeInterval? = nil,
        isWindowStillFocused: () -> Bool = { true }
    ) -> UInt64? {
        let current = overrideNow ?? now()
        let candidateMatches: Bool
        lock.lock()
        if windowNumber != 0,
           let entry = lastEntry,
           entry.pid == pid,
           entry.windowNumber == windowNumber
        {
            let elapsed = current - entry.primedAtUptime
            candidateMatches = elapsed >= 0 && elapsed < ttl
        } else {
            candidateMatches = false
        }
        if !candidateMatches {
            generation &+= 1
            lastEntry = nil
            let gen = generation
            lock.unlock()
            return gen
        }
        lock.unlock()

        if isWindowStillFocused() {
            return nil
        }

        lock.lock()
        generation &+= 1
        lastEntry = nil
        let gen = generation
        lock.unlock()
        return gen
    }

    public func needsPrime(pid: pid_t, windowNumber: Int, now overrideNow: TimeInterval? = nil) -> Bool {
        guard windowNumber != 0 else { return true }
        let current = overrideNow ?? now()
        lock.lock()
        defer { lock.unlock() }
        guard let entry = lastEntry, entry.pid == pid, entry.windowNumber == windowNumber else {
            return true
        }
        let elapsed = current - entry.primedAtUptime
        return elapsed < 0 || elapsed >= ttl
    }

    public func recordPrimed(
        pid: pid_t,
        windowNumber: Int,
        expectedGeneration: UInt64? = nil,
        now overrideNow: TimeInterval? = nil
    ) {
        guard windowNumber != 0 else {
            invalidate()
            return
        }
        let current = overrideNow ?? now()
        lock.lock()
        defer { lock.unlock() }
        if let expectedGeneration, generation != expectedGeneration {
            return
        }
        lastEntry = Entry(pid: pid, windowNumber: windowNumber, primedAtUptime: current)
    }

    public func invalidate() {
        lock.lock()
        generation &+= 1
        lastEntry = nil
        lock.unlock()
    }
}

struct BackgroundMouseDispatcher {
    let targetPID: pid_t
    let windowNumber: Int
    let windowLayer: Int
    let windowFrame: CGRect
    let modifierFlags: CGEventFlags
    /// Polled before every new button press, drag step and scroll page: once the user takes over it returns the
    /// error to stop with, and no further input goes in. A press already down is still released.
    var interruption: () -> Error? = { nil }
    var onPost: (() -> Void)?
    /// Receives each synthesized event instead of the target process (tests).
    var eventSink: ((CGEvent) -> Void)?
    var primerCache: BackgroundClickPrimerCache = .shared
    /// Waits between scroll pages while the main queue keeps running (the pause button, the cursor's glide).
    var pause: (TimeInterval) -> Void = { ActionOverlayRuntime.pump(for: $0) }
    /// When true and the target window is already frontmost and focused, skip `primeClick` and `runLightMove`.
    var skipPrimerWhenFrontmostFocused: Bool = false
    /// Test hook overriding frontmost+focused detection when `skipPrimerWhenFrontmostFocused` is true.
    var isFrontmostFocused: (() -> Bool)? = nil

    func checkInterruption() throws {
        if let error = interruption() { throw error }
    }

    enum AXFocusedWindowCheck: Equatable { case focused(Int), absent, unavailable }
    static func isFrontmostWindowFocused(
        targetPID: pid_t, windowNumber: Int, frontmostPID: pid_t?,
        axCheck: AXFocusedWindowCheck, topmostCGWindowID: () -> Int?
    ) -> Bool {
        guard windowNumber != 0, frontmostPID == targetPID else { return false }
        if case let .focused(id) = axCheck { return id == windowNumber }
        return axCheck == .absent && topmostCGWindowID() == windowNumber
    }
    static func topmostLayerZeroWindowID(for pid: pid_t, in rawWindows: [[CFString: Any]]?) -> Int? {
        rawWindows?.first {
            ($0[kCGWindowOwnerPID] as? NSNumber)?.int32Value == pid && ($0[kCGWindowLayer] as? NSNumber)?.intValue == 0
                && (($0[kCGWindowAlpha] as? NSNumber)?.doubleValue ?? 1) > 0
                && ($0[kCGWindowBounds].flatMap { CGRect(dictionaryRepresentation: $0 as! CFDictionary) }.map { $0.width >= 40 && $0.height >= 40 } ?? false)
        }.flatMap { ($0[kCGWindowNumber] as? NSNumber)?.intValue }
    }
    private func defaultIsFrontmostFocused() -> Bool {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let focused = Self.isFrontmostWindowFocused(
            targetPID: targetPID, windowNumber: windowNumber, frontmostPID: front,
            axCheck: Self.queryAXFocusedWindow(pid: targetPID, timeout: 0.03)
        ) {
            let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]]
            return Self.topmostLayerZeroWindowID(for: targetPID, in: raw)
        }
        return focused && NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
    }

    func click(at windowLocalPoint: CGPoint, button: MouseButton = .left, clicks: Int = 1) throws {
        if eventSink == nil, ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            throw LiveControlRejectedError("unsupported_action")
        }
        guard (1 ... 3).contains(clicks) else {
            throw ComputerUseError.invalidArgument("clicks must be 1, 2, or 3")
        }
        try checkInterruption()
        let postClick: () throws -> Void = {
            let events = try makeClickEvents(at: windowLocalPoint, button: button, clicks: clicks)
            for (idx, event) in events.enumerated() {
                // Each press is checked; its release always follows it.
                if idx.isMultiple(of: 2) { try checkInterruption() }
                postMouseEvent(event); onPost?()
                if idx + 1 < events.count {
                    usleep(idx.isMultiple(of: 2) ? 1000 : 15000)
                }
            }
        }
        if skipPrimerWhenFrontmostFocused, isFrontmostFocused?() ?? defaultIsFrontmostFocused() {
            try postClick()
            return
        }
        try Self.performClickWithPrimer(
            pid: targetPID,
            windowNumber: windowNumber,
            cache: primerCache,
            isWindowStillFocused: { Self.isAXWindowStillFocused(pid: targetPID, windowNumber: windowNumber) },
            runFullPrime: { try primeClick(at: windowLocalPoint) },
            runLightMove: {
                let move = try skyLightMouseEvent(type: .mouseMoved, at: windowLocalPoint, clickState: 0, pressure: 0, flags: [])
                postMouseEvent(move)
                usleep(1000)
            },
            postClick: postClick
        )
    }

    func makeClickEvents(at windowLocalPoint: CGPoint, button: MouseButton = .left, clicks: Int = 1) throws -> [CGEvent] {
        guard (1 ... 3).contains(clicks) else {
            throw ComputerUseError.invalidArgument("clicks must be 1, 2, or 3")
        }
        let (downType, upType) = eventTypes(for: button)
        var events: [CGEvent] = []
        events.reserveCapacity(clicks * 2)
        for clickCount in 1 ... clicks {
            events.append(try skyLightMouseEvent(type: downType, at: windowLocalPoint, clickState: clickCount, pressure: 1, button: button))
            events.append(try skyLightMouseEvent(type: upType, at: windowLocalPoint, clickState: clickCount, pressure: 0, button: button))
        }
        return events
    }

    func makeHoverEvent(at windowLocalPoint: CGPoint) throws -> CGEvent {
        try skyLightMouseEvent(type: .mouseMoved, at: windowLocalPoint, clickState: 0, pressure: 0, button: .left)
    }

    func hover(at windowLocalPoint: CGPoint) throws {
        if eventSink == nil, ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            throw LiveControlRejectedError("unsupported_action")
        }
        try checkInterruption()
        postMouseEvent(try makeHoverEvent(at: windowLocalPoint))
    }

    static func scrollDelta(direction: String, step: Int32 = 360) throws -> (dx: Int32, dy: Int32) {
        switch direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "up": (0, step)
        case "down": (0, -step)
        case "left": (step, 0)
        case "right": (-step, 0)
        default: throw ComputerUseError.invalidArgument("scroll direction must be up, down, left, or right")
        }
    }

    func makeScrollEvent(at windowLocalPoint: CGPoint, direction: String, step: Int32 = 360) throws -> CGEvent {
        let (dx, dy) = try Self.scrollDelta(direction: direction, step: step)
        return try makeScrollEvent(at: windowLocalPoint, dx: dx, dy: dy)
    }

    func makeScrollEvent(at windowLocalPoint: CGPoint, dx: Int32, dy: Int32) throws -> CGEvent {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0
        ) else {
            throw UIElementError.synthesizedEventCreationFailed(type: "scrollWheel")
        }
        attachSkyLightTarget(
            to: event,
            screenPoint: axScreenPoint(fromWindowLocal: Point(windowLocalPoint), windowFrame: windowFrame).cgPoint,
            windowLocalPoint: quartzWindowPoint(fromWindowLocal: Point(windowLocalPoint), windowHeight: windowFrame.height).cgPoint,
            flags: modifierFlags
        )
        return event
    }

    func scroll(at windowLocalPoint: CGPoint, dx: Int32, dy: Int32) throws {
        if eventSink == nil, ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            throw LiveControlRejectedError("unsupported_action")
        }
        // Let the app hit-test the scroll container before the wheel arrives.
        try hover(at: windowLocalPoint)
        try checkInterruption()
        let event = try makeScrollEvent(at: windowLocalPoint, dx: dx, dy: dy)
        postMouseEvent(event)
        onPost?()
    }

    func scroll(at windowLocalPoint: CGPoint, direction: String, pages: Int = 1) throws {
        if eventSink == nil, ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            throw LiveControlRejectedError("unsupported_action")
        }
        guard (1 ... ComputerUseCLI.maxScrollPages).contains(pages) else {
            throw ComputerUseError.invalidArgument("pages must be an integer from 1 to \(ComputerUseCLI.maxScrollPages)")
        }
        let event = try makeScrollEvent(at: windowLocalPoint, direction: direction)
        for page in 0 ..< pages {
            if page > 0 { pause(0.015) }
            try checkInterruption()
            postMouseEvent(page == 0 ? event : try makeScrollEvent(at: windowLocalPoint, direction: direction))
        }
    }

    static func parseModifierFlags(_ tokens: [String]) throws -> CGEventFlags {
        var flags: CGEventFlags = []
        for raw in tokens {
            for part in raw.split(separator: ",") {
                let token = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !token.isEmpty else { continue }
                do {
                    flags.formUnion(try KeyModifier(token: token).flags)
                } catch {
                    throw ComputerUseError.invalidArgument("invalid modifier: \(token)")
                }
            }
        }
        return flags
    }

    /// Primitives for driving a drag externally (e.g. from DaemonCursor which owns timing).
    func startDrag(at windowLocalPoint: CGPoint, button: MouseButton = .left) throws -> DragHandle {
        if eventSink == nil, ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            throw LiveControlRejectedError("unsupported_action")
        }
        try checkInterruption()
        let timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        let base = nextBackgroundSyntheticEventNumber()
        let (downType, _) = eventTypes(for: button)

        primerCache.invalidate()
        if windowNumber != 0 {
            _ = BackgroundSkyLight.focusWithoutRaise(
                targetPID: targetPID,
                windowID: CGWindowID(windowNumber)
            )
            pause(0.05)
        }
        // Again right before the press: the user may have taken over while the window was being focused.
        try checkInterruption()

        let down = try buildMouseEvent(
            spec: MouseEventSpec(
                type: downType,
                windowLocalPoint: windowLocalPoint,
                clickCount: 1,
                pressure: 1,
                button: button
            ),
            timestamp: timestamp,
            eventNumber: Int(base)
        )
        postMouseEvent(down); onPost?()

        return DragHandle(
            dispatcher: self,
            button: button,
            timestamp: timestamp,
            baseEventNumber: base,
            ordinal: 1
        )
    }

    fileprivate func postDragMove(
        handle: inout DragHandle,
        windowLocalPoint: CGPoint
    ) throws {
        let dragType: NSEvent.EventType = switch handle.button {
        case .left: .leftMouseDragged
        case .right: .rightMouseDragged
        case .middle: .otherMouseDragged
        }
        let event = try buildMouseEvent(
            spec: MouseEventSpec(
                type: dragType,
                windowLocalPoint: windowLocalPoint,
                clickCount: 1,
                pressure: 1,
                button: handle.button
            ),
            timestamp: handle.timestamp,
            eventNumber: Int(handle.baseEventNumber + Int64(handle.ordinal))
        )
        postMouseEvent(event)
        handle.ordinal += 1
    }

    fileprivate func postDragUp(
        handle: inout DragHandle,
        windowLocalPoint: CGPoint
    ) throws {
        let (_, upType) = eventTypes(for: handle.button)
        let event = try buildMouseEvent(
            spec: MouseEventSpec(
                type: upType,
                windowLocalPoint: windowLocalPoint,
                clickCount: 1,
                pressure: 0,
                button: handle.button
            ),
            timestamp: handle.timestamp,
            eventNumber: Int(handle.baseEventNumber + Int64(handle.ordinal))
        )
        postMouseEvent(event)
        handle.ordinal += 1
    }

    @discardableResult
    static func performClickWithPrimer(
        pid: pid_t,
        windowNumber: Int,
        cache: BackgroundClickPrimerCache,
        isWindowStillFocused: () -> Bool = { true },
        runFullPrime: () throws -> Bool,
        runLightMove: () throws -> Void,
        postClick: () throws -> Void
    ) throws -> Bool {
        guard let gen = cache.beginClick(
            pid: pid,
            windowNumber: windowNumber,
            isWindowStillFocused: isWindowStillFocused
        ) else {
            try runLightMove()
            try postClick()
            return false
        }
        let focused = try runFullPrime()
        try postClick()
        if focused, windowNumber != 0 {
            cache.recordPrimed(pid: pid, windowNumber: windowNumber, expectedGeneration: gen)
        }
        return true
    }

    private static func queryAXFocusedWindow(pid: pid_t, timeout: Float? = nil) -> AXFocusedWindowCheck {
        let appElement = AXUIElementCreateApplication(pid)
        if let timeout { AXUIElementSetMessagingTimeout(appElement, timeout) }
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &ref)
        if err == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID(),
           let id = BackgroundSkyLight.cgWindowID(forAXWindow: ref as! AXUIElement) { return .focused(Int(id)) }
        return (err == .attributeUnsupported || err == .notImplemented || err == .noValue) ? .absent : .unavailable
    }

    private static func isAXWindowStillFocused(pid: pid_t, windowNumber: Int, timeout: Float? = nil) -> Bool {
        guard windowNumber != 0, case let .focused(id) = queryAXFocusedWindow(pid: pid, timeout: timeout) else { return false }
        return id == windowNumber
    }

    /// Makes the window take a press at the point: it is focused without being raised, and the press that an inactive
    /// window only activates on goes off-screen.
    @discardableResult
    func primeClick(at windowLocalPoint: CGPoint) throws -> Bool {
        let windowID = CGWindowID(max(0, windowNumber))
        let focused: Bool
        if windowID != 0 {
            focused = BackgroundSkyLight.focusWithoutRaise(targetPID: targetPID, windowID: windowID)
            pause(0.05)
        } else {
            focused = false
        }
        try checkInterruption()

        let screenPoint = axScreenPoint(
            fromWindowLocal: Point<WindowLocalSpace>(windowLocalPoint),
            windowFrame: windowFrame
        ).cgPoint
        let quartzPoint = quartzWindowPoint(
            fromWindowLocal: Point<WindowLocalSpace>(windowLocalPoint),
            windowHeight: windowFrame.height
        ).cgPoint
        let offscreen = CGPoint(x: -1, y: -1)
        let base = nextBackgroundSyntheticEventNumber()

        let move = try buildSkyLightMouseEvent(
            type: .mouseMoved,
            screenPoint: screenPoint,
            windowLocalPoint: quartzPoint,
            clickState: 0,
            pressure: 0,
            eventNumber: Int(base),
            flags: []
        )
        let primerDown = try buildSkyLightMouseEvent(
            type: .leftMouseDown,
            screenPoint: offscreen,
            windowLocalPoint: offscreen,
            clickState: 1,
            pressure: 1,
            eventNumber: Int(base + 1),
            flags: []
        )
        let primerUp = try buildSkyLightMouseEvent(
            type: .leftMouseUp,
            screenPoint: offscreen,
            windowLocalPoint: offscreen,
            clickState: 1,
            pressure: 0,
            eventNumber: Int(base + 2),
            flags: []
        )

        postMouseEvent(move)
        pause(0.015)
        try checkInterruption()
        postMouseEvent(primerDown)
        usleep(1000)
        postMouseEvent(primerUp)
        pause(0.1)
        return focused
    }

    /// One mouse event for the window, at a point in it, that moves no pointer.
    func skyLightMouseEvent(
        type: NSEvent.EventType,
        at windowLocalPoint: CGPoint,
        clickState: Int,
        pressure: Float,
        button: MouseButton = .left,
        flags: CGEventFlags? = nil
    ) throws -> CGEvent {
        try buildSkyLightMouseEvent(
            type: type,
            screenPoint: axScreenPoint(fromWindowLocal: Point(windowLocalPoint), windowFrame: windowFrame).cgPoint,
            windowLocalPoint: quartzWindowPoint(fromWindowLocal: Point(windowLocalPoint), windowHeight: windowFrame.height).cgPoint,
            clickState: clickState,
            pressure: pressure,
            eventNumber: Int(nextBackgroundSyntheticEventNumber()),
            button: button,
            flags: flags
        )
    }

    private func buildSkyLightMouseEvent(
        type: NSEvent.EventType,
        screenPoint: CGPoint,
        windowLocalPoint: CGPoint,
        clickState: Int,
        pressure: Float,
        eventNumber: Int,
        button: MouseButton = .left,
        flags overrideFlags: CGEventFlags? = nil
    ) throws -> CGEvent {
        let effectiveFlags = overrideFlags ?? modifierFlags
        guard let appKitEvent = NSEvent.mouseEvent(
            with: type,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(effectiveFlags.rawValue)),
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickState,
            pressure: pressure
        ) else {
            throw UIElementError.synthesizedEventCreationFailed(type: "\(type.rawValue)")
        }

        guard let event = appKitEvent.cgEvent else {
            throw UIElementError.synthesizedEventCreationFailed(type: "\(type.rawValue)")
        }

        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.setIntegerValueField(buttonNumberField, value: button.cgButtonNumber)
        event.setIntegerValueField(mouseSubtypeField, value: 3)
        attachSkyLightTarget(to: event, screenPoint: screenPoint, windowLocalPoint: windowLocalPoint, flags: effectiveFlags)
        return event
    }

    private func attachSkyLightTarget(to event: CGEvent, screenPoint: CGPoint, windowLocalPoint: CGPoint, flags: CGEventFlags) {
        event.location = screenPoint
        event.timestamp = CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        event.flags = flags
        if windowNumber != 0 {
            event.setIntegerValueField(windowNumberField, value: Int64(windowNumber))
            event.setIntegerValueField(mouseWindowUnderPointerField, value: Int64(windowNumber))
            event.setIntegerValueField(mouseWindowUnderPointerThatCanHandleField, value: Int64(windowNumber))
        }
        _ = BackgroundSkyLight.setIntegerField(event, field: 40, value: Int64(targetPID))
        _ = BackgroundSkyLight.setWindowLocalPoint(event, windowLocalPoint)
    }

    private func buildMouseEvent(
        spec: MouseEventSpec,
        timestamp: CGEventTimestamp,
        eventNumber: Int
    ) throws -> CGEvent {
        guard let appKitEvent = NSEvent.mouseEvent(
            with: spec.type,
            location: spec.windowLocalPoint,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(modifierFlags.rawValue)),
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: spec.clickCount,
            pressure: spec.pressure
        ) else {
            throw UIElementError.synthesizedEventCreationFailed(type: "\(spec.type.rawValue)")
        }

        guard let event = appKitEvent.cgEvent else {
            throw UIElementError.synthesizedEventCreationFailed(type: "\(spec.type.rawValue)")
        }

        event.flags = backgroundDispatchFlags(
            modifierFlags: modifierFlags,
            isTargetActive: false
        )
        // NSEvent.mouseEvent already set the global location from
        // windowNumber + windowLocalPoint. We re-pin it via
        // CGEventSetWindowLocation (Quartz window-local, top-origin) so
        // downstream apps that read that field get a consistent value.
        let quartzPoint = quartzWindowPoint(
            fromWindowLocal: Point<WindowLocalSpace>(spec.windowLocalPoint),
            windowHeight: windowFrame.height
        )
        cgEventWindowLocationSetter?(event, quartzPoint.cgPoint)
        event.timestamp = timestamp
        event.setIntegerValueField(buttonNumberField, value: spec.button.cgButtonNumber)
        event.setIntegerValueField(mouseSubtypeField, value: 3)
        event.setIntegerValueField(mouseWindowUnderPointerField, value: Int64(windowNumber))
        event.setIntegerValueField(mouseWindowUnderPointerThatCanHandleField, value: Int64(windowNumber))
        return event
    }

    func postMouseEvent(_ event: CGEvent) {
        if let eventSink {
            eventSink(event)
            return
        }
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            return
        }
        if !BackgroundSkyLight.postToPid(targetPID, event: event, attachAuthMessage: false) {
            event.postToPid(targetPID)
        }
    }

    private func eventTypes(for button: MouseButton) -> (down: NSEvent.EventType, up: NSEvent.EventType) {
        switch button {
        case .left:
            (.leftMouseDown, .leftMouseUp)
        case .right:
            (.rightMouseDown, .rightMouseUp)
        case .middle:
            (.otherMouseDown, .otherMouseUp)
        }
    }
}

struct DragHandle {
    fileprivate let dispatcher: BackgroundMouseDispatcher
    fileprivate let button: MouseButton
    fileprivate let timestamp: CGEventTimestamp
    fileprivate let baseEventNumber: Int64
    fileprivate var ordinal: Int

    /// Stops with the takeover error before moving once the user takes over; the caller then releases.
    mutating func move(to windowLocalPoint: CGPoint) throws {
        try dispatcher.checkInterruption()
        try dispatcher.postDragMove(handle: &self, windowLocalPoint: windowLocalPoint)
    }

    mutating func release(at windowLocalPoint: CGPoint) throws {
        try dispatcher.postDragUp(handle: &self, windowLocalPoint: windowLocalPoint)
    }
}

private struct MouseEventSpec {
    let type: NSEvent.EventType
    let windowLocalPoint: CGPoint
    let clickCount: Int
    let pressure: Float
    let button: MouseButton
}

/// Monotonic per-process counter for synthesized CGEvent numbers. The old
/// uptime-derived scheme collided when two events were synthesized within
/// the same microsecond, which some apps interpret as a spurious
/// double-click or drop entirely. A simple lock-guarded increment avoids
/// the race and is cheap (a handful of ns per event).
private final class SyntheticEventNumberSequence: @unchecked Sendable {
    static let shared = SyntheticEventNumberSequence()
    private let lock = NSLock()
    private var counter: Int64 = 0

    func next() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        counter &+= 1
        if counter <= 0 {
            counter = 1
        }
        return counter & 0x7FFF_FFFF
    }
}

private func nextBackgroundSyntheticEventNumber() -> Int64 {
    SyntheticEventNumberSequence.shared.next()
}

struct BackgroundKeyboardDispatcher {
    let targetPID: pid_t
    var useSkyLightAuth: Bool = false
    var eventSink: ((CGEvent) -> Void)? = nil

    private func postKeyEvent(_ event: CGEvent) {
        if let eventSink {
            eventSink(event)
            return
        }
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            return
        }
        if useSkyLightAuth, BackgroundSkyLight.postToPid(targetPID, event: event, attachAuthMessage: true) {
            return
        }
        event.postToPid(targetPID)
    }

    /// Post `text` as synthetic key events carrying Unicode strings.
    ///
    /// Why not AXUIElementSetAttributeValue(kAXValueAttribute,…)? That path
    /// mutates the DOM/AX value directly but bypasses the app's key-handling
    /// pipeline — React controlled inputs don't observe it, IMEs don't compose
    /// over it, undo stacks don't record it. keyboardSetUnicodeString fires a
    /// real NSEvent/TextInputEvent, which Blink/AppKit translate into proper
    /// `input` / `onChange` / `-insertText:` callbacks.
    ///
    /// We post one keyDown + keyUp pair per grapheme cluster. Chrome's
    /// RWHVMac ignores unicode strings attached to keyDown events whose
    /// virtualKey matches a shortcut (e.g. arrows, Enter), so we also keep
    /// virtualKey at 0 (kVK_ANSI_A) and let the Unicode payload override the
    /// displayed character.
    func typeText(_ text: String) throws {
        if eventSink == nil, ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            throw LiveControlRejectedError("unsupported_action")
        }
        guard text.isEmpty == false else { return }

        // One event per grapheme cluster: Chrome/Blink coalesces events that
        // share a timestamp, so successive characters would collapse if we
        // reused a single nanosecond. `systemUptime * 1e9` gives us roughly
        // microsecond resolution from Swift, so we add an index offset to
        // guarantee monotonic, unique timestamps.
        var tickOffset: UInt64 = 0
        let baseTick = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)

        for cluster in text {
            let units: [UniChar] = Array(String(cluster).utf16)
            let downTick = CGEventTimestamp(baseTick &+ tickOffset)
            let upTick = CGEventTimestamp(baseTick &+ tickOffset &+ 1)
            tickOffset &+= 2

            try units.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress, buffer.count > 0 else { return }
                guard
                    let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                    let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
                else {
                    throw ComputerUseError.invalidArgument("keyboard event creation failed")
                }

                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                down.timestamp = downTick
                postKeyEvent(down)

                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                up.timestamp = upTick
                postKeyEvent(up)
            }

            // Brief pause between grapheme clusters so Blink's input event
            // pipeline sees them as distinct keystrokes rather than a burst.
            // 500µs is below human perception but enough to avoid coalescing
            // of high-plane surrogate pairs.
            usleep(500)
        }
    }

    func press(keyCombination: String, shouldContinue: (() -> String?)? = nil) throws {
        if eventSink == nil, ForegroundHIDGuardPolicy.requiresForegroundHIDInput(pid: targetPID) {
            throw LiveControlRejectedError("unsupported_action")
        }
        let combo: KeyCombination
        do { combo = try KeyCombination.parse(keyCombination) } catch {
            throw shouldContinue != nil ? (LiveControlRejectedError("unsupported_action") as Error) : error
        }
        let timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        var pressedMods: [KeyModifier] = []; var combinedFlags = CGEventFlags()
        func checkBeforePress() throws {
            guard let reason = shouldContinue?() else { return }
            var rem = combinedFlags
            for m in pressedMods.reversed() {
                rem.subtract(m.flags)
                if let e = try? buildKeyEvent(keyCode: m.virtualKey, flags: rem, isDown: false, timestamp: timestamp) { postKeyEvent(e) }
            }
            throw pressedMods.isEmpty ? (LiveControlRejectedError(reason) as Error) : LiveControlPartialExecutionError(reason)
        }
        for modifier in combo.modifiers {
            try checkBeforePress()
            let event = try buildKeyEvent(keyCode: modifier.virtualKey, flags: modifier.flags, isDown: true, timestamp: timestamp)
            postKeyEvent(event); pressedMods.append(modifier); combinedFlags.formUnion(modifier.flags)
        }
        try checkBeforePress()

        let down = try buildKeyEvent(
            keyCode: combo.keyCode,
            flags: combinedFlags,
            isDown: true,
            timestamp: timestamp
        )
        postKeyEvent(down)

        let up = try buildKeyEvent(
            keyCode: combo.keyCode,
            flags: combinedFlags,
            isDown: false,
            timestamp: timestamp
        )
        postKeyEvent(up)

        // Peel off modifiers in reverse. Each modifier-up event must show the
        // flags state *after* it is released — i.e. with every modifier
        // released so far already subtracted, not just the current one.
        var remainingFlags = combinedFlags
        for modifier in combo.modifiers.reversed() {
            remainingFlags.subtract(modifier.flags)
            let event = try buildKeyEvent(
                keyCode: modifier.virtualKey,
                flags: remainingFlags,
                isDown: false,
                timestamp: timestamp
            )
            postKeyEvent(event)
        }
    }

    private func buildKeyEvent(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        isDown: Bool,
        timestamp: CGEventTimestamp
    ) throws -> CGEvent {
        guard let event = CGEvent(
            keyboardEventSource: nil,
            virtualKey: keyCode,
            keyDown: isDown
        ) else {
            throw ComputerUseError.invalidArgument("keyboard event creation failed")
        }

        event.flags = flags
        event.timestamp = timestamp
        return event
    }
}

/// Presses a chord system-wide, as the keyboard does, so a global shortcut that another app holds
/// (`RegisterEventHotKey`, Electron `globalShortcut`) fires. Per-pid posting skips that registry.
struct GlobalKeyDispatcher {
    /// Posts one press unless the user stopped, paused or took control since the command came in; else returns
    /// the error to stop with. Nothing more goes down after that, and every key already down comes up.
    var pressUnlessInterrupted: (CGEvent) -> Error?
    /// Posts a release. Releases always go out.
    var release: (CGEvent) -> Void = Self.postToHID
    /// What a key types with Command on the current layout, or nil when that is unknown.
    var characterWithCommand: (CGKeyCode) -> String? = Self.currentLayoutCharacterWithCommand

    /// With Command (plus these), the key that types `q` quits, logs out or locks the screen.
    static let quitModifiers: [CGEventFlags] = [
        .maskCommand,
        [.maskShift, .maskCommand],
        [.maskAlternate, .maskShift, .maskCommand],
        [.maskControl, .maskCommand],
    ]

    static func postToHID(_ event: CGEvent) {
        event.post(tap: .cghidEventTap)
    }

    func press(keyCombination: String) throws {
        let combo = try KeyCombination.parse(keyCombination)
        let flags = combo.modifiers.reduce(into: CGEventFlags()) { $0.formUnion($1.flags) }
        guard !flags.isEmpty else {
            throw ComputerUseError.invalidArgument("a global key needs a modifier (cmd, ctrl, opt or shift): \(keyCombination)")
        }
        guard Set(combo.modifiers.map(\.virtualKey)).count == combo.modifiers.count else {
            throw ComputerUseError.invalidArgument("\(keyCombination) names a modifier twice")
        }
        // A layout other than US may type `q` on another key (`a` on AZERTY): unknown counts as `q`.
        let typesQ = combo.keyCode == CGKeyCode(kVK_ANSI_Q) || (characterWithCommand(combo.keyCode)?.lowercased() ?? "q") == "q"
        let forceQuit = combo.keyCode == CGKeyCode(kVK_Escape) && flags == [.maskAlternate, .maskCommand]
        guard !(typesQ && Self.quitModifiers.contains(flags)), !forceQuit else {
            throw ComputerUseError.invalidArgument("\(keyCombination) quits, locks or logs out; it is not pressed globally")
        }

        // Every event is made before the first goes out, so a failure leaves no key down.
        let source = Self.makeInputEventSource()
        var held = CGEventFlags()
        var downs: [CGEvent] = []
        var ups: [CGEvent] = []
        for modifier in combo.modifiers {
            held.formUnion(modifier.flags)
            downs.append(try Self.keyEvent(modifier.virtualKey, flags: held, down: true, source: source))
        }
        downs.append(try Self.keyEvent(combo.keyCode, flags: held, down: true, source: source))
        ups.append(try Self.keyEvent(combo.keyCode, flags: held, down: false, source: source))
        for modifier in combo.modifiers.reversed() {
            held.subtract(modifier.flags)
            ups.append(try Self.keyEvent(modifier.virtualKey, flags: held, down: false, source: source))
        }

        // `ups` runs in release order, so its last `pressed` events let go of exactly the keys that went down.
        var pressed = 0
        defer {
            for up in ups.suffix(pressed) { release(up) }
        }
        for down in downs {
            if let error = pressUnlessInterrupted(down) { throw error }
            pressed += 1
        }
    }

    /// The source of what goes to the HID tap: the user's own keys and pointer are not held off after each event
    /// (the default 0.25 s).
    static func makeInputEventSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        return source
    }

    private static func keyEvent(_ keyCode: CGKeyCode, flags: CGEventFlags, down: Bool, source: CGEventSource?) throws -> CGEvent {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else {
            throw ComputerUseError.invalidArgument("keyboard event creation failed")
        }
        event.flags = flags
        return event
    }

    /// `UCKeyTranslate` on the current keyboard layout with Command held. Main thread only (Text Input Sources).
    static func currentLayoutCharacterWithCommand(_ keyCode: CGKeyCode) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else {
            return nil
        }
        let layout = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layout) else { return nil }
        var deadKeys: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) {
            UCKeyTranslate(
                $0, keyCode, UInt16(kUCKeyActionDown), UInt32((cmdKey >> 8) & 0xFF), UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars
            )
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }
}

internal struct KeyCombination {
    let modifiers: [KeyModifier]
    let keyCode: CGKeyCode

    static func parse(_ raw: String) throws -> KeyCombination {
        let segments = raw
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

        guard let final = segments.last, final.isEmpty == false else {
            throw ComputerUseError.unsupportedKey(raw)
        }

        let modifiers = try segments.dropLast().map(KeyModifier.init(token:))
        let keyCode = try keyCode(for: final)
        return KeyCombination(modifiers: modifiers, keyCode: keyCode)
    }

    private static func keyCode(for token: String) throws -> CGKeyCode {
        if token.count == 1, let scalar = token.unicodeScalars.first {
            switch scalar {
            case "a" ... "z":
                return alphaKeyCodes[String(scalar)]!
            case "0" ... "9":
                return digitKeyCodes[String(scalar)]!
            default:
                break
            }
        }

        guard let keyCode = namedKeyCodes[token] else {
            throw ComputerUseError.unsupportedKey(token)
        }
        return keyCode
    }
}

internal struct KeyModifier {
    let flags: CGEventFlags
    let virtualKey: CGKeyCode

    init(token: String) throws {
        switch token {
        case "shift":
            flags = .maskShift
            virtualKey = CGKeyCode(kVK_Shift)
        case "control", "ctrl":
            flags = .maskControl
            virtualKey = CGKeyCode(kVK_Control)
        case "option", "opt", "alt":
            flags = .maskAlternate
            virtualKey = CGKeyCode(kVK_Option)
        case "command", "cmd", "super", "meta":
            flags = .maskCommand
            virtualKey = CGKeyCode(kVK_Command)
        default:
            throw ComputerUseError.unsupportedKey(token)
        }
    }
}

private let alphaKeyCodes: [String: CGKeyCode] = [
    "a": CGKeyCode(kVK_ANSI_A),
    "b": CGKeyCode(kVK_ANSI_B),
    "c": CGKeyCode(kVK_ANSI_C),
    "d": CGKeyCode(kVK_ANSI_D),
    "e": CGKeyCode(kVK_ANSI_E),
    "f": CGKeyCode(kVK_ANSI_F),
    "g": CGKeyCode(kVK_ANSI_G),
    "h": CGKeyCode(kVK_ANSI_H),
    "i": CGKeyCode(kVK_ANSI_I),
    "j": CGKeyCode(kVK_ANSI_J),
    "k": CGKeyCode(kVK_ANSI_K),
    "l": CGKeyCode(kVK_ANSI_L),
    "m": CGKeyCode(kVK_ANSI_M),
    "n": CGKeyCode(kVK_ANSI_N),
    "o": CGKeyCode(kVK_ANSI_O),
    "p": CGKeyCode(kVK_ANSI_P),
    "q": CGKeyCode(kVK_ANSI_Q),
    "r": CGKeyCode(kVK_ANSI_R),
    "s": CGKeyCode(kVK_ANSI_S),
    "t": CGKeyCode(kVK_ANSI_T),
    "u": CGKeyCode(kVK_ANSI_U),
    "v": CGKeyCode(kVK_ANSI_V),
    "w": CGKeyCode(kVK_ANSI_W),
    "x": CGKeyCode(kVK_ANSI_X),
    "y": CGKeyCode(kVK_ANSI_Y),
    "z": CGKeyCode(kVK_ANSI_Z),
]

private let digitKeyCodes: [String: CGKeyCode] = [
    "0": CGKeyCode(kVK_ANSI_0),
    "1": CGKeyCode(kVK_ANSI_1),
    "2": CGKeyCode(kVK_ANSI_2),
    "3": CGKeyCode(kVK_ANSI_3),
    "4": CGKeyCode(kVK_ANSI_4),
    "5": CGKeyCode(kVK_ANSI_5),
    "6": CGKeyCode(kVK_ANSI_6),
    "7": CGKeyCode(kVK_ANSI_7),
    "8": CGKeyCode(kVK_ANSI_8),
    "9": CGKeyCode(kVK_ANSI_9),
]

private let namedKeyCodes: [String: CGKeyCode] = [
    "space": CGKeyCode(kVK_Space),
    "spacebar": CGKeyCode(kVK_Space),
    "tab": CGKeyCode(kVK_Tab),
    "return": CGKeyCode(kVK_Return),
    "enter": CGKeyCode(kVK_Return),
    "escape": CGKeyCode(kVK_Escape),
    "esc": CGKeyCode(kVK_Escape),
    "delete": CGKeyCode(kVK_Delete),
    "backspace": CGKeyCode(kVK_Delete),
    "forward-delete": CGKeyCode(kVK_ForwardDelete),
    "left": CGKeyCode(kVK_LeftArrow),
    "right": CGKeyCode(kVK_RightArrow),
    "up": CGKeyCode(kVK_UpArrow),
    "down": CGKeyCode(kVK_DownArrow),
    "home": CGKeyCode(kVK_Home),
    "end": CGKeyCode(kVK_End),
    "pageup": CGKeyCode(kVK_PageUp),
    "pgup": CGKeyCode(kVK_PageUp),
    "pagedown": CGKeyCode(kVK_PageDown),
    "pgdn": CGKeyCode(kVK_PageDown),
    "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3), "f4": CGKeyCode(kVK_F4),
    "f5": CGKeyCode(kVK_F5), "f6": CGKeyCode(kVK_F6), "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8),
    "f9": CGKeyCode(kVK_F9), "f10": CGKeyCode(kVK_F10), "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12),
    // Punctuation, for shortcuts such as cmd+, (an app's Settings).
    ",": CGKeyCode(kVK_ANSI_Comma),
    "comma": CGKeyCode(kVK_ANSI_Comma),
    ".": CGKeyCode(kVK_ANSI_Period),
    "/": CGKeyCode(kVK_ANSI_Slash),
    ";": CGKeyCode(kVK_ANSI_Semicolon),
    "'": CGKeyCode(kVK_ANSI_Quote),
    "[": CGKeyCode(kVK_ANSI_LeftBracket),
    "]": CGKeyCode(kVK_ANSI_RightBracket),
    "-": CGKeyCode(kVK_ANSI_Minus),
    "=": CGKeyCode(kVK_ANSI_Equal),
    "`": CGKeyCode(kVK_ANSI_Grave),
    "\\": CGKeyCode(kVK_ANSI_Backslash),
]
