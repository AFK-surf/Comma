import AppKit
import ApplicationServices
import Foundation

/// Persisted record of a window moved onto the agent's virtual desktop so
/// `deactivate()` (and crash recovery) can place it back on the user's display.
public struct MigratedWindowRecord: Codable, Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    public var appName: String
    public var windowID: UInt32
    public var windowTitle: String?
    public var originX: Double
    public var originY: Double
    public var width: Double
    public var height: Double

    public init(
        pid: Int32,
        bundleID: String?,
        appName: String,
        windowID: UInt32,
        windowTitle: String?,
        originX: Double,
        originY: Double,
        width: Double,
        height: Double
    ) {
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.originX = originX
        self.originY = originY
        self.width = width
        self.height = height
    }

    public var originalFrame: CGRect {
        CGRect(x: originX, y: originY, width: width, height: height)
    }
}

/// On-disk snapshot of windows moved onto the virtual desktop during an active
/// session. Lives in `DaemonPaths.runtimeDirectory/virtual-desktop-snapshot.json`.
public struct VirtualDesktopSnapshot: Codable, Sendable, Equatable {
    public var virtualDisplayID: UInt32
    public var windows: [MigratedWindowRecord]
    public var savedAt: Date

    public init(
        virtualDisplayID: UInt32,
        windows: [MigratedWindowRecord],
        savedAt: Date = Date()
    ) {
        self.virtualDisplayID = virtualDisplayID
        self.windows = windows
        self.savedAt = savedAt
    }
}

/// Crash-safe persistence & recovery for windows relocated to the virtual
/// desktop. If the daemon is `kill -9`'d mid-session, any subsequent startup
/// or `recover` call restores those windows back to their original frames.
public enum VirtualDesktopRecovery {
    public static var snapshotURL: URL {
        DaemonPaths.runtimeDirectory.appendingPathComponent("virtual-desktop-snapshot.json")
    }

    public static func hasSnapshot(at url: URL = snapshotURL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public static func loadSnapshot(from url: URL = snapshotURL) throws -> VirtualDesktopSnapshot {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(VirtualDesktopSnapshot.self, from: data)
    }

    public static func writeSnapshot(_ snapshot: VirtualDesktopSnapshot, to url: URL = snapshotURL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: url, options: .atomic)
    }

    public static func discardSnapshot(at url: URL = snapshotURL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Restore any windows saved in an orphan snapshot back to their recorded
    /// Quartz screen positions and discard the snapshot file.
    @MainActor
    @discardableResult
    public static func applyRecovery(from url: URL = snapshotURL) -> String {
        guard hasSnapshot(at: url) else {
            return "no virtual desktop snapshot present"
        }
        let snapshot: VirtualDesktopSnapshot
        do {
            snapshot = try loadSnapshot(from: url)
        } catch {
            discardSnapshot(at: url)
            return "discarded unreadable virtual desktop snapshot: \(error)"
        }

        let restoredCount = restoreWindows(snapshot.windows)
        discardSnapshot(at: url)
        return "restored \(restoredCount) window(s) from virtual desktop"
    }

    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let axGetWindow: AXUIElementGetWindowFn? = {
        _ = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
            RTLD_LAZY
        )
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    private static func cgWindowID(of element: AXUIElement) -> CGWindowID? {
        guard let axGetWindow else { return nil }
        var windowID: CGWindowID = 0
        guard axGetWindow(element, &windowID) == .success, windowID != 0 else { return nil }
        return windowID
    }

    @MainActor
    @discardableResult
    public static func restoreWindows(_ records: [MigratedWindowRecord]) -> Int {
        guard !records.isEmpty else { return 0 }
        var restored = 0
        var matchedIndicesByPID: [Int32: Set<Int>] = [:]
        for record in records {
            guard let app = NSRunningApplication(processIdentifier: record.pid) else { continue }
            if let expectedBundle = record.bundleID, !expectedBundle.isEmpty,
               app.bundleIdentifier != expectedBundle
            {
                continue
            }
            let appElement = AXUIElementCreateApplication(record.pid)
            var windowsValue: CFTypeRef?
            guard
                AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue) == .success,
                let axWindows = windowsValue as? [AXUIElement],
                !axWindows.isEmpty
            else { continue }

            let used = matchedIndicesByPID[record.pid, default: []]
            let candidates = axWindows.enumerated().filter { !used.contains($0.offset) }

            let matchedPair: (offset: Int, element: AXUIElement)?
            if record.windowID != 0, axGetWindow != nil {
                // If we have an exact windowID and the original window is gone (closed),
                // skip rather than relocating a different window of the same app.
                matchedPair = candidates.first { cgWindowID(of: $0.element) == record.windowID }
            } else {
                matchedPair = candidates.first { _, win in
                    guard let expectedTitle = record.windowTitle, !expectedTitle.isEmpty else { return false }
                    var titleRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                       let title = titleRef as? String
                    {
                        return title == expectedTitle
                    }
                    return false
                } ?? candidates.first
            }

            guard let matchedPair else { continue }
            matchedIndicesByPID[record.pid, default: []].insert(matchedPair.offset)
            let targetWindow = matchedPair.element

            let backend = LiveAXWindowFrameBackend(appElement: appElement, windowElement: targetWindow)
            _ = AXWindowFrameApplier.apply(
                target: record.originalFrame,
                to: backend
            )
            restored += 1
        }
        return restored
    }
}

