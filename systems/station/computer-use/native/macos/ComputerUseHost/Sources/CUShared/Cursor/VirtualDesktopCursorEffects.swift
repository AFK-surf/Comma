import AppKit
import CoreGraphics
import QuartzCore

private final class CursorEffectPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to _: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Visual enhancements rendered around the AI cursor (both on the isolated
/// virtual display and window-anchored in plain background mode) so every
/// glide, click, and focus action is clearly legible in the Notch thumbnail,
/// full viewer, and directly on visible background windows.
@MainActor
public final class VirtualDesktopClickRipple {
    public static let shared = VirtualDesktopClickRipple()

    public enum EffectWindowOrdering: Equatable, Sendable {
        case elevated(level: Int)
        case aboveWindow(number: Int, layer: Int)
    }

    private var activePanels: [NSPanel] = []
    internal private(set) var lastAppliedSharingType: NSWindow.SharingType = .readOnly
    private var badgePanel: NSPanel?
    private var badgeLabel: String?
    private var appliedBadgeOrdering: EffectWindowOrdering?
    /// Optional AppKit screen bounds (y-up) of the virtual display used to keep
    /// cursor name tags and click ripples strictly inside the virtual display so
    /// edge clicks never bleed onto adjacent physical monitors.
    public var confinementAppKitBounds: CGRect? {
        didSet {
            if let bounds = confinementAppKitBounds, !bounds.isEmpty,
               let badgePanel, !bounds.contains(badgePanel.frame)
            {
                hideCursorBadge()
                return
            }
            reapplyBadgeOrdering(force: true)
        }
    }

    /// Optional window anchor used in physical-screen mode (`confinementAppKitBounds == nil`)
    /// so the `Comma AI` badge and click ripples ride the target window's layer instead of
    /// floating above unrelated user foreground windows.
    public private(set) var windowAnchor: CursorAnchor?

    /// While the user has paused the agent or holds control: the badge and every effect on screen go away and
    /// nothing new is drawn. Confinement and anchor are kept for when it lifts.
    public var effectsSuspended = false {
        didSet {
            guard effectsSuspended, !oldValue else { return }
            hideCursorBadge()
            for panel in activePanels {
                dismiss(panel)
            }
        }
    }
    public private(set) var cursorWindowNumber: Int = 0

    public func syncWindowAnchor(
        _ anchor: CursorAnchor?,
        cursorWindowNumber: Int,
        force: Bool = false
    ) {
        self.windowAnchor = anchor
        self.cursorWindowNumber = cursorWindowNumber
        reapplyBadgeOrdering(force: force)
    }

    public nonisolated static func resolvedBadgeOrdering(
        confinementAppKitBounds: CGRect?,
        windowAnchor: CursorAnchor?,
        cursorWindowNumber: Int,
        screenSaverLevel: Int = Int(CGWindowLevelForKey(.screenSaverWindow))
    ) -> EffectWindowOrdering {
        if let bounds = confinementAppKitBounds, !bounds.isEmpty {
            return .elevated(level: screenSaverLevel + 3)
        }
        if case let .window(targetNumber, layer) = windowAnchor {
            let relativeTo = cursorWindowNumber > 0 ? cursorWindowNumber : targetNumber
            if relativeTo > 0 {
                return .aboveWindow(number: relativeTo, layer: layer)
            }
        }
        return .elevated(level: screenSaverLevel + 3)
    }

    public nonisolated static func resolvedRippleOrdering(
        confinementAppKitBounds: CGRect?,
        windowAnchor: CursorAnchor?,
        screenSaverLevel: Int = Int(CGWindowLevelForKey(.screenSaverWindow))
    ) -> EffectWindowOrdering {
        if let bounds = confinementAppKitBounds, !bounds.isEmpty {
            return .elevated(level: screenSaverLevel + 1)
        }
        if case let .window(targetNumber, layer) = windowAnchor, targetNumber > 0 {
            return .aboveWindow(number: targetNumber, layer: layer)
        }
        return .elevated(level: screenSaverLevel + 1)
    }

    /// Converts a Quartz screen rect (y-down from primary top-left) to AppKit screen coords (y-up).
    public nonisolated static func appKitRect(fromScreenRect rect: CGRect) -> CGRect {
        appKitRect(
            fromScreenRect: rect,
            primaryDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height
        )
    }

    /// Pure Quartz-to-AppKit rect conversion taking the primary display's logical height.
    public nonisolated static func appKitRect(
        fromScreenRect rect: CGRect,
        primaryDisplayHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryDisplayHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Exact sRGB blue (#1040F2) sampled from `OverlayCursor.png` so the pointer
    /// arrow, `Comma AI` name tag, and click ripple read as one unified cursor.
    public static let cursorAccent = NSColor(srgbRed: 0.0627, green: 0.2510, blue: 0.9490, alpha: 1)

    private init() {}

    /// Updates or creates the compact name tag that follows the AI cursor,
    /// matched to the cursor arrow's color and crisp white outline.
    public func updateCursorBadge(at appKitScreenPoint: CGPoint, label: String = "Comma AI") {
        guard !effectsSuspended else { return }
        if let bounds = confinementAppKitBounds, !bounds.isEmpty {
            guard appKitScreenPoint.x >= bounds.minX - 1, appKitScreenPoint.x <= bounds.maxX + 1,
                  appKitScreenPoint.y >= bounds.minY - 1, appKitScreenPoint.y <= bounds.maxY + 1
            else {
                hideCursorBadge()
                return
            }
        }
        if let existing = badgePanel, badgeLabel == label {
            existing.setFrameOrigin(
                Self.badgeOrigin(
                    for: appKitScreenPoint,
                    size: existing.frame.size,
                    in: confinementAppKitBounds
                )
            )
            let ordering = Self.resolvedBadgeOrdering(
                confinementAppKitBounds: confinementAppKitBounds,
                windowAnchor: windowAnchor,
                cursorWindowNumber: cursorWindowNumber
            )
            if appliedBadgeOrdering != ordering {
                applyOrdering(ordering, to: existing)
                appliedBadgeOrdering = ordering
            }
            return
        }
        hideCursorBadge()

        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let textWidth = ceil((label as NSString).size(withAttributes: [.font: font]).width)
        let size = CGSize(width: textWidth + 18, height: 22)

        let panel = CursorEffectPanel(
            contentRect: NSRect(
                origin: Self.badgeOrigin(for: appKitScreenPoint, size: size, in: confinementAppKitBounds),
                size: size
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        panel.contentView = Self.makeBadgeView(label: label, size: size, font: font)
        let ordering = Self.resolvedBadgeOrdering(
            confinementAppKitBounds: confinementAppKitBounds,
            windowAnchor: windowAnchor,
            cursorWindowNumber: cursorWindowNumber
        )
        applyOrdering(ordering, to: panel)
        appliedBadgeOrdering = ordering
        CATransaction.flush()
        badgePanel = panel
        badgeLabel = label
    }

    private func reapplyBadgeOrdering(force: Bool = false) {
        guard let badgePanel, badgePanel.isVisible else { return }
        let ordering = Self.resolvedBadgeOrdering(
            confinementAppKitBounds: confinementAppKitBounds,
            windowAnchor: windowAnchor,
            cursorWindowNumber: cursorWindowNumber
        )
        guard force || appliedBadgeOrdering != ordering else { return }
        applyOrdering(ordering, to: badgePanel)
        appliedBadgeOrdering = ordering
    }

    private func applyOrdering(_ ordering: EffectWindowOrdering, to panel: NSPanel) {
        switch ordering {
        case let .elevated(level):
            panel.level = NSWindow.Level(rawValue: level)
            panel.orderFrontRegardless()
        case let .aboveWindow(number, layer):
            panel.level = NSWindow.Level(rawValue: layer)
            panel.order(.above, relativeTo: number)
        }
    }

    public func hideCursorBadge() {
        badgePanel?.orderOut(nil)
        badgePanel?.close()
        badgePanel = nil
        badgeLabel = nil
        appliedBadgeOrdering = nil
    }

    /// True while a `Comma AI` cursor badge panel is currently live.
    public var hasCursorBadge: Bool {
        badgePanel != nil
    }

    /// Builds the unified cursor label view (shared by live panel and offscreen previews).
    public static func makeBadgeView(
        label: String = "Comma AI",
        size: CGSize? = nil,
        font: NSFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    ) -> NSView {
        let textWidth = ceil((label as NSString).size(withAttributes: [.font: font]).width)
        let resolvedSize = size ?? CGSize(width: textWidth + 18, height: 22)

        let container = NSView(frame: NSRect(origin: .zero, size: resolvedSize))
        container.wantsLayer = true
        container.layer?.backgroundColor = cursorAccent.cgColor
        container.layer?.cornerRadius = resolvedSize.height / 2
        container.layer?.cornerCurve = .circular
        container.layer?.masksToBounds = true
        // Crisp white stroke matching the pointer sprite's white border so arrow
        // and label read as a single cohesive multiplayer cursor on any surface.
        container.layer?.borderWidth = 1.25
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.95).cgColor

        let text = NSTextField(labelWithString: label)
        text.font = font
        text.textColor = .white
        text.alignment = .center
        let textHeight = ceil(text.fittingSize.height)
        text.frame = NSRect(
            x: 0,
            y: round((resolvedSize.height - textHeight) / 2) + 0.5,
            width: resolvedSize.width,
            height: textHeight
        )
        container.addSubview(text)
        return container
    }

    /// Bottom-right of the cursor tip by default; when `bounds` is provided, flips
    /// left/above and clamps strictly inside `bounds` so the badge never spills onto
    /// an adjacent physical monitor.
    public nonisolated static func badgeOrigin(
        for point: CGPoint,
        size: CGSize,
        in bounds: CGRect? = nil
    ) -> CGPoint {
        var x = round(point.x + 12)
        var y = round(point.y - size.height - 10)
        if let bounds, !bounds.isEmpty {
            if x + size.width > bounds.maxX {
                x = round(point.x - size.width - 12)
            }
            if y < bounds.minY {
                y = round(point.y + 10)
            }
            let maxX = max(bounds.minX, bounds.maxX - size.width)
            let maxY = max(bounds.minY, bounds.maxY - size.height)
            x = min(max(bounds.minX, x), maxX)
            y = min(max(bounds.minY, y), maxY)
        }
        return CGPoint(x: x, y: y)
    }

    /// Computes the AppKit frame and local ripple center for a click ripple at `point`,
    /// clipped to `bounds` when provided so edge clicks never draw onto adjacent physical screens.
    public nonisolated static func ripplePlacement(
        for point: CGPoint,
        size: CGFloat = 96,
        in bounds: CGRect? = nil
    ) -> (frame: CGRect, center: CGPoint)? {
        let raw = CGRect(
            x: point.x - size / 2,
            y: point.y - size / 2,
            width: size,
            height: size
        )
        let frame: CGRect
        if let bounds, !bounds.isEmpty {
            let clipped = raw.intersection(bounds)
            guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else {
                return nil
            }
            frame = clipped
        } else {
            frame = raw
        }
        let center = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        return (frame: frame, center: center)
    }

    /// Plays `effect` around `appKitScreenPoint` (see `CursorActionEffect`).
    /// Returns the effect panel's window number (0 if there is nothing to draw or it is clipped away).
    @discardableResult
    public func emit(_ effect: CursorActionEffect, at appKitScreenPoint: CGPoint) -> Int {
        guard !effectsSuspended, !effect.marks.isEmpty, let placement = Self.ripplePlacement(
            for: appKitScreenPoint,
            size: 96,
            in: confinementAppKitBounds
        ) else {
            return 0
        }
        let (panel, root) = makeEffectPanel(frame: placement.frame)
        let begin = CACurrentMediaTime()
        for mark in effect.marks {
            for paint in mark.paints {
                root.addSublayer(Self.layer(for: mark, paint: paint, center: placement.center, beginTime: begin))
            }
        }
        show(panel)
        DispatchQueue.main.asyncAfter(deadline: .now() + effect.duration + 0.05) { [weak self, weak panel] in
            guard let panel else { return }
            self?.dismiss(panel)
        }
        return panel.windowNumber
    }

    /// AppKit frame of a drag trail panel from `start` to `end`, clipped to `bounds`; nil when nothing is left.
    public nonisolated static func dragTrailFrame(from start: CGPoint, to end: CGPoint, in bounds: CGRect? = nil) -> CGRect? {
        var frame = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        ).insetBy(dx: -CursorDragTrailStyle.padding, dy: -CursorDragTrailStyle.padding)
        if let bounds, !bounds.isEmpty {
            frame = frame.intersection(bounds)
            guard !frame.isNull, frame.width > 1, frame.height > 1 else { return nil }
        }
        return frame
    }

    /// Starts the trail of a held-button drag from `start` to `end` (AppKit screen points).
    /// Returns its effect panel's window number alongside it.
    public func beginDragTrail(from start: CGPoint, to end: CGPoint) -> (trail: CursorDragTrail, windowNumber: Int)? {
        guard !effectsSuspended, let frame = Self.dragTrailFrame(from: start, to: end, in: confinementAppKitBounds) else {
            return nil
        }
        let (panel, root) = makeEffectPanel(frame: frame)
        let trail = CursorDragTrail(root: root, origin: frame.origin, start: start, end: end) { [weak self, weak panel] in
            guard let panel else { return }
            self?.dismiss(panel)
        }
        show(panel)
        return (trail, panel.windowNumber)
    }

    private func makeEffectPanel(frame: CGRect) -> (NSPanel, CALayer) {
        let panel = CursorEffectPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let host = NSView(frame: NSRect(origin: .zero, size: frame.size))
        host.wantsLayer = true
        let root = host.layer ?? CALayer()
        root.isOpaque = false
        root.masksToBounds = true
        root.backgroundColor = NSColor.clear.cgColor
        panel.contentView = host
        return (panel, root)
    }

    func updateSharingType(_ sharingType: NSWindow.SharingType) {
        lastAppliedSharingType = sharingType
        for panel in activePanels { panel.sharingType = sharingType }
    }

    private func show(_ panel: NSPanel) {
        let sharingType = DaemonCursor.shared.overlaySharingType
        lastAppliedSharingType = sharingType
        panel.sharingType = sharingType
        applyOrdering(
            Self.resolvedRippleOrdering(
                confinementAppKitBounds: confinementAppKitBounds,
                windowAnchor: windowAnchor
            ),
            to: panel
        )
        CATransaction.flush()
        activePanels.append(panel)
    }

    private func dismiss(_ panel: NSPanel) {
        panel.orderOut(nil)
        panel.close()
        activePanels.removeAll { $0 === panel }
    }

    /// One mark as a shape layer whose path and opacity animate exactly as `CursorEffectMark.state(at:)` describes.
    /// The soft light blue of the halo under every stroke: it lifts the accent off dark windows and melts into light ones.
    public static let haloColor = NSColor(srgbRed: 0.66, green: 0.74, blue: 1.0, alpha: 1)

    private static func layer(
        for mark: CursorEffectMark,
        paint: CursorEffectMark.Paint,
        center: CGPoint,
        beginTime: CFTimeInterval
    ) -> CAShapeLayer {
        let layer = CAShapeLayer()
        let color = (paint.halo ? haloColor : cursorAccent).withAlphaComponent(paint.alpha).cgColor
        if let lineWidth = paint.lineWidth {
            layer.fillColor = nil
            layer.strokeColor = color
            layer.lineWidth = lineWidth
            layer.lineCap = .round
            layer.lineJoin = .round
        } else {
            layer.fillColor = color
            layer.strokeColor = nil
        }
        func path(_ offset: CGVector, _ radius: CGFloat) -> CGPath {
            mark.path(radius: radius, center: CGPoint(x: center.x + offset.dx, y: center.y + offset.dy))
        }
        let c = mark.curve
        let easeOut = CAMediaTimingFunction(controlPoints: Float(c.x1), Float(c.y1), Float(c.x2), Float(c.y2))
        let shape = CABasicAnimation(keyPath: "path")
        shape.fromValue = path(mark.fromOffset, mark.fromRadius)
        shape.toValue = path(mark.toOffset, mark.toRadius)
        shape.timingFunction = easeOut

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        if mark.fadeIn > 0 {
            fade.values = [0, 1, 0]
            fade.keyTimes = [0, NSNumber(value: mark.fadeIn), 1]
            fade.timingFunctions = [CAMediaTimingFunction(name: .linear), easeOut]
        } else {
            fade.values = [1, 0]
            fade.keyTimes = [0, 1]
            fade.timingFunctions = [easeOut]
        }

        let group = CAAnimationGroup()
        group.animations = [shape, fade]
        group.duration = mark.duration
        group.beginTime = beginTime + mark.delay
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        // Hidden until its delay passes, and after it ends.
        layer.path = (shape.fromValue as! CGPath)
        layer.opacity = 0
        layer.add(group, forKey: "effect")
        return layer
    }

    public func tearDown() {
        effectsSuspended = false
        confinementAppKitBounds = nil
        windowAnchor = nil
        cursorWindowNumber = 0
        hideCursorBadge()
        for panel in activePanels {
            panel.orderOut(nil)
            panel.close()
        }
        activePanels.removeAll()
    }
}

/// The live trail of one held-button drag (see `CursorDragTrailStyle`).
@MainActor
public final class CursorDragTrail {
    private let origin: CGPoint
    private let container = CALayer()
    private let line = CAShapeLayer()
    private let lineHalo = CAShapeLayer()
    private let disc = CAShapeLayer()
    private let onDone: () -> Void

    init(root: CALayer, origin: CGPoint, start: CGPoint, end: CGPoint, onDone: @escaping () -> Void) {
        self.origin = origin
        self.onDone = onDone
        let tint = VirtualDesktopClickRipple.cursorAccent
        let s = CGPoint(x: start.x - origin.x, y: start.y - origin.y)
        let e = CGPoint(x: end.x - origin.x, y: end.y - origin.y)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.frame = root.bounds
        root.addSublayer(container)

        let path = CGMutablePath()
        path.move(to: s)
        path.addLine(to: e)
        lineHalo.path = path
        lineHalo.fillColor = nil
        lineHalo.strokeColor = VirtualDesktopClickRipple.haloColor
            .withAlphaComponent(CursorDragTrailStyle.lineAlpha * CursorEffectMark.haloAlpha).cgColor
        lineHalo.lineWidth = CursorDragTrailStyle.lineWidth + CursorEffectMark.haloWidth
        lineHalo.lineCap = .round
        lineHalo.strokeEnd = 0
        container.addSublayer(lineHalo)
        line.path = path
        line.fillColor = nil
        line.strokeColor = tint.withAlphaComponent(CursorDragTrailStyle.lineAlpha).cgColor
        line.lineWidth = CursorDragTrailStyle.lineWidth
        line.lineCap = .round
        line.strokeEnd = 0
        container.addSublayer(line)

        let r = CursorDragTrailStyle.anchorRadius
        let anchorMark = CursorEffectMark(style: .ring(lineWidth: 1.5), fromRadius: r, toRadius: r, alpha: CursorDragTrailStyle.anchorAlpha, duration: 1)
        for paint in anchorMark.paints {
            let anchor = CAShapeLayer()
            anchor.path = anchorMark.path(radius: r, center: s)
            anchor.fillColor = nil
            anchor.strokeColor = (paint.halo ? VirtualDesktopClickRipple.haloColor : tint).withAlphaComponent(paint.alpha).cgColor
            anchor.lineWidth = paint.lineWidth ?? 1.5
            container.addSublayer(anchor)
        }

        let d = CursorDragTrailStyle.discRadius
        disc.path = CGPath(ellipseIn: CGRect(x: -d, y: -d, width: d * 2, height: d * 2), transform: nil)
        disc.fillColor = tint.withAlphaComponent(CursorDragTrailStyle.discAlpha).cgColor
        disc.position = s
        container.addSublayer(disc)
        CATransaction.commit()
    }

    /// Moves the held disc to `point` and draws the line `progress` (0...1) of the way to the end.
    public func update(to point: CGPoint, progress: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.strokeEnd = min(max(progress, 0), 1)
        lineHalo.strokeEnd = line.strokeEnd
        disc.position = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        CATransaction.commit()
        CATransaction.flush()
    }

    /// The button is up: the trail fades out and its panel closes.
    public func end() {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = CursorDragTrailStyle.fadeOut
        let c = CursorEffectMark.Curve.snappy
        fade.timingFunction = CAMediaTimingFunction(controlPoints: Float(c.x1), Float(c.y1), Float(c.x2), Float(c.y2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.opacity = 0
        container.add(fade, forKey: "fadeOut")
        CATransaction.commit()
        let onDone = onDone
        DispatchQueue.main.asyncAfter(deadline: .now() + CursorDragTrailStyle.fadeOut + 0.05) {
            onDone()
        }
    }
}
