import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Pure, deterministic policy for preventing background Computer Use operations
/// from stealing foreground application focus from the user.
///
/// Key invariants:
/// - Tracks the user's genuine foreground external app (`userFrontmostPID`),
///   updating whenever the user switches to an unmanaged app or switches to a
///   managed app via physical input (mouse click or Command-key app switch).
/// - Never steals focus away from a target app the user was already working in
///   when the guard window began (`userOwnedBeforeGuard`).
/// - Distinguishes normal typing in the user's current app from intentional app
///   switching: plain keystrokes do not suppress focus restoration, whereas
///   recent physical mouse clicks or an active Command modifier relinquish the
///   guard immediately so we never fight the user.
/// - Caps restore attempts per guard window (`maxRestoresPerWindow`) so a
///   pathological app cannot cause an infinite focus-ping-pong loop.
public struct BackgroundFocusGuardPolicy: Equatable, Sendable {
    public struct GuardedTarget: Equatable, Sendable {
        public var inFlightCount: Int
        public var guardUntilUptime: TimeInterval
        public var restoresUsed: Int
        public var userOwnedBeforeGuard: Bool

        public init(
            inFlightCount: Int,
            guardUntilUptime: TimeInterval,
            restoresUsed: Int = 0,
            userOwnedBeforeGuard: Bool = false
        ) {
            self.inFlightCount = inFlightCount
            self.guardUntilUptime = guardUntilUptime
            self.restoresUsed = restoresUsed
            self.userOwnedBeforeGuard = userOwnedBeforeGuard
        }

        public func isActive(at now: TimeInterval) -> Bool {
            inFlightCount > 0 || now < guardUntilUptime
        }
    }

    public static let defaultActionTailSeconds: TimeInterval = 0.5
    public static let defaultLaunchTailSeconds: TimeInterval = 5.0
    public static let defaultPhysicalClickWindowSeconds: TimeInterval = 0.25
    public static let defaultMaxRestoresPerWindow = 4

    public let selfPID: pid_t
    public let physicalClickWindowSeconds: TimeInterval
    public let maxRestoresPerWindow: Int

    public private(set) var userFrontmostPID: pid_t?
    private var userFrontmostWasUserInitiated: Bool = false
    private var recentForegroundPIDs: [pid_t] = []
    public private(set) var guardedTargets: [pid_t: GuardedTarget] = [:]
    public private(set) var isSuspended: Bool = false
    private var selfRestoresUsed: Int = 0

    public init(
        selfPID: pid_t,
        initialFrontmostPID: pid_t? = nil,
        physicalClickWindowSeconds: TimeInterval = BackgroundFocusGuardPolicy.defaultPhysicalClickWindowSeconds,
        maxRestoresPerWindow: Int = BackgroundFocusGuardPolicy.defaultMaxRestoresPerWindow
    ) {
        self.selfPID = selfPID
        self.physicalClickWindowSeconds = physicalClickWindowSeconds
        self.maxRestoresPerWindow = maxRestoresPerWindow
        if let initialFrontmostPID, initialFrontmostPID != selfPID {
            self.userFrontmostPID = initialFrontmostPID
            self.recentForegroundPIDs = [initialFrontmostPID]
        }
    }

    public mutating func setSuspended(_ suspended: Bool, currentFrontmostPID: pid_t?) {
        isSuspended = suspended
        selfRestoresUsed = 0
        if suspended {
            guardedTargets.removeAll()
        }
        if let currentFrontmostPID, currentFrontmostPID != selfPID {
            recordForegroundHistory(currentFrontmostPID)
            userFrontmostPID = currentFrontmostPID
            userFrontmostWasUserInitiated = false
        }
    }

    private mutating func recordForegroundHistory(_ pid: pid_t) {
        guard pid > 0, pid != selfPID else { return }
        if recentForegroundPIDs.last != pid {
            recentForegroundPIDs.append(pid)
            if recentForegroundPIDs.count > 8 {
                recentForegroundPIDs.removeFirst(recentForegroundPIDs.count - 8)
            }
        }
    }

    public mutating func beginGuard(
        pid: pid_t,
        tailSeconds: TimeInterval = BackgroundFocusGuardPolicy.defaultActionTailSeconds,
        now: TimeInterval,
        currentFrontmostPID: pid_t?
    ) {
        guard !isSuspended, pid > 0, pid != selfPID else { return }
        pruneExpired(at: now)
        if userFrontmostPID == nil,
           let currentFrontmostPID,
           currentFrontmostPID != selfPID
        {
            userFrontmostPID = currentFrontmostPID
        }
        let deadline = now + max(0, tailSeconds)
        selfRestoresUsed = 0
        if var existing = guardedTargets[pid] {
            existing.inFlightCount += 1
            existing.guardUntilUptime = max(existing.guardUntilUptime, deadline)
            existing.restoresUsed = 0
            guardedTargets[pid] = existing
        } else {
            let alreadyUserOwned = (userFrontmostPID == pid) || (currentFrontmostPID == pid)
            guardedTargets[pid] = GuardedTarget(
                inFlightCount: 1,
                guardUntilUptime: deadline,
                restoresUsed: 0,
                userOwnedBeforeGuard: alreadyUserOwned
            )
        }
    }