/// Narrow, testable Accessibility window-frame mutation surface shared by
/// `VirtualDesktopManager` (cross-display migration) and `VirtualDesktopRecovery`
/// (restoration).
@MainActor
public protocol AXWindowFrameBackend: AnyObject {
    func readFrame() -> CGRect?
    func setPosition(_ origin: CGPoint)
    func setSize(_ size: CGSize)
    func isEnhancedUserInterfaceEnabled() -> Bool
    func setEnhancedUserInterfaceEnabled(_ enabled: Bool)
}

@MainActor
public final class LiveAXWindowFrameBackend: AXWindowFrameBackend {
    private let appElement: AXUIElement
    private let windowElement: AXUIElement
    private static let enhancedUserInterfaceAttribute = "AXEnhancedUserInterface" as CFString

    public init(appElement: AXUIElement, windowElement: AXUIElement) {
        self.appElement = appElement
        self.windowElement = windowElement
    }

    public func readFrame() -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(windowElement, kAXPositionAttribute as CFString, &posRef) == .success,
            AXUIElementCopyAttributeValue(windowElement, kAXSizeAttribute as CFString, &sizeRef) == .success,
            let posVal = posRef,
            let sizeVal = sizeRef,
            CFGetTypeID(posVal) == AXValueGetTypeID(),
            CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    public func setPosition(_ origin: CGPoint) {
        var point = origin
        if let posVal = AXValueCreate(.cgPoint, &point) {
            _ = AXUIElementSetAttributeValue(windowElement, kAXPositionAttribute as CFString, posVal)
        }
    }

    public func setSize(_ size: CGSize) {
        guard size.width > 50, size.height > 50 else { return }
        var mutableSize = size
        if let sizeVal = AXValueCreate(.cgSize, &mutableSize) {
            _ = AXUIElementSetAttributeValue(windowElement, kAXSizeAttribute as CFString, sizeVal)
        }
    }

    public func isEnhancedUserInterfaceEnabled() -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, Self.enhancedUserInterfaceAttribute, &value) == .success else {
            return false
        }
        return (value as? Bool) == true
    }

    public func setEnhancedUserInterfaceEnabled(_ enabled: Bool) {
        _ = AXUIElementSetAttributeValue(
            appElement,
            Self.enhancedUserInterfaceAttribute,
            enabled ? kCFBooleanTrue : kCFBooleanFalse
        )
    }
}

/// Separates two distinct outcomes of an AX frame relocation attempt:
/// - `observedFrame`: the last frame actually read back from `backend.readFrame()`
///   (never fabricated from `target`, so `nil` never masquerades as confirmed isolation).
/// - `didIssueWrite`: whether at least one `setSize`/`setPosition` write was sent
///   to `backend` (so callers conservatively record recovery and invalidate snapshots
///   even if post-write readback failed).
public struct AXWindowFrameApplyResult: Equatable, Sendable {
    public let observedFrame: CGRect?
    public let didIssueWrite: Bool

    public init(observedFrame: CGRect?, didIssueWrite: Bool) {
        self.observedFrame = observedFrame
        self.didIssueWrite = didIssueWrite
    }
}

