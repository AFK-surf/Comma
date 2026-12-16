import AppKit
import CoreGraphics
import CUShared
import Foundation
import OSLog

private let backgroundBorderLogger = Logger(
    subsystem: "surf.comma.CommaComputerUse",
    category: "BackgroundModeRuntime"
)

/// Default Computer Use runtime: runs target app windows on an isolated
/// secondary virtual desktop (`CGVirtualDisplay`) with live AI cursor overlay,
/// `ScreenCaptureKit` preview streaming, and the macOS Notch Dynamic Island HUD.
@MainActor
public final class BackgroundModeRuntime: ModeRuntime {
    private let borderOverlay: BorderOverlay
    private let virtualDesktop: VirtualDesktopManager
    private let stream: VirtualDesktopStream?
    private let notchController: NotchOverlayController?
    private var attachedWindowID: CGWindowID?
    /// A session asked to work on the person's own screens (Quick Control Computer): no glow around its windows.
    private var suppressBorderOverlay = false
    /// Whether target apps should be brought to the foreground on the physical screen (`virtual_desktop: false`).
    private var foregroundTargetApps = false
    private var preferencesWatcher: DispatchSourceFileSystemObject?
    private var preferencesWatcherFD: Int32 = -1
    private var screenParametersObserver: NSObjectProtocol?
    private var isDeactivated = false
    /// Windows brought back to the physical screen during a local Notch/Viewer
    /// pause so local Resume can re-isolate surviving windows onto the virtual desktop.
    private var pausedWindowTargets: [MigratedWindowRecord] = []