    public mutating func endGuard(
        pid: pid_t,
        tailSeconds: TimeInterval = BackgroundFocusGuardPolicy.defaultActionTailSeconds,
        now: TimeInterval
    ) {
        guard var existing = guardedTargets[pid] else { return }
        existing.inFlightCount = max(0, existing.inFlightCount - 1)
        existing.guardUntilUptime = max(existing.guardUntilUptime, now + max(0, tailSeconds))
        guardedTargets[pid] = existing
    }

    /// Registers a passive tail window (no in-flight counter) for an already-launched
    /// or migrated PID so delayed self-activation is caught event-driven.
    /// When `preLaunchFrontmostPID` is supplied and `pid` already stole focus before
    /// registration completed, returns the `pid_t` to restore immediately.
    @discardableResult
    public mutating func extendGuard(
        pid: pid_t,
        tailSeconds: TimeInterval,
        now: TimeInterval,
        currentFrontmostPID: pid_t?,
        preLaunchFrontmostPID: pid_t? = nil,
        secondsSincePhysicalMouseDown: TimeInterval? = nil,
        commandModifierHeld: Bool = false
    ) -> pid_t? {
        guard !isSuspended, pid > 0, pid != selfPID else { return nil }
        pruneExpired(at: now)
        let baselineFrontmost = preLaunchFrontmostPID ?? currentFrontmostPID
        if userFrontmostPID == nil {
            if let baselineFrontmost, baselineFrontmost != selfPID {
                recordForegroundHistory(baselineFrontmost)
                userFrontmostPID = baselineFrontmost
            }
        } else if userFrontmostPID == pid,
                  !userFrontmostWasUserInitiated,
                  preLaunchFrontmostPID != pid
        {
            // Target self-activated without user intent during openApplication before registration;
            // prefer the most recent non-target app from activation history (e.g. user switched A -> C)
            // over the older preLaunchFrontmostPID (A).
            if let recentNonTarget = recentForegroundPIDs.reversed().first(where: { $0 != pid && $0 != selfPID }) {
                userFrontmostPID = recentNonTarget
                userFrontmostWasUserInitiated = false
            } else if let preLaunchFrontmostPID,
                      preLaunchFrontmostPID != selfPID,
                      preLaunchFrontmostPID != pid
            {
                userFrontmostPID = preLaunchFrontmostPID
                userFrontmostWasUserInitiated = false
            }
        }
        let deadline = now + max(0, tailSeconds)
        selfRestoresUsed = 0
        let alreadyUserOwned = (userFrontmostPID == pid)
        if var existing = guardedTargets[pid] {
            existing.guardUntilUptime = max(existing.guardUntilUptime, deadline)
            existing.restoresUsed = 0
            existing.userOwnedBeforeGuard = alreadyUserOwned
            guardedTargets[pid] = existing
        } else {
            guardedTargets[pid] = GuardedTarget(
                inFlightCount: 0,
                guardUntilUptime: deadline,
                restoresUsed: 0,
                userOwnedBeforeGuard: alreadyUserOwned
            )
        }
        if !alreadyUserOwned, currentFrontmostPID == pid {
            return handleAppActivated(
                activatedPID: pid,
                now: now,
                secondsSincePhysicalMouseDown: secondsSincePhysicalMouseDown,
                commandModifierHeld: commandModifierHeld
            )
        }
        return nil
    }

    public func hasActiveGuard(at now: TimeInterval) -> Bool {
        guardedTargets.values.contains { $0.isActive(at: now) }
    }

    /// Evaluates an `NSWorkspace.didActivateApplicationNotification` event.
    /// Returns the `pid_t` to restore focus to, or `nil` if the activation should be accepted.
    private mutating func acceptForegroundApp(_ pid: pid_t, userInitiated: Bool) {
        recordForegroundHistory(pid)
        userFrontmostPID = pid
        userFrontmostWasUserInitiated = userInitiated
        for (targetPID, var target) in guardedTargets where targetPID != pid && target.userOwnedBeforeGuard {
            target.userOwnedBeforeGuard = false
            guardedTargets[targetPID] = target
        }
    }