/// Applies cross-display AX window frames without letting macOS WindowServer
/// clamp oversized windows back onto the primary display or letting Chromium's
/// `AXEnhancedUserInterface` animate/drop the relocation.
@MainActor
public enum AXWindowFrameApplier {
    @discardableResult
    public static func apply(
        target: CGRect,
        to backend: AXWindowFrameBackend,
        fallbackDisplayBounds: CGRect? = nil,
        verifyInside: ((CGRect) -> Bool)? = nil,
        maxRetries: Int = 2,
        deadline: TimeInterval? = nil,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> CGRect {
        let result = applyWithResult(
            target: target,
            to: backend,
            fallbackDisplayBounds: fallbackDisplayBounds,
            verifyInside: verifyInside,
            maxRetries: maxRetries,
            deadline: deadline,
            now: now
        )
        return result.observedFrame ?? target
    }

    @discardableResult
    public static func applyWithResult(
        target: CGRect,
        to backend: AXWindowFrameBackend,
        fallbackDisplayBounds: CGRect? = nil,
        verifyInside: ((CGRect) -> Bool)? = nil,
        maxRetries: Int = 2,
        deadline: TimeInterval? = nil,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> AXWindowFrameApplyResult {
        func isExpired() -> Bool {
            guard let deadline else { return false }
            return now() >= deadline
        }

        if isExpired() {
            return AXWindowFrameApplyResult(observedFrame: backend.readFrame(), didIssueWrite: false)
        }

        let hadEnhancedUI = backend.isEnhancedUserInterfaceEnabled()
        if hadEnhancedUI {
            backend.setEnhancedUserInterfaceEnabled(false)
        }
        defer {
            if hadEnhancedUI {
                backend.setEnhancedUserInterfaceEnabled(true)
            }
        }

        let current = backend.readFrame()
        if isExpired() {
            return AXWindowFrameApplyResult(observedFrame: current, didIssueWrite: false)
        }
        var didIssueWrite = false
        let needsPreShrink = current.map {
            $0.width > target.width + 1 || $0.height > target.height + 1
        } ?? true

        if needsPreShrink, target.width > 50, target.height > 50 {
            backend.setSize(target.size)
            didIssueWrite = true
        }
        if isExpired() {
            return AXWindowFrameApplyResult(
                observedFrame: didIssueWrite ? backend.readFrame() : current,
                didIssueWrite: didIssueWrite
            )
        }
        backend.setPosition(target.origin)
        didIssueWrite = true
        if target.width > 50, target.height > 50, !isExpired() {
            backend.setSize(target.size)
        }

        guard let verifyInside else {
            return AXWindowFrameApplyResult(observedFrame: backend.readFrame(), didIssueWrite: didIssueWrite)
        }

        var actual = backend.readFrame()
        if let frame = actual, verifyInside(frame) {
            return AXWindowFrameApplyResult(observedFrame: frame, didIssueWrite: didIssueWrite)
        }

        for _ in 0 ..< max(0, maxRetries) {
            if isExpired() {
                break
            }
            if target.width > 50, target.height > 50 {
                backend.setSize(target.size)
                didIssueWrite = true
            }
            if isExpired() {
                actual = backend.readFrame()
                break
            }
            var retryOrigin = target.origin
            if let bounds = fallbackDisplayBounds, let frame = actual {
                let minY = bounds.minY + 28
                let maxX = max(bounds.minX, bounds.maxX - frame.width)
                let maxY = max(minY, bounds.maxY - frame.height)
                retryOrigin = CGPoint(
                    x: round(min(max(bounds.minX, target.origin.x), maxX)),
                    y: round(min(max(minY, target.origin.y), maxY))
                )
            }
            backend.setPosition(retryOrigin)
            didIssueWrite = true
            if target.width > 50, target.height > 50, !isExpired() {
                backend.setSize(target.size)
            }
            // Read back the REAL frame after every write. If readback returns nil,
            // do NOT fabricate `target` or short-circuit `verifyInside` — continue
            // retrying while budget/retries remain, and let `didIssueWrite` separately
            // tell callers to conservatively record recovery and invalidate snapshots.
            actual = backend.readFrame()
            if let frame = actual, verifyInside(frame) {
                return AXWindowFrameApplyResult(observedFrame: frame, didIssueWrite: didIssueWrite)
            }
        }

        return AXWindowFrameApplyResult(observedFrame: actual, didIssueWrite: didIssueWrite)
    }
}
