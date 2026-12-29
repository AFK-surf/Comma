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
    /// Whether the person's screens were last told the cursor is on them (`announcePresence`).
    private var announcedOnScreen = false

    private var poseScreen: CGPoint = .zero
    /// The pixel-snapped point the panel was last placed at.
    private var placedScreen: CGPoint?
    private var poseCanvasTheta: CGFloat = ActionOverlayApproachConstants.cursorDockHeading
    private var hasAnimatedApproachOnce = false
    private var stopRequested: Bool = false
    /// Effect of the action whose glide is under way, played where the cursor lands.
    private var arrivalEffect: (effect: CursorActionEffect, at: CGPoint)?
    /// The glide or drag picture under way, stepped on every frame of `driver` (120 Hz) and nothing at rest.
    private var motion = CursorMotion(at: .zero)
    private var motionAnchor: CursorAnchor?
    private var lastFrameTime: CFTimeInterval = 0
    private var activeCAGlide = false
    internal private(set) var debugPanelResizeCount = 0
    internal private(set) var lastAppliedSharingType: NSWindow.SharingType = .readOnly
    internal var clock: () -> CFTimeInterval = { CACurrentMediaTime() }
    private var dragTrail: CursorDragTrail?
    private lazy var driver = CursorFrameDriver { [weak self] in self?.frame() }

    private let planner = ActionOverlayBezierPlanner.default

    /// Ownership token claimed by LiveControl while it drives the shared cursor; cleared whenever
    /// another cursor path takes over or tears the cursor down.
    public var ownerToken: UUID? {
        didSet {
            guard (oldValue == nil) != (ownerToken == nil) else { return }
            lastAppliedSharingType = overlaySharingType
            panel?.sharingType = overlaySharingType
            VirtualDesktopClickRipple.shared.updateSharingType(overlaySharingType)
        }
    }

    var overlaySharingType: NSWindow.SharingType { ownerToken == nil ? .readOnly : .none }

    /// Optional AppKit-space clipping rectangle (e.g. the isolated virtual display).
    /// When set, the cursor panel is clipped strictly inside these bounds so the
    /// arrow sprite never bleeds across an adjacent physical display boundary, while
    /// offsetting the inner view so the arrow hotspot remains pixel-exact.
    public var confinementAppKitBounds: CGRect? {
        didSet {
            if confinementAppKitBounds != nil { ownerToken = nil }
            defer { announcePresence() }
            guard materialized, confinementAppKitBounds != oldValue else { return }
            if activeCAGlide {
                stopCAGlide(at: currentPoseAppKitScreenPoint, canvasTheta: poseCanvasTheta)
            } else {
                placedScreen = nil
                applyPose(screenPoint: poseScreen, canvasTheta: poseCanvasTheta)
            }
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

    /// AppKit y-up half-open match aligned with AX y-down coordinates (top edge `y == maxY` belongs to the screen).
    private nonisolated static func screenContains(_ rect: CGRect, point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x < rect.maxX && point.y > rect.minY && point.y <= rect.maxY
    }

    private nonisolated static func screenContainsClosed(_ rect: CGRect, point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
    }

    /// Resolves the static transparent canvas frame covering `screenPoint` (and any glide
    /// `extraPoints`). Virtual-display sessions stay confined strictly to `confinementAppKitBounds`
    /// (returning `nil` when outside); physical-screen sessions cover the containing `NSScreen`(s).
    internal nonisolated static func canvasFrame(
        for screenPoint: CGPoint,
        extraPoints: [CGPoint] = [],
        confinementAppKitBounds: CGRect?,
        screens: [CGRect],
        mainScreen: CGRect?,
        spriteSize: CGSize = CGSize(width: 160, height: 160)
    ) -> CGRect? {
        if let bounds = confinementAppKitBounds, !bounds.isEmpty {
            if extraPoints.isEmpty {
                guard screenPoint.x >= bounds.minX - 1, screenPoint.x <= bounds.maxX + 1,
                      screenPoint.y >= bounds.minY - 1, screenPoint.y <= bounds.maxY + 1
                else { return nil }
                return bounds
            }
            let all = [screenPoint] + extraPoints
            let xs = all.map(\.x), ys = all.map(\.y)
            let unclipped = CGRect(
                x: xs.min()! - spriteSize.width / 2, y: ys.min()! - spriteSize.height / 2,
                width: (xs.max()! - xs.min()!) + spriteSize.width, height: (ys.max()! - ys.min()!) + spriteSize.height
            )
            let clipped = unclipped.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { return nil }
            return bounds
        }
        let all = [screenPoint] + extraPoints
        var matched: [CGRect] = []
        for point in all {
            let hits = screens.filter { screenContains($0, point: point) }
            let resolved = hits.isEmpty ? screens.filter { screenContainsClosed($0, point: point) } : hits
            for rect in resolved where !matched.contains(rect) {
                matched.append(rect)
            }
        }
        if let first = matched.first {
            return matched.dropFirst().reduce(first) { $0.union($1) }
        }
        if let fallback = mainScreen ?? screens.first {
            return fallback
        }
        let xs = all.map(\.x), ys = all.map(\.y)
        let padded = CGRect(
            x: xs.min()! - spriteSize.width / 2, y: ys.min()! - spriteSize.height / 2,
            width: (xs.max()! - xs.min()!) + spriteSize.width, height: (ys.max()! - ys.min()!) + spriteSize.height
        )
        return CGRect(x: 0, y: 0, width: 1440, height: 900).union(padded)
    }

    private init() {
        // A helper that started after the cursor came on screen asks: it hears that it is there.
        DistributedNotificationCenter.default().addObserver(forName: Self.query, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DaemonCursor.shared.announcePresence(again: true) }
        }
    }

    /// Posted (distributed, at once, so an app that is not active hears it too) with this process's `pid` as the
    /// cursor comes onto the person's own screens, before it is drawn there, and once it has left them. Quick Control
    /// Computer's helper keeps its own pointer away meanwhile, so one pointer shows. A cursor confined to the virtual
    /// display is never on them. The helper posts `query` when it starts; a cursor on screen then says so again.
    public nonisolated static let shownOnScreen = Notification.Name("com.comma.cua.daemonCursorActive")
    public nonisolated static let hiddenFromScreen = Notification.Name("com.comma.cua.daemonCursorIdle")
    public nonisolated static let query = Notification.Name("com.comma.cua.daemonCursorQuery")

    /// Tells the person's screens whether the cursor is on them: once per change, or `again` when it is.
    private func announcePresence(again: Bool = false) {
        let onScreen = panel != nil && !suspended && !hiddenByCaller && !hiddenByConfinement
            && confinementAppKitBounds == nil
        guard onScreen != announcedOnScreen || (again && onScreen) else { return }
        announcedOnScreen = onScreen
        DistributedNotificationCenter.default().postNotificationName(
            onScreen ? Self.shownOnScreen : Self.hiddenFromScreen, object: nil,
            userInfo: ["pid": Int(ProcessInfo.processInfo.processIdentifier)], deliverImmediately: true
        )
    }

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
        // The previous action's effect, if its glide was cut short, plays where that action happened.
        playArrivalEffect()
        _ = ActionOverlayRuntime.prepareAppKit()
        ensureMaterialized(
            target: target,
            fallbackWindowFrame: fallbackWindowFrame,
            skipBootstrapHold: nonBlocking
        )

        if nonBlocking {
            // The action runs at once; its effect waits for the glide so it plays where the cursor lands.
            let targetScreen = tracking.resolvePlacement()?.screenPoint ?? fallbackScreenPoint
            arrivalEffect = emitClickRipples ? (kind.effect, targetScreen) : nil
            if kind.usesApproachAnimation {
                glide(to: targetScreen, target: target)
            } else {
                applyPose(screenPoint: targetScreen, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
                playArrivalEffect()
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

        if emitClickRipples {
            playEffect(kind.effect, at: poseScreen)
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
        playArrivalEffect()
        _ = ActionOverlayRuntime.prepareAppKit()
        ensureMaterialized(
            target: target,
            fallbackWindowFrame: fallbackWindowFrame,
            skipBootstrapHold: nonBlockingApproach
        )
        if !nonBlockingApproach {
            try animateApproach(
                tracking: approachTracking,
                fallbackTargetScreen: startScreenPoint
            )
            ActionOverlayRuntime.pump(for: ActionOverlayTiming.postApproachDwell)
        }

        try onDragDown()
        // The picture plays on the frame driver beside the events: the cursor glides on to the start from wherever
        // it is, presses, strokes and lets go, instead of jumping to the start.
        if activeCAGlide {
            stopCAGlide(at: currentPoseAppKitScreenPoint, canvasTheta: poseCanvasTheta)
        }
        syncMotionToPose()
        motionAnchor = target
        handle(motion.drag(from: startScreenPoint, to: endScreenPoint))
        startDriver()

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
                try onDragMove(point, progress)
                // Only a point the app was moved to: a stopped drag lets go there.
                lastPoint = point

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
            // The picture stops too, and the cursor rests where the button was let go: placed, not flown there, and
            // without starting frames for a cursor that may be hidden.
            endDragPicture()
            place(at: lastPoint)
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
        ownerToken = nil
        let centerAX = Point<AXScreenSpace>(x: bounds.midX, y: bounds.midY)
        let centerAppKit = appKitScreenPoint(from: centerAX).cgPoint
        let entering = !materialized
        ensureMaterialized(
            target: .display(screenID: displayID),
            fallbackWindowFrame: bounds
        )
        if entering {
            enter(at: centerAppKit, target: .display(screenID: displayID), screen: VirtualDesktopClickRipple.appKitRect(fromScreenRect: bounds))
        } else {
            place(at: centerAppKit)
            showPanel()
        }
    }

    public func ensureVisibleInWindow(number: Int, layer: Int, frame: CGRect, flyIn: Bool = true) {
        ownerToken = nil
        let target = CursorAnchor.window(number: number, layer: layer)
        let centerAppKit = appKitScreenPoint(from: Point<AXScreenSpace>(x: frame.midX, y: frame.midY)).cgPoint
        let screen: CGRect
        if confinementAppKitBounds == nil, !flyIn,
           let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.frame
        {
            screen = mouseScreen
        } else {
            screen = NSScreen.screens.first(where: { $0.frame.contains(centerAppKit) })?.frame
                ?? NSScreen.main?.frame
                ?? CGRect(origin: .zero, size: CGSize(width: 1, height: 1))
        }
        let landing = Self.firstLanding(
            windowCenter: centerAppKit, screen: screen, confinementAppKitBounds: confinementAppKitBounds
        )
        guard !materialized else {
            // Re-anchor both static and in-flight glide anchors so switching apps never
            // leaves the cursor buried behind the newly foregrounded window or snapped back
            // on the next 120 Hz frame; also unhide if hidden by a prior pause.
            let previousAnchor = currentAnchor
            motionAnchor = target
            currentAnchor = target
            let needsRelocate = hiddenByConfinement
                || (confinementAppKitBounds == nil
                    && !NSScreen.screens.isEmpty
                    && !NSScreen.screens.contains(where: { $0.frame.contains(poseScreen) }))
            if needsRelocate {
                place(at: landing)
            }
            if hiddenByCaller {
                showPanel()
            } else {
                applyAnchor(target, force: true)
            }
            if !needsRelocate, confinementAppKitBounds == nil, !suspended, !hiddenByCaller,
               !motion.isMoving, let previousAnchor, previousAnchor != target
            {
                glide(to: centerAppKit, target: target)
            }
            return
        }
        _ = ActionOverlayRuntime.prepareAppKit()
        if flyIn {
            ensureMaterialized(target: target, fallbackWindowFrame: frame, skipBootstrapHold: true)
            enter(at: landing, target: target, screen: screen)
        } else {
            ensureMaterialized(
                target: target,
                fallbackWindowFrame: frame,
                initialScreenPoint: landing,
                skipBootstrapHold: true
            )
            motion.place(at: landing)
            if !suspended, let panel {
                let scale = max(panel.backingScaleFactor, 1)
                placedScreen = CGPoint(
                    x: (landing.x * scale).rounded() / scale,
                    y: (landing.y * scale).rounded() / scale
                )
            }
            if confinementAppKitBounds == nil, !suspended, !hiddenByCaller,
               hypot(centerAppKit.x - landing.x, centerAppKit.y - landing.y) > 4
            {
                glide(to: centerAppKit, target: target)
            }
        }
    }

    /// Where the cursor first lands, in AppKit points: on the person's own screens (no confinement) the middle of
    /// the screen (rounded to match `QuickCuaPointer`), before it glides on to its first action; on an
    /// isolated virtual display the target window's middle.
    public nonisolated static func firstLanding(
        windowCenter: CGPoint, screen: CGRect, confinementAppKitBounds: CGRect?
    ) -> CGPoint {
        guard confinementAppKitBounds == nil else { return windowCenter }
        return CGPoint(
            x: screen.minX + (screen.width / 2).rounded(),
            y: screen.minY + (screen.height / 2).rounded()
        )
    }

    /// The cursor's first appearance: it glides in from just past the screen edge nearest its landing point, without
    /// holding anything up; an action that comes meanwhile glides on from wherever it got to. Paused or taken over,
    /// it is only placed, hidden, at the landing point.
    private func enter(at landing: CGPoint, target: CursorAnchor, screen: CGRect) {
        guard !suspended else {
            place(at: landing)
            return
        }
        place(at: Self.offscreenEntryPoint(for: landing, in: screen))
        showPanel()
        glide(to: landing, target: target)
    }

    /// AppKit point just outside the edge of `screen` nearest to `point`, level with it.
    public nonisolated static func offscreenEntryPoint(for point: CGPoint, in screen: CGRect, margin: CGFloat = 56) -> CGPoint {
        let edges: [(distance: CGFloat, entry: CGPoint)] = [
            (point.x - screen.minX, CGPoint(x: screen.minX - margin, y: point.y)),
            (screen.maxX - point.x, CGPoint(x: screen.maxX + margin, y: point.y)),
            (point.y - screen.minY, CGPoint(x: point.x, y: screen.minY - margin)),
            (screen.maxY - point.y, CGPoint(x: point.x, y: screen.maxY + margin)),
        ]
        return edges.min(by: { $0.distance < $1.distance })!.entry
    }

    /// True while the user has paused the agent or holds control: the cursor, its badge and every effect stay off
    /// screen, nothing new is played, and the stream is not told where the cursor is. Lifting it shows the cursor
    /// again at its pose.
    public private(set) var suspended = false

    public func setSuspended(_ value: Bool) {
        suspended = value
        VirtualDesktopClickRipple.shared.effectsSuspended = value
        if value {
            hidePanel()
            setPressed(1)
        } else {
            showPanel()
        }
    }

    public func tearDown() {
        // Off the screens first, and said so, before anything else changes.
        hiddenByCaller = true
        panel?.orderOut(nil)
        ownerToken = nil
        announcePresence()
        arrivalEffect = nil
        activeCAGlide = false
        view?.stopGlideAnimation(canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
        endDragPicture()
        driver.stop()
        motion = CursorMotion(at: .zero)
        motionAnchor = nil
        setPressed(1)
        suspended = false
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
        placedScreen = nil
        debugPanelResizeCount = 0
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
        activeCAGlide ? liveGlideState().position : poseScreen
    }

    /// Current cursor hotspot in top-left-origin CG/AX screen coordinates while visible, else `nil`.
    public var visibleAXScreenPoint: CGPoint? {
        // The hold flag flips on the socket queue before the cursor is hidden on the main queue: either is enough.
        guard materialized, !suspended, !hiddenByCaller, !hiddenByConfinement, !SessionRegistry.shared.isPausedByUser else {
            return nil
        }
        return axScreenPoint(from: Point<AppKitScreenSpace>(currentPoseAppKitScreenPoint)).cgPoint
    }

    /// Ask any in-flight `runApproachThen…` call to bail out on its
    /// next frame check and throw `Interrupted`. The `body` closure
    /// does NOT fire for a stopped approach; for `runApproachThenDrag`,
    /// if the mouse button has already been pressed, the caller is
    /// responsible for posting the matching up event before rethrowing.
    public func requestStopAnimation() {
        stopRequested = true
        if activeCAGlide || motion.isMoving {
            let live = currentPoseAppKitScreenPoint
            arrivalEffect = nil
            place(at: live)
        }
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
        place(at: screenPoint)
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
        arrivalEffect = nil
        let resting = motion.isMoving ? motion.restingPoint : nil
        activeCAGlide = false
        view?.stopGlideAnimation(canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
        endDragPicture()
        driver.stop()
        hiddenByCaller = true
        // A glide or entrance cut short lands at once: shown again, the cursor is where it was going, on screen.
        if let resting {
            place(at: resting)
        }
        appliedOrdering = nil
        panel?.orderOut(nil)
        VirtualDesktopClickRipple.shared.hideCursorBadge()
        announcePresence()
    }

    /// Inverse of `hidePanel()` — re-orders the existing panel front at
    /// the current pose. Does nothing if not materialized or currently
    /// outside `confinementAppKitBounds`.
    public func showPanel() {
        guard !suspended else { return }
        hiddenByCaller = false
        announcePresence()
        guard let panel, !hiddenByConfinement else { return }
        if let currentAnchor {
            applyAnchor(currentAnchor, force: true)
        } else {
            panel.orderFrontRegardless()
        }
        if materialized {
            onPoseApplied?(poseScreen)
        }
    }

    // MARK: - Private

    /// True while the cursor is gliding or drawing a drag: the 120 Hz frame driver runs only then.
    public var isMoving: Bool {
        driver.isRunning
    }

    internal var debugCurrentAnchor: CursorAnchor? {
        currentAnchor
    }

    internal var debugHasActiveCAAnimation: Bool { activeCAGlide && (view?.hasActiveGlideAnimation ?? false) }

    internal var debugPanelFrame: CGRect? { panel?.frame }

    internal var debugGlidePositionAnimation: CAKeyframeAnimation? { view?.glidePositionAnimation }

    internal var debugTipLocalPosition: CGPoint? { view?.tipPosition }

    internal func stepMotionFrameForTesting() {
        frame()
    }

    /// Starts the glide to `targetScreen`, or turns the one under way toward it at the speed it is going.
    private func glide(to targetScreen: CGPoint, target anchor: CursorAnchor) {
        let now = clock()
        if activeCAGlide, lastFrameTime > 0 {
            _ = motion.step(to: now, by: max(0, now - lastFrameTime))
            poseScreen = motion.glide.position; poseCanvasTheta = CursorGlide.heading(for: motion.glide.velocity)
        }
        syncMotionToPose(); motionAnchor = anchor
        handle(motion.glide(to: targetScreen))
        if motion.isMoving {
            lastFrameTime = now; applyAnchor(anchor, force: false)
            submitCAGlide(beginTime: CACurrentMediaTime()); startDriver()
        } else {
            stopCAGlide(at: targetScreen, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
            playArrivalEffect()
        }
    }

    private func place(at point: CGPoint) {
        driver.stop(); motion.place(at: point)
        stopCAGlide(at: point, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
    }

    private func syncMotionToPose() {
        if !motion.isMoving, motion.glide.position != poseScreen { motion.place(at: poseScreen) }
    }

    private func liveGlideState(at now: CFTimeInterval? = nil) -> CursorGlide {
        var copy = motion.glide
        if !motion.isDragging, !copy.isAtRest, lastFrameTime > 0 { copy.advance(by: max(0, (now ?? clock()) - lastFrameTime)) }
        return copy
    }

    private func submitCAGlide(beginTime: CFTimeInterval) {
        guard materialized, !suspended, !hiddenByCaller, let panel, let containerView, let view else { return }
        var sim = motion.glide
        let step: TimeInterval = 1.0 / 120.0
        let rot: (CGVector) -> CGFloat = { -(CursorGlide.heading(for: $0) + ActionOverlayApproachConstants.cursorBaseRotation) }
        var points = [sim.position], rotations = [rot(sim.velocity)], times: [TimeInterval] = [0], elapsed: TimeInterval = 0
        while !sim.isAtRest, elapsed < 0.6 {
            sim.advance(by: step); elapsed += step
            points.append(sim.position); rotations.append(rot(sim.velocity)); times.append(elapsed)
        }
        if points.last != sim.target { elapsed += step; points.append(sim.target); rotations.append(0); times.append(elapsed) }
        guard elapsed > 0, points.count >= 2 else {
            return stopCAGlide(at: sim.target, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading)
        }
        guard let frame = canvasFrame(for: points[0], extraPoints: Array(points.dropFirst())) else {
            if !hiddenByConfinement { hiddenByConfinement = true; appliedOrdering = nil; panel.orderOut(nil); announcePresence() }
            return
        }
        if hiddenByConfinement { hiddenByConfinement = false; announcePresence() }
        ensureCanvasFrame(frame, panel: panel, containerView: containerView, view: view)
        view.animateGlide(
            positions: points.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) },
            rotations: rotations, keyTimes: times.map { NSNumber(value: $0 / elapsed) },
            duration: elapsed, beginTime: beginTime
        )
        activeCAGlide = true
        if let currentAnchor { applyAnchor(currentAnchor, force: false) }
        CATransaction.flush()
    }

    private func stopCAGlide(at screenPoint: CGPoint, canvasTheta: CGFloat) {
        if activeCAGlide {
            activeCAGlide = false
            let local = panel.map { CGPoint(x: screenPoint.x - $0.frame.minX, y: screenPoint.y - $0.frame.minY) }
            view?.stopGlideAnimation(at: local, canvasTheta: canvasTheta)
            placedScreen = nil
        }
        applyPose(screenPoint: screenPoint, canvasTheta: canvasTheta)
    }

    private func startDriver() {
        guard materialized, !suspended, !hiddenByCaller, !driver.isRunning else { return }
        lastFrameTime = clock()
        driver.start(on: panel)
    }

    /// One frame: steps the motion by the time since the last, moves the panel, and plays what happened.
    private func frame() {
        guard materialized, !hiddenByCaller else { driver.stop(); return }
        let now = clock()
        let dt = max(now - lastFrameTime, 0)
        lastFrameTime = now
        let events = motion.step(to: now, by: dt)
        if let motionAnchor { applyAnchor(motionAnchor) }
        let heading = CursorGlide.heading(for: motion.glide.velocity)
        if activeCAGlide {
            poseScreen = motion.glide.position; poseCanvasTheta = heading
            if !hiddenByCaller { onPoseApplied?(poseScreen) }
        } else {
            applyPose(screenPoint: motion.glide.position, canvasTheta: heading)
        }
        handle(events)
        if !motion.isMoving {
            driver.stop()
            if activeCAGlide { stopCAGlide(at: motion.glide.position, canvasTheta: ActionOverlayApproachConstants.cursorDockHeading) }
        }
    }

    /// Shows what the motion says happened: an arrival's effect, a drag's press, trail and release.
    private func handle(_ events: [CursorMotion.Event]) {
        for event in events {
            switch event {
            case .arrived:
                playArrivalEffect()
            case let .pressed(start, end):
                setPressed(CursorDragTrailStyle.pressScale)
                dragTrail = emitClickRipples ? beginDragTrail(from: start, to: end) : nil
            case let .dragged(point, progress):
                dragTrail?.update(to: point, progress: progress)
            case let .released(end):
                setPressed(1)
                dragTrail?.end()
                dragTrail = nil
                if emitClickRipples {
                    playEffect(.release, at: end)
                }
            }
        }
    }

    /// Ends a drag picture under way at once: the button comes up, the trail fades.
    private func endDragPicture() {
        if dragTrail != nil || view?.pressScale != 1 {
            setPressed(1)
        }
        dragTrail?.end()
        dragTrail = nil
    }

    private func playArrivalEffect() {
        guard let pending = arrivalEffect else { return }
        arrivalEffect = nil
        playEffect(pending.effect, at: pending.at)
    }

    private func playEffect(_ effect: CursorActionEffect, at screenPoint: CGPoint) {
        keepAbove(effectWindow: VirtualDesktopClickRipple.shared.emit(effect, at: screenPoint))
        // The tip pushes in once per click, on the GPU.
        view?.press(at: effect.pressTimes)
    }

    private func beginDragTrail(from start: CGPoint, to end: CGPoint) -> CursorDragTrail? {
        guard let begun = VirtualDesktopClickRipple.shared.beginDragTrail(from: start, to: end) else { return nil }
        keepAbove(effectWindow: begun.windowNumber)
        return begun.trail
    }

    private func setPressed(_ scale: CGFloat) {
        view?.pressScale = scale
    }

    /// On a physical screen the effect rides the target window's layer; put the cursor back above it.
    private func keepAbove(effectWindow rippleWin: Int) {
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

    private func ensureMaterialized(
        target: CursorAnchor,
        fallbackWindowFrame: CGRect,
        initialScreenPoint overrideInitialScreenPoint: CGPoint? = nil,
        skipBootstrapHold: Bool = false
    ) {
        if materialized {
            applyAnchor(target, force: true)
            return
        }

        let initialScreenPoint: CGPoint
        if let overrideInitialScreenPoint {
            initialScreenPoint = overrideInitialScreenPoint
        } else {
            initialScreenPoint = switch target {
            case .window:
                actionOverlayBottomLeftScreenPoint(
                    forWindowFrame: fallbackWindowFrame
                )
            case let .display(screenID):
                actionOverlayBottomLeftScreenPoint(forScreenID: screenID)
            }
        }
        poseScreen = initialScreenPoint
        poseCanvasTheta = ActionOverlayApproachConstants.cursorDockHeading

        let canvas = canvasFrame(for: initialScreenPoint)
        let initialPanelFrame = canvas
            ?? confinementAppKitBounds
            ?? CGRect(origin: panelOrigin(forScreen: initialScreenPoint), size: size)
        let localBounds = CGRect(origin: .zero, size: initialPanelFrame.size)

        let container = NSView(frame: localBounds)
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.layer?.isOpaque = false
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let newView = ActionOverlayCursorView(frame: localBounds)
        newView.setTipPosition(
            CGPoint(x: initialScreenPoint.x - initialPanelFrame.minX, y: initialScreenPoint.y - initialPanelFrame.minY),
            canvasTheta: poseCanvasTheta
        )
        container.addSubview(newView)

        let newPanel = ActionOverlayPanel(
            contentRect: initialPanelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        lastAppliedSharingType = overlaySharingType
        newPanel.sharingType = overlaySharingType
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
        hiddenByConfinement = (canvas == nil)
        announcePresence()
        if !suspended, !hiddenByConfinement, !hiddenByCaller {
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

    private func canvasFrame(for screenPoint: CGPoint, extraPoints: [CGPoint] = []) -> CGRect? {
        Self.canvasFrame(
            for: screenPoint,
            extraPoints: extraPoints,
            confinementAppKitBounds: confinementAppKitBounds,
            screens: NSScreen.screens.map(\.frame),
            mainScreen: NSScreen.main?.frame,
            spriteSize: size
        )
    }

    private func ensureCanvasFrame(
        _ targetCanvas: CGRect,
        panel: ActionOverlayPanel,
        containerView: NSView,
        view: ActionOverlayCursorView
    ) {
        guard panel.frame != targetCanvas else { return }
        panel.setFrame(targetCanvas, display: true)
        let localBounds = CGRect(origin: .zero, size: targetCanvas.size)
        if containerView.frame != localBounds { containerView.frame = localBounds }
        if view.frame != localBounds { view.frame = localBounds }
        panel.displayIfNeeded()
        debugPanelResizeCount += 1
    }

    private func updatePanelGeometry(forScreen screenPoint: CGPoint) -> CGRect? {
        guard let panel, let containerView, let view else { return nil }
        guard let targetCanvas = canvasFrame(for: screenPoint) else {
            if !hiddenByConfinement {
                hiddenByConfinement = true
                appliedOrdering = nil
                panel.orderOut(nil)
                announcePresence()
            }
            return nil
        }
        ensureCanvasFrame(targetCanvas, panel: panel, containerView: containerView, view: view)
        if hiddenByConfinement {
            hiddenByConfinement = false
            announcePresence()
            if !hiddenByCaller {
                if let currentAnchor {
                    applyAnchor(currentAnchor, force: true)
                } else {
                    panel.orderFrontRegardless()
                }
            }
        }
        return targetCanvas
    }

    private func applyPose(screenPoint: CGPoint, canvasTheta: CGFloat) {
        guard let panel, let view else { return }
        poseScreen = screenPoint
        poseCanvasTheta = canvasTheta
        let scale = max(panel.backingScaleFactor, 1)
        let snapped = CGPoint(x: (screenPoint.x * scale).rounded() / scale, y: (screenPoint.y * scale).rounded() / scale)
        let moved = snapped != placedScreen
        placedScreen = snapped
        if moved {
            if let canvas = updatePanelGeometry(forScreen: snapped) {
                view.setTipPosition(
                    CGPoint(x: snapped.x - canvas.minX, y: snapped.y - canvas.minY),
                    canvasTheta: canvasTheta
                )
            }
        } else {
            view.canvasTheta = canvasTheta
        }
        if moved, !hiddenByCaller {
            onPoseApplied?(snapped)
        }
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
