import ApplicationServices
import Foundation

/// Tracks specific `AXMenu` elements opened by this host (via before/after snapshot diffing)
/// so dangling menus can be cancelled via `AXCancel` when a session stops or the user takes over,
/// without touching pre-existing or later user-opened menus even under the same control or PID.
public final class LiveControlMenuGuard: @unchecked Sendable {
    public static let menuBarItemRole = "AXMenuBarItem"
    private static let cleanupQueue = DispatchQueue(label: "com.comma.cua.menuGuardCleanup", qos: .utility)

    private final class UncheckedMenuList: @unchecked Sendable {
        let elements: [AXUIElement]
        init(_ elements: [AXUIElement]) { self.elements = elements }
    }

    private let lock = NSLock()
    private var recordedMenus: [pid_t: [AXUIElement]] = [:]

    /// Test hook replacing live AX menu cancellation for a given `(pid, recordedMenus)`.
    internal var closePIDHandler: (@Sendable (pid_t, [AXUIElement]) -> Int)?
    /// Test hook overriding async dispatch used by `closeAllOpenMenusAsync()`.
    internal var cleanupDispatch: @Sendable (@escaping @Sendable () -> Void) -> Void = { work in
        LiveControlMenuGuard.cleanupQueue.async(execute: work)
    }

    public init() {}

    /// Never trigger `AXPress` on a menu bar item: it starts a blocking menu-tracking loop on
    /// the app's main thread.
    public static func shouldRefuseAXClick(role: String?) -> Bool {
        role == menuBarItemRole
    }

    /// Records a specific `AXMenu` element opened by this host (never a control or `AXApplication` root)
    /// so `stop()` cancels only that menu identity and never closes a later user-opened menu.
    public func recordDirectMenu(_ menu: AXUIElement, pid: pid_t) {
        lock.withLock {
            recordedMenus[pid, default: []].append(menu)
        }
    }

    /// Bounded BFS snapshot of all `AXMenu` nodes reachable within `maxDepth` and `maxVisited`.
    /// Returns `nil` (`.incomplete`) if any node's `role` or `children` lookup fails, if `maxVisited`
    /// is exceeded, or if a non-`AXMenu` node at `maxDepth` still has children.
    internal static func collectMenus<Node>(
        roots: [Node],
        maxDepth: Int = 4,
        maxVisited: Int = 64,
        children: (Node) -> [Node]?,
        role: (Node) -> String?
    ) -> [Node]? {
        var queue: [(Node, Int)] = []
        var idx = 0
        var menus: [Node] = []
        for root in roots {
            guard queue.count < maxVisited else { return nil }
            queue.append((root, 0))
        }
        while idx < queue.count {
            let (node, depth) = queue[idx]
            idx += 1
            guard let nodeRole = role(node) else { return nil }
            if nodeRole == "AXMenu" {
                menus.append(node)
                continue
            }
            guard let kids = children(node) else { return nil }
            if kids.isEmpty { continue }
            guard depth < maxDepth else { return nil }
            for kid in kids {
                guard queue.count < maxVisited else { return nil }
                queue.append((kid, depth + 1))
            }
        }
        return menus
    }

    /// Computes menus present in `after` that were not present in `before`.
    /// Returns `[]` whenever either snapshot is `nil` (incomplete) so ownership is never guessed.
    internal static func newlyOpenedMenus<Node>(
        before: [Node]?,
        after: [Node]?,
        equal: (Node, Node) -> Bool
    ) -> [Node] {
        guard let before, let after else { return [] }
        var added: [Node] = []
        for candidate in after {
            if !before.contains(where: { equal($0, candidate) }),
               !added.contains(where: { equal($0, candidate) })
            {
                added.append(candidate)
            }
        }
        return added
    }

    public static func newlyOpenedMenus(before: [AXUIElement]?, after: [AXUIElement]?) -> [AXUIElement] {
        newlyOpenedMenus(before: before, after: after, equal: { CFEqual($0, $1) })
    }

