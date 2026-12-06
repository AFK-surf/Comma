import AppKit
import ApplicationServices
import CoreGraphics
import CUShared
import Foundation
import ObjectiveC
import OSLog

private let virtualDesktopLogger = Logger(
    subsystem: "surf.comma.CommaComputerUse",
    category: "VirtualDesktop"
)

/// Pure frame placement math for migrating an app window onto the virtual desktop.
public enum VirtualDesktopLayout {
    public static let menuBarReserve: CGFloat = 28
    public static let outerMargin: CGFloat = 20

    public static func targetFrame(
        for originalSize: CGSize,
        in displayBounds: CGRect,
        windowIndex: Int = 0
    ) -> CGRect {
        let usable = CGRect(
            x: displayBounds.minX + outerMargin,
            y: displayBounds.minY + menuBarReserve + outerMargin,
            width: max(320, displayBounds.width - outerMargin * 2),
            height: max(240, displayBounds.height - menuBarReserve - outerMargin * 2)
        )
        let targetW = min(max(originalSize.width, 480), usable.width)
        let targetH = min(max(originalSize.height, 360), usable.height)
        let cascadeOffset = CGFloat(windowIndex % 4) * 28
        let rawX = usable.minX + (usable.width - targetW) * 0.5 + cascadeOffset
        let rawY = usable.minY + (usable.height - targetH) * 0.5 + cascadeOffset
        let clampedX = min(max(usable.minX, rawX), usable.maxX - targetW)
        let clampedY = min(max(usable.minY, rawY), usable.maxY - targetH)
        return CGRect(
            x: round(clampedX),
            y: round(clampedY),
            width: round(targetW),
            height: round(targetH)
        )
    }

    public static func isFrame(_ frame: CGRect, inside displayBounds: CGRect) -> Bool {
        guard !frame.isEmpty, !displayBounds.isEmpty else { return false }
        let expanded = displayBounds.insetBy(dx: -2, dy: -2)
        if expanded.contains(frame) {
            return true
        }
        let intersection = frame.intersection(displayBounds)
        guard !intersection.isNull else { return false }
        let frameArea = frame.width * frame.height
        let overlapArea = intersection.width * intersection.height
        return frameArea > 0
            && displayBounds.contains(CGPoint(x: frame.midX, y: frame.midY))
            && (overlapArea / frameArea) >= 0.85
    }

    public static func didFrameChange(
        from original: CGRect,
        to updated: CGRect,
        tolerance: CGFloat = 2
    ) -> Bool {
        abs(original.origin.x - updated.origin.x) >= tolerance
            || abs(original.origin.y - updated.origin.y) >= tolerance
            || abs(original.size.width - updated.size.width) >= tolerance
            || abs(original.size.height - updated.size.height) >= tolerance
    }
}

/// Identifies a running or installed macOS application across localized names,
/// English `.app` bundle stems, and bundle identifiers.
public struct AppIdentity: Sendable, Equatable {
    public let bundleIdentifier: String?
    public let localizedName: String?
    public let bundleName: String?
    public let displayName: String?

    public init(
        bundleIdentifier: String? = nil,
        localizedName: String? = nil,
        bundleName: String? = nil,
        displayName: String? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.bundleName = bundleName
        self.displayName = displayName
    }

    public init(runningApp: NSRunningApplication) {
        self.bundleIdentifier = runningApp.bundleIdentifier
        self.localizedName = runningApp.localizedName
        self.bundleName = runningApp.bundleURL?.deletingPathExtension().lastPathComponent
        self.displayName = nil
    }
}

public enum AppIdentifierMatcher {
    public static func bestMatchIndex(for query: String, in candidates: [AppIdentity]) -> Int? {
        let normalized = normalize(query)
        guard !normalized.isEmpty else { return nil }
        let stripped = stripAppSuffix(normalized)
        guard !stripped.isEmpty else { return nil }

        if let idx = candidates.firstIndex(where: { normalize($0.bundleIdentifier) == normalized }) {
            return idx
        }
        if let idx = candidates.firstIndex(where: { stripAppSuffix(normalize($0.localizedName)) == stripped }) {
            return idx
        }
        if let idx = candidates.firstIndex(where: {
            stripAppSuffix(normalize($0.bundleName)) == stripped
                || stripAppSuffix(normalize($0.displayName)) == stripped
        }) {
            return idx
        }
        if let idx = bestSubstringMatchIndex(
            needle: stripped,
            in: candidates,
            extract: { [stripAppSuffix(normalize($0.localizedName))] }
        ) {
            return idx
        }
        if let idx = bestSubstringMatchIndex(
            needle: stripped,
            in: candidates,
            extract: { [stripAppSuffix(normalize($0.bundleName)), stripAppSuffix(normalize($0.displayName))] }
        ) {
            return idx
        }
        return nil
    }

    private static func bestSubstringMatchIndex(
        needle: String,
        in candidates: [AppIdentity],
        extract: (AppIdentity) -> [String]
    ) -> Int? {
        var best: (index: Int, length: Int, text: String)?
        for (index, candidate) in candidates.enumerated() {
            let matching = extract(candidate).filter { !$0.isEmpty && $0.contains(needle) }
            guard let shortest = matching.min(by: {
                if $0.count != $1.count { return $0.count < $1.count }
                return $0 < $1
            }) else {
                continue
            }
            if let current = best {
                if shortest.count < current.length
                    || (shortest.count == current.length && shortest < current.text)
                {
                    best = (index, shortest.count, shortest)
                }
            } else {
                best = (index, shortest.count, shortest)
            }
        }
        return best?.index
    }

