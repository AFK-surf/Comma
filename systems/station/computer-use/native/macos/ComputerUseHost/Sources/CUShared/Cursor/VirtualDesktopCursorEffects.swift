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

    /// Spawns a soft click ripple centered at `appKitScreenPoint`: a tinted press
    /// disc that settles quickly and a thin ring that expands and fades.
    /// Returns the created ripple panel's window number (0 if clipped away).
    @discardableResult
    public func emit(at appKitScreenPoint: CGPoint) -> Int {
        let size: CGFloat = 96
        guard let placement = Self.ripplePlacement(
            for: appKitScreenPoint,
            size: size,
            in: confinementAppKitBounds
        ) else {
            return 0
        }
        let panel = CursorEffectPanel(
            contentRect: placement.frame,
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

        let host = NSView(frame: NSRect(origin: .zero, size: placement.frame.size))
        host.wantsLayer = true
        host.layer?.isOpaque = false
        host.layer?.masksToBounds = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        let center = placement.center
        let tint = Self.cursorAccent

        // Press disc: appears at once, then shrinks slightly and fades.
        let disc = Self.circleLayer(radius: 11, center: center, bounds: size)
        disc.fillColor = tint.withAlphaComponent(0.20).cgColor
        disc.strokeColor = nil
        host.layer?.addSublayer(disc)

        // Ring: expands from the press point and dissolves.
        let ring = Self.circleLayer(radius: 12, center: center, bounds: size)
        ring.fillColor = nil
        ring.strokeColor = tint.withAlphaComponent(0.72).cgColor
        ring.lineWidth = 1.5
        host.layer?.addSublayer(ring)

        let duration: CFTimeInterval = 0.6
        let easeOut = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.3, 1.0)

        disc.add(Self.animation("transform.scale", from: 1.0, to: 0.82, duration: 0.32, timing: easeOut), forKey: "pressScale")
        disc.add(Self.animation("opacity", from: 1.0, to: 0.0, duration: 0.36, timing: easeOut), forKey: "pressOpacity")
        ring.add(Self.animation("transform.scale", from: 0.7, to: 3.4, duration: duration, timing: easeOut), forKey: "rippleScale")
        ring.add(Self.animation("opacity", from: 1.0, to: 0.0, duration: duration, timing: easeOut), forKey: "rippleOpacity")
        ring.add(Self.animation("lineWidth", from: 1.5, to: 0.5, duration: duration, timing: easeOut), forKey: "rippleLine")

        panel.contentView = host
        applyOrdering(
            Self.resolvedRippleOrdering(
                confinementAppKitBounds: confinementAppKitBounds,
                windowAnchor: windowAnchor
            ),
            to: panel
        )
        CATransaction.flush()
        activePanels.append(panel)

        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak self, weak panel] in
            guard let panel else { return }
            panel.orderOut(nil)
            panel.close()
            self?.activePanels.removeAll { $0 === panel }
        }
        return panel.windowNumber
    }

    public func tearDown() {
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

    private static func circleLayer(radius: CGFloat, center: CGPoint, bounds: CGFloat) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.bounds = CGRect(x: 0, y: 0, width: bounds, height: bounds)
        layer.position = center
        layer.path = CGPath(
            ellipseIn: CGRect(
                x: bounds / 2 - radius,
                y: bounds / 2 - radius,
                width: radius * 2,
                height: radius * 2
            ),
            transform: nil
        )
        return layer
    }

    private static func animation(
        _ keyPath: String,
        from: CGFloat,
        to: CGFloat,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = timing
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        return anim
    }
}