    public static func captureMenus(pid: pid_t, maxDepth: Int = 4, maxVisited: Int = 64) -> [AXUIElement]? {
        guard AXIsProcessTrusted() else { return nil }
        return captureMenus(roots: [AXUIElementCreateApplication(pid)], maxDepth: maxDepth, maxVisited: maxVisited)
    }

    public static func captureMenus(roots: [AXUIElement], maxDepth: Int = 4, maxVisited: Int = 64) -> [AXUIElement]? {
        guard AXIsProcessTrusted() else { return nil }
        return collectMenus(
            roots: roots,
            maxDepth: maxDepth,
            maxVisited: maxVisited,
            children: liveAXChildrenChecked(of:),
            role: liveAXRole(of:)
        )
    }

    public func trackedPIDs() -> Set<pid_t> {
        lock.withLock {
            Set(recordedMenus.keys)
        }
    }

    @discardableResult
    public func closeOpenMenus(pid: pid_t) -> Int {
        let recorded = lock.withLock {
            recordedMenus.removeValue(forKey: pid) ?? []
        }
        guard !recorded.isEmpty else { return 0 }
        if let closePIDHandler {
            return closePIDHandler(pid, recorded)
        }
        return Self.liveCloseOpenMenus(menus: recorded)
    }

    @discardableResult
    public func closeAllOpenMenus() -> Int {
        let snapshot = snapshotAndClearMenus()
        guard !snapshot.isEmpty else { return 0 }
        var total = 0
        for (pid, boxed) in snapshot {
            if let closePIDHandler {
                total += closePIDHandler(pid, boxed.elements)
            } else {
                total += Self.liveCloseOpenMenus(menus: boxed.elements)
            }
        }
        return total
    }

    /// Synchronously snapshots and clears recorded menu elements, then runs AX cancellation
    /// asynchronously so `stop()` / `triggerUserTakeover()` never blocks the caller or stop drain.
    public func closeAllOpenMenusAsync() {
        let snapshot = snapshotAndClearMenus()
        guard !snapshot.isEmpty else { return }
        let handler = closePIDHandler
        cleanupDispatch {
            for (pid, boxed) in snapshot {
                if let handler {
                    _ = handler(pid, boxed.elements)
                } else {
                    _ = Self.liveCloseOpenMenus(menus: boxed.elements)
                }
            }
        }
    }

    private func snapshotAndClearMenus() -> [(pid_t, UncheckedMenuList)] {
        lock.withLock {
            let pairs = recordedMenus.keys.sorted().compactMap { pid -> (pid_t, UncheckedMenuList)? in
                guard let list = recordedMenus[pid], !list.isEmpty else { return nil }
                return (pid, UncheckedMenuList(list))
            }
            recordedMenus.removeAll()
            return pairs
        }
    }

    /// Cancels only recorded `AXMenu` element identities whose current role is still `"AXMenu"`.
    /// Never re-reads children of a parent control or `AXApplication`.
    internal static func cancelOpenMenus<Node>(
        menus: [Node],
        role: (Node) -> String?,
        cancel: (Node) -> Bool
    ) -> Int {
        var closed = 0
        for menu in menus where role(menu) == "AXMenu" {
            if cancel(menu) {
                closed += 1
            }
        }
        return closed
    }

    private static func liveCloseOpenMenus(menus: [AXUIElement]) -> Int {
        guard !menus.isEmpty, AXIsProcessTrusted() else { return 0 }
        for menu in menus {
            AXUIElementSetMessagingTimeout(menu, 0.15)
        }
        return cancelOpenMenus(
            menus: menus,
            role: { axString($0, kAXRoleAttribute) },
            cancel: { AXUIElementPerformAction($0, kAXCancelAction as CFString) == .success }
        )
    }

    private static func liveAXChildrenChecked(of element: AXUIElement) -> [AXUIElement]? {
        AXUIElementSetMessagingTimeout(element, 0.05)
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref)
        switch err {
        case .success:
            return (ref as? [AXUIElement]) ?? []
        case .noValue, .attributeUnsupported:
            return []
        default:
            return nil
        }
    }

    private static func liveAXRole(of element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.05)
        return axString(element, kAXRoleAttribute)
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }
}