    private static func normalize(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private static func stripAppSuffix(_ value: String) -> String {
        if value.hasSuffix(".app") {
            return String(value.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }
}

/// Snapshot of AX window properties used to select an app's primary window for
/// virtual-desktop migration.
public struct VirtualDesktopWindowCandidate: Sendable, Equatable {
    public let title: String
    public let subrole: String
    public let isMain: Bool
    public let isFocused: Bool
    public let isMinimized: Bool
    public let isFullScreen: Bool
    public let frame: CGRect?

    public init(
        title: String,
        subrole: String = "",
        isMain: Bool = false,
        isFocused: Bool = false,
        isMinimized: Bool = false,
        isFullScreen: Bool = false,
        frame: CGRect? = nil
    ) {
        self.title = title
        self.subrole = subrole
        self.isMain = isMain
        self.isFocused = isFocused
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
        self.frame = frame
    }
}

public enum VirtualDesktopWindowSelector {
    public static func selectIndex(
        from candidates: [VirtualDesktopWindowCandidate],
        preferredTitle: String? = nil
    ) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let indexed = Array(candidates.enumerated())

        let usable = indexed.filter { _, c in
            guard !c.isMinimized, !c.isFullScreen else { return false }
            guard let frame = c.frame else { return true }
            return frame.width >= 50 && frame.height >= 50
        }
        let nonMinimized = indexed.filter { !$0.element.isMinimized && !$0.element.isFullScreen }
        let pool = !usable.isEmpty ? usable : (!nonMinimized.isEmpty ? nonMinimized : indexed)

        if let wanted = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !wanted.isEmpty
        {
            if let exact = pool.first(where: { $0.element.title.lowercased() == wanted }) {
                return exact.offset
            }
            if let partial = pool.first(where: { $0.element.title.lowercased().contains(wanted) }) {
                return partial.offset
            }
        }

        if let main = pool.first(where: { $0.element.isMain }) {
            return main.offset
        }
        if let focused = pool.first(where: { $0.element.isFocused }) {
            return focused.offset
        }

        let standard = pool.filter { $0.element.subrole == (kAXStandardWindowSubrole as String) }
        if let largestStandard = largestByArea(in: standard) {
            return largestStandard.offset
        }
        if let largest = largestByArea(in: pool) {
            return largest.offset
        }
        return pool.first?.offset
    }

    private static func largestByArea(
        in candidates: [(offset: Int, element: VirtualDesktopWindowCandidate)]
    ) -> (offset: Int, element: VirtualDesktopWindowCandidate)? {
        candidates
            .compactMap { entry -> ((offset: Int, element: VirtualDesktopWindowCandidate), CGFloat)? in
                guard let frame = entry.element.frame, !frame.isEmpty else { return nil }
                return (entry, frame.width * frame.height)
            }
            .max(by: { $0.1 < $1.1 })?
            .0
    }
}

/// Pure decision policy for whether Computer Use should launch or reopen an app
/// via `NSWorkspace.openApplication`.
public enum VirtualDesktopAppLaunchPolicy {
    /// Returns `true` only when launching/reopening is allowed and will not
    /// disturb an already-running app whose windows live on another Mission
    /// Control Space or Full-Screen Space (which AX omits from the current Space).
    public static func shouldLaunchOrReopen(
        isRunning: Bool,
        hasVisibleAXWindow: Bool,
        hasAnyLayerZeroCGWindow: Bool,
        allowLaunch: Bool
    ) -> Bool {
        guard allowLaunch else { return false }
        if hasVisibleAXWindow {
            return false
        }
        if isRunning && hasAnyLayerZeroCGWindow {
            return false
        }
        return true
    }
}

/// Tracks the live user-selected foreground PID across an explicit
/// `VirtualDesktopManager` lifecycle operation (launch, unhide, unminimize,
/// or synchronous migration) via `NSWorkspace.didActivateApplicationNotification`.
///
/// Using an ordered activation history rather than a static start-of-operation PID:
/// - `A -> B` (target self-activates, even before `openApplication` completes) restores `A`.
/// - `A -> C` (user switches to `C`) preserves `C`.
/// - `A -> C -> B` (user switches to `C`, then target self-activates) restores `C` (never stale `A`).
/// - `B -> B` (user was already working in target `B`) never suppresses `B` and never restores.
public struct VirtualDesktopFocusTracker: Equatable, Sendable {
    public let initialFrontmostPID: pid_t?
    public let selfPID: pid_t
    public private(set) var suppressedTargetPIDs: Set<pid_t>
    private var activationHistory: [pid_t]

    public init(
        initialFrontmostPID: pid_t?,
        suppressedTargetPIDs: Set<pid_t> = [],
        selfPID: pid_t
    ) {
        self.selfPID = selfPID
        let resolvedInitial: pid_t? = if let initialFrontmostPID, initialFrontmostPID != selfPID {
            initialFrontmostPID
        } else {
            nil
        }
        self.initialFrontmostPID = resolvedInitial
        self.activationHistory = resolvedInitial.map { [$0] } ?? []
        // Never suppress the app the user was ALREADY working in before this operation started.
        self.suppressedTargetPIDs = suppressedTargetPIDs.filter { $0 != resolvedInitial }
    }

    public mutating func addSuppressedTarget(_ pid: pid_t) {
        guard pid != initialFrontmostPID else { return }
        suppressedTargetPIDs.insert(pid)
    }

    public mutating func recordActivation(_ pid: pid_t) {
        guard pid != selfPID else { return }
        if activationHistory.last != pid {
            activationHistory.append(pid)
            if activationHistory.count > 32 {
                activationHistory.removeFirst(activationHistory.count - 32)
            }
        }
    }

    public var restoreTargetPID: pid_t? {
        activationHistory.last { !suppressedTargetPIDs.contains($0) }
    }

    /// `true` once any external app OTHER than `initialFrontmostPID` and
    /// `suppressedTargetPIDs` has activated since tracking began (used by the
    /// post-launch watch to permanently relinquish focus restoration once the
    /// user manually switches to another app).
    public var userSwitchedAwayFromInitial: Bool {
        activationHistory.contains { pid in
            pid != initialFrontmostPID && !suppressedTargetPIDs.contains(pid)
        }
    }

    public func restorePIDIfStolen(
        by targetPID: pid_t,
        currentFrontmostPID: pid_t?
    ) -> pid_t? {
        // If the user was already working in `targetPID` at operation start, we
        // never claim focus ownership over `targetPID` (fail-open on both B -> B
        // and B -> C -> B, since switching back to B is indistinguishable from steal).
        guard initialFrontmostPID != targetPID else { return nil }
        guard let candidate = restoreTargetPID,
              VirtualDesktopFocusGuard.shouldRestoreFrontmost(
                  previousPID: candidate,
                  targetPID: targetPID,
                  currentFrontmostPID: currentFrontmostPID
              )
        else {
            return nil
        }
        return candidate
    }
}

/// Guards the user's active application focus during background app launches
/// and window migrations.
public enum VirtualDesktopFocusGuard {
    /// Restores `previousPID` ONLY when the launched/migrated target app stole
    /// frontmost activation away from a different app. Never overrides focus if
    /// the user was already in `targetPID` or intentionally switched to a third
    /// application.
    public static func shouldRestoreFrontmost(
        previousPID: pid_t?,
        targetPID: pid_t,
        currentFrontmostPID: pid_t?
    ) -> Bool {
        guard let previousPID, let currentFrontmostPID else { return false }
        guard previousPID != targetPID else { return false }
        return currentFrontmostPID == targetPID
    }
}

/// Per-tick decision for the asynchronous post-launch watch task.
public struct VirtualDesktopPostLaunchWatchAction: Equatable, Sendable {
    public let shouldIsolateWindows: Bool
    public let shouldKeepGuardingFocus: Bool
    public let shouldAttemptFocusRestore: Bool
    public let shouldContinueWatch: Bool
}

/// Pure policy decoupling post-launch window isolation from focus restoration.
public enum VirtualDesktopPostLaunchWatchPolicy {
    /// Evaluates one post-launch watch tick:
    /// - If the user switches to a third non-managed app, focus restoration stops
    ///   (`shouldKeepGuardingFocus == false`) so we never yank them back, while
    ///   virtual-desktop window isolation continues for late-spawning windows.
    /// - Another session-managed app self-activating during multi-app launch is
    ///   ignored as a user switch.
    public static func step(
        isolateToVirtualDesktop: Bool,
        guardingFocus: Bool,
        remainingRestoreAttempts: Int,
        previousPID: pid_t?,
        launchedPID: pid_t,
        currentFrontmostPID: pid_t?,
        managedPIDs: Set<pid_t>,
        userTookOverFocus: Bool = false
    ) -> VirtualDesktopPostLaunchWatchAction {
        var keepGuarding = guardingFocus && !userTookOverFocus && remainingRestoreAttempts > 0
        if keepGuarding,
           let previousPID,
           let frontPID = currentFrontmostPID,
           frontPID != previousPID,
           frontPID != launchedPID,
           !managedPIDs.contains(frontPID)
        {
            keepGuarding = false
        }
        let shouldRestore = keepGuarding && VirtualDesktopFocusGuard.shouldRestoreFrontmost(
            previousPID: previousPID,
            targetPID: launchedPID,
            currentFrontmostPID: currentFrontmostPID
        )
        let shouldContinue = isolateToVirtualDesktop || keepGuarding
        return VirtualDesktopPostLaunchWatchAction(
            shouldIsolateWindows: isolateToVirtualDesktop,
            shouldKeepGuardingFocus: keepGuarding,
            shouldAttemptFocusRestore: shouldRestore,
            shouldContinueWatch: shouldContinue
        )
    }
}

/// Resolves installed macOS `.app` bundles from standard application folders
/// and LaunchServices without launching subprocesses.
public enum VirtualDesktopAppResolver {
    public static func defaultSearchDirectories() -> [URL] {
        var dirs: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
        ]
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        dirs.append(userApps)
        return dirs
    }

    @MainActor
    public static func resolveAppBundleURL(
        matching query: String,
        searchDirectories: [URL]? = nil,
        selfBundleID: String? = Bundle.main.bundleIdentifier,
        allowLaunchServicesLookup: Bool = true
    ) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if allowLaunchServicesLookup,
           let direct = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)
        {
            if let selfBundleID, !selfBundleID.isEmpty,
               readBundleInfo(at: direct).bundleIdentifier == selfBundleID
            {
                return nil
            }
            return direct
        }

        let directories = searchDirectories ?? defaultSearchDirectories()
        let fm = FileManager.default
        var candidates: [(url: URL, identity: AppIdentity)] = []

        for dir in directories {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            let sortedItems = items.sorted { lhs, rhs in
                let lName = lhs.lastPathComponent.lowercased()
                let rName = rhs.lastPathComponent.lowercased()
                if lName != rName { return lName < rName }
                return lhs.lastPathComponent < rhs.lastPathComponent
            }

            for url in sortedItems where url.pathExtension.lowercased() == "app" {
                let info = readBundleInfo(at: url)
                if let selfBundleID, !selfBundleID.isEmpty, info.bundleIdentifier == selfBundleID {
                    continue
                }
                let displayName = fm.displayName(atPath: url.path)
                let identity = AppIdentity(
                    bundleIdentifier: info.bundleIdentifier,
                    localizedName: info.displayName ?? info.bundleName,
                    bundleName: url.deletingPathExtension().lastPathComponent,
                    displayName: displayName
                )
                candidates.append((url, identity))
            }
        }

        guard let index = AppIdentifierMatcher.bestMatchIndex(
            for: trimmed,
            in: candidates.map(\.identity)
        ) else {
            return nil
        }
        return candidates[index].url
    }

    private static func readBundleInfo(at appURL: URL) -> (
        bundleIdentifier: String?,
        displayName: String?,
        bundleName: String?
    ) {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard
            let data = try? Data(contentsOf: plistURL),
            let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            return (nil, nil, nil)
        }
        return (
            bundleIdentifier: dict["CFBundleIdentifier"] as? String,
            displayName: dict["CFBundleDisplayName"] as? String,
            bundleName: dict["CFBundleName"] as? String
        )
    }
}

/// Manages an isolated, non-mirrored HiDPI virtual display (`CGVirtualDisplay`)
/// dedicated to the active Computer Use session, along with window migration,
/// crash-safe restoration, and a human cursor barrier.
@MainActor
public final class VirtualDesktopManager {
    public enum ScreenChangeOutcome: Equatable, Sendable {
        case unchanged
        case updated(CGRect)
        case shouldDowngrade
    }

