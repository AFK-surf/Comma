import AppKit
import CoreGraphics
import CUShared
import Foundation
import OSLog

private let backgroundBorderLogger = Logger(
    subsystem: "surf.comma.CommaComputerUse",
    category: "BackgroundModeRuntime"
)

/// Default Computer Use runtime: operates target app windows directly in plain
/// background mode with event-driven focus-steal prevention, AI cursor overlay,
/// and window border highlight (or in foreground physical-screen mode for Quick
/// Control Computer when `virtual_desktop: false` is passed).
@MainActor
public final class BackgroundModeRuntime: ModeRuntime {
    private let borderOverlay: BorderOverlay
    private let appLauncher: VirtualDesktopManager
    private let focusGuard: BackgroundFocusGuard
    private var attachedWindowID: CGWindowID?
    /// A session asked to work on the person's own screens (Quick Control Computer): no glow around its windows.
    private var suppressBorderOverlay = false
    /// Whether target apps should be brought to the foreground on the physical screen (`virtual_desktop: false`).
    private var foregroundTargetApps = false
    private var isDeactivated = false

    public init() {
        borderOverlay = BorderOverlay()
        appLauncher = VirtualDesktopManager()
        let guardInstance = BackgroundFocusGuard()
        focusGuard = guardInstance
        appLauncher.onBackgroundTargetPID = { [weak guardInstance] pid, tailSeconds, preLaunchFrontmostPID in
            guardInstance?.extendGuard(
                pid: pid,
                tailSeconds: tailSeconds,
                preLaunchFrontmostPID: preLaunchFrontmostPID
            )
        }
    }

    /// Whether the target window gets its glow: not for a session that explicitly works on the physical screen.
    public nonisolated static func shouldShowBorderOverlay(explicitVirtualDesktop: Bool?) -> Bool {
        explicitVirtualDesktop != false
    }

    /// Whether target apps should be foregrounded on the physical screen (`virtual_desktop: false`).
    public nonisolated static func shouldForegroundTargetApp(explicitVirtualDesktop: Bool?) -> Bool {
        explicitVirtualDesktop == false
    }

    private var canForegroundTargetApp: Bool {
        let reg = SessionRegistry.shared
        return foregroundTargetApps && !reg.heldByRemoteUser && !reg.isPausedByUser
            && !isDeactivated && !reg.stoppedByUser && !reg.isCancelledDuringActivation(self)
    }

    private func foregroundGate(since takeoverGeneration: UInt64) -> @MainActor () -> Bool {
        { [weak self] in
            (self?.canForegroundTargetApp ?? false) && SessionRegistry.shared.takeoverGeneration == takeoverGeneration
        }
    }

    public func activate(payload: SessionControl) async throws {
        isDeactivated = false
        let args = payload.background ?? BackgroundStartArgs()
        suppressBorderOverlay = !Self.shouldShowBorderOverlay(explicitVirtualDesktop: args.virtualDesktop)
        foregroundTargetApps = Self.shouldForegroundTargetApp(explicitVirtualDesktop: args.virtualDesktop)
        if suppressBorderOverlay {
            borderOverlay.detach()
            attachedWindowID = nil
        }

        let remoteHeldAtStart = SessionRegistry.shared.heldByRemoteUser
        if !foregroundTargetApps {
            focusGuard.start()
            if remoteHeldAtStart || SessionRegistry.shared.pausedByUser {
                focusGuard.setSuspended(true)
            }
        } else {
            focusGuard.stop()
        }

        VirtualDesktopClickRipple.shared.confinementAppKitBounds = nil
        DaemonCursor.shared.confinementAppKitBounds = nil
        configureCursorEffects()

        if !args.apps.isEmpty && !remoteHeldAtStart {
            if canForegroundTargetApp {
                let gate = foregroundGate(since: SessionRegistry.shared.takeoverGeneration)
                for app in args.apps {
                    guard gate() else { break }
                    await appLauncher.activateOrLaunchAppOnPhysicalScreen(named: app, shouldContinue: gate)
                }
            } else {
                await appLauncher.launchAppsInBackgroundIfNeeded(named: args.apps)
            }
        }
    }

    /// Synchronizes remote Comma screen-panel Control state with revision caches and overlays.
    public func syncRemoteUserHold(_ held: Bool) {
        if !foregroundTargetApps {
            focusGuard.setSuspended(held || SessionRegistry.shared.pausedByUser)
        }
        Self.syncCursorSuspension()
        BackgroundClickPrimerCache.shared.invalidate()
        ComputerUseRevisionStore.shared.clear()
        if held {
            borderOverlay.detach()
            attachedWindowID = nil
        }
    }

