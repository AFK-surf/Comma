import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

private let cursorOverlayLogger = Logger(
    subsystem: "surf.comma.CommaComputerUse",
    category: "ActionOverlayCursor"
)

/// Where the overlay cursor sits in the window-server stack.
///
/// - `.window`: pin above a specific window number, riding that window's
///   layer so unrelated foreground windows still occlude the sprite
///   correctly. Used by background mode (per-window automation).
/// - `.display`: float above an entire display at a fixed level (above
///   normal app windows, below the screen-saver). Used by foreground mode
///   when there is no single owning window — the agent acts on whatever is
///   on top of the user's display.
public enum CursorAnchor: Equatable, Sendable {
    case window(number: Int, layer: Int)
    case display(screenID: CGDirectDisplayID)
}

/// Backwards-compatible wrapper preserved for in-tree call sites that were
/// constructed before `CursorAnchor` existed. Treats every instance as a
/// `.window` anchor.
public typealias ActionOverlayTarget = CursorAnchor
public extension CursorAnchor {
    init(windowNumber: Int, windowLayer: Int) {
        self = .window(number: windowNumber, layer: windowLayer)
    }

    var windowNumber: Int {
        if case let .window(n, _) = self { return n }
        return 0
    }

    var windowLayer: Int {
        if case let .window(_, l) = self { return l }
        return Int(CGWindowLevelForKey(.normalWindow))
    }
}

public enum ActionOverlayKind: Equatable, Sendable {
    case click(button: MouseButton, clicks: Int = 1)
    case hover
    case drag(button: MouseButton)
    case scroll(direction: String)
    case accessibilityAction
    case secondaryAction
    case focusElement

    public var usesApproachAnimation: Bool {
        true
    }
}

public struct ActionOverlayPlacement: Sendable {
    public let screenPoint: CGPoint
    public let target: CursorAnchor
    public let windowFrame: CGRect?

    public init(screenPoint: CGPoint, target: CursorAnchor, windowFrame: CGRect?) {
        self.screenPoint = screenPoint
        self.target = target
        self.windowFrame = windowFrame
    }
}

public struct ActionOverlayTracking: @unchecked Sendable {
    public let resolvePlacement: () -> ActionOverlayPlacement?

    public init(resolvePlacement: @escaping () -> ActionOverlayPlacement?) {
        self.resolvePlacement = resolvePlacement
    }
}

public enum ActionOverlayRuntime {
    @MainActor
    public static func prepareAppKit() -> Bool {
        guard Thread.isMainThread else {
            return false
        }

        let app = NSApplication.shared
        _ = app.setActivationPolicy(.accessory)
        return true
    }

    public static func pump(for duration: TimeInterval) {
        guard duration > 0 else {
            return
        }

        let deadline = ProcessInfo.processInfo.systemUptime + duration
        while true {
            // Drain ready AppKit/UI events without blocking in `RunLoop.run(before:)`,
            // which macOS background timer coalescing can pad from 30 ms to ~170 ms.
            _ = CFRunLoopRunInMode(.defaultMode, 0, true)
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                break
            }
            let slice = min(remaining, 0.008)
            usleep(useconds_t(slice * 1_000_000))
        }
    }
}

public enum ActionOverlayTiming {
    public static var bootstrapHold: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_BOOTSTRAP_MS", fallback: 20)
    }

    public static var updateHold: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_UPDATE_MS", fallback: 8)
    }

    public static var preActionHold: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_PRE_MS", fallback: 40)
    }

    /// Dwell at the target after the approach settles so the user sees the
    /// cursor "land" before it changes into pressed/dragging state.
    public static var postApproachDwell: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_DWELL_MS", fallback: 40)
    }

    public static var finalHold: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_HOLD_MS", fallback: 20)
    }

    public static var trackingInterval: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_TRACK_MS", fallback: 16)
    }

    public static var approachDuration: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_APPROACH_MS", fallback: 460)
    }

    public static var approachStep: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_APPROACH_STEP_MS", fallback: 12)
    }

    public static var approachSettleTimeout: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_APPROACH_SETTLE_MS", fallback: 900)
    }

    public static var dragDuration: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_DRAG_MS", fallback: 300)
    }

    public static var dragStep: TimeInterval {
        milliseconds(from: "CUNEXT_OVERLAY_DRAG_STEP_MS", fallback: 10)
    }

    private static func milliseconds(from key: String, fallback: Double) -> TimeInterval {
        guard
            let raw = ProcessInfo.processInfo.environment[key],
            let value = Double(raw),
            value >= 0
        else {
            return fallback / 1000
        }

        return value / 1000
    }
}

