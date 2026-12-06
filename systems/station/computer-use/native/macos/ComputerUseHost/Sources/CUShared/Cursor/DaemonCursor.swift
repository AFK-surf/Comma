import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// The single, long-lived overlay cursor owned by the daemon.
///
/// State model mirrors demo/mouse-pose-demo.js:
/// - Pose is stored as AppKit screen point (for panel placement) plus a
///   canvas-style heading (y-down CCW). The view applies
///   `canvasTheta + cursorBaseRotation` as its rotation, so at rest
///   (`canvasTheta == cursorDockHeading`) the sprite is un-rotated.
/// - The bezier planner works in canvas coords; we flip y once at the
///   boundary when building the plan and once when mapping samples back
///   onto the AppKit screen.
@MainActor
public final class DaemonCursor {
    public static let shared = DaemonCursor()

    private let size = CGSize(width: 160, height: 160)
    private var panel: ActionOverlayPanel?
    private var containerView: NSView?
    private var view: ActionOverlayCursorView?
    private var currentAnchor: CursorAnchor?
    private var appliedOrdering: WindowOrdering?
    private var materialized = false
    private var hiddenByConfinement = false
    private var hiddenByCaller = false

    private var poseScreen: CGPoint = .zero
    private var poseCanvasTheta: CGFloat = ActionOverlayApproachConstants.cursorDockHeading
    private var hasAnimatedApproachOnce = false
    private var stopRequested: Bool = false
    private var backgroundGlideTimer: DispatchSourceTimer?

    private let planner = ActionOverlayBezierPlanner.default

    /// Optional AppKit-space clipping rectangle (e.g. the isolated virtual display).
    /// When set, the cursor panel is clipped strictly inside these bounds so the
    /// arrow sprite never bleeds across an adjacent physical display boundary, while
    /// offsetting the inner view so the arrow hotspot remains pixel-exact.
    public var confinementAppKitBounds: CGRect? {
        didSet {
            guard materialized else { return }
            updatePanelGeometry(forScreen: poseScreen)
            if !hiddenByConfinement, !hiddenByCaller, let currentAnchor {
                applyAnchor(currentAnchor, force: true)
            }
        }
    }

    public enum WindowOrdering: Equatable, Sendable {
        case elevated(level: Int)
        case aboveWindow(number: Int, layer: Int)
    }

    /// Resolves the window level and ordering for the AI cursor panel.
    ///
    /// When confined to an isolated virtual display (`confinementAppKitBounds != nil`),
    /// the display belongs exclusively to the agent and the panel is strictly clipped
    /// inside its bounds, so we keep the cursor at `screenSaverLevel + 2` (between the
    /// click ripple at `+1` and the `Comma AI` badge at `+3`). Demoting it to layer `0`
    /// on `.window` actions would allow target app windows, sheets, popovers, and menus
    /// on the virtual desktop to bury the pointer.
    ///
    /// On physical displays (`confinementAppKitBounds == nil`), `.window` anchors stay
    /// pinned at the target window's layer immediately above that window so unrelated
    /// user foreground windows continue to occlude the background cursor naturally.
    public nonisolated static func resolvedWindowOrdering(
        for anchor: CursorAnchor,
        confinementAppKitBounds: CGRect?,
        screenSaverLevel: Int = Int(CGWindowLevelForKey(.screenSaverWindow))
    ) -> WindowOrdering {
        if let bounds = confinementAppKitBounds, !bounds.isEmpty {
            return .elevated(level: screenSaverLevel + 2)
        }
        switch anchor {
        case let .window(number, layer):
            if number > 0 {
                return .aboveWindow(number: number, layer: layer)
            }
            return .elevated(level: screenSaverLevel + 2)
        case .display:
            return .elevated(level: screenSaverLevel + 2)
        }
    }

    public struct PanelPlacement: Equatable, Sendable {
        public let panelFrame: CGRect
        public let viewOrigin: CGPoint

        public init(panelFrame: CGRect, viewOrigin: CGPoint) {
            self.panelFrame = panelFrame
            self.viewOrigin = viewOrigin
        }
    }