    public enum WindowMigrationOutcome: Equatable, Sendable {
        case unchanged
        case geometryChanged(insideVirtualDesktop: Bool)
    }

    public struct DisplayDescriptor: Equatable, Sendable {
        public let id: CGDirectDisplayID
        public let bounds: CGRect
        public let isAsleep: Bool
        public let isMirroredSecondary: Bool

        public init(
            id: CGDirectDisplayID,
            bounds: CGRect,
            isAsleep: Bool,
            isMirroredSecondary: Bool
        ) {
            self.id = id
            self.bounds = bounds
            self.isAsleep = isAsleep
            self.isMirroredSecondary = isMirroredSecondary
        }
    }

    /// Separates online physical displays (including sleeping displays, used for
    /// virtual-desktop isolation checks) from interactive/awake physical displays
    /// (preferred by `CursorBarrierRunner` so the human cursor is never clamped onto
    /// a sleeping monitor while an awake physical display exists).
    public struct PhysicalDisplayTopology: Equatable, Sendable {
        public let onlineBounds: [CGRect]
        public let interactiveBounds: [CGRect]

        public init(onlineBounds: [CGRect], interactiveBounds: [CGRect]) {
            self.onlineBounds = onlineBounds
            self.interactiveBounds = interactiveBounds
        }
    }

    public private(set) var displayID: CGDirectDisplayID?
    public private(set) var displayBounds: CGRect = .zero
    public private(set) var migratedRecords: [MigratedWindowRecord] = []

    private let snapshotURL: URL
    private var virtualDisplayObject: NSObject?
    private var cursorBarrier: CursorBarrierRunner?
    private var sessionGeneration: UInt64 = 0
    public private(set) var migrationEpoch: UInt64 = 0
    private var launchWatchTasks: [UUID: Task<Void, Never>] = [:]

    private static let focusRestoreAXTimeoutSeconds: Float = 0.25
    private static let maxLaunchFocusRestoreAttempts = 8
    private static let postLaunchWatchBudgetSeconds: TimeInterval = 1.5

    @MainActor
    final class ScopedFocusTracker {
        var state: VirtualDesktopFocusTracker
        private nonisolated(unsafe) var observer: NSObjectProtocol?

        init(
            initialFrontmostPID: pid_t?,
            suppressedTargetPIDs: Set<pid_t> = [],
            selfPID: pid_t = getpid()
        ) {
            self.state = VirtualDesktopFocusTracker(
                initialFrontmostPID: initialFrontmostPID,
                suppressedTargetPIDs: suppressedTargetPIDs,
                selfPID: selfPID
            )
            self.observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                    .processIdentifier
                MainActor.assumeIsolated {
                    guard let self, let pid else { return }
                    self.state.recordActivation(pid)
                }
            }
        }

        func addSuppressedTarget(_ pid: pid_t) {
            state.addSuppressedTarget(pid)
        }

        var restoreTargetPID: pid_t? {
            state.restoreTargetPID
        }

        var suppressedTargetPIDs: Set<pid_t> {
            state.suppressedTargetPIDs
        }

        var userSwitchedAwayFromInitial: Bool {
            state.userSwitchedAwayFromInitial
        }

        func restorePIDIfStolen(by targetPID: pid_t, currentFrontmostPID: pid_t?) -> pid_t? {
            state.restorePIDIfStolen(by: targetPID, currentFrontmostPID: currentFrontmostPID)
        }

        func stop() {
            if let observer {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
                self.observer = nil
            }
        }