final class ActionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }

    override func constrainFrameRect(_ frameRect: NSRect, to _: NSScreen?) -> NSRect {
        frameRect
    }
}

final class ActionOverlayCursorView: NSView {
    private static let cursorImage: NSImage? = {
        guard let url = Bundle.commaResources.url(forResource: "OverlayCursor", withExtension: "png") else {
            cursorOverlayLogger.warning("OverlayCursor.png missing from CUShared resource bundle; using vector fallback")
            return nil
        }
        guard let image = NSImage(contentsOf: url) else {
            cursorOverlayLogger.warning("OverlayCursor.png failed to decode at \(url.path, privacy: .public); using vector fallback")
            return nil
        }
        return image
    }()

    /// The arrow is a layer drawn once: turning, gliding and pressing move or transform it on the GPU and never
    /// redraw it. `tipLayer` sits on the hotspot and turns; `spriteLayer` hangs from it by its tip and scales about it.
    private let tipLayer = CALayer()
    let spriteLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        let size = ActionOverlayCursorGeometry.renderSize
        let hotspot = ActionOverlayCursorGeometry.hotspot
        spriteLayer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        spriteLayer.anchorPoint = CGPoint(x: hotspot.x, y: 1 - hotspot.y)
        spriteLayer.position = .zero
        spriteLayer.contents = Self.spriteImage
        spriteLayer.contentsGravity = .resize
        tipLayer.addSublayer(spriteLayer)
        layer?.addSublayer(tipLayer)
        placeTip()
        applyRotation()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var hasActiveGlideAnimation: Bool { tipLayer.animation(forKey: "glidePosition") != nil }

    var tipPosition: CGPoint { tipLayer.position }

    var glidePositionAnimation: CAKeyframeAnimation? {
        tipLayer.animation(forKey: "glidePosition") as? CAKeyframeAnimation
    }

    func setTipPosition(_ localPoint: CGPoint, canvasTheta: CGFloat) {
        withoutActions {
            tipLayer.position = localPoint
            self.canvasTheta = canvasTheta
            applyRotation()
        }
    }

    static func unwrapAngles(_ angles: [CGFloat]) -> [CGFloat] {
        guard var prev = angles.first else { return [] }
        return [prev] + angles.dropFirst().map { a in
            var d = (a - prev).truncatingRemainder(dividingBy: 2 * .pi)
            if d > .pi { d -= 2 * .pi } else if d < -.pi { d += 2 * .pi }
            prev += d; return prev
        }
    }

    func animateGlide(
        positions: [CGPoint], rotations: [CGFloat], keyTimes: [NSNumber], duration: CFTimeInterval, beginTime: CFTimeInterval
    ) {
        let unwrapped = Self.unwrapAngles(rotations)
        guard let firstPos = positions.first, let lastPos = positions.last, let lastRot = unwrapped.last, duration > 0 else { return }
        let localBegin = tipLayer.convertTime(beginTime, from: nil)
        withoutActions {
            tipLayer.removeAnimation(forKey: "glidePosition")
            tipLayer.removeAnimation(forKey: "glideRotation")
            tipLayer.position = lastPos
            tipLayer.setAffineTransform(CGAffineTransform(rotationAngle: lastRot))
        }
        let path = CGMutablePath()
        path.move(to: firstPos)
        for p in positions.dropFirst() { path.addLine(to: p) }
        let posAnim = CAKeyframeAnimation(keyPath: "position")
        posAnim.path = path
        posAnim.keyTimes = keyTimes
        posAnim.calculationMode = .linear
        posAnim.duration = duration
        posAnim.beginTime = localBegin
        posAnim.fillMode = .backwards
        tipLayer.add(posAnim, forKey: "glidePosition")

        let rotAnim = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        rotAnim.values = unwrapped
        rotAnim.keyTimes = keyTimes
        rotAnim.calculationMode = .linear
        rotAnim.duration = duration
        rotAnim.beginTime = localBegin
        rotAnim.fillMode = .backwards
        tipLayer.add(rotAnim, forKey: "glideRotation")
    }