    /// Computes the clipped panel frame and subview origin for a cursor hotspot at
    /// `point` (AppKit screen coordinates). Returns `nil` when confined to `bounds`
    /// and the hotspot lies outside `bounds` (or leaves no visible intersection).
    public nonisolated static func panelPlacement(
        forScreen point: CGPoint,
        size: CGSize = CGSize(width: 160, height: 160),
        in bounds: CGRect? = nil
    ) -> PanelPlacement? {
        let unclipped = CGRect(
            x: point.x - size.width / 2,
            y: point.y - size.height / 2,
            width: size.width,
            height: size.height
        )
        guard let bounds, !bounds.isEmpty else {
            return PanelPlacement(panelFrame: unclipped, viewOrigin: .zero)
        }
        guard point.x >= bounds.minX - 1, point.x <= bounds.maxX + 1,
              point.y >= bounds.minY - 1, point.y <= bounds.maxY + 1
        else {
            return nil
        }
        let clipped = unclipped.intersection(bounds)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 1, clipped.height >= 1 else {
            return nil
        }
        return PanelPlacement(
            panelFrame: clipped,
            viewOrigin: CGPoint(
                x: unclipped.minX - clipped.minX,
                y: unclipped.minY - clipped.minY
            )
        )
    }

    private init() {}

    // MARK: - Public API

