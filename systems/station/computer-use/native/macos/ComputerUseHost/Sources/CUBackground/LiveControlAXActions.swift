import ApplicationServices
import CoreGraphics
import CUShared
import Darwin
import Foundation

/// Pure geometry helper for `AXScrollToVisible` scrolling: selects the nearest off-screen
/// descendant in the requested scroll direction relative to the scroll container's viewport.
public struct LiveControlScrollRect: Equatable, Sendable {
    public let minX: Double
    public let minY: Double
    public let maxX: Double
    public let maxY: Double

    public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }
}

public enum LiveControlScrollDirection: String, Sendable {
    case up, down, left, right
}

public enum LiveControlScrollPick {
    private static let edgeSlop = 4.0
    private static let partialMargin = 2.0

    /// Index of the nearest off-screen candidate in `direction`, or `nil` when none lies past the edge.
    /// Prefers elements completely past the viewport edge; falls back to partially clipped elements
    /// while skipping giant wrappers that span the entire viewport.
    public static func nextOffscreen(
        viewport: LiveControlScrollRect,
        candidates: [LiveControlScrollRect],
        direction: LiveControlScrollDirection
    ) -> Int? {
        var bestStrict: (Int, Double)?
        var bestPartial: (Int, Double)?

        for (i, c) in candidates.enumerated() {
            guard c.maxX > c.minX, c.maxY > c.minY else { continue }
            switch direction {
            case .down:
                if c.minY >= viewport.maxY - edgeSlop {
                    let dist = c.minY - viewport.maxY
                    if bestStrict == nil || dist < bestStrict!.1 { bestStrict = (i, dist) }
                } else if c.minY > viewport.minY + edgeSlop && c.maxY > viewport.maxY + partialMargin {
                    let dist = c.maxY - viewport.maxY
                    if bestPartial == nil || dist < bestPartial!.1 { bestPartial = (i, dist) }
                }
            case .up:
                if c.maxY <= viewport.minY + edgeSlop {
                    let dist = viewport.minY - c.maxY
                    if bestStrict == nil || dist < bestStrict!.1 { bestStrict = (i, dist) }
                } else if c.maxY < viewport.maxY - edgeSlop && c.minY < viewport.minY - partialMargin {
                    let dist = viewport.minY - c.minY
                    if bestPartial == nil || dist < bestPartial!.1 { bestPartial = (i, dist) }
                }
            case .right:
                if c.minX >= viewport.maxX - edgeSlop {
                    let dist = c.minX - viewport.maxX
                    if bestStrict == nil || dist < bestStrict!.1 { bestStrict = (i, dist) }
                } else if c.minX > viewport.minX + edgeSlop && c.maxX > viewport.maxX + partialMargin {
                    let dist = c.maxX - viewport.maxX
                    if bestPartial == nil || dist < bestPartial!.1 { bestPartial = (i, dist) }
                }
            case .left:
                if c.maxX <= viewport.minX + edgeSlop {
                    let dist = viewport.minX - c.maxX
                    if bestStrict == nil || dist < bestStrict!.1 { bestStrict = (i, dist) }
                } else if c.maxX < viewport.maxX - edgeSlop && c.minX < viewport.minX - partialMargin {
                    let dist = viewport.minX - c.minX
                    if bestPartial == nil || dist < bestPartial!.1 { bestPartial = (i, dist) }
                }
            }
        }
        return bestStrict?.0 ?? bestPartial?.0
    }
}

public enum LiveControlAXActionOutcome: Equatable, Sendable {
    /// AX action succeeded; caller should NOT fall back to SkyLight.
    case performed
    /// AX element/action unsupported or unavailable; safe to fall back to SkyLight.
    case unsupported
    /// AX action returned a timeout or uncertain error (e.g. `.cannotComplete`); caller MUST NOT
    /// fall back to SkyLight to avoid double-triggering buttons/destructive actions.
    case uncertain
    /// Pre-side-effect `shouldContinue()` guard fired (e.g. `user_takeover`); caller MUST NOT
    /// execute the AX action or fall back to SkyLight.
    case aborted(String)
}

public protocol LiveControlAXActionHandling: Sendable {
    func performClick(
        at point: CGPoint,
        window: LiveControlWindowInfo,
        button: MouseButton,
        clicks: Int,
        shouldContinue: @escaping () -> String?
    ) -> LiveControlAXActionOutcome
    func performScroll(
        at point: CGPoint,
        window: LiveControlWindowInfo,
        dx: Int32,
        dy: Int32,
        shouldContinue: @escaping () -> String?
    ) -> LiveControlAXActionOutcome
}