        deinit {
            if let observer {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
            }
        }
    }

    public var isActive: Bool {
        displayID != nil && virtualDisplayObject != nil
    }

    public var currentSessionGeneration: UInt64 {
        sessionGeneration
    }

    var activeLaunchWatchCount: Int {
        launchWatchTasks.count
    }

    public init(snapshotURL: URL = VirtualDesktopRecovery.snapshotURL) {
        self.snapshotURL = snapshotURL
    }

    /// Pure classification comparing the caller's snapshot baseline frame (when
    /// provided) or pre-migration frame against the live post-migration frame.
    /// Catches both partial resize-without-move AND concurrent migrations where
    /// the live window already entered the virtual desktop after the snapshot was taken.
    public nonisolated static func migrationOutcome(
        initialFrame: CGRect,
        finalFrame: CGRect,
        displayBounds: CGRect
    ) -> WindowMigrationOutcome {
        guard VirtualDesktopLayout.didFrameChange(from: initialFrame, to: finalFrame) else {
            return .unchanged
        }
        return .geometryChanged(
            insideVirtualDesktop: VirtualDesktopLayout.isFrame(finalFrame, inside: displayBounds)
        )
    }

    /// Classifies an `AXWindowFrameApplyResult` against `initialFrame` without ever
    /// claiming `insideVirtualDesktop == true` when post-write readback returned `nil`.
    public nonisolated static func migrationOutcome(
        initialFrame: CGRect,
        applyResult: AXWindowFrameApplyResult,
        displayBounds: CGRect
    ) -> WindowMigrationOutcome {
        if let observed = applyResult.observedFrame {
            return migrationOutcome(
                initialFrame: initialFrame,
                finalFrame: observed,
                displayBounds: displayBounds
            )
        }
        return applyResult.didIssueWrite
            ? .geometryChanged(insideVirtualDesktop: false)
            : .unchanged
    }

    /// Returns `true` when `ensureWindowOnVirtualDesktop` must persist the original
    /// window frame for "Bring Windows Here" restoration: any write whose observed
    /// post-write frame changed OR whose post-write readback failed (`nil`).
    public nonisolated static func shouldRecordMigrationRecovery(
        initialFrame: CGRect,
        applyResult: AXWindowFrameApplyResult
    ) -> Bool {
        guard applyResult.didIssueWrite else { return false }
        guard let observed = applyResult.observedFrame else { return true }
        return VirtualDesktopLayout.didFrameChange(from: initialFrame, to: observed)
    }

    /// Splits online non-mirrored physical displays into isolation bounds (keeping
    /// sleeping displays) and interactive cursor-barrier bounds (preferring awake
    /// displays, falling back to online bounds when all physical displays sleep).
    public nonisolated static func resolveDisplayTopology(
        displays: [DisplayDescriptor],
        excluding virtualDisplayID: CGDirectDisplayID
    ) -> PhysicalDisplayTopology {
        var online: [CGRect] = []
        var awake: [CGRect] = []
        for display in displays where display.id != virtualDisplayID && !display.isMirroredSecondary && !display.bounds.isEmpty {
            online.append(display.bounds)
            if !display.isAsleep {
                awake.append(display.bounds)
            }
        }
        return PhysicalDisplayTopology(
            onlineBounds: online,
            interactiveBounds: awake.isEmpty ? online : awake
        )
    }

    /// Pure topology check shared by `start(...)` and `handleScreenParametersChanged()`:
    /// confirms the virtual display has non-empty bounds, is NOT the primary display,
    /// is NOT mirrored, has at least one physical display, and does NOT overlap
    /// any physical display.
    public nonisolated static func isVirtualDisplayIsolated(
        virtualDisplayID: CGDirectDisplayID,
        virtualBounds: CGRect,
        physicalBounds: [CGRect],
        mainDisplayID: CGDirectDisplayID,
        isMirrored: Bool
    ) -> Bool {
        guard !virtualBounds.isEmpty,
              mainDisplayID != virtualDisplayID,
              !isMirrored,
              !physicalBounds.isEmpty
        else {
            return false
        }
        return !physicalBounds.contains(where: { virtualBounds.intersects($0) })
    }

    /// Returns `true` only while neither `stop()` nor an explicit `restoreAllWindows()`
    /// ("Bring Windows Here") has invalidated this in-flight migration/watch.
    func canContinueMigration(
        generation: UInt64,
        migrationEpoch epoch: UInt64,
        isolateToVirtualDesktop: Bool
    ) -> Bool {
        guard sessionGeneration == generation, migrationEpoch == epoch else { return false }
        return !isolateToVirtualDesktop || isActive
    }

    @discardableResult
    public func start(
        logicalWidth: UInt32 = 1440,
        logicalHeight: UInt32 = 900,
        initialApps: [String] = []
    ) async throws -> CGDirectDisplayID {
        if let existing = displayID {
            return existing
        }

        if VirtualDesktopRecovery.hasSnapshot(at: snapshotURL) {
            let msg = VirtualDesktopRecovery.applyRecovery(from: snapshotURL)
            virtualDesktopLogger.notice("Recovered orphan virtual desktop snapshot: \(msg, privacy: .public)")
        }

        guard
            let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
            let vdCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
            let settingsCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
            let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type
        else {
            throw VirtualDesktopError.privateAPIUnavailable
        }

        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)

        let desc = descCls.init()
        desc.setValue("Comma Agent Desktop", forKey: "name")
        desc.setValue(NSNumber(value: Int(logicalWidth * 2)), forKey: "maxPixelsWide")
        desc.setValue(NSNumber(value: Int(logicalHeight * 2)), forKey: "maxPixelsHigh")
        desc.setValue(
            NSValue(size: NSSize(width: 300, height: 187.5)),
            forKey: "sizeInMillimeters"
        )
        desc.setValue(NSNumber(value: 0x0001), forKey: "productID")
        desc.setValue(NSNumber(value: 0xC0AA), forKey: "vendorID")
        let uniqueSerial = UInt32.random(in: 0x1000...0x7FFF_FFFF)
        desc.setValue(NSNumber(value: uniqueSerial), forKey: "serialNum")
        desc.setValue(DispatchQueue.main, forKey: "queue")

        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithDescriptor:")
        guard
            let vdAllocObj = vdCls.perform(allocSel)?.takeUnretainedValue() as? NSObject,
            let vd = vdAllocObj.perform(initSel, with: desc)?.takeRetainedValue() as? NSObject
        else {
            virtualDesktopLogger.error("CGVirtualDisplay initWithDescriptor returned nil")
            throw VirtualDesktopError.creationFailed
        }

        let modeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let modeMethod = class_getInstanceMethod(modeCls, modeSel) else {
            throw VirtualDesktopError.creationFailed
        }
        typealias ModeInitFn = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> Unmanaged<AnyObject>?
        let modeInit = unsafeBitCast(method_getImplementation(modeMethod), to: ModeInitFn.self)
        let mode1x: AnyObject? = modeCls.perform(allocSel).flatMap { raw in
            modeInit(raw.takeUnretainedValue(), modeSel, UInt(logicalWidth), UInt(logicalHeight), 60.0)?.takeRetainedValue()
        }
        let mode2x: AnyObject? = modeCls.perform(allocSel).flatMap { raw in
            modeInit(raw.takeUnretainedValue(), modeSel, UInt(logicalWidth * 2), UInt(logicalHeight * 2), 60.0)?.takeRetainedValue()
        }

        let settings = settingsCls.init()
        settings.setValue(NSNumber(value: 1), forKey: "hiDPI")
        settings.setValue([mode2x as Any, mode1x as Any].compactMap { $0 }, forKey: "modes")
        _ = vd.perform(NSSelectorFromString("applySettings:"), with: settings)

        let createdID = CGDirectDisplayID((vd.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0)
        guard createdID != 0 else {
            throw VirtualDesktopError.creationFailed
        }

        virtualDisplayObject = vd
        displayID = createdID

        try? await Task.sleep(nanoseconds: 250_000_000)

        // Do NOT call CGBeginDisplayConfiguration / CGConfigureDisplayOrigin on a
        // CGVirtualDisplay: mutating its display configuration traps it in WindowServer
        // until process exit, leaking one ghost display per session in a long-lived daemon.
        // Without a display transaction, releasing `virtualDisplayObject` tears the display
        // down cleanly in-process (~0.2s on macOS 26), while `installCursorBarrier` keeps
        // the human pointer inside `mainBounds` regardless of which edge WindowServer chose.

        for _ in 0..<15 {
            let bounds = CGDisplayBounds(createdID)
            let hasScreen = NSScreen.screens.contains { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == createdID
            }
            if bounds.width >= 320, bounds.height >= 240, hasScreen {
                displayBounds = bounds
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if displayBounds.isEmpty {
            displayBounds = CGDisplayBounds(createdID)
        }

        let isMirrored = CGDisplayIsInMirrorSet(createdID) != 0
        let currentMainID = CGMainDisplayID()
        let topology = Self.physicalDisplayTopology(excluding: createdID)
        guard Self.isVirtualDisplayIsolated(
            virtualDisplayID: createdID,
            virtualBounds: displayBounds,
            physicalBounds: topology.onlineBounds,
            mainDisplayID: currentMainID,
            isMirrored: isMirrored
        ) else {
            virtualDesktopLogger.error(
                "Virtual display \(createdID) is not isolated from physical displays (mirrored=\(isMirrored), mainID=\(currentMainID), bounds=\(NSStringFromRect(self.displayBounds), privacy: .public), main=\(NSStringFromRect(mainBounds), privacy: .public))"
            )
            stop()
            throw VirtualDesktopError.creationFailed
        }

        installCursorBarrier(physicalBounds: topology.interactiveBounds, virtualBounds: displayBounds)

        if !initialApps.isEmpty {
            await ensureAppsOnVirtualDesktop(named: initialApps, allowLaunch: true)
        }

        virtualDesktopLogger.notice(
            "Virtual desktop ready: id=\(createdID) bounds=\(NSStringFromRect(self.displayBounds), privacy: .public)"
        )
        return createdID
    }

    public func migrateApps(named appNames: [String], preferredWindowTitle: String? = nil) {
        guard isActive, !displayBounds.isEmpty else { return }
        let focusTracker = ScopedFocusTracker(initialFrontmostPID: currentExternalFrontmostPID())
        defer { focusTracker.stop() }
        for query in appNames {
            guard let app = matchingRunningApplication(for: query) else { continue }
            focusTracker.addSuppressedTarget(app.processIdentifier)
            if app.isHidden {
                let windows = mergedAXWindows(of: app)
                if hasUsableAXWindow(in: windows) {
                    migrateAllUsableWindows(of: app, windows: windows, preferredWindowTitle: preferredWindowTitle)
                    app.unhide()
                }
            } else {
                migratePrimaryWindow(of: app, preferredWindowTitle: preferredWindowTitle)
            }
            _ = restoreFocusIfStolen(using: focusTracker, targetPID: app.processIdentifier)
        }
    }

    /// Ensures each named app is running with a visible window migrated onto
    /// the isolated virtual desktop without activating the app or stealing
    /// focus from the user's primary screen.
    public func ensureAppsOnVirtualDesktop(
        named appNames: [String],
        preferredWindowTitle: String? = nil,
        allowLaunch: Bool = true
    ) async {
        guard isActive, !displayBounds.isEmpty else { return }
        let generation = sessionGeneration
        let epoch = migrationEpoch
        // Track live user activations across the batch so:
        // - launching App B never treats an earlier batch-launched App A as user focus;
        // - if the user switches A -> C mid-batch and App B self-activates, we restore C (never stale A).
        let focusTracker = ScopedFocusTracker(initialFrontmostPID: currentExternalFrontmostPID())
        defer { focusTracker.stop() }
        for query in appNames {
            guard !Task.isCancelled,
                  canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: true)
            else { return }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            await ensureSingleAppOnVirtualDesktop(
                named: trimmed,
                preferredWindowTitle: preferredWindowTitle,
                allowLaunch: allowLaunch,
                focusTracker: focusTracker,
                generation: generation,
                migrationEpoch: epoch
            )
        }
    }

    /// Plain background-mode fallback when the virtual desktop is disabled:
    /// launches unrunning or genuinely windowless installed apps silently
    /// (`activates = false`) under one cancellation generation.
    public func launchAppsInBackgroundIfNeeded(named appNames: [String]) async {
        let generation = sessionGeneration
        let epoch = migrationEpoch
        let focusTracker = ScopedFocusTracker(initialFrontmostPID: currentExternalFrontmostPID())
        defer { focusTracker.stop() }
        for query in appNames {
            guard !Task.isCancelled,
                  canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: false)
            else { return }
            await launchAppInBackgroundIfNeeded(
                named: query,
                focusTracker: focusTracker,
                generation: generation,
                migrationEpoch: epoch
            )
        }
    }

    /// Plain background-mode fallback when the virtual desktop is disabled:
    /// launches an unrunning or genuinely windowless installed app silently
    /// (`activates = false`) and restores user focus if the app tries to steal
    /// activation.
    public func launchAppInBackgroundIfNeeded(named query: String) async {
        let focusTracker = ScopedFocusTracker(initialFrontmostPID: currentExternalFrontmostPID())
        defer { focusTracker.stop() }
        await launchAppInBackgroundIfNeeded(
            named: query,
            focusTracker: focusTracker,
            generation: sessionGeneration,
            migrationEpoch: migrationEpoch
        )
    }

    private func launchAppInBackgroundIfNeeded(
        named query: String,
        focusTracker: ScopedFocusTracker,
        generation: UInt64,
        migrationEpoch epoch: UInt64
    ) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let running = matchingRunningApplication(for: trimmed)
        let hasAX = running.map { hasUsableAXWindow(of: $0) } ?? false
        let hasCG = running.map { hasAnyLayerZeroCGWindow(for: $0.processIdentifier) } ?? false
        guard VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
            isRunning: running != nil,
            hasVisibleAXWindow: hasAX,
            hasAnyLayerZeroCGWindow: hasCG,
            allowLaunch: true
        ) else {
            return
        }
        guard let appURL = resolveBundleURL(for: trimmed, runningApp: running) else { return }
        await launchAndIsolateInBackground(
            appURL: appURL,
            query: trimmed,
            preferredWindowTitle: nil,
            isolateToVirtualDesktop: false,
            focusTracker: focusTracker,
            generation: generation,
            migrationEpoch: epoch
        )
    }

    public func handleScreenParametersChanged() -> ScreenChangeOutcome {
        guard let vdID = displayID, isActive else { return .unchanged }
        let mainID = CGMainDisplayID()
        let vdBounds = CGDisplayBounds(vdID)
        let topology = Self.physicalDisplayTopology(excluding: vdID)
        let isMirrored = CGDisplayIsInMirrorSet(vdID) != 0
        if !Self.isVirtualDisplayIsolated(
            virtualDisplayID: vdID,
            virtualBounds: vdBounds,
            physicalBounds: topology.onlineBounds,
            mainDisplayID: mainID,
            isMirrored: isMirrored
        ) {
            return .shouldDowngrade
        }
        let changed = vdBounds != displayBounds
        displayBounds = vdBounds
        cursorBarrier?.updateBounds(physicalBounds: topology.interactiveBounds, virtualBounds: vdBounds)
        return changed ? .updated(vdBounds) : .unchanged
    }

    @discardableResult
    public func ensureWindowOnVirtualDesktop(
        app: NSRunningApplication,
        axWindow: AXUIElement,
        windowID: CGWindowID,
        windowTitle: String?,
        axTimeoutSeconds: Float? = nil,
        deadline: TimeInterval? = nil
    ) -> CGRect? {
        ensureWindowOnVirtualDesktopWithResult(
            app: app,
            axWindow: axWindow,
            windowID: windowID,
            windowTitle: windowTitle,
            axTimeoutSeconds: axTimeoutSeconds,
            deadline: deadline
        )?.observedFrame
    }

    private func ensureWindowOnVirtualDesktopWithResult(
        app: NSRunningApplication,
        axWindow: AXUIElement,
        windowID: CGWindowID,
        windowTitle: String?,
        axTimeoutSeconds: Float? = nil,
        deadline: TimeInterval? = nil
    ) -> AXWindowFrameApplyResult? {
        guard isActive, !displayBounds.isEmpty else { return nil }
        if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        if let axTimeoutSeconds {
            _ = AXUIElementSetMessagingTimeout(appEl, axTimeoutSeconds)
            _ = AXUIElementSetMessagingTimeout(axWindow, axTimeoutSeconds)
        } else {
            ComputerUseCore.configureAXMessagingTimeout(appEl)
        }
        if cuBoolAttribute(axWindow, name: "AXFullScreen") == true {
            return nil
        }
        if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return nil }
        let backend = LiveAXWindowFrameBackend(appElement: appEl, windowElement: axWindow)
        guard let currentFrame = backend.readFrame() else { return nil }
        if VirtualDesktopLayout.isFrame(currentFrame, inside: displayBounds) {
            return AXWindowFrameApplyResult(observedFrame: currentFrame, didIssueWrite: false)
        }
        if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return nil }

        let alreadyRecorded = migratedRecords.contains { existing in
            if windowID != 0 {
                return existing.windowID == windowID
            }
            return existing.pid == app.processIdentifier && existing.windowTitle == windowTitle
        }
        let cascadeIndex = alreadyRecorded ? max(0, migratedRecords.count - 1) : migratedRecords.count
        let target = VirtualDesktopLayout.targetFrame(
            for: currentFrame.size,
            in: displayBounds,
            windowIndex: cascadeIndex
        )
        let bounds = displayBounds
        let applyResult = AXWindowFrameApplier.applyWithResult(
            target: target,
            to: backend,
            fallbackDisplayBounds: bounds,
            verifyInside: { VirtualDesktopLayout.isFrame($0, inside: bounds) },
            deadline: deadline
        )

        if !alreadyRecorded, Self.shouldRecordMigrationRecovery(initialFrame: currentFrame, applyResult: applyResult) {
            let record = MigratedWindowRecord(
                pid: app.processIdentifier,
                bundleID: app.bundleIdentifier,
                appName: app.localizedName ?? "App",
                windowID: windowID,
                windowTitle: windowTitle,
                originX: currentFrame.origin.x,
                originY: currentFrame.origin.y,
                width: currentFrame.size.width,
                height: currentFrame.size.height
            )
            migratedRecords.append(record)
            persistSnapshot()
        }

        return applyResult
    }

    @discardableResult
    public func ensureWindowIDOnVirtualDesktop(
        pid: pid_t,
        windowID: CGWindowID,
        windowTitle: String?,
        snapshotFrame: CGRect? = nil
    ) -> WindowMigrationOutcome {
        guard isActive, !displayBounds.isEmpty, windowID != 0 else { return .unchanged }
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return .unchanged }
        let windows = mergedAXWindows(of: app)
        guard let match = windows.first(where: { BackgroundSkyLight.cgWindowID(forAXWindow: $0) == windowID }) else {
            return .unchanged
        }
        guard let initialFrame = cuFrame(match) else { return .unchanged }
        let baselineFrame = snapshotFrame ?? initialFrame
        if VirtualDesktopLayout.isFrame(initialFrame, inside: displayBounds) {
            // Even if a concurrent watch or the app itself moved the window onto
            // the virtual desktop before this check ran, compare against the
            // snapshot's frame so stale pre-migration coordinates still trigger recapture.
            return Self.migrationOutcome(
                initialFrame: baselineFrame,
                finalFrame: initialFrame,
                displayBounds: displayBounds
            )
        }
        let previousPID = currentExternalFrontmostPID()
        let applyResult = ensureWindowOnVirtualDesktopWithResult(
            app: app,
            axWindow: match,
            windowID: windowID,
            windowTitle: windowTitle
        )
        restoreFocusIfStolen(previousPID: previousPID, targetPID: pid)
        guard let applyResult else { return .unchanged }
        return Self.migrationOutcome(
            initialFrame: baselineFrame,
            applyResult: applyResult,
            displayBounds: displayBounds
        )
    }

    /// Snapshot of currently migrated windows so a local pause ("Take control" /
    /// "Bring Windows Here") can re-isolate surviving windows upon local Resume.
    public func currentMigratedTargets() -> [MigratedWindowRecord] {
        migratedRecords
    }

    /// Re-migrates surviving windows from a prior local pause back onto the
    /// active virtual desktop without stealing the user's current foreground focus.
    @discardableResult
    public func remigrateWindows(_ records: [MigratedWindowRecord]) -> Int {
        guard isActive, !displayBounds.isEmpty, !records.isEmpty else { return 0 }
        let previousPID = currentExternalFrontmostPID()
        var moved = 0
        for record in records {
            let outcome = ensureWindowIDOnVirtualDesktop(
                pid: record.pid,
                windowID: record.windowID,
                windowTitle: record.windowTitle
            )
            if case .geometryChanged(insideVirtualDesktop: true) = outcome {
                moved += 1
            }
        }
        let migratedPIDs = Set(records.map(\.pid))
        if let previousPID,
           let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           migratedPIDs.contains(frontPID)
        {
            restoreFocusIfStolen(previousPID: previousPID, targetPID: frontPID)
        }
        return moved
    }

    @discardableResult
    public func restoreAllWindows() -> Int {
        // Explicit "Bring Windows Here" advances `migrationEpoch` AND cancels all
        // registered watches so neither pending watches nor in-flight launches/actions
        // suspended across an `await` can drag restored windows back onto the virtual desktop.
        migrationEpoch &+= 1
        cancelLaunchWatches()
        guard !migratedRecords.isEmpty else {
            VirtualDesktopRecovery.discardSnapshot(at: snapshotURL)
            return 0
        }
        let count = VirtualDesktopRecovery.restoreWindows(migratedRecords)
        migratedRecords.removeAll()
        VirtualDesktopRecovery.discardSnapshot(at: snapshotURL)
        return count
    }

    public func stop() {
        sessionGeneration &+= 1
        removeCursorBarrier()
        _ = restoreAllWindows()
        displayID = nil
        displayBounds = .zero
        virtualDisplayObject = nil
        virtualDesktopLogger.notice("Virtual desktop torn down")
    }

    private func cancelLaunchWatches() {
        for task in launchWatchTasks.values {
            task.cancel()
        }
        launchWatchTasks.removeAll()
    }

    // MARK: - Private helpers

    private func ensureSingleAppOnVirtualDesktop(
        named query: String,
        preferredWindowTitle: String?,
        allowLaunch: Bool,
        focusTracker: ScopedFocusTracker,
        generation: UInt64,
        migrationEpoch epoch: UInt64
    ) async {
        let running = matchingRunningApplication(for: query)

        if let running {
            focusTracker.addSuppressedTarget(running.processIdentifier)
            let windows = mergedAXWindows(of: running)
            if hasUsableAXWindow(in: windows) {
                guard canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: true) else {
                    return
                }
                if running.isHidden {
                    migrateAllUsableWindows(of: running, windows: windows, preferredWindowTitle: preferredWindowTitle)
                    running.unhide()
                } else {
                    migratePrimaryWindow(of: running, preferredWindowTitle: preferredWindowTitle)
                }
                _ = restoreFocusIfStolen(using: focusTracker, targetPID: running.processIdentifier)
                return
            }

            let minimizedWindows = windows.filter {
                cuBoolAttribute($0, name: kAXMinimizedAttribute as String) == true
            }
            if !minimizedWindows.isEmpty {
                let minimizedCandidates = minimizedWindows.map(windowCandidate(for:))
                let chosenIdx = VirtualDesktopWindowSelector.selectIndex(
                    from: minimizedCandidates,
                    preferredTitle: preferredWindowTitle
                ) ?? 0
                let minimizedWindow = minimizedWindows[chosenIdx]
                _ = AXUIElementSetAttributeValue(
                    minimizedWindow,
                    kAXMinimizedAttribute as CFString,
                    kCFBooleanFalse
                )
                var unminimizeRestoreAttempts = 0
                for _ in 0 ..< 10 {
                    guard !Task.isCancelled,
                          canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: true)
                    else { return }
                    if hasUsableAXWindow(of: running) {
                        migratePrimaryWindow(of: running, preferredWindowTitle: preferredWindowTitle)
                        if unminimizeRestoreAttempts < 3,
                           restoreFocusIfStolen(using: focusTracker, targetPID: running.processIdentifier)
                        {
                            unminimizeRestoreAttempts += 1
                        }
                        return
                    }
                    if unminimizeRestoreAttempts < 3,
                       restoreFocusIfStolen(using: focusTracker, targetPID: running.processIdentifier)
                    {
                        unminimizeRestoreAttempts += 1
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }

            if running.isHidden {
                running.unhide()
                var unhideRestoreAttempts = 0
                for _ in 0 ..< 15 {
                    guard !Task.isCancelled,
                          canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: true)
                    else { return }
                    let currentWindows = mergedAXWindows(of: running)
                    if hasUsableAXWindow(in: currentWindows) {
                        migrateAllUsableWindows(
                            of: running,
                            windows: currentWindows,
                            preferredWindowTitle: preferredWindowTitle
                        )
                        if unhideRestoreAttempts < 3,
                           restoreFocusIfStolen(using: focusTracker, targetPID: running.processIdentifier)
                        {
                            unhideRestoreAttempts += 1
                        }
                        return
                    }
                    if unhideRestoreAttempts < 3,
                       restoreFocusIfStolen(using: focusTracker, targetPID: running.processIdentifier)
                    {
                        unhideRestoreAttempts += 1
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }

        guard canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: true) else {
            return
        }
        let hasAnyCGWindow = running.map { hasAnyLayerZeroCGWindow(for: $0.processIdentifier) } ?? false
        guard VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
            isRunning: running != nil,
            hasVisibleAXWindow: false,
            hasAnyLayerZeroCGWindow: hasAnyCGWindow,
            allowLaunch: allowLaunch
        ) else {
            return
        }
        guard let appURL = resolveBundleURL(for: query, runningApp: running) else { return }
        await launchAndIsolateInBackground(
            appURL: appURL,
            query: query,
            preferredWindowTitle: preferredWindowTitle,
            isolateToVirtualDesktop: true,
            focusTracker: focusTracker,
            generation: generation,
            migrationEpoch: epoch
        )
    }

    private func launchAndIsolateInBackground(
        appURL: URL,
        query: String,
        preferredWindowTitle: String?,
        isolateToVirtualDesktop: Bool,
        focusTracker: ScopedFocusTracker,
        generation: UInt64,
        migrationEpoch epoch: UInt64
    ) async {
        let launchedPID: pid_t
        do {
            launchedPID = try await Self.openApplicationInBackground(at: appURL)
        } catch {
            virtualDesktopLogger.warning(
                "Background launch failed for \(query, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return
        }

        guard !Task.isCancelled,
              canContinueMigration(
                  generation: generation,
                  migrationEpoch: epoch,
                  isolateToVirtualDesktop: isolateToVirtualDesktop
              )
        else { return }
        focusTracker.addSuppressedTarget(launchedPID)

        var focusRestoreAttempts = 0
        func guardFocus() {
            guard focusRestoreAttempts < Self.maxLaunchFocusRestoreAttempts else { return }
            if restoreFocusIfStolen(using: focusTracker, targetPID: launchedPID) {
                focusRestoreAttempts += 1
            }
        }

        guardFocus()
        let timeout: TimeInterval = isolateToVirtualDesktop ? 5.0 : 3.0
        let deadline = ProcessInfo.processInfo.systemUptime + timeout

        while ProcessInfo.processInfo.systemUptime < deadline {
            guard !Task.isCancelled,
                  canContinueMigration(
                      generation: generation,
                      migrationEpoch: epoch,
                      isolateToVirtualDesktop: isolateToVirtualDesktop
                  )
            else { return }
            guardFocus()

            guard let app = NSRunningApplication(processIdentifier: launchedPID), !app.isTerminated else {
                return
            }

            let windows = mergedAXWindows(of: app)
            if hasUsableAXWindow(in: windows) {
                if isolateToVirtualDesktop {
                    migrateAllUsableWindows(of: app, windows: windows, preferredWindowTitle: preferredWindowTitle)
                }
                guardFocus()

                // Brief inline settle to catch immediate splash replacement, followed by a
                // non-blocking 1.2s watch for Electron/Chromium apps that self-activate or
                // materialize their main window asynchronously after initial launch.
                for _ in 0 ..< 2 {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard !Task.isCancelled,
                          canContinueMigration(
                              generation: generation,
                              migrationEpoch: epoch,
                              isolateToVirtualDesktop: isolateToVirtualDesktop
                          )
                    else { return }
                    if isolateToVirtualDesktop {
                        let currentWindows = mergedAXWindows(of: app)
                        migrateAllUsableWindows(
                            of: app,
                            windows: currentWindows,
                            preferredWindowTitle: preferredWindowTitle
                        )
                    }
                    guardFocus()
                }
                guard !Task.isCancelled,
                      canContinueMigration(
                          generation: generation,
                          migrationEpoch: epoch,
                          isolateToVirtualDesktop: isolateToVirtualDesktop
                      )
                else { return }
                schedulePostLaunchWatch(
                    launchedPID: launchedPID,
                    previousPID: focusTracker.restoreTargetPID,
                    suppressedTargetPIDs: focusTracker.suppressedTargetPIDs,
                    preferredWindowTitle: preferredWindowTitle,
                    isolateToVirtualDesktop: isolateToVirtualDesktop,
                    generation: generation,
                    migrationEpoch: epoch,
                    remainingRestoreAttempts: max(0, Self.maxLaunchFocusRestoreAttempts - focusRestoreAttempts)
                )
                return
            }

            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private static func openApplicationInBackground(at appURL: URL) async throws -> pid_t {
        try await withCheckedThrowingContinuation { continuation in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = false
            config.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let app {
                    continuation.resume(returning: app.processIdentifier)
                } else {
                    continuation.resume(throwing: VirtualDesktopError.launchFailed)
                }
            }
        }
    }

    private func matchingRunningApplication(for query: String) -> NSRunningApplication? {
        let selfPID = getpid()
        let allRunning = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy != .prohibited && $0.processIdentifier != selfPID
        }
        let regular = allRunning.filter { $0.activationPolicy == .regular }
        if let idx = AppIdentifierMatcher.bestMatchIndex(
            for: query,
            in: regular.map(AppIdentity.init(runningApp:))
        ) {
            return regular[idx]
        }
        if let idx = AppIdentifierMatcher.bestMatchIndex(
            for: query,
            in: allRunning.map(AppIdentity.init(runningApp:))
        ) {
            return allRunning[idx]
        }
        return nil
    }

    private func resolveBundleURL(for query: String, runningApp: NSRunningApplication?) -> URL? {
        let selfURL = Bundle.main.bundleURL.standardizedFileURL
        let candidate = runningApp?.bundleURL ?? VirtualDesktopAppResolver.resolveAppBundleURL(matching: query)
        guard let candidate, candidate.standardizedFileURL != selfURL else {
            return nil
        }
        return candidate
    }

    func schedulePostLaunchWatch(
        launchedPID: pid_t,
        previousPID: pid_t?,
        suppressedTargetPIDs: Set<pid_t> = [],
        preferredWindowTitle: String?,
        isolateToVirtualDesktop: Bool,
        generation: UInt64,
        migrationEpoch epoch: UInt64,
        remainingRestoreAttempts: Int
    ) {
        guard canContinueMigration(
            generation: generation,
            migrationEpoch: epoch,
            isolateToVirtualDesktop: isolateToVirtualDesktop
        ) else {
            return
        }
        let watchID = UUID()
        let deadline = ProcessInfo.processInfo.systemUptime + Self.postLaunchWatchBudgetSeconds
        // Post-launch watch has a strict handover boundary: `expectedUserPID` is fixed
        // to the active user app at the end of explicit launch. The instant ANY non-suppressed
        // third app activates (`userSwitchedAwayFromInitial`), focus guarding permanently stops
        // (so user switches A -> C -> B are never reverted to C or A) while window isolation continues.
        let expectedUserPID = previousPID
        var watchTargets = suppressedTargetPIDs
        watchTargets.insert(launchedPID)
        let watchTracker = ScopedFocusTracker(
            initialFrontmostPID: expectedUserPID,
            suppressedTargetPIDs: watchTargets
        )
        let task = Task { @MainActor [weak self] in
            defer {
                watchTracker.stop()
                self?.launchWatchTasks.removeValue(forKey: watchID)
            }
            var attemptsLeft = remainingRestoreAttempts
            var guardingFocus = attemptsLeft > 0
                && expectedUserPID != nil
                && expectedUserPID != launchedPID
            for _ in 0 ..< 12 {
                if ProcessInfo.processInfo.systemUptime >= deadline { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
                if ProcessInfo.processInfo.systemUptime >= deadline { return }
                guard let self, !Task.isCancelled,
                      self.canContinueMigration(
                          generation: generation,
                          migrationEpoch: epoch,
                          isolateToVirtualDesktop: isolateToVirtualDesktop
                      )
                else { return }
                guard let app = NSRunningApplication(processIdentifier: launchedPID), !app.isTerminated else {
                    return
                }
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let action = VirtualDesktopPostLaunchWatchPolicy.step(
                    isolateToVirtualDesktop: isolateToVirtualDesktop,
                    guardingFocus: guardingFocus,
                    remainingRestoreAttempts: attemptsLeft,
                    previousPID: expectedUserPID,
                    launchedPID: launchedPID,
                    currentFrontmostPID: frontPID,
                    managedPIDs: watchTracker.suppressedTargetPIDs,
                    userTookOverFocus: watchTracker.userSwitchedAwayFromInitial
                )
                guardingFocus = action.shouldKeepGuardingFocus
                if action.shouldIsolateWindows {
                    let currentWindows = self.mergedAXWindows(
                        of: app,
                        timeoutSeconds: Self.focusRestoreAXTimeoutSeconds
                    )
                    if !currentWindows.isEmpty,
                       ProcessInfo.processInfo.systemUptime < deadline,
                       self.canContinueMigration(
                           generation: generation,
                           migrationEpoch: epoch,
                           isolateToVirtualDesktop: isolateToVirtualDesktop
                       )
                    {
                        self.migrateAllUsableWindows(
                            of: app,
                            windows: currentWindows,
                            preferredWindowTitle: preferredWindowTitle,
                            axTimeoutSeconds: Self.focusRestoreAXTimeoutSeconds,
                            deadline: deadline,
                            generation: generation,
                            migrationEpoch: epoch
                        )
                    }
                }
                if action.shouldAttemptFocusRestore,
                   !watchTracker.userSwitchedAwayFromInitial,
                   ProcessInfo.processInfo.systemUptime < deadline,
                   self.canContinueMigration(
                       generation: generation,
                       migrationEpoch: epoch,
                       isolateToVirtualDesktop: isolateToVirtualDesktop
                   )
                {
                    if self.restoreFocusIfStolen(previousPID: expectedUserPID, targetPID: launchedPID) {
                        attemptsLeft -= 1
                    }
                }
                if !action.shouldContinueWatch {
                    return
                }
            }
        }
        launchWatchTasks[watchID] = task
    }

    /// Returns the ACTUAL current frontmost external application PID (excluding only this daemon).
    /// Never substitutes a cached PID when the user is legitimately working in a managed app.
    public func currentExternalFrontmostPID() -> pid_t? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid()
        else { return nil }
        return front.processIdentifier
    }

    @discardableResult
    private func restoreFocusIfStolen(using tracker: ScopedFocusTracker, targetPID: pid_t) -> Bool {
        let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let restorePID = tracker.restorePIDIfStolen(
            by: targetPID,
            currentFrontmostPID: currentPID
        ) else {
            return false
        }
        return restoreFocusIfStolen(previousPID: restorePID, targetPID: targetPID)
    }

    @discardableResult
    public func restoreFocusIfStolen(previousPID: pid_t?, targetPID: pid_t) -> Bool {
        let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard VirtualDesktopFocusGuard.shouldRestoreFrontmost(
            previousPID: previousPID,
            targetPID: targetPID,
            currentFrontmostPID: currentPID
        ) else {
            return false
        }
        guard let previousPID,
              let previousApp = NSRunningApplication(processIdentifier: previousPID),
              !previousApp.isTerminated
        else {
            return false
        }
        // On macOS 14–27, NSRunningApplication.activate() is cooperative and ignored
        // when called by an inactive `.accessory` daemon. Setting kAXFrontmostAttribute
        // through our granted Accessibility permission reliably returns frontmost focus
        // to the user's app without stealing Spaces. Use a short dedicated AX timeout
        // so a hung app can never stall MainActor.
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(previousPID)
            _ = AXUIElementSetMessagingTimeout(appEl, Self.focusRestoreAXTimeoutSeconds)
            if AXUIElementSetAttributeValue(
                appEl,
                kAXFrontmostAttribute as CFString,
                kCFBooleanTrue
            ) == .success {
                return true
            }
        }
        // Re-check current frontmost after AX failure/timeout so we never yank focus back
        // if the user intentionally switched to a third app while AX was in flight.
        let latestPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard VirtualDesktopFocusGuard.shouldRestoreFrontmost(
            previousPID: previousPID,
            targetPID: targetPID,
            currentFrontmostPID: latestPID
        ) else {
            return false
        }
        return previousApp.activate()
    }

    private func mergedAXWindows(
        of app: NSRunningApplication,
        timeoutSeconds: Float? = nil
    ) -> [AXUIElement] {
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        if let timeoutSeconds {
            _ = AXUIElementSetMessagingTimeout(appEl, timeoutSeconds)
        } else {
            ComputerUseCore.configureAXMessagingTimeout(appEl)
        }
        return mergeAXWindowCandidates(
            listedWindows: cuAttribute(appEl, name: kAXWindowsAttribute as String) as [AXUIElement]? ?? [],
            focusedWindow: cuAttribute(appEl, name: kAXFocusedWindowAttribute as String) as AXUIElement?,
            mainWindow: cuAttribute(appEl, name: kAXMainWindowAttribute as String) as AXUIElement?
        )
    }

    private func hasUsableAXWindow(of app: NSRunningApplication) -> Bool {
        hasUsableAXWindow(in: mergedAXWindows(of: app))
    }

    private func hasUsableAXWindow(in windows: [AXUIElement]) -> Bool {
        windows.contains { window in
            guard cuBoolAttribute(window, name: kAXMinimizedAttribute as String) != true else {
                return false
            }
            guard let frame = cuFrame(window) else { return false }
            return frame.width >= 50 && frame.height >= 50
        }
    }

    private func hasAnyLayerZeroCGWindow(for pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        for info in list {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid
            else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { continue }
            if bounds.width >= 50 && bounds.height >= 50 {
                return true
            }
        }
        return false
    }

    private func windowCandidate(for window: AXUIElement) -> VirtualDesktopWindowCandidate {
        VirtualDesktopWindowCandidate(
            title: cuTitle(window),
            subrole: cuAttribute(window, name: kAXSubroleAttribute as String) as String? ?? "",
            isMain: cuBoolAttribute(window, name: kAXMainAttribute as String) == true,
            isFocused: cuBoolAttribute(window, name: kAXFocusedAttribute as String) == true,
            isMinimized: cuBoolAttribute(window, name: kAXMinimizedAttribute as String) == true,
            isFullScreen: cuBoolAttribute(window, name: "AXFullScreen") == true,
            frame: cuFrame(window)
        )
    }

    private func migratePrimaryWindow(of app: NSRunningApplication, preferredWindowTitle: String? = nil) {
        let windows = mergedAXWindows(of: app)
        guard !windows.isEmpty else { return }

        let candidates = windows.map(windowCandidate(for:))
        guard let selectedIndex = VirtualDesktopWindowSelector.selectIndex(
            from: candidates,
            preferredTitle: preferredWindowTitle
        ) else { return }

        let targetWindow = windows[selectedIndex]
        let title = candidates[selectedIndex].title.isEmpty ? nil : candidates[selectedIndex].title
        let winID = BackgroundSkyLight.cgWindowID(forAXWindow: targetWindow) ?? 0
        _ = ensureWindowOnVirtualDesktop(
            app: app,
            axWindow: targetWindow,
            windowID: winID,
            windowTitle: title
        )
    }

    private func migrateAllUsableWindows(
        of app: NSRunningApplication,
        windows: [AXUIElement],
        preferredWindowTitle: String? = nil,
        axTimeoutSeconds: Float? = nil,
        deadline: TimeInterval? = nil,
        generation: UInt64? = nil,
        migrationEpoch epoch: UInt64? = nil
    ) {
        guard !windows.isEmpty else { return }

        var candidates: [VirtualDesktopWindowCandidate] = []
        candidates.reserveCapacity(windows.count)
        for window in windows {
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return }
            if let axTimeoutSeconds {
                _ = AXUIElementSetMessagingTimeout(window, axTimeoutSeconds)
            }
            candidates.append(windowCandidate(for: window))
        }
        var usableIndices: [Int] = []
        for (idx, candidate) in candidates.enumerated() {
            guard !candidate.isMinimized, !candidate.isFullScreen else { continue }
            guard let frame = candidate.frame, frame.width >= 50, frame.height >= 50 else { continue }
            usableIndices.append(idx)
        }
        guard !usableIndices.isEmpty else { return }

        var orderedIndices: [Int] = []
        if let primaryIdx = VirtualDesktopWindowSelector.selectIndex(
            from: candidates,
            preferredTitle: preferredWindowTitle
        ), usableIndices.contains(primaryIdx) {
            orderedIndices.append(primaryIdx)
        }
        for idx in usableIndices where !orderedIndices.contains(idx) {
            orderedIndices.append(idx)
        }

        for idx in orderedIndices {
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return }
            if let generation, let epoch,
               !canContinueMigration(generation: generation, migrationEpoch: epoch, isolateToVirtualDesktop: true)
            {
                return
            }
            let targetWindow = windows[idx]
            let title = candidates[idx].title.isEmpty ? nil : candidates[idx].title
            let winID = BackgroundSkyLight.cgWindowID(forAXWindow: targetWindow) ?? 0
            _ = ensureWindowOnVirtualDesktop(
                app: app,
                axWindow: targetWindow,
                windowID: winID,
                windowTitle: title,
                axTimeoutSeconds: axTimeoutSeconds,
                deadline: deadline
            )
        }
    }

    private func persistSnapshot() {
        guard let displayID else { return }
        let snapshot = VirtualDesktopSnapshot(
            virtualDisplayID: displayID,
            windows: migratedRecords
        )
        try? VirtualDesktopRecovery.writeSnapshot(snapshot, to: snapshotURL)
    }

    /// Enumerates online non-mirrored physical displays dynamically without excluding
    /// sleeping displays for isolation checks, while preferring awake interactive
    /// displays for `CursorBarrierRunner`.
    private static func physicalDisplayTopology(
        excluding virtualDisplayID: CGDirectDisplayID
    ) -> PhysicalDisplayTopology {
        var displayCount: UInt32 = 0
        var descriptors: [DisplayDescriptor] = []
        if CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 {
            var onlineIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
            if CGGetOnlineDisplayList(displayCount, &onlineIDs, &displayCount) == .success {
                for id in onlineIDs.prefix(Int(displayCount)) {
                    descriptors.append(
                        DisplayDescriptor(
                            id: id,
                            bounds: CGDisplayBounds(id),
                            isAsleep: CGDisplayIsAsleep(id) != 0,
                            isMirroredSecondary: CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay
                        )
                    )
                }
            }
        }
        let topology = resolveDisplayTopology(displays: descriptors, excluding: virtualDisplayID)
        if !topology.onlineBounds.isEmpty {
            return topology
        }
        let mainID = CGMainDisplayID()
        if mainID != virtualDisplayID {
            let mainBounds = CGDisplayBounds(mainID)
            if !mainBounds.isEmpty {
                return PhysicalDisplayTopology(onlineBounds: [mainBounds], interactiveBounds: [mainBounds])
            }
        }
        return PhysicalDisplayTopology(onlineBounds: [], interactiveBounds: [])
    }

    private func installCursorBarrier(physicalBounds: [CGRect], virtualBounds: CGRect) {
        removeCursorBarrier()
        guard !virtualBounds.isEmpty, !physicalBounds.isEmpty else { return }
        let runner = CursorBarrierRunner(physicalBounds: physicalBounds, virtualBounds: virtualBounds)
        runner.start()
        cursorBarrier = runner
    }

    private func removeCursorBarrier() {
        cursorBarrier?.stop()
        cursorBarrier = nil
    }
}

