import ApplicationServices
import Foundation

private let chromiumAXObserverNoopCallback: AXObserverCallbackWithInfo = { _, _, _, _, _ in }

final class ChromiumAccessibilityActivation: @unchecked Sendable {
    static let shared = ChromiumAccessibilityActivation()

    private typealias AddNotificationAndCheckRemoteFn = @convention(c) (
        AXObserver,
        AXUIElement,
        CFString,
        UnsafeMutableRawPointer?
    ) -> AXError

    private static let addNotificationAndCheckRemote: AddNotificationAndCheckRemoteFn? = {
        _ = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
            RTLD_LAZY
        )

        for name in [
            "_AXObserverAddNotificationAndCheckRemote",
            "AXObserverAddNotificationAndCheckRemote",
        ] {
            if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) {
                return unsafeBitCast(symbol, to: AddNotificationAndCheckRemoteFn.self)
            }
        }
        return nil
    }()

    private let lock = NSLock()
    private var activatedPIDs = Set<pid_t>()
    private var observers: [pid_t: AXObserver] = [:]

    static let maxActivationWait: CFTimeInterval = 0.5
    static let activationPollSlice: CFTimeInterval = 0.025

    @discardableResult
    func activateIfNeeded<Window>(
        pid: pid_t, root: AXUIElement, resolveWindow: () -> Window?, axElement: (Window) -> AXUIElement
    ) -> Window? {
        lock.lock()
        if activatedPIDs.contains(pid) { lock.unlock(); return nil }
        lock.unlock()
        guard assertChromiumAccessibility(root: root) else { return nil }
        lock.lock()
        let inserted = activatedPIDs.insert(pid).inserted
        lock.unlock()
        guard inserted else { return nil }
        registerObserver(pid: pid, root: root)
        return Self.waitForResolvedWebTreeReady(
            resolveWindow: resolveWindow, rootNode: axElement,
            role: { Self.copyAXAttr($0, kAXRoleAttribute) ?? "" },
            children: { Self.copyAXAttr($0, kAXChildrenAttribute) ?? [] }
        )
    }

    @discardableResult
    static func waitForResolvedWebTreeReady<Window, Node>(
        maxDuration: CFTimeInterval = maxActivationWait, sliceDuration: CFTimeInterval = activationPollSlice,
        resolveWindow: () -> Window?, rootNode: (Window) -> Node,
        role: (Node) -> String, children: (Node) -> [Node],
        pumpSlice: (CFTimeInterval) -> Void = { _ = CFRunLoopRunInMode(CFRunLoopMode.defaultMode, $0, false) },
        now: () -> CFTimeInterval = { CFAbsoluteTimeGetCurrent() }
    ) -> Window? {
        var matched: Window?
        _ = waitForActivationReady(
            maxDuration: maxDuration, sliceDuration: sliceDuration,
            isReady: {
                guard let w = resolveWindow(), isWebTreeReady(root: rootNode(w), role: role, children: children) else { return false }
                matched = w; return true
            },
            pumpSlice: pumpSlice, now: now
        )
        return matched
    }

    @discardableResult
    static func waitForActivationReady(
        maxDuration: CFTimeInterval = maxActivationWait, sliceDuration: CFTimeInterval = activationPollSlice,
        isReady: () -> Bool,
        pumpSlice: (CFTimeInterval) -> Void = { _ = CFRunLoopRunInMode(CFRunLoopMode.defaultMode, $0, false) },
        now: () -> CFTimeInterval = { CFAbsoluteTimeGetCurrent() }
    ) -> Bool {
        if isReady() { return true }
        let deadline = now() + max(0, maxDuration)
        while now() < deadline {
            let remaining = deadline - now()
            guard remaining > 0 else { break }
            pumpSlice(min(max(sliceDuration, 0.001), remaining))
            if isReady() { return true }
        }
        return isReady()
    }

    static func isWebTreeReady<Node>(
        root: Node, maxDepth: Int = 6, maxVisited: Int = 64,
        role: (Node) -> String, children: (Node) -> [Node]
    ) -> Bool {
        var queue: [(Node, Int)] = [(root, 0)], idx = 0
        while idx < queue.count, idx < maxVisited {
            let (node, depth) = queue[idx]; idx += 1
            let kids = children(node)
            if role(node) == "AXWebArea" { if !kids.isEmpty { return true }; continue }
            if depth < maxDepth { for kid in kids where queue.count < maxVisited { queue.append((kid, depth + 1)) } }
        }
        return false
    }

    private static func copyAXAttr<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private func assertChromiumAccessibility(root: AXUIElement) -> Bool {
        let attributes = [
            "AXManualAccessibility",
            "AXEnhancedUserInterface",
        ]

        var accepted = false
        for attribute in attributes {
            let result = AXUIElementSetAttributeValue(
                root,
                attribute as CFString,
                kCFBooleanTrue
            )
            accepted = accepted || result == .success
        }
        return accepted
    }

    private func registerObserver(pid: pid_t, root: AXUIElement) {
        var observer: AXObserver?
        guard AXObserverCreateWithInfoCallback(
            pid,
            chromiumAXObserverNoopCallback,
            &observer
        ) == .success, let observer else {
            return
        }

        if let source = AXObserverGetRunLoopSource(observer) as CFRunLoopSource? {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, CFRunLoopMode.defaultMode)
        }

        for notification in notifications {
            _ = addNotification(observer: observer, element: root, notification: notification)
        }

        lock.lock()
        observers[pid] = observer
        lock.unlock()
    }

    private func addNotification(
        observer: AXObserver,
        element: AXUIElement,
        notification: CFString
    ) -> AXError {
        if let fn = Self.addNotificationAndCheckRemote {
            return fn(observer, element, notification, nil)
        }
        return AXObserverAddNotification(observer, element, notification, nil)
    }

    private let notifications: [CFString] = [
        kAXFocusedUIElementChangedNotification as CFString,
        kAXFocusedWindowChangedNotification as CFString,
        kAXApplicationActivatedNotification as CFString,
        kAXApplicationDeactivatedNotification as CFString,
        kAXApplicationHiddenNotification as CFString,
        kAXApplicationShownNotification as CFString,
        kAXWindowCreatedNotification as CFString,
        kAXWindowMovedNotification as CFString,
        kAXWindowResizedNotification as CFString,
        kAXValueChangedNotification as CFString,
        kAXTitleChangedNotification as CFString,
        kAXSelectedChildrenChangedNotification as CFString,
        kAXLayoutChangedNotification as CFString,
    ]
}