/// Complementary Accessibility click and scroll actions for background non-Electron windows
/// (and fallback when SkyLight event posting is unavailable).
public final class LiveControlAXActions: LiveControlAXActionHandling, @unchecked Sendable {
    private static let pressableRoles: Set<String> = [
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXPopUpButton",
        "AXDisclosureTriangle",
    ]
    private static let menuOpeningRoles: Set<String> = [
        "AXPopUpButton",
        "AXMenuButton",
    ]
    private static let pageScrollThreshold: Int32 = 240
    private static let axMessagingTimeout: Float = 0.08
    private static let scrollBudgetMs: Int64 = 150
    private static let maxScrollVisitedNodes = 120

    internal struct AXOps: Sendable {
        var isProcessTrusted: @Sendable () -> Bool
        var elementAt: @Sendable (CGPoint, LiveControlWindowInfo) -> AXUIElement?
        var axString: @Sendable (AXUIElement, String) -> String?
        var axNumber: @Sendable (AXUIElement, String) -> NSNumber?
        var axElement: @Sendable (AXUIElement, String) -> AXUIElement?
        var axChildren: @Sendable (AXUIElement) -> [AXUIElement]
        var axActionNames: @Sendable (AXUIElement) -> [String]
        var axFrame: @Sendable (AXUIElement) -> CGRect?
        var setMessagingTimeout: @Sendable (AXUIElement, Float) -> Void
        var performAction: @Sendable (AXUIElement, CFString) -> AXError
        var setAttributeValue: @Sendable (AXUIElement, CFString, CFTypeRef) -> AXError
        var captureMenus: @Sendable ([AXUIElement]) -> [AXUIElement]? = { LiveControlMenuGuard.captureMenus(roots: $0) }
    }

    private let menuGuard: LiveControlMenuGuard
    private let nowMs: @Sendable () -> Int64
    internal var axOps: AXOps

    public init(
        menuGuard: LiveControlMenuGuard,
        nowMs: @escaping @Sendable () -> Int64 = { LiveControlMonotonicClock().nowMs() }
    ) {
        self.menuGuard = menuGuard
        self.nowMs = nowMs
        self.axOps = Self.liveAXOps
    }

    private static let liveAXOps = AXOps(
        isProcessTrusted: { AXIsProcessTrusted() },
        elementAt: { point, window in LiveControlAXActions.liveElementAt(point: point, expectedWindow: window) },
        axString: { el, attr in LiveControlAXActions.liveAXString(el, attr) },
        axNumber: { el, attr in LiveControlAXActions.liveAXNumber(el, attr) },
        axElement: { el, attr in LiveControlAXActions.liveAXElement(el, attr) },
        axChildren: { el in LiveControlAXActions.liveAXChildren(el) },
        axActionNames: { el in LiveControlAXActions.liveAXActionNames(el) },
        axFrame: { el in LiveControlAXActions.liveAXFrame(el) },
        setMessagingTimeout: { el, timeout in AXUIElementSetMessagingTimeout(el, timeout) },
        performAction: { el, action in AXUIElementPerformAction(el, action) },
        setAttributeValue: { el, attr, value in AXUIElementSetAttributeValue(el, attr, value) }
    )

    public static func classifyAXError(_ error: AXError) -> LiveControlAXActionOutcome {
        switch error {
        case .success:
            return .performed
        case .actionUnsupported, .attributeUnsupported, .invalidUIElement, .noValue, .notImplemented:
            return .unsupported
        default:
            return .uncertain
        }
    }

    public func performClick(
        at point: CGPoint,
        window: LiveControlWindowInfo,
        button: MouseButton,
        clicks: Int,
        shouldContinue: @escaping () -> String? = { nil }
    ) -> LiveControlAXActionOutcome {
        if let reason = shouldContinue() { return .aborted(reason) }
        guard axOps.isProcessTrusted(), let element = axOps.elementAt(point, window) else {
            return .unsupported
        }
        let role = axOps.axString(element, kAXRoleAttribute)
        if LiveControlMenuGuard.shouldRefuseAXClick(role: role) {
            return .unsupported
        }

        let actions = Set(axOps.axActionNames(element))
        if button == .right {
            guard actions.contains("AXShowMenu") else { return .unsupported }
            let menuRoots = [element, AXUIElementCreateApplication(window.pid)]
            let menusBefore = axOps.captureMenus(menuRoots)
            if let reason = shouldContinue() { return .aborted(reason) }
            let outcome = Self.classifyAXError(axOps.performAction(element, "AXShowMenu" as CFString))
            if outcome == .performed || outcome == .uncertain {
                let menusAfter = axOps.captureMenus(menuRoots)
                for menu in LiveControlMenuGuard.newlyOpenedMenus(before: menusBefore, after: menusAfter) {
                    menuGuard.recordDirectMenu(menu, pid: window.pid)
                }
            }
            return outcome
        }

        guard button == .left, clicks == 1, let role, Self.pressableRoles.contains(role), actions.contains("AXPress") else {
            return .unsupported
        }
        let tracksMenus = Self.menuOpeningRoles.contains(role)
        let menuRoots = tracksMenus ? [element, AXUIElementCreateApplication(window.pid)] : []
        let menusBefore = tracksMenus ? axOps.captureMenus(menuRoots) : nil
        if let reason = shouldContinue() { return .aborted(reason) }
        let outcome = Self.classifyAXError(axOps.performAction(element, "AXPress" as CFString))
        if tracksMenus, (outcome == .performed || outcome == .uncertain) {
            let menusAfter = axOps.captureMenus(menuRoots)
            for menu in LiveControlMenuGuard.newlyOpenedMenus(before: menusBefore, after: menusAfter) {
                menuGuard.recordDirectMenu(menu, pid: window.pid)
            }
        }
        return outcome
    }