    public init() {
        borderOverlay = BorderOverlay()
        virtualDesktop = VirtualDesktopManager()
        if #available(macOS 14.0, *) {
            stream = VirtualDesktopStream()
            notchController = NotchOverlayController()
        } else {
            stream = nil
            notchController = nil
        }
    }

    public static func shouldUseVirtualDesktop(
        explicit: Bool?,
        preferenceURL: URL = ComputerUsePreferences.preferencesURL
    ) -> Bool {
        explicit ?? ComputerUsePreferences.showInNotch(from: preferenceURL)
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
        let useVirtualDesktop = Self.shouldUseVirtualDesktop(explicit: args.virtualDesktop)
        let sessionTitle = args.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let taskTitle = (sessionTitle?.isEmpty == false) ? sessionTitle : nil
        let activeApp = args.apps.first

        let remoteHeldAtStart = SessionRegistry.shared.heldByRemoteUser
        guard useVirtualDesktop else {
            // A cursor left confined by an earlier virtual-desktop session would stay hidden on the physical screen.
            VirtualDesktopClickRipple.shared.confinementAppKitBounds = nil
            DaemonCursor.shared.confinementAppKitBounds = nil
            configureCursorEffects()
            if !args.apps.isEmpty && !remoteHeldAtStart {
                if canForegroundTargetApp {
                    let gate = foregroundGate(since: SessionRegistry.shared.takeoverGeneration)
                    for app in args.apps {
                        guard gate() else { break }
                        await virtualDesktop.activateOrLaunchAppOnPhysicalScreen(named: app, shouldContinue: gate)
                    }
                } else {
                    await virtualDesktop.launchAppsInBackgroundIfNeeded(named: args.apps)
                }
            }
            return
        }

        do {
            // If a remote Comma user already holds desktop Control at start time,
            // defer hijacking initialApps onto the virtual desktop until they return control.
            let vdID = try await virtualDesktop.start(initialApps: remoteHeldAtStart ? [] : args.apps)
            let bounds = virtualDesktop.displayBounds

            if !bounds.isEmpty {
                refreshVirtualDesktopOverlayConfinement(bounds: bounds)
                configureCursorEffects()
                DaemonCursor.shared.parkOnVirtualDesktop(displayID: vdID, bounds: bounds)
            }

            if #available(macOS 14.0, *), let stream, let notchController {
                // Thumbnail-size capture; the viewer raises it to full size while open.
                await stream.start(displayID: vdID, fps: 30)
                // Control may have changed hands while the stream started.
                Self.syncCursorSuspension()
                notchController.onRestoreWindowsRequested = { [weak self] in
                    self?.takeOverLocally()
                }
                notchController.onPauseRequested = { [weak self] in
                    self?.takeOverLocally()
                }
                notchController.onResumeRequested = { [weak self] in
                    self?.resumeLocally()
                }
                notchController.onStopRequested = { [weak self] in
                    self?.stopRequestedByUser()
                }
                notchController.show(
                    stream: stream,
                    virtualDisplayID: vdID,
                    virtualDisplayBounds: bounds,
                    taskTitle: taskTitle,
                    activeAppName: activeApp,
                    playEntrance: true
                )
                if SessionRegistry.shared.pausedByUser {
                    takeOverLocally()
                } else if SessionRegistry.shared.heldByRemoteUser {
                    notchController.setPauseState(.remoteHeld)
                }
            }
            startScreenParametersObserver()
            if args.virtualDesktop == nil {
                startPreferencesWatcher()
            }
        } catch {
            guard SessionRegistry.shared.ensurePhysicalScreenLeaseForActiveSession(for: self) else {
                throw ComputerUseError.invalidArgument("Physical screen busy with live.control")
            }
            downgradeToPlainBackground()
            backgroundBorderLogger.warning(
                "Virtual desktop unavailable, continuing in plain background mode: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Unified local takeover (triggered from Notch "Pause" or Viewer "Bring Windows Here"):
    /// pauses the agent non-destructively, invalidates all pre-takeover snapshots, restores
    /// migrated windows onto the physical screen, and closes the floating read-only viewer
    /// so it never covers the windows the user just brought back.
    public func takeOverLocally() {
        let targets = virtualDesktop.currentMigratedTargets()
        if !targets.isEmpty {
            pausedWindowTargets = targets
        }
        _ = SessionRegistry.shared.pauseByUser(self)
        Self.syncCursorSuspension()
        ComputerUseSnapshotStore.invalidateAll()
        ComputerUseRevisionStore.shared.clear()
        _ = virtualDesktop.restoreAllWindows()
        borderOverlay.detach()
        attachedWindowID = nil
        if #available(macOS 14.0, *) {
            notchController?.closeViewer()
            notchController?.setPauseState(.localPaused)
        }
    }

    /// Local Resume from the Notch or Viewer: clears local pause, invalidates snapshots
    /// created before/during pause, and immediately re-isolates surviving windows back onto
    /// the virtual desktop without stealing foreground focus.
    public func resumeLocally() {
        guard SessionRegistry.shared.resumeByUser(self) else { return }
        Self.syncCursorSuspension()
        ComputerUseSnapshotStore.invalidateAll()
        ComputerUseRevisionStore.shared.clear()
        if SessionRegistry.shared.heldByRemoteUser {
            if #available(macOS 14.0, *) {
                notchController?.setPauseState(.remoteHeld)
            }
            return
        }
        let targets = pausedWindowTargets
        pausedWindowTargets.removeAll()
        if virtualDesktop.isActive, !targets.isEmpty {
            _ = virtualDesktop.remigrateWindows(targets)
        }
        if #available(macOS 14.0, *) {
            notchController?.setPauseState(.resumedWaiting)
        }
    }

    /// Synchronizes remote Comma screen-panel Control state with revision caches and Notch UI.
    /// Does NOT restore windows to the physical screen (remote user drives them via the stream).
    public func syncRemoteUserHold(_ held: Bool) {
        Self.syncCursorSuspension()
        BackgroundClickPrimerCache.shared.invalidate()
        ComputerUseRevisionStore.shared.clear()
        if held {
            borderOverlay.detach()
            attachedWindowID = nil
            if #available(macOS 14.0, *), !SessionRegistry.shared.pausedByUser {
                notchController?.setPauseState(.remoteHeld)
            }
        } else {
            if #available(macOS 14.0, *) {
                if SessionRegistry.shared.pausedByUser {
                    notchController?.setPauseState(.localPaused)
                } else {
                    notchController?.setPauseState(.resumedWaiting)
                }
            }
        }
    }

    /// "Stop" in the island: end this session through the registry, so the
    /// daemon's session state, the windows on the virtual desktop and the UI
    /// all end together.
    private func stopRequestedByUser() {
        if !SessionRegistry.shared.stopByUser(self) {
            // Not (or no longer) the registered session: still clean up its UI
            // and virtual desktop. `deactivate` is idempotent.
            deactivate()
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

    /// Pure decision for whether the AI cursor & effects should be confined to
    /// the isolated virtual display for a given target window frame.
    ///
    /// Returns `false` when operating on a physical-screen window (plain background
    /// mode, after "Bring Windows Here", or when a window stayed on a physical screen)
    /// so virtual-display confinement never hides the pointer on physical displays.
    internal nonisolated static func shouldConfineCursorToVirtualDesktop(
        virtualDesktopActive: Bool,
        virtualDisplayBounds: CGRect,
        targetWindowFrame: CGRect?
    ) -> Bool {
        guard virtualDesktopActive, !virtualDisplayBounds.isEmpty else {
            return false
        }
        guard let targetWindowFrame, !targetWindowFrame.isEmpty else {
            return true
        }
        return VirtualDesktopLayout.isFrame(targetWindowFrame, inside: virtualDisplayBounds)
    }

    private static func liveCGWindowBounds(for windowID: CGWindowID, fallback: CGRect) -> CGRect {
        guard windowID != 0,
              let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let row = info.first,
              let dict = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dict),
              !rect.isEmpty
        else {
            return fallback
        }
        return rect
    }

    /// Turns off the virtual desktop and Notch island while keeping the session
    /// active in plain background mode (windows return to the main screen).
    private func downgradeToPlainBackground(forDeactivation: Bool = false) {
        stopPreferencesWatcher()
        stopScreenParametersObserver()
        if #available(macOS 14.0, *) {
            notchController?.onStopRequested = nil
            notchController?.onPauseRequested = nil
            notchController?.onResumeRequested = nil
            notchController?.onRestoreWindowsRequested = nil
            notchController?.tearDown()
            stream?.stopSync()
        }
        DaemonCursor.shared.emitClickRipples = false
        DaemonCursor.shared.onPoseApplied = nil
        DaemonCursor.shared.tearDown()
        virtualDesktop.stop()
        if !forDeactivation {
            guard SessionRegistry.shared.ensurePhysicalScreenLeaseForActiveSession(for: self) else {
                SessionRegistry.shared.deactivateIfActive()
                return
            }
            configureCursorEffects()
        }
    }

    private func startScreenParametersObserver() {
        stopScreenParametersObserver()
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    private func stopScreenParametersObserver() {
        if let obs = screenParametersObserver {
            NotificationCenter.default.removeObserver(obs)
            screenParametersObserver = nil
        }
    }

    private func refreshVirtualDesktopOverlayConfinement(bounds: CGRect) {
        let appKitBounds = bounds.isEmpty ? nil : VirtualDesktopClickRipple.appKitRect(fromScreenRect: bounds)
        VirtualDesktopClickRipple.shared.confinementAppKitBounds = appKitBounds
        DaemonCursor.shared.confinementAppKitBounds = appKitBounds
    }

    private func handleScreenParametersChanged() {
        guard virtualDesktop.isActive else { return }
        switch virtualDesktop.handleScreenParametersChanged() {
        case .shouldDowngrade:
            backgroundBorderLogger.notice("Display topology changed; downgrading virtual desktop to plain background mode")
            downgradeToPlainBackground()
        case let .updated(bounds):
            refreshVirtualDesktopOverlayConfinement(bounds: bounds)
            if let attachedWindowID {
                attachBorder(for: attachedWindowID, reason: "screen-params")
            }
            if #available(macOS 14.0, *) {
                notchController?.handleScreenParametersChanged(
                    virtualDisplayID: virtualDesktop.displayID,
                    virtualDisplayBounds: bounds
                )
            }
        case .unchanged:
            // Primary display height or arrangement changes shift Quartz->AppKit Y coordinates
            // even when the virtual display's own Quartz rect stayed unchanged; always refresh
            // AppKit confinement bounds and border placement on screen-parameter changes.
            let bounds = virtualDesktop.displayBounds
            refreshVirtualDesktopOverlayConfinement(bounds: bounds)
            if let attachedWindowID {
                attachBorder(for: attachedWindowID, reason: "screen-params")
            }
            if #available(macOS 14.0, *) {
                notchController?.handleScreenParametersChanged(
                    virtualDisplayID: virtualDesktop.displayID,
                    virtualDisplayBounds: bounds
                )
            }
        }
    }

    private func startPreferencesWatcher() {
        stopPreferencesWatcher()
        let dirURL = ComputerUsePreferences.preferencesURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let fd = open(dirURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.virtualDesktop.isActive else { return }
                if !ComputerUsePreferences.showInNotch() {
                    self.downgradeToPlainBackground()
                }
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        preferencesWatcherFD = fd
        preferencesWatcher = source
        source.resume()
    }

    private func stopPreferencesWatcher() {
        if let watcher = preferencesWatcher {
            preferencesWatcher = nil
            preferencesWatcherFD = -1
            watcher.cancel()
        } else if preferencesWatcherFD >= 0 {
            close(preferencesWatcherFD)
            preferencesWatcherFD = -1
        }
    }

    public func deactivate() {
        isDeactivated = true
        pausedWindowTargets.removeAll()
        BackgroundClickPrimerCache.shared.invalidate()
        ComputerUseSnapshotStore.invalidateAll()
        ComputerUseRevisionStore.shared.clear()
        downgradeToPlainBackground(forDeactivation: true)
        borderOverlay.detach()
        attachedWindowID = nil
        suppressBorderOverlay = false
        foregroundTargetApps = false
    }

    public func recordThinking(_ text: String) {
        if #available(macOS 14.0, *) {
            notchController?.recordStatus(text)
        }
    }

    /// Resolves the snapshot output after migrating or resizing a window during
    /// virtual-desktop isolation. Never returns the stale pre-migration snapshot ID
    /// when recapture fails: callers must re-query `get_app_state` rather than reusing
    /// outdated pre-migration bounds.
    internal static func resolvePostMigrationOutput(
        appName: String,
        windowTitle: String,
        insideVirtualDesktop: Bool = true,
        recapture: () throws -> ComputerUseCommandOutput
    ) throws -> ComputerUseCommandOutput {
        do {
            let refreshed = try recapture()
            if refreshed.metadata != nil {
                return refreshed
            }
            backgroundBorderLogger.warning(
                "Post-migration recapture for \(appName, privacy: .public) (\"\(windowTitle, privacy: .public)\") returned no snapshot metadata"
            )
        } catch ComputerUseError.screenRecordingPermissionRequired {
            throw ComputerUseError.screenRecordingPermissionRequired
        } catch ComputerUseError.screenLocked {
            throw ComputerUseError.screenLocked
        } catch {
            backgroundBorderLogger.warning(
                "Post-migration recapture failed for \(appName, privacy: .public) (\"\(windowTitle, privacy: .public)\"): \(error.localizedDescription, privacy: .public)"
            )
        }
        let changeSummary = insideVirtualDesktop
            ? "moved \(appName) onto the virtual desktop"
            : "changed \(appName)'s window geometry"
        return ComputerUseCommandOutput(
            text: "Action succeeded and \(changeSummary), but re-capturing its updated state failed; call get_app_state before the next coordinate action.",
            metadata: nil
        )
    }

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
        if #available(macOS 14.0, *) {
            notchController?.markAgentActive()
        }
        if virtualDesktop.isActive, preferencesWatcher != nil, !ComputerUsePreferences.showInNotch() {
            downgradeToPlainBackground()
        }
        let dispatchGeneration = virtualDesktop.currentSessionGeneration
        let dispatchEpoch = virtualDesktop.migrationEpoch
        do {
            let (command, options) = try ComputerUseCLI.parseWithOptions(arguments: args)
            switch command {
            case .listApps, .permissions: break
            default: try ScreenAccess.requireUnlocked()
            }
            let preSnapshot = snapshotID(of: command).flatMap { try? ComputerUseSnapshotStore.loadMetadata(snapshotID: $0) }
            if #available(macOS 14.0, *) {
                recordCommandSummaryIfNeeded(command, preSnapshot: preSnapshot)
            }
            if let preSnapshot {
                let liveFrame = Self.liveCGWindowBounds(
                    for: CGWindowID(preSnapshot.windowID),
                    fallback: preSnapshot.windowFrame.cgRect
                )
                if Self.shouldConfineCursorToVirtualDesktop(
                    virtualDesktopActive: virtualDesktop.isActive,
                    virtualDisplayBounds: virtualDesktop.displayBounds,
                    targetWindowFrame: liveFrame
                ) {
                    refreshVirtualDesktopOverlayConfinement(bounds: virtualDesktop.displayBounds)
                } else {
                    VirtualDesktopClickRipple.shared.confinementAppKitBounds = nil
                    DaemonCursor.shared.confinementAppKitBounds = nil
                }
                attachBorder(for: CGWindowID(preSnapshot.windowID), reason: "pre-action")
            } else if let preSnapshotID = snapshotID(of: command) {
                backgroundBorderLogger.warning(
                    "pre-action lookup skipped: snapshot \(preSnapshotID, privacy: .public) did not resolve to a CGWindowID"
                )
            }
            var output = try await execute(
                command: command, options: options, takeoverGeneration: takeoverGeneration, interruption: interruption
            )
            if isDeactivated || SessionRegistry.shared.stoppedByUser {
                return .failure(SessionRegistry.stoppedByUserMessage)
            }
            if SessionRegistry.shared.isPausedByUser {
                return .failure(SessionRegistry.shared.currentPauseMessage)
            }
            if var post = output.metadata {
                let epochUnchanged = virtualDesktop.currentSessionGeneration == dispatchGeneration
                    && virtualDesktop.migrationEpoch == dispatchEpoch
                var recaptureFailed = false
                if virtualDesktop.isActive,
                   epochUnchanged,
                   !VirtualDesktopLayout.isFrame(post.windowFrame.cgRect, inside: virtualDesktop.displayBounds)
                {
                    let outcome = virtualDesktop.ensureWindowIDOnVirtualDesktop(
                        pid: post.pid,
                        windowID: CGWindowID(post.windowID),
                        windowTitle: post.windowTitle,
                        snapshotFrame: post.windowFrame.cgRect
                    )
                    if case let .geometryChanged(insideVirtualDesktop) = outcome {
                        output = try Self.resolvePostMigrationOutput(
                            appName: post.appName,
                            windowTitle: post.windowTitle,
                            insideVirtualDesktop: insideVirtualDesktop
                        ) {
                            try ComputerUseAction.recaptureMigratedSnapshot(
                                matching: post,
                                forceFull: options.full,
                                includeHelp: options.includeHelp
                            )
                        }
                        if let refreshedMeta = output.metadata {
                            post = refreshedMeta
                        } else {
                            recaptureFailed = true
                        }
                    }
                }
                if recaptureFailed {
                    borderOverlay.detach()
                    attachedWindowID = nil
                } else {
                    if Self.shouldConfineCursorToVirtualDesktop(
                        virtualDesktopActive: virtualDesktop.isActive,
                        virtualDisplayBounds: virtualDesktop.displayBounds,
                        targetWindowFrame: post.windowFrame.cgRect
                    ) {
                        refreshVirtualDesktopOverlayConfinement(bounds: virtualDesktop.displayBounds)
                    } else {
                        VirtualDesktopClickRipple.shared.confinementAppKitBounds = nil
                        DaemonCursor.shared.confinementAppKitBounds = nil
                    }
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
                if #available(macOS 14.0, *) {
                    notchController?.setActiveApp(post.appName)
                }
            }
            // Ordinary background actions (click/type/scroll/drag) stay non-activating by
            // construction via `BackgroundSkyLight.focusWithoutRaise` (without 0x02 defocus)
            // and `SLEventPostToPid`. Do NOT heuristically restore focus at the end of
            // `dispatch`: macOS cannot distinguish a user intentionally switching to the
            // target app from the app self-activating during a multi-second action, so
            // automatic focus restoration is scoped strictly to explicit lifecycle operations
            // inside `VirtualDesktopManager` (launch, unhide, unminimize, synchronous migrate).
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

    /// Pure guard: Point to Ask overlays live on the physical display and cannot
    /// be driven while the session is isolated on a virtual desktop.
    public nonisolated static func validatePointToAskMode(virtualDesktopActive: Bool) throws {
        if virtualDesktopActive {
            throw ComputerUseError.invalidArgument(
                "point_to_ask requires physical-screen mode (virtual_desktop: false); Point to Ask overlays render on the physical screen and are unavailable while virtual_desktop is active."
            )
        }
    }

    public nonisolated static func shouldShowCursorBeforeGetAppState(
        virtualDesktopActive: Bool, isDeactivated: Bool, interrupted: Bool,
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
            if virtualDesktop.isActive {
                await virtualDesktop.ensureAppsOnVirtualDesktop(
                    named: [app],
                    preferredWindowTitle: title,
                    allowLaunch: true
                )
            } else if canForegroundTargetApp {
                await virtualDesktop.activateOrLaunchAppOnPhysicalScreen(
                    named: app,
                    preferredWindowTitle: title,
                    shouldContinue: foregroundGate(since: takeoverGeneration)
                )
            } else {
                await virtualDesktop.launchAppInBackgroundIfNeeded(named: app)
            }
            if isDeactivated || SessionRegistry.shared.stoppedByUser {
                throw ComputerUseError.stoppedByUser
            }
            if SessionRegistry.shared.isPausedByUser {
                throw ComputerUseError.pausedByUser(SessionRegistry.shared.currentPauseMessage)
            }
            if Self.shouldShowCursorBeforeGetAppState(
                virtualDesktopActive: virtualDesktop.isActive, isDeactivated: isDeactivated,
                interrupted: interruption() != nil, pausedOrStopped: SessionRegistry.shared.stoppedByUser || SessionRegistry.shared.isPausedByUser,
                wantsScreenshot: options.screenshot != false, hasScreenRecording: CGPreflightScreenCaptureAccess()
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
            try Self.validatePointToAskMode(virtualDesktopActive: virtualDesktop.isActive)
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

    /// Puts the action about to run on the island's status line, named from
    /// the snapshot it acts on (element title or role, and app).
    @available(macOS 14.0, *)
    private func recordCommandSummaryIfNeeded(
        _ command: ComputerUseCLICommand,
        preSnapshot: ComputerUseSnapshotMetadata?
    ) {
        guard let notchController else { return }
        var target = preSnapshot.map(NotchActivityText.Target.init(metadata:))
        if case let .getAppState(app, _) = command {
            if let name = AppIdentifierMatcher.runningApplication(
                matching: app,
                in: NSWorkspace.shared.runningApplications
            )?.localizedName {
                // The agent may name the app by bundle id or English bundle stem; show its display name.
                target = NotchActivityText.Target(appName: name, elements: [])
            }
        }
        guard let line = NotchActivityText.describe(command, target: target) else { return }
        notchController.recordStatus(line, appName: target?.appName)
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
        let clipBounds = (virtualDesktop.isActive && !virtualDesktop.displayBounds.isEmpty)
            ? virtualDesktop.displayBounds
            : nil
        borderOverlay.attach(toCGWindow: windowID, clipToBounds: clipBounds)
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