public final class CursorBarrierRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var physicalBounds: [CGRect]
    private var virtualBounds: CGRect
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var stopped = false

    public init(physicalBounds: [CGRect], virtualBounds: CGRect) {
        self.physicalBounds = physicalBounds
        self.virtualBounds = virtualBounds
    }

    public convenience init(mainBounds: CGRect, virtualBounds: CGRect) {
        self.init(
            physicalBounds: mainBounds.isEmpty ? [] : [mainBounds],
            virtualBounds: virtualBounds
        )
    }

    public static func clampedPoint(
        _ point: CGPoint,
        mainBounds: CGRect,
        virtualBounds: CGRect
    ) -> CGPoint? {
        clampedPoint(
            point,
            physicalBounds: mainBounds.isEmpty ? [] : [mainBounds],
            virtualBounds: virtualBounds
        )
    }

    /// Clamps `point` back onto the nearest physical display when it enters
    /// `virtualBounds`, preventing cross-monitor warps on multi-display setups.
    public static func clampedPoint(
        _ point: CGPoint,
        physicalBounds: [CGRect],
        virtualBounds: CGRect
    ) -> CGPoint? {
        guard !virtualBounds.isEmpty, virtualBounds.contains(point) else {
            return nil
        }
        var bestPoint: CGPoint?
        var bestDistanceSquared = CGFloat.greatestFiniteMagnitude
        for rect in physicalBounds where !rect.isEmpty {
            let insetX = min(2, rect.width / 4)
            let insetY = min(2, rect.height / 4)
            let candidate = CGPoint(
                x: min(max(rect.minX + insetX, point.x), rect.maxX - insetX),
                y: min(max(rect.minY + insetY, point.y), rect.maxY - insetY)
            )
            let dx = candidate.x - point.x
            let dy = candidate.y - point.y
            let distSq = dx * dx + dy * dy
            if distSq < bestDistanceSquared {
                bestDistanceSquared = distSq
                bestPoint = candidate
            }
        }
        return bestPoint
    }

    public func updateBounds(physicalBounds: [CGRect], virtualBounds: CGRect) {
        lock.lock()
        self.physicalBounds = physicalBounds
        self.virtualBounds = virtualBounds
        lock.unlock()
    }

    public func updateBounds(mainBounds: CGRect, virtualBounds: CGRect) {
        updateBounds(
            physicalBounds: mainBounds.isEmpty ? [] : [mainBounds],
            virtualBounds: virtualBounds
        )
    }

    func start() {
        let thread = Thread { [self] in
            self.runTapLoop()
        }
        thread.name = "surf.comma.vd-cursor-barrier"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let activeTap = tap
        let activeRunLoop = runLoop
        lock.unlock()

        if let activeTap {
            CGEvent.tapEnable(tap: activeTap, enable: false)
        }
        if let activeRunLoop {
            CFRunLoopStop(activeRunLoop)
            CFRunLoopWakeUp(activeRunLoop)
        }
    }

    private func clampedIfNeeded(_ point: CGPoint) -> CGPoint? {
        lock.lock()
        let physical = physicalBounds
        let virtual = virtualBounds
        let isStopped = stopped
        lock.unlock()
        guard !isStopped else { return nil }
        return Self.clampedPoint(point, physicalBounds: physical, virtualBounds: virtual)
    }

    private func isStopped() -> Bool {
        lock.lock()
        let value = stopped
        lock.unlock()
        return value
    }

    private func reenableTapIfActive() {
        lock.lock()
        let activeTap = stopped ? nil : tap
        lock.unlock()
        if let activeTap {
            CGEvent.tapEnable(tap: activeTap, enable: true)
        }
    }

    private func runTapLoop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        lock.unlock()

        let refcon = Unmanaged.passRetained(self).toOpaque()
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)

        guard let createdTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let runner = Unmanaged<CursorBarrierRunner>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    runner.reenableTapIfActive()
                    return Unmanaged.passUnretained(event)
                }
                if let clamped = runner.clampedIfNeeded(event.location) {
                    CGWarpMouseCursorPosition(clamped)
                    event.location = clamped
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            Unmanaged<CursorBarrierRunner>.fromOpaque(refcon).release()
            return
        }

        let currentRL = CFRunLoopGetCurrent()
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, createdTap, 0)

        lock.lock()
        if stopped {
            lock.unlock()
            CGEvent.tapEnable(tap: createdTap, enable: false)
            CFMachPortInvalidate(createdTap)
            Unmanaged<CursorBarrierRunner>.fromOpaque(refcon).release()
            return
        }
        tap = createdTap
        runLoop = currentRL
        lock.unlock()

        CFRunLoopAddSource(currentRL, source, .commonModes)
        CGEvent.tapEnable(tap: createdTap, enable: true)
        while !isStopped() {
            _ = CFRunLoopRunInMode(.defaultMode, 0.5, false)
        }

        CGEvent.tapEnable(tap: createdTap, enable: false)
        CFRunLoopRemoveSource(currentRL, source, .commonModes)
        CFMachPortInvalidate(createdTap)

        lock.lock()
        tap = nil
        runLoop = nil
        lock.unlock()

        Unmanaged<CursorBarrierRunner>.fromOpaque(refcon).release()
    }
}

public enum VirtualDesktopError: LocalizedError {
    case privateAPIUnavailable
    case creationFailed
    case launchFailed

    public var errorDescription: String? {
        switch self {
        case .privateAPIUnavailable:
            "CGVirtualDisplay private API is unavailable on this macOS version"
        case .creationFailed:
            "Failed to create virtual display for Comma Computer Use"
        case .launchFailed:
            "Failed to launch target application in the background"
        }
    }
}