    /// Enables click ripples for the active session and keeps the cursor unified
    /// with Quick Control Computer's clean pointer style (no `Comma AI` badge).
    private func configureCursorEffects() {
        Self.syncCursorSuspension()
        DaemonCursor.shared.emitClickRipples = true
        DaemonCursor.shared.onPoseApplied = nil
        VirtualDesktopClickRipple.shared.hideCursorBadge()
    }

    /// The agent cursor and its effects show only while the user neither paused the agent here nor holds control in
    /// Comma: one rule for start, pause, takeover and their ends in any order.
    static func syncCursorSuspension() {
        DaemonCursor.shared.setSuspended(SessionRegistry.shared.isPausedByUser)
    }

    /// A remote takeover or its end, on the main queue: the active session updates its UI; a session still starting
    /// (not active yet) still gets its cursor hidden or shown.
    public static func applyRemoteUserHold() {
        let registry = SessionRegistry.shared
        registry.syncIdleTimerForHoldState()
        if let runtime = registry.active as? BackgroundModeRuntime {
            runtime.syncRemoteUserHold(registry.heldByRemoteUser)
        } else {
            syncCursorSuspension()
        }
    }

    public func deactivate() {
        isDeactivated = true
        focusGuard.stop()
        BackgroundClickPrimerCache.shared.invalidate()
        ComputerUseSnapshotStore.invalidateAll()
        ComputerUseRevisionStore.shared.clear()
        DaemonCursor.shared.emitClickRipples = false
        DaemonCursor.shared.onPoseApplied = nil
        DaemonCursor.shared.tearDown()
        appLauncher.stop()
        borderOverlay.detach()
        attachedWindowID = nil
        suppressBorderOverlay = false
        foregroundTargetApps = false
    }

    public func recordThinking(_ text: String) {}