    public mutating func handleAppActivated(
        activatedPID: pid_t,
        now: TimeInterval,
        secondsSincePhysicalMouseDown: TimeInterval?,
        commandModifierHeld: Bool
    ) -> pid_t? {
        pruneExpired(at: now)

        let userInitiatedSwitch =
            commandModifierHeld
            || (secondsSincePhysicalMouseDown.map { $0 >= 0 && $0 < physicalClickWindowSeconds } ?? false)

        if activatedPID == selfPID {
            guard !isSuspended, !userInitiatedSwitch,
                  hasActiveGuard(at: now),
                  let restorePID = userFrontmostPID, restorePID != selfPID,
                  selfRestoresUsed < maxRestoresPerWindow
            else {
                return nil
            }
            selfRestoresUsed += 1
            return restorePID
        }

        if isSuspended {
            acceptForegroundApp(activatedPID, userInitiated: userInitiatedSwitch)
            return nil
        }

        if userInitiatedSwitch {
            acceptForegroundApp(activatedPID, userInitiated: true)
            return nil
        }

        if var entry = guardedTargets[activatedPID], entry.isActive(at: now) {
            if entry.userOwnedBeforeGuard {
                acceptForegroundApp(activatedPID, userInitiated: false)
                return nil
            }
            guard let restorePID = userFrontmostPID, restorePID != activatedPID else {
                return nil
            }
            guard entry.restoresUsed < maxRestoresPerWindow else {
                return nil
            }
            entry.restoresUsed += 1
            guardedTargets[activatedPID] = entry
            return restorePID
        }

        // Unmanaged app became active (e.g. user switched via Spotlight, Mission Control, or gesture,
        // or our own restore returned focus to the user's app): keep userFrontmostPID current without
        // resetting the per-window restore budget, and clear userOwnedBeforeGuard on other guarded targets.
        acceptForegroundApp(activatedPID, userInitiated: false)
        return nil
    }

    public mutating func pruneExpired(at now: TimeInterval) {
        guardedTargets = guardedTargets.filter { $0.value.isActive(at: now) }
    }
}

/// Event-driven, session-scoped focus-steal preventer for non-foreground
/// Computer Use sessions (`BackgroundModeRuntime`).
///
/// Subscribes to `NSWorkspace.didActivateApplicationNotification` on `@MainActor`
/// and immediately restores the user's foreground app via `kAXFrontmostAttribute`
/// whenever a guarded background target app self-activates without physical user
/// app-switching input.
@MainActor
public final class BackgroundFocusGuard {
    private static let focusRestoreAXTimeoutSeconds: Float = 0.15
    private static let cmdTabReleaseGraceSeconds: TimeInterval = 0.8

    private var policy: BackgroundFocusGuardPolicy
    private nonisolated(unsafe) var activationObserver: NSObjectProtocol?
    private nonisolated(unsafe) var keySwitchMonitor: Any?
    private var cmdTabSwitchActive = false
    private var lastCmdTabSwitchUptime: TimeInterval?
    private let nowProvider: () -> TimeInterval
    private let physicalMouseDownAgeProvider: () -> TimeInterval?
    private let commandModifierHeldProvider: () -> Bool

    public init(
        selfPID: pid_t = getpid(),
        nowProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        physicalMouseDownAgeProvider: @escaping () -> TimeInterval? = BackgroundFocusGuard.defaultPhysicalMouseDownAge,
        commandModifierHeldProvider: @escaping () -> Bool = BackgroundFocusGuard.defaultCommandModifierHeld
    ) {
        self.policy = BackgroundFocusGuardPolicy(selfPID: selfPID)
        self.nowProvider = nowProvider
        self.physicalMouseDownAgeProvider = physicalMouseDownAgeProvider
        self.commandModifierHeldProvider = commandModifierHeldProvider
    }

    deinit {
        if let observer = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let monitor = keySwitchMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    public var isRunning: Bool {
        activationObserver != nil
    }

    public func start() {
        stop()
        let frontPID = currentExternalFrontmostPID()
        policy = BackgroundFocusGuardPolicy(selfPID: policy.selfPID, initialFrontmostPID: frontPID)
        keySwitchMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let type = event.type
            let keyCode = type == .keyDown ? event.keyCode : 0
            let hasCommand = event.modifierFlags.contains(.command)
            MainActor.assumeIsolated {
                self?.recordKeySwitchEvent(type: type, keyCode: keyCode, hasCommand: hasCommand)
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let activatedPID = app.processIdentifier
            MainActor.assumeIsolated {
                self?.handleDidActivate(pid: activatedPID)
            }
        }
    }

    public func stop() {
        if let observer = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            activationObserver = nil
        }
        if let monitor = keySwitchMonitor {
            NSEvent.removeMonitor(monitor)
            keySwitchMonitor = nil
        }
        cmdTabSwitchActive = false
        lastCmdTabSwitchUptime = nil
        policy.setSuspended(true, currentFrontmostPID: nil)
    }