    public func performScroll(
        at point: CGPoint,
        window: LiveControlWindowInfo,
        dx: Int32,
        dy: Int32,
        shouldContinue: @escaping () -> String?
    ) -> LiveControlAXActionOutcome {
        if let reason = shouldContinue() { return .aborted(reason) }
        guard axOps.isProcessTrusted(), (dx != 0 || dy != 0) else { return .unsupported }
        let deadlineMs = nowMs() + Self.scrollBudgetMs
        guard let start = axOps.elementAt(point, window) else { return .unsupported }
        if let reason = shouldContinue() { return .aborted(reason) }
        guard nowMs() < deadlineMs else { return .unsupported }

        let isVertical = abs(dy) >= abs(dx)
        let primaryDelta = isVertical ? dy : dx
        let direction: LiveControlScrollDirection = isVertical
            ? (dy < 0 ? .up : .down)
            : (dx < 0 ? .left : .right)
        let pageAction: String = switch direction {
        case .up: "AXScrollUpByPage"
        case .down: "AXScrollDownByPage"
        case .left: "AXScrollLeftByPage"
        case .right: "AXScrollRightByPage"
        }
        let barAttribute = isVertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute
        let preferPageAction = abs(primaryDelta) >= Self.pageScrollThreshold

        var current: AXUIElement? = start
        var scrollContainer: AXUIElement?
        var depth = 0
        while let node = current, depth < 8 {
            if let reason = shouldContinue() { return .aborted(reason) }
            guard nowMs() < deadlineMs else { return .unsupported }
            axOps.setMessagingTimeout(node, Self.axMessagingTimeout)
            if scrollContainer == nil {
                let role = axOps.axString(node, kAXRoleAttribute)
                if role == "AXScrollArea" || role == "AXWebArea" {
                    scrollContainer = node
                }
            }
            let actions = Set(axOps.axActionNames(node))
            let scrollBar = axOps.axElement(node, barAttribute)

            // 1. Page action when doing a large page-level scroll or when no scrollbar value is available.
            var triedPageAction = false
            if (preferPageAction || scrollBar == nil), actions.contains(pageAction) {
                triedPageAction = true
                if let reason = shouldContinue() { return .aborted(reason) }
                switch Self.classifyAXError(axOps.performAction(node, pageAction as CFString)) {
                case .performed: return .performed
                case .uncertain: return .uncertain
                case let .aborted(reason): return .aborted(reason)
                case .unsupported: break
                }
            }

            // 2. Direct AXScrollBar AXValue adjustment clamped to 0...1.
            if let scrollBar {
                axOps.setMessagingTimeout(scrollBar, Self.axMessagingTimeout)
                if let currentValue = axOps.axNumber(scrollBar, kAXValueAttribute)?.doubleValue {
                    let magnitude = min(0.5, max(0.05, abs(Double(primaryDelta)) / 1000.0))
                    let signedDelta = (direction == .down || direction == .right) ? magnitude : -magnitude
                    let nextValue = min(1.0, max(0.0, currentValue + signedDelta))
                    if let reason = shouldContinue() { return .aborted(reason) }
                    switch Self.classifyAXError(axOps.setAttributeValue(scrollBar, kAXValueAttribute as CFString, NSNumber(value: nextValue))) {
                    case .performed: return .performed
                    case .uncertain: return .uncertain
                    case let .aborted(reason): return .aborted(reason)
                    case .unsupported: break
                    }
                }
            }

            // If scrollbar adjustment failed and page action wasn't tried yet, try it now.
            if !triedPageAction, !preferPageAction, actions.contains(pageAction) {
                if let reason = shouldContinue() { return .aborted(reason) }
                switch Self.classifyAXError(axOps.performAction(node, pageAction as CFString)) {
                case .performed: return .performed
                case .uncertain: return .uncertain
                case let .aborted(reason): return .aborted(reason)
                case .unsupported: break
                }
            }

            current = axOps.axElement(node, kAXParentAttribute)
            depth += 1
        }

        if let reason = shouldContinue() { return .aborted(reason) }
        guard nowMs() < deadlineMs else { return .unsupported }
        // 3. Fallback: scroll nearest off-screen descendant into view via AXScrollToVisible.
        return scrollByVisible(
            container: scrollContainer ?? start,
            direction: direction,
            deadlineMs: deadlineMs,
            shouldContinue: shouldContinue
        )
    }