    public func dispatch(args: [String]) async -> DaemonResponse {
        // Taken once, before anything is read, and handed to the action: a takeover from here on ends it.
        let takeoverGeneration = SessionRegistry.shared.takeoverGeneration
        let interruption = ComputerUseAction.interruptionCheck(since: takeoverGeneration)
        if isDeactivated || SessionRegistry.shared.stoppedByUser {
            return .failure(SessionRegistry.stoppedByUserMessage)
        }
        if SessionRegistry.shared.isPausedByUser {
            return .failure(SessionRegistry.shared.currentPauseMessage)
        }
        let dispatchStartUptime = ProcessInfo.processInfo.systemUptime
        do {
            let (command, options) = try ComputerUseCLI.parseWithOptions(arguments: args)
            switch command {
            case .listApps, .permissions: break
            default: try ScreenAccess.requireUnlocked()
            }
            let preSnapshot = snapshotID(of: command).flatMap { try? ComputerUseSnapshotStore.loadMetadata(snapshotID: $0) }
            let guardedActionPID: pid_t? = {
                guard !foregroundTargetApps else { return nil }
                if let pid = preSnapshot?.pid, pid > 0 { return pid }
                if case let .getAppState(app, _) = command {
                    let selfPID = getpid()
                    let running = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != selfPID }
                    return AppIdentifierMatcher.runningApplication(matching: app, in: running)?.processIdentifier
                }
                return nil
            }()
            if let guardedActionPID {
                focusGuard.beginGuard(pid: guardedActionPID)
            }
            defer {
                if let guardedActionPID {
                    focusGuard.endGuard(pid: guardedActionPID)
                }
            }
            if let preSnapshot {
                VirtualDesktopClickRipple.shared.confinementAppKitBounds = nil
                DaemonCursor.shared.confinementAppKitBounds = nil
                attachBorder(for: CGWindowID(preSnapshot.windowID), reason: "pre-action")
            } else if let preSnapshotID = snapshotID(of: command) {
                backgroundBorderLogger.warning(
                    "pre-action lookup skipped: snapshot \(preSnapshotID, privacy: .public) did not resolve to a CGWindowID"
                )
            }
            let output = try await execute(
                command: command, options: options, takeoverGeneration: takeoverGeneration, interruption: interruption
            )
            let execEndUptime = ProcessInfo.processInfo.systemUptime
            if isDeactivated || SessionRegistry.shared.stoppedByUser {
                return .failure(SessionRegistry.stoppedByUserMessage)
            }
            if SessionRegistry.shared.isPausedByUser {
                return .failure(SessionRegistry.shared.currentPauseMessage)
            }
            if let post = output.metadata {
                if !foregroundTargetApps, post.pid > 0, post.pid != guardedActionPID {
                    focusGuard.extendGuard(pid: post.pid, tailSeconds: BackgroundFocusGuardPolicy.defaultActionTailSeconds)
                }
                VirtualDesktopClickRipple.shared.confinementAppKitBounds = nil
                DaemonCursor.shared.confinementAppKitBounds = nil
                attachBorder(for: CGWindowID(post.windowID), reason: "post-action")
                if !SessionRegistry.shared.isPausedByUser {
                    DaemonCursor.shared.ensureVisibleInWindow(
                        number: post.windowID,
                        layer: post.windowLayer ?? 0,
                        frame: post.windowFrame.cgRect,
                        flyIn: !suppressBorderOverlay
                    )
                }
            }
            let totalMs = Int(((ProcessInfo.processInfo.systemUptime - dispatchStartUptime) * 1000).rounded())
            let execMs = Int(((execEndUptime - dispatchStartUptime) * 1000).rounded())
            backgroundBorderLogger.debug(
                "dispatch timing: exec_ms=\(execMs, privacy: .public) total_ms=\(totalMs, privacy: .public)"
            )
            return .success(
                output.text,
                screenshotPath: output.metadata?.screenshotPath,
                screenshotWidth: output.metadata?.screenshotSize.map { Int($0.width) },
                screenshotHeight: output.metadata?.screenshotSize.map { Int($0.height) }
            )
        } catch let error as ComputerUseError {
            return error.daemonResponse
        } catch {
            return .failure("\(error)")
        }
    }

    // MARK: - Action dispatch

    public nonisolated static func shouldShowCursorBeforeGetAppState(
        virtualDesktopActive: Bool = false, isDeactivated: Bool, interrupted: Bool,
        pausedOrStopped: Bool, wantsScreenshot: Bool, hasScreenRecording: Bool
    ) -> Bool {
        !virtualDesktopActive && !isDeactivated && !interrupted && !pausedOrStopped && (!wantsScreenshot || hasScreenRecording)
    }

    private func execute(
        command: ComputerUseCLICommand,
        options: ComputerUseOutputOptions = .init(),
        takeoverGeneration: UInt64,
        interruption: @escaping ComputerUseAction.Interruption
    ) async throws -> ComputerUseCommandOutput {
        switch command {
        case .listApps:
            return ComputerUseAction.listApps()
        case let .getAppState(app, title):
            if canForegroundTargetApp {
                await appLauncher.activateOrLaunchAppOnPhysicalScreen(
                    named: app,
                    preferredWindowTitle: title,
                    shouldContinue: foregroundGate(since: takeoverGeneration)
                )
            } else {
                await appLauncher.launchAppInBackgroundIfNeeded(named: app)
            }
            if isDeactivated || SessionRegistry.shared.stoppedByUser {
                throw ComputerUseError.stoppedByUser
            }
            if SessionRegistry.shared.isPausedByUser {
                throw ComputerUseError.pausedByUser(SessionRegistry.shared.currentPauseMessage)
            }
            if Self.shouldShowCursorBeforeGetAppState(
                isDeactivated: isDeactivated,
                interrupted: interruption() != nil,
                pausedOrStopped: SessionRegistry.shared.stoppedByUser || SessionRegistry.shared.isPausedByUser,
                wantsScreenshot: options.screenshot != false,
                hasScreenRecording: CGPreflightScreenCaptureAccess()
            ), let preview = ComputerUseCore.resolveTargetWindowPreview(appIdentifier: app, titleSubstring: title),
               interruption() == nil, !isDeactivated, !SessionRegistry.shared.stoppedByUser, !SessionRegistry.shared.isPausedByUser
            {
                VirtualDesktopClickRipple.shared.confinementAppKitBounds = nil
                DaemonCursor.shared.confinementAppKitBounds = nil
                DaemonCursor.shared.ensureVisibleInWindow(
                    number: preview.windowID, layer: preview.windowLayer, frame: preview.windowFrame, flyIn: !suppressBorderOverlay
                )
            }
            return try ComputerUseAction.getAppState(
                appIdentifier: app,
                windowTitle: title,
                options: options
            )
        case let .click(snapshotID, elementIndex, x, y, button, clicks, modifiers):
            return try ComputerUseAction.click(
                snapshotID: snapshotID,
                elementIndex: elementIndex,
                x: x,
                y: y,
                button: button,
                clicks: clicks,
                modifiers: modifiers,
                options: options,
                interruption: interruption
            )
        case let .hover(snapshotID, elementIndex, x, y):
            return try ComputerUseAction.hover(
                snapshotID: snapshotID,
                elementIndex: elementIndex,
                x: x,
                y: y,
                options: options,
                interruption: interruption
            )
        case let .typeText(snapshotID, text, elementIndex):
            return try ComputerUseAction.typeText(
                snapshotID: snapshotID,
                text: text,
                elementIndex: elementIndex,
                options: options
            )
        case let .setValue(snapshotID, elementIndex, value):
            return try ComputerUseAction.setValue(
                snapshotID: snapshotID,
                elementIndex: elementIndex,
                value: value,
                options: options
            )
        case let .pressKey(snapshotID, key):
            return try ComputerUseAction.pressKey(
                snapshotID: snapshotID,
                key: key,
                options: options
            )
        case let .pressGlobalKey(key):
            return try ComputerUseAction.pressGlobalKey(key, takeoverGeneration: takeoverGeneration, interruption: interruption)
        case let .pointToAsk(op, snapshotID, elementIndex, x, y, w, h, text):
            return try await ComputerUseAction.pointToAsk(
                op: op,
                snapshotID: snapshotID,
                elementIndex: elementIndex,
                x: x,
                y: y,
                w: w,
                h: h,
                text: text,
                interruption: interruption
            )
        case let .scroll(snapshotID, elementIndex, x, y, direction, pages):
            return try ComputerUseAction.scroll(
                snapshotID: snapshotID,
                elementIndex: elementIndex,
                x: x,
                y: y,
                direction: direction,
                pages: pages,
                options: options,
                interruption: interruption
            )
        case let .performSecondaryAction(snapshotID, elementIndex, action):
            return try ComputerUseAction.performSecondaryAction(
                snapshotID: snapshotID,
                elementIndex: elementIndex,
                action: action,
                options: options,
                interruption: interruption
            )
        case let .drag(snapshotID, fromX, fromY, toX, toY):
            return try ComputerUseAction.drag(
                snapshotID: snapshotID,
                fromX: fromX,
                fromY: fromY,
                toX: toX,
                toY: toY,
                options: options,
                interruption: interruption
            )
        case let .actions(snapshotID, steps):
            return try ComputerUseAction.actions(
                snapshotID: snapshotID,
                steps: steps,
                options: options,
                shouldAbort: { [weak self] in
                    (self?.isDeactivated ?? true) || SessionRegistry.shared.isInterruptedByUser
                },
                interruption: interruption
            )
        case let .permissions(permAction):
            if permAction == .status {
                return ComputerUseCommandOutput(
                    text: SessionRegistry.shared.permissionsStatusJSON()
                )
            }
            guard let bridge = DaemonPermissionBridge.shared else {
                throw ComputerUseError.invalidArgument(
                    "permission authorization UI is unavailable in this host"
                )
            }
            let head = bridge.showAuthorizationUI()
            let tail = "Poll status with: ComputerUse permissions status"
            return ComputerUseCommandOutput(text: "\(head)\n\(tail)")
        }
    }

    // MARK: - Border lifecycle

    private func attachBorder(for windowID: CGWindowID, reason: String) {
        guard !suppressBorderOverlay else {
            borderOverlay.detach()
            attachedWindowID = nil
            return
        }
        if windowID != attachedWindowID {
            let previousWindowID = attachedWindowID.map(String.init) ?? "none"
            backgroundBorderLogger.info(
                "border switch (\(reason, privacy: .public)): \(previousWindowID, privacy: .public) -> \(windowID, privacy: .public)"
            )
        }
        attachedWindowID = windowID
        borderOverlay.attach(toCGWindow: windowID, clipToBounds: nil)
    }

    private func snapshotID(of command: ComputerUseCLICommand) -> String? {
        switch command {
        case let .click(id, _, _, _, _, _, _),
             let .hover(id, _, _, _),
             let .typeText(id, _, _),
             let .setValue(id, _, _),
             let .pressKey(id, _),
             let .scroll(id, _, _, _, _, _),
             let .performSecondaryAction(id, _, _),
             let .drag(id, _, _, _, _),
             let .actions(id, _):
            id
        case let .pointToAsk(_, id, _, _, _, _, _, _):
            id
        case .listApps, .getAppState, .pressGlobalKey, .permissions:
            nil
        }
    }
}