    private func recordKeySwitchEvent(type: NSEvent.EventType, keyCode: UInt16, hasCommand: Bool) {
        if type == .keyDown, hasCommand, keyCode == 48 {
            cmdTabSwitchActive = true
            lastCmdTabSwitchUptime = nowProvider()
        } else if type == .flagsChanged, cmdTabSwitchActive, !hasCommand {
            cmdTabSwitchActive = false
            lastCmdTabSwitchUptime = nowProvider()
        }
    }

    private func consumeRecentAppSwitchShortcut(at now: TimeInterval) -> Bool {
        if cmdTabSwitchActive {
            return true
        }
        if let last = lastCmdTabSwitchUptime {
            lastCmdTabSwitchUptime = nil
            if now - last >= 0, now - last < Self.cmdTabReleaseGraceSeconds {
                return true
            }
        }
        return commandModifierHeldProvider()
    }

    public func setSuspended(_ suspended: Bool) {
        guard activationObserver != nil else { return }
        policy.setSuspended(suspended, currentFrontmostPID: currentExternalFrontmostPID())
    }

    public func beginGuard(
        pid: pid_t,
        tailSeconds: TimeInterval = BackgroundFocusGuardPolicy.defaultActionTailSeconds
    ) {
        guard activationObserver != nil else { return }
        policy.beginGuard(
            pid: pid,
            tailSeconds: tailSeconds,
            now: nowProvider(),
            currentFrontmostPID: currentExternalFrontmostPID()
        )
    }

    public func endGuard(
        pid: pid_t,
        tailSeconds: TimeInterval = BackgroundFocusGuardPolicy.defaultActionTailSeconds
    ) {
        guard activationObserver != nil else { return }
        policy.endGuard(pid: pid, tailSeconds: tailSeconds, now: nowProvider())
    }

    public func extendGuard(
        pid: pid_t,
        tailSeconds: TimeInterval = BackgroundFocusGuardPolicy.defaultLaunchTailSeconds,
        preLaunchFrontmostPID: pid_t? = nil
    ) {
        guard activationObserver != nil else { return }
        let now = nowProvider()
        let currentFrontmost = currentExternalFrontmostPID()
        let isCommandSwitch = (currentFrontmost == pid) ? consumeRecentAppSwitchShortcut(at: now) : false
        if let restorePID = policy.extendGuard(
            pid: pid,
            tailSeconds: tailSeconds,
            now: now,
            currentFrontmostPID: currentFrontmost,
            preLaunchFrontmostPID: preLaunchFrontmostPID,
            secondsSincePhysicalMouseDown: physicalMouseDownAgeProvider(),
            commandModifierHeld: isCommandSwitch
        ) {
            _ = restoreFrontmost(to: restorePID, stolenBy: pid)
        }
    }

    private func handleDidActivate(pid activatedPID: pid_t) {
        let now = nowProvider()
        guard let restorePID = policy.handleAppActivated(
            activatedPID: activatedPID,
            now: now,
            secondsSincePhysicalMouseDown: physicalMouseDownAgeProvider(),
            commandModifierHeld: consumeRecentAppSwitchShortcut(at: now)
        ) else {
            return
        }
        _ = restoreFrontmost(to: restorePID, stolenBy: activatedPID)
    }

    private func currentExternalFrontmostPID() -> pid_t? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != policy.selfPID
        else { return nil }
        return front.processIdentifier
    }

    @discardableResult
    private func restoreFrontmost(to restorePID: pid_t, stolenBy targetPID: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID,
              let previousApp = NSRunningApplication(processIdentifier: restorePID),
              !previousApp.isTerminated
        else {
            return false
        }
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(restorePID)
            _ = AXUIElementSetMessagingTimeout(appEl, Self.focusRestoreAXTimeoutSeconds)
            if AXUIElementSetAttributeValue(
                appEl,
                kAXFrontmostAttribute as CFString,
                kCFBooleanTrue
            ) == .success {
                return true
            }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
            return false
        }
        return previousApp.activate()
    }

    public nonisolated static func defaultPhysicalMouseDownAge() -> TimeInterval? {
        let left = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown)
        let right = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown)
        let other = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .otherMouseDown)
        let minimum = min(left, min(right, other))
        return minimum.isFinite && minimum >= 0 ? minimum : nil
    }

    public nonisolated static func defaultCommandModifierHeld() -> Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        // Require Command+Tab (keyCode 48) so normal editor shortcuts like Cmd+C/Cmd+V
        // are never misclassified as an intentional app switch.
        return flags.contains(.maskCommand) && CGEventSource.keyState(.hidSystemState, key: 48)
    }
}