    func stopGlideAnimation(at localPoint: CGPoint? = nil, canvasTheta: CGFloat) {
        withoutActions {
            tipLayer.removeAnimation(forKey: "glidePosition")
            tipLayer.removeAnimation(forKey: "glideRotation")
            if let localPoint { tipLayer.position = localPoint }
            self.canvasTheta = canvasTheta
            applyRotation()
        }
    }

    /// Canvas-style heading (radians, y-down CCW), matching the demo's
    /// convention. At rest, callers set `canvasTheta = cursorDockHeading`
    /// so the applied rotation below becomes zero — the sprite is drawn in
    /// its natural un-rotated orientation.
    var canvasTheta: CGFloat = ActionOverlayApproachConstants.cursorDockHeading {
        didSet {
            if canvasTheta != oldValue { applyRotation() }
        }
    }

    /// Below 1 while the agent holds a button down: the arrow is pushed in toward its tip.
    var pressScale: CGFloat = 1 {
        didSet {
            spriteLayer.removeAnimation(forKey: "press")
            withoutActions { spriteLayer.transform = CATransform3DMakeScale(pressScale, pressScale, 1) }
        }
    }

    /// Plays one tip press per time (seconds from now), as `CursorActionEffect.pressKeyframes` describe.
    func press(at times: [TimeInterval]) {
        guard let first = times.first else { return }
        let keyframes = CursorActionEffect.pressKeyframes
        let duration = CursorActionEffect.pressDuration
        var values: [CGFloat] = []
        var keyTimes: [NSNumber] = []
        // One animation over all presses: each press's keyframes at its own time, cut where the next press begins
        // (as `CursorActionEffect.pressScale(at:times:)` reads them).
        let span = (times.last! - first) + duration
        for (index, time) in times.enumerated() {
            let next = index + 1 < times.count ? times[index + 1] : .infinity
            for frame in keyframes where time + frame.time < next {
                values.append(frame.scale)
                keyTimes.append(NSNumber(value: (time - first + frame.time) / span))
            }
        }
        let animation = CAKeyframeAnimation(keyPath: "transform.scale")
        animation.values = values
        animation.keyTimes = keyTimes
        animation.duration = span
        animation.beginTime = CACurrentMediaTime() + first
        animation.fillMode = .backwards
        spriteLayer.add(animation, forKey: "press")
    }

    override var isFlipped: Bool {
        false
    }

    private func placeTip() {
        withoutActions { tipLayer.position = CGPoint(x: bounds.midX, y: bounds.midY) }
    }

    private func applyRotation() {
        let angle = -(canvasTheta + ActionOverlayApproachConstants.cursorBaseRotation)
        withoutActions { tipLayer.setAffineTransform(CGAffineTransform(rotationAngle: angle)) }
    }

    private func withoutActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// The arrow, rendered once at 4x.
    private static let spriteImage: CGImage? = {
        let side = Int((ActionOverlayCursorGeometry.renderSize * 4).rounded())
        guard let ctx = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        if let image = cursorImage {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            drawVectorFallback(in: ctx, rect: rect)
        }
        return ctx.makeImage()
    }()

    /// Draws the agent cursor with its tip at `center` into the current `NSGraphicsContext`, whose
    /// CGContext is `ctx`; shared by the live panel and offscreen previews.
    static func drawCursor(in ctx: CGContext, hotspotAt center: CGPoint, canvasTheta: CGFloat, pressScale: CGFloat = 1) {
        let size = ActionOverlayCursorGeometry.renderSize
        let hotspot = ActionOverlayCursorGeometry.hotspot
        let baseRot = ActionOverlayApproachConstants.cursorBaseRotation

        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: pressScale, y: pressScale)
        ctx.rotate(by: -(canvasTheta + baseRot))
        let drawRect = CGRect(
            x: -hotspot.x * size,
            y: (hotspot.y - 1) * size,
            width: size,
            height: size
        )
        if let image = cursorImage {
            image.draw(
                in: drawRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
        } else {
            drawVectorFallback(in: ctx, rect: drawRect)
        }
        ctx.restoreGState()
    }