    private func scrollByVisible(
        container: AXUIElement,
        direction: LiveControlScrollDirection,
        deadlineMs: Int64,
        shouldContinue: () -> String?
    ) -> LiveControlAXActionOutcome {
        axOps.setMessagingTimeout(container, Self.axMessagingTimeout)
        guard let frame = axOps.axFrame(container), frame.width > 0, frame.height > 0 else { return .unsupported }
        let viewport = LiveControlScrollRect(
            minX: Double(frame.minX),
            minY: Double(frame.minY),
            maxX: Double(frame.maxX),
            maxY: Double(frame.maxY)
        )
        var queue: [(AXUIElement, Int)] = axOps.axChildren(container).map { ($0, 1) }
        var idx = 0
        var visited = 0
        var elements: [AXUIElement] = []
        var rects: [LiveControlScrollRect] = []
        while idx < queue.count && visited < Self.maxScrollVisitedNodes {
            if let reason = shouldContinue() { return .aborted(reason) }
            guard nowMs() < deadlineMs else { return .unsupported }
            let (node, depth) = queue[idx]
            idx += 1
            visited += 1
            axOps.setMessagingTimeout(node, Self.axMessagingTimeout)
            if let rect = axOps.axFrame(node), rect.width > 0, rect.height > 0,
               axOps.axActionNames(node).contains("AXScrollToVisible")
            {
                elements.append(node)
                rects.append(LiveControlScrollRect(
                    minX: Double(rect.minX),
                    minY: Double(rect.minY),
                    maxX: Double(rect.maxX),
                    maxY: Double(rect.maxY)
                ))
            }
            if depth < 16 {
                for child in axOps.axChildren(node) where queue.count < Self.maxScrollVisitedNodes {
                    queue.append((child, depth + 1))
                }
            }
        }
        if let reason = shouldContinue() { return .aborted(reason) }
        guard nowMs() < deadlineMs else { return .unsupported }
        guard let pick = LiveControlScrollPick.nextOffscreen(viewport: viewport, candidates: rects, direction: direction) else {
            return .unsupported
        }
        if let reason = shouldContinue() { return .aborted(reason) }
        return Self.classifyAXError(axOps.performAction(elements[pick], "AXScrollToVisible" as CFString))
    }

    private static func liveElementAt(point: CGPoint, expectedWindow: LiveControlWindowInfo) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(expectedWindow.pid)
        AXUIElementSetMessagingTimeout(appEl, Self.axMessagingTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &hit) == .success,
              let hit
        else {
            return nil
        }
        AXUIElementSetMessagingTimeout(hit, Self.axMessagingTimeout)
        var hitPID: pid_t = 0
        if AXUIElementGetPid(hit, &hitPID) == .success, hitPID != expectedWindow.pid {
            return nil
        }
        if expectedWindow.windowID != 0 {
            var wid = RemoteWindowInput.windowID(of: hit).map(Int.init)
            if wid == nil, let winEl = liveAXElement(hit, kAXWindowAttribute) {
                AXUIElementSetMessagingTimeout(winEl, Self.axMessagingTimeout)
                wid = RemoteWindowInput.windowID(of: winEl).map(Int.init)
            }
            guard wid == expectedWindow.windowID else {
                return nil
            }
        }
        return hit
    }

    private static func liveAXString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func liveAXNumber(_ element: AXUIElement, _ attribute: String) -> NSNumber? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? NSNumber
    }

    private static func liveAXElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private static func liveAXChildren(_ element: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success,
              let list = ref as? [AXUIElement]
        else {
            return []
        }
        return list
    }

    private static func liveAXActionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let list = names as? [String]
        else {
            return []
        }
        return list
    }

    private static func liveAXFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
            AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
            let posRef, let sizeRef
        else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