    public func runApproachThenAction(
        kind: ActionOverlayKind,
        target: CursorAnchor,
        fallbackScreenPoint: CGPoint,
        fallbackWindowFrame: CGRect,
        tracking: ActionOverlayTracking,
        nonBlocking: Bool = false,
        perform body: () throws -> Void
    ) throws {
        stopRequested = false
        cancelBackgroundGlide()
        _ = ActionOverlayRuntime.prepareAppKit()
        ensureMaterialized(
            target: target,
            fallbackWindowFrame: fallbackWindowFrame,
            skipBootstrapHold: nonBlocking
        )

        if nonBlocking {
            let targetScreen = tracking.resolvePlacement()?.screenPoint ?? fallbackScreenPoint
            if kind.usesApproachAnimation {
                startBackgroundGlide(to: targetScreen, target: target)
            } else {
                applyPose(screenPoint: targetScreen, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
            }
            if emitClickRipples, kind.emitsClickRipple {
                emitRipple(at: targetScreen)
            }
            try body()
            if let currentAnchor {
                applyAnchor(currentAnchor, force: false)
            }
            return
        }

        if kind.usesApproachAnimation {
            try animateApproach(
                tracking: tracking,
                fallbackTargetScreen: fallbackScreenPoint
            )
        } else {
            let target = tracking.resolvePlacement()?.screenPoint ?? fallbackScreenPoint
            applyPose(screenPoint: target, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
        }

        ActionOverlayRuntime.pump(for: ActionOverlayTiming.postApproachDwell)

        if emitClickRipples, kind.emitsClickRipple {
            emitRipple(at: poseScreen)
        }
        try body()

        if let currentAnchor {
            applyAnchor(currentAnchor, force: true)
        }
        ActionOverlayRuntime.pump(for: ActionOverlayTiming.finalHold)
    }

    public func runApproachThenDrag(
        button _: MouseButton,
        target: CursorAnchor,
        startScreenPoint: CGPoint,
        endScreenPoint: CGPoint,
        fallbackWindowFrame: CGRect,
        approachTracking: ActionOverlayTracking,
        nonBlockingApproach: Bool = false,
        onDragDown: () throws -> Void,
        onDragMove: (CGPoint, CGFloat) throws -> Void,
        onDragUp: (CGPoint) throws -> Void
    ) throws {
        stopRequested = false
        cancelBackgroundGlide()
        _ = ActionOverlayRuntime.prepareAppKit()
        ensureMaterialized(
            target: target,
            fallbackWindowFrame: fallbackWindowFrame,
            skipBootstrapHold: nonBlockingApproach
        )
        if nonBlockingApproach {
            applyPose(
                screenPoint: startScreenPoint,
                canvasTheta: ActionOverlayApproachConstants.cursorDockHeading
            )
        } else {
            try animateApproach(
                tracking: approachTracking,
                fallbackTargetScreen: startScreenPoint
            )
            ActionOverlayRuntime.pump(for: ActionOverlayTiming.postApproachDwell)
        }

        try onDragDown()

        let dragCanvasTheta = ActionOverlayApproachConstants.cursorDockHeading

        let duration = ActionOverlayTiming.dragDuration
        let step = max(ActionOverlayTiming.dragStep, 0.001)
        let startedAt = ProcessInfo.processInfo.systemUptime

        var lastPoint = startScreenPoint
        do {
            while true {
                if stopRequested {
                    stopRequested = false
                    throw Interrupted()
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                let progress = duration > 0 ? min(1, CGFloat(elapsed / duration)) : 1
                let eased = easeInOut(progress)
                let point = CGPoint(
                    x: startScreenPoint.x + (endScreenPoint.x - startScreenPoint.x) * eased,
                    y: startScreenPoint.y + (endScreenPoint.y - startScreenPoint.y) * eased
                )
                lastPoint = point

                applyPose(screenPoint: point, canvasTheta: dragCanvasTheta)

                try onDragMove(point, progress)

                if progress >= 1 {
                    break
                }

                ActionOverlayRuntime.pump(for: step)
            }
        } catch {
            // Down has fired; we MUST release the button before
            // propagating the error or the system stays in a pressed
            // state and subsequent clicks will misfire.
            try? onDragUp(lastPoint)
            throw error
        }

        try onDragUp(endScreenPoint)

        if let currentAnchor {
            applyAnchor(currentAnchor, force: true)
        }
        if !nonBlockingApproach {
            ActionOverlayRuntime.pump(for: ActionOverlayTiming.finalHold)
        }
    }

    /// Materializes and visibly parks the AI cursor at the center of the
    /// agent's virtual display so the user immediately sees the AI pointer
    /// inside the Notch preview and viewer window.
    public var emitClickRipples: Bool = false

    public func parkOnVirtualDesktop(displayID: CGDirectDisplayID, bounds: CGRect) {
        let centerAX = Point<AXScreenSpace>(x: bounds.midX, y: bounds.midY)
        let centerAppKit = appKitScreenPoint(from: centerAX).cgPoint
        ensureMaterialized(
            target: .display(screenID: displayID),
            fallbackWindowFrame: bounds
        )
        applyPose(screenPoint: centerAppKit, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
        showPanel()
    }

    public func tearDown() {
        cancelBackgroundGlide()
        emitClickRipples = false
        confinementAppKitBounds = nil
        VirtualDesktopClickRipple.shared.tearDown()
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        containerView = nil
        view = nil
        currentAnchor = nil
        appliedOrdering = nil
        materialized = false
        hiddenByConfinement = false
        hiddenByCaller = false
        hasAnimatedApproachOnce = false
        stopRequested = false
    }

    /// Thrown mid-animation when `requestStopAnimation()` was called
    /// (user intervened). Foreground callers catch this to drop the
    /// pending click without firing its CGEvent body.
    public struct Interrupted: Error {}

    /// AppKit-space (y-up, origin bottom-left) location of the cursor
    /// sprite's centre right now. Foreground mode reads this at
    /// intervention time so the pink marker gets anchored where the
    /// agent sprite actually is, including mid-animation.
    public var currentPoseAppKitScreenPoint: CGPoint {
        poseScreen
    }

    /// Ask any in-flight `runApproachThen…` call to bail out on its
    /// next frame check and throw `Interrupted`. The `body` closure
    /// does NOT fire for a stopped approach; for `runApproachThenDrag`,
    /// if the mouse button has already been pressed, the caller is
    /// responsible for posting the matching up event before rethrowing.
    public func requestStopAnimation() {
        stopRequested = true
    }

    /// Fired every time the sprite's pose changes — both during bezier
    /// animation and when `syncPose` / `applyPose` nudges it to a new
    /// place. The point is in AppKit screen space (y-up, origin at the
    /// bottom-left of the primary display, same space `applyPose` uses).
    ///
    /// Foreground mode sets this so the real system cursor follows the
    /// sprite frame-by-frame: if the user intervenes mid-animation, the
    /// hidden system cursor is already at the sprite's current position,
    /// so there's no jump between "where the sprite is" and "where the
    /// user's cursor takes over from" once the cursor un-hides.
    /// Background mode leaves it `nil`.
    public var onPoseApplied: (@Sendable (CGPoint) -> Void)?

    /// Foreground-mode helpers: let the host reposition the cursor
    /// sprite to an arbitrary screen point before an action runs.
    ///
    /// In foreground mode the daemon hides the real system cursor, so
    /// this sprite is the ONLY cursor the user sees. To avoid the
    /// bezier animation starting from yesterday's last-action endpoint
    /// (which looks teleporty after an intervention+recovery), the
    /// foreground executor calls `syncPose(toScreenPoint:)` with
    /// `CGEvent.location` just before each `runApproachThen…`, so the
    /// approach bezier always starts from where the real cursor is now.
    /// First call materializes the panel; later calls just move it.
    public func syncPose(toScreenPoint screenPoint: CGPoint) {
        ensureMaterialized(
            target: .display(screenID: CGMainDisplayID()),
            fallbackWindowFrame: .zero
        )
        applyPose(
            screenPoint: screenPoint,
            canvasTheta: ActionOverlayApproachConstants.cursorDockHeading
        )
        // Reset the "first approach" flag so the next animation starts
        // at dock-heading rather than inferring from a stale pose.
        hasAnimatedApproachOnce = false
    }

    /// Temporarily take the panel off-screen without destroying state.
    /// Foreground uses this when an intervention switches to observe
    /// mode: the user needs their real system cursor back and the pink
    /// marker overlay takes over; leaving our sprite visible alongside
    /// would double-draw.
    public func hidePanel() {
        cancelBackgroundGlide()
        hiddenByCaller = true
        appliedOrdering = nil
        panel?.orderOut(nil)
    }

    /// Inverse of `hidePanel()` — re-orders the existing panel front at
    /// the current pose. Does nothing if not materialized or currently
    /// outside `confinementAppKitBounds`.
    public func showPanel() {
        hiddenByCaller = false
        guard let panel, !hiddenByConfinement else { return }
        if let currentAnchor {
            applyAnchor(currentAnchor, force: true)
        } else {
            panel.orderFrontRegardless()
        }
    }

    // MARK: - Private

    private func cancelBackgroundGlide() {
        backgroundGlideTimer?.cancel()
        backgroundGlideTimer = nil
    }

    private func emitRipple(at screenPoint: CGPoint) {
        let rippleWin = VirtualDesktopClickRipple.shared.emit(at: screenPoint)
        if rippleWin > 0, let panel, confinementAppKitBounds == nil,
           case let .window(_, layer) = currentAnchor
        {
            panel.level = NSWindow.Level(rawValue: layer)
            panel.order(.above, relativeTo: rippleWin)
            appliedOrdering = nil
            VirtualDesktopClickRipple.shared.syncWindowAnchor(
                currentAnchor,
                cursorWindowNumber: panel.windowNumber,
                force: true
            )
            CATransaction.flush()
        }
    }

    private func startBackgroundGlide(to targetScreen: CGPoint, target: CursorAnchor) {
        cancelBackgroundGlide()
        let startCanvas = canvasPoint(fromAppKitScreen: poseScreen)
        let endCanvas = canvasPoint(fromAppKitScreen: targetScreen)
        let startHeading: CGFloat
        if hasAnimatedApproachOnce {
            startHeading = poseCanvasTheta
        } else {
            let dx = endCanvas.x - startCanvas.x
            let dy = endCanvas.y - startCanvas.y
            let distance = hypot(dx, dy)
            startHeading = distance > 120 ? atan2(dy, dx) : poseCanvasTheta
        }
        let plan = planner.buildPlan(
            startPoint: startCanvas,
            startHeading: startHeading,
            endPoint: endCanvas,
            endHeading: ActionOverlayApproachConstants.cursorDockHeading
        )
        let duration = planner.planDuration(plan)
        hasAnimatedApproachOnce = true

        guard duration > 0.016 else {
            applyAnchor(target)
            applyPose(screenPoint: targetScreen, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
            return
        }

        let startedAt = ProcessInfo.processInfo.systemUptime
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.materialized, !self.stopRequested else {
                    self?.cancelBackgroundGlide()
                    return
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                let progress = min(1, CGFloat(elapsed / duration))
                let eased = easeInOut(progress)
                let sample = self.planner.samplePlan(plan, atArcLength: eased * plan.totalLength)
                self.applyAnchor(target)
                self.applyPose(
                    screenPoint: self.screenPoint(fromCanvas: sample.point),
                    canvasTheta: sample.theta
                )
                if progress >= 1 {
                    self.cancelBackgroundGlide()
                }
            }
        }
        backgroundGlideTimer = timer
        timer.resume()
    }

    private func ensureMaterialized(
        target: CursorAnchor,
        fallbackWindowFrame: CGRect,
        skipBootstrapHold: Bool = false
    ) {
        if materialized {
            applyAnchor(target, force: true)
            return
        }

        let initialScreenPoint: CGPoint = switch target {
        case .window:
            actionOverlayBottomLeftScreenPoint(
                forWindowFrame: fallbackWindowFrame
            )
        case let .display(screenID):
            actionOverlayBottomLeftScreenPoint(forScreenID: screenID)
        }
        poseScreen = initialScreenPoint
        poseCanvasTheta = ActionOverlayApproachConstants.cursorDockHeading

        let placement = Self.panelPlacement(
            forScreen: initialScreenPoint,
            size: size,
            in: confinementAppKitBounds
        )
        let initialPanelFrame = placement?.panelFrame
            ?? CGRect(origin: panelOrigin(forScreen: initialScreenPoint), size: size)
        let initialViewOrigin = placement?.viewOrigin ?? .zero

        let container = NSView(frame: CGRect(origin: .zero, size: initialPanelFrame.size))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.layer?.isOpaque = false
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let newView = ActionOverlayCursorView(
            frame: CGRect(origin: initialViewOrigin, size: size)
        )
        newView.canvasTheta = poseCanvasTheta
        container.addSubview(newView)

        let newPanel = ActionOverlayPanel(
            contentRect: initialPanelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isReleasedWhenClosed = false
        newPanel.hidesOnDeactivate = false
        newPanel.backgroundColor = .clear
        newPanel.isOpaque = false
        newPanel.hasShadow = false
        newPanel.ignoresMouseEvents = true
        newPanel.animationBehavior = .none
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        newPanel.contentView = container

        panel = newPanel
        containerView = container
        view = newView
        hiddenByConfinement = (placement == nil)
        if !hiddenByConfinement, !hiddenByCaller {
            applyAnchor(target, force: true)
        } else {
            currentAnchor = target
            appliedOrdering = nil
        }

        newPanel.displayIfNeeded()
        CATransaction.flush()
        if !skipBootstrapHold {
            ActionOverlayRuntime.pump(for: ActionOverlayTiming.bootstrapHold)
        }

        materialized = true
    }

    private func applyAnchor(_ anchor: CursorAnchor, force: Bool = false) {
        currentAnchor = anchor
        guard let panel, !hiddenByConfinement, !hiddenByCaller else { return }
        let ordering = Self.resolvedWindowOrdering(
            for: anchor,
            confinementAppKitBounds: confinementAppKitBounds
        )
        guard force || appliedOrdering != ordering else { return }
        appliedOrdering = ordering
        switch ordering {
        case let .aboveWindow(number, layer):
            panel.level = NSWindow.Level(rawValue: layer)
            panel.order(.above, relativeTo: number)
            VirtualDesktopClickRipple.shared.syncWindowAnchor(
                anchor,
                cursorWindowNumber: panel.windowNumber,
                force: force
            )
        case let .elevated(level):
            panel.level = NSWindow.Level(rawValue: level)
            panel.orderFrontRegardless()
            VirtualDesktopClickRipple.shared.syncWindowAnchor(
                nil,
                cursorWindowNumber: panel.windowNumber,
                force: force
            )
        }
        if force {
            CATransaction.flush()
        }
    }

    private func updatePanelGeometry(forScreen screenPoint: CGPoint) {
        guard let panel, let containerView, let view else { return }
        guard let placement = Self.panelPlacement(
            forScreen: screenPoint,
            size: size,
            in: confinementAppKitBounds
        ) else {
            hiddenByConfinement = true
            appliedOrdering = nil
            panel.orderOut(nil)
            return
        }
        panel.setFrame(placement.panelFrame, display: false)
        containerView.frame = CGRect(origin: .zero, size: placement.panelFrame.size)
        view.frame = CGRect(origin: placement.viewOrigin, size: size)
        if hiddenByConfinement {
            hiddenByConfinement = false
            if !hiddenByCaller {
                if let currentAnchor {
                    applyAnchor(currentAnchor, force: true)
                } else {
                    panel.orderFrontRegardless()
                }
            }
        }
    }

    private func applyPose(screenPoint: CGPoint, canvasTheta: CGFloat) {
        guard let panel, let view else { return }
        poseScreen = screenPoint
        poseCanvasTheta = canvasTheta
        updatePanelGeometry(forScreen: screenPoint)
        view.canvasTheta = canvasTheta
        if !hiddenByConfinement {
            panel.displayIfNeeded()
        }
        onPoseApplied?(screenPoint)
        if !hiddenByConfinement {
            CATransaction.flush()
        }
    }

    private func animateApproach(
        tracking: ActionOverlayTracking,
        fallbackTargetScreen: CGPoint
    ) throws {
        let targetScreen = tracking.resolvePlacement()?.screenPoint ?? fallbackTargetScreen

        let startCanvas = canvasPoint(fromAppKitScreen: poseScreen)
        let endCanvas = canvasPoint(fromAppKitScreen: targetScreen)

        let startHeading: CGFloat
        if hasAnimatedApproachOnce {
            startHeading = poseCanvasTheta
        } else {
            let dx = endCanvas.x - startCanvas.x
            let dy = endCanvas.y - startCanvas.y
            let distance = hypot(dx, dy)
            startHeading = distance > 120 ? atan2(dy, dx) : poseCanvasTheta
        }

        let plan = planner.buildPlan(
            startPoint: startCanvas,
            startHeading: startHeading,
            endPoint: endCanvas,
            endHeading: ActionOverlayApproachConstants.cursorDockHeading
        )
        let duration = planner.planDuration(plan)

        guard duration > 0 else {
            applyPose(
                screenPoint: targetScreen,
                canvasTheta: ActionOverlayApproachConstants.cursorDockHeading
            )
            hasAnimatedApproachOnce = true
            return
        }

        let startedAt = ProcessInfo.processInfo.systemUptime
        let deadline = startedAt + duration + ActionOverlayTiming.approachSettleTimeout

        while true {
            if stopRequested {
                stopRequested = false
                throw Interrupted()
            }
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = now - startedAt
            let progress = min(1, CGFloat(elapsed / duration))
            let eased = easeInOut(progress)
            let s = eased * plan.totalLength
            let sample = planner.samplePlan(plan, atArcLength: s)
            let screenPt = screenPoint(fromCanvas: sample.point)

            if let placement = tracking.resolvePlacement() {
                applyAnchor(placement.target)
            }

            applyPose(screenPoint: screenPt, canvasTheta: sample.theta)

            if progress >= 1 || now >= deadline {
                break
            }

            ActionOverlayRuntime.pump(for: ActionOverlayTiming.approachStep)
        }

        hasAnimatedApproachOnce = true
    }

    // MARK: Coordinate helpers

    private func panelOrigin(forScreen p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - size.width / 2, y: p.y - size.height / 2)
    }

    private func canvasPoint(fromAppKitScreen p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: -p.y)
    }

    private func screenPoint(fromCanvas p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: -p.y)
    }
}

private func easeInOut(_ t: CGFloat) -> CGFloat {
    let x = min(max(t, 0), 1)
    return (10 * pow(x, 3)) - (15 * pow(x, 4)) + (6 * pow(x, 5))
}