    /// Crisp brand-blue (#1040F2) pointer with white outline matching `OverlayCursor.png`
    /// (normalized to its 101×101 canvas with hotspot at `(17, 13)` top-origin) so the
    /// agent cursor never renders blank if the resource bundle is unavailable.
    static func drawVectorFallback(in ctx: CGContext, rect: CGRect) {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(
                x: rect.minX + (x / 101.0) * rect.width,
                y: rect.minY + ((101.0 - y) / 101.0) * rect.height
            )
        }
        let path = CGMutablePath()
        path.move(to: pt(17, 13))
        path.addLine(to: pt(75, 36))
        path.addLine(to: pt(47, 46))
        path.addLine(to: pt(38, 75))
        path.closeSubpath()

        ctx.saveGState()
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1.5),
            blur: 3.0,
            color: NSColor.black.withAlphaComponent(0.32).cgColor
        )
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(max(2.0, rect.width * 0.14))
        ctx.strokePath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        ctx.addPath(path)
        ctx.setFillColor(VirtualDesktopClickRipple.cursorAccent.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }
}

public enum ActionOverlayCursorGeometry {
    public static let hotspot = CGPoint(x: 17.0 / 101.0, y: 13.0 / 101.0)
    public static let naturalHeading: CGFloat = 2.270552
    /// Rendered cursor edge in points. Halved from the original 56pt so
    /// the sprite reads closer to the size of the system cursor (~24pt
    /// on Retina) — applies to both foreground and background, since
    /// they share this single geometry constant through
    /// `ActionOverlayCursorView` / `DaemonCursor`.
    /// `hotspot` is normalized against the rendered rect, so clicks still
    /// land where the sprite's tip is after the scale change. Then 10% larger
    /// (30.8pt), as Quick Control Computer's standing pointer.
    public static let renderSize: CGFloat = 30.8
}

public func overlayOrigin(for screenPoint: CGPoint, size: CGSize) -> CGPoint {
    CGPoint(
        x: screenPoint.x - (size.width / 2),
        y: screenPoint.y - (size.height / 2)
    )
}

public func windowLocalPointOverlayTracking(
    target: CursorAnchor,
    fallbackWindowFrame: CGRect,
    currentWindowLocalPoint: @escaping () -> CGPoint
) -> ActionOverlayTracking {
    ActionOverlayTracking {
        let anchor = currentWindowLocalPoint()
        guard
            case let .window(windowNumber, fallbackLayer) = target,
            let snapshot = actionOverlayWindowSnapshot(
                windowNumber: windowNumber,
                fallbackLayer: fallbackLayer
            )
        else {
            return ActionOverlayPlacement(
                screenPoint: overlayScreenPointForLocalPoint(
                    windowLocalPoint: anchor,
                    windowFrame: fallbackWindowFrame
                ),
                target: target,
                windowFrame: fallbackWindowFrame
            )
        }

        guard snapshot.isOnscreen else {
            return nil
        }

        return ActionOverlayPlacement(
            screenPoint: overlayScreenPointForLocalPoint(
                windowLocalPoint: anchor,
                windowFrame: snapshot.bounds
            ),
            target: snapshot.target,
            windowFrame: snapshot.bounds
        )
    }
}

public func axFrameOverlayTracking(
    target: CursorAnchor,
    fallbackWindowFrame: CGRect,
    fallbackFrame: CGRect,
    frameProvider: @escaping () -> CGRect?
) -> ActionOverlayTracking {
    ActionOverlayTracking {
        let frame = frameProvider() ?? fallbackFrame

        guard
            case let .window(windowNumber, fallbackLayer) = target,
            let snapshot = actionOverlayWindowSnapshot(
                windowNumber: windowNumber,
                fallbackLayer: fallbackLayer
            )
        else {
            return ActionOverlayPlacement(
                screenPoint: overlayScreenPointForAXFrame(frame),
                target: target,
                windowFrame: fallbackWindowFrame
            )
        }

        guard snapshot.isOnscreen else {
            return nil
        }

        return ActionOverlayPlacement(
            screenPoint: overlayScreenPointForAXFrame(frame),
            target: snapshot.target,
            windowFrame: snapshot.bounds
        )
    }
}

private struct ActionOverlayWindowSnapshot {
    let bounds: CGRect
    let target: CursorAnchor
    let isOnscreen: Bool
}

private func actionOverlayWindowSnapshot(
    windowNumber: Int,
    fallbackLayer: Int
) -> ActionOverlayWindowSnapshot? {
    guard
        windowNumber > 0,
        let rows = CGWindowListCopyWindowInfo(
            [.optionIncludingWindow],
            CGWindowID(windowNumber)
        ) as? [[String: Any]],
        let row = rows.first
    else {
        return nil
    }

    let bounds = CGRect(
        dictionaryRepresentation: (
            row[kCGWindowBounds as String] as? [String: Any] ?? [:]
        ) as CFDictionary
    ) ?? .zero
    let layer = row[kCGWindowLayer as String] as? Int ?? fallbackLayer
    let onscreen = row[kCGWindowIsOnscreen as String] as? Int ?? 1

    return ActionOverlayWindowSnapshot(
        bounds: bounds,
        target: .window(number: windowNumber, layer: layer),
        isOnscreen: onscreen != 0
    )
}

public func actionOverlayAXFrame(of element: AXUIElement) -> CGRect? {
    guard
        let positionRef = actionOverlayAXAttribute(element, name: kAXPositionAttribute),
        let sizeRef = actionOverlayAXAttribute(element, name: kAXSizeAttribute)
    else {
        return nil
    }

    let positionValue = positionRef as! AXValue
    let sizeValue = sizeRef as! AXValue
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard
        AXValueGetType(positionValue) == .cgPoint,
        AXValueGetValue(positionValue, .cgPoint, &origin),
        AXValueGetType(sizeValue) == .cgSize,
        AXValueGetValue(sizeValue, .cgSize, &size)
    else {
        return nil
    }

    return CGRect(origin: origin, size: size)
}

private func actionOverlayAXAttribute(
    _ element: AXUIElement,
    name: String
) -> AnyObject? {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    guard error == .success else {
        return nil
    }
    return value
}

public enum ActionOverlayApproachConstants {
    public static let cursorBaseRotation = ActionOverlayCursorGeometry.naturalHeading
    public static let cursorDockHeading: CGFloat = -cursorBaseRotation
}

/// AppKit screen point for a spawn location just OUTSIDE the bottom-left
/// corner of the display containing the target window. The cursor flies in
/// from off-screen on the first action so the user sees a smooth entrance
/// rather than a sprite appearing at the screen edge.
public func actionOverlayBottomLeftScreenPoint(forWindowFrame windowFrame: CGRect) -> CGPoint {
    let windowAppKitMid = overlayScreenPointForAXFrame(windowFrame)
    let screen = NSScreen.screens.first(where: { $0.frame.contains(windowAppKitMid) })
        ?? NSScreen.main
        ?? NSScreen.screens.first

    let offset: CGFloat = 60
    guard let frame = screen?.frame else {
        return CGPoint(x: -offset, y: -offset)
    }

    return CGPoint(x: frame.minX - offset, y: frame.minY - offset)
}

/// AppKit screen point just outside the bottom-left of `screenID`. Same
/// idea as `actionOverlayBottomLeftScreenPoint(forWindowFrame:)` but for
/// foreground mode where the cursor anchor is a display rather than a
/// window.
public func actionOverlayBottomLeftScreenPoint(forScreenID screenID: CGDirectDisplayID) -> CGPoint {
    let target = NSScreen.screens.first {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screenID
    } ?? NSScreen.main ?? NSScreen.screens.first

    let offset: CGFloat = 60
    guard let frame = target?.frame else {
        return CGPoint(x: -offset, y: -offset)
    }
    return CGPoint(x: frame.minX - offset, y: frame.minY - offset)
}
