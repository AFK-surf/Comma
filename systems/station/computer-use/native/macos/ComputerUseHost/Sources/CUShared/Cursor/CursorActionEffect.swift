import CoreGraphics
import Foundation

/// One stroke of a cursor action effect, drawn in the cursor accent color around
/// the cursor hotspot (AppKit points, y-up). Both the live Core Animation layers
/// and offscreen previews read the same values through `state(at:)` and `path`.
public struct CursorEffectMark: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        /// Circle outline.
        case ring(lineWidth: CGFloat)
        /// Filled circle.
        case disc
        /// Open arrowhead pointing along the unit vector `(dx, dy)`; the radius is its half width.
        case chevron(dx: CGFloat, dy: CGFloat, lineWidth: CGFloat)
    }

    /// A CSS-style `cubic-bezier` easing for a mark's radius, travel and fade.
    public struct Curve: Equatable, Sendable {
        public let x1, y1, x2, y2: Double

        /// Quick start, long settle: a press.
        public static let snappy = Curve(x1: 0.2, y1: 0.7, x2: 0.3, y2: 1)
        /// Even spacing, so the staggered rings of a double or triple click stay apart and readable.
        public static let even = Curve(x1: 0.39, y1: 0.575, x2: 0.565, y2: 1)

        public func value(at t: Double) -> Double {
            func bezier(_ s: Double, _ a: Double, _ b: Double) -> Double {
                3 * a * s * (1 - s) * (1 - s) + 3 * b * s * s * (1 - s) + s * s * s
            }
            guard t > 0 else { return 0 }
            guard t < 1 else { return 1 }
            var lo = 0.0, hi = 1.0
            for _ in 0 ..< 32 {
                let mid = (lo + hi) / 2
                if bezier(mid, x1, x2) < t { lo = mid } else { hi = mid }
            }
            return bezier((lo + hi) / 2, y1, y2)
        }
    }

    /// One coat of paint, back to front: the accent color, or the light halo under a stroke.
    public struct Paint: Equatable, Sendable {
        public let halo: Bool
        public let alpha: CGFloat
        /// nil fills the path.
        public let lineWidth: CGFloat?
    }

    /// Strokes ride on a soft light-blue halo, as the cursor rides on its outline, so they stay as crisp on a dark
    /// window as on a light one; on white the halo all but disappears.
    public var paints: [Paint] {
        switch style {
        case .disc:
            [Paint(halo: false, alpha: alpha, lineWidth: nil)]
        case let .ring(lineWidth), let .chevron(_, _, lineWidth):
            [
                Paint(halo: true, alpha: alpha * CursorEffectMark.haloAlpha, lineWidth: lineWidth + CursorEffectMark.haloWidth),
                Paint(halo: false, alpha: alpha, lineWidth: lineWidth),
            ]
        }
    }

    public static let haloAlpha: CGFloat = 0.85
    public static let haloWidth: CGFloat = 2

    public struct State: Equatable, Sendable {
        public let radius: CGFloat
        public let offset: CGVector
        public let opacity: CGFloat
    }

    public var style: Style
    public var fromRadius: CGFloat
    public var toRadius: CGFloat
    public var fromOffset: CGVector = .zero
    public var toOffset: CGVector = .zero
    /// Peak alpha of the accent color.
    public var alpha: CGFloat
    public var delay: TimeInterval = 0
    public var duration: TimeInterval
    /// Fraction of `duration` spent fading in; 0 starts fully visible, like a press.
    public var fadeIn: Double = 0
    public var curve: Curve = .snappy

    /// Geometry and opacity `t` seconds after the effect starts; `nil` while not on screen.
    public func state(at t: TimeInterval) -> State? {
        let u = (t - delay) / duration
        guard duration > 0, u >= 0, u <= 1 else { return nil }
        let e = CGFloat(curve.value(at: u))
        let opacity = fadeIn > 0 && u < fadeIn
            ? u / fadeIn
            : 1 - curve.value(at: (u - fadeIn) / (1 - fadeIn))
        return State(
            radius: fromRadius + (toRadius - fromRadius) * e,
            offset: CGVector(
                dx: fromOffset.dx + (toOffset.dx - fromOffset.dx) * e,
                dy: fromOffset.dy + (toOffset.dy - fromOffset.dy) * e
            ),
            opacity: CGFloat(opacity)
        )
    }

    public func path(radius: CGFloat, center: CGPoint) -> CGPath {
        switch style {
        case .ring, .disc:
            return CGPath(
                ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2),
                transform: nil
            )
        case let .chevron(dx, dy, _):
            let path = CGMutablePath()
            path.move(to: CGPoint(x: center.x - dx * radius * 0.5 - dy * radius, y: center.y - dy * radius * 0.5 + dx * radius))
            path.addLine(to: CGPoint(x: center.x + dx * radius * 0.5, y: center.y + dy * radius * 0.5))
            path.addLine(to: CGPoint(x: center.x - dx * radius * 0.5 + dy * radius, y: center.y - dy * radius * 0.5 - dx * radius))
            return path
        }
    }
}

/// What an action looks like around the agent cursor once it lands.
public struct CursorActionEffect: Equatable, Sendable {
    public var marks: [CursorEffectMark]
    /// Seconds after landing at which the cursor sprite dips like a pressed button.
    public var pressTimes: [TimeInterval] = []

    /// Gap between the pulses of a double or triple click: slow enough to count, quick enough to read as one gesture.
    public static let clickInterval: TimeInterval = 0.12
    public static let pressScale: CGFloat = 0.82
    /// One press of the cursor's tip (seconds, scale about the tip): a crisp push in, a 65 ms hold, a small spring back.
    public static let pressKeyframes: [(time: TimeInterval, scale: CGFloat)] = [
        (0, 1), (0.03, pressScale), (0.095, pressScale), (0.145, 1.03), (0.19, 1),
    ]
    public static var pressDuration: TimeInterval { pressKeyframes.last!.time }

    /// The tip's scale `t` seconds after landing, for presses starting at `times` (the latest one under way wins).
    public static func pressScale(at t: TimeInterval, times: [TimeInterval]) -> CGFloat {
        guard let start = times.last(where: { $0 <= t && t < $0 + pressDuration }) else { return 1 }
        let local = t - start
        for (a, b) in zip(pressKeyframes, pressKeyframes.dropFirst()) where local < b.time {
            let u = CGFloat((local - a.time) / (b.time - a.time))
            return a.scale + (b.scale - a.scale) * u
        }
        return 1
    }

    public var duration: TimeInterval {
        marks.map { $0.delay + $0.duration }.max() ?? 0
    }

    /// Soft press disc and one expanding ring per click. Right clicks draw a double ring;
    /// middle clicks drop the disc and keep a small inner ring at the hotspot.
    public static func click(button: MouseButton, clicks: Int) -> CursorActionEffect {
        let count = min(max(clicks, 1), 3)
        var marks: [CursorEffectMark] = []
        for i in 0 ..< count {
            let at = Double(i) * clickInterval
            if button != .middle {
                marks.append(.init(style: .disc, fromRadius: 11, toRadius: 9, alpha: 0.20, delay: at, duration: count == 1 ? 0.34 : 0.2))
            }
            let curve: CursorEffectMark.Curve = count == 1 ? .snappy : .even
            marks.append(.init(style: .ring(lineWidth: 1.5), fromRadius: 8.4, toRadius: 40.8, alpha: 0.72, delay: at, duration: 0.6, curve: curve))
            if button == .right {
                marks.append(.init(style: .ring(lineWidth: 1), fromRadius: 12, toRadius: 44.4, alpha: 0.55, delay: at, duration: 0.6, curve: curve))
            }
        }
        if button == .middle {
            let hold = Double(count - 1) * clickInterval + 0.42
            marks.append(.init(style: .ring(lineWidth: 1.5), fromRadius: 6, toRadius: 5, alpha: 0.85, duration: hold))
        }
        return CursorActionEffect(marks: marks, pressTimes: (0 ..< count).map { Double($0) * clickInterval })
    }

    /// One faint ring settling onto the hotspot: a hover or focus, never a press.
    public static let focus = CursorActionEffect(marks: [
        .init(style: .ring(lineWidth: 1.25), fromRadius: 22, toRadius: 13, alpha: 0.55, duration: 0.45, fadeIn: 0.35),
    ])

    /// The crisp pulse where a drag lets go.
    public static let release = CursorActionEffect(marks: [
        .init(style: .ring(lineWidth: 1.5), fromRadius: 8.4, toRadius: 34, alpha: 0.72, duration: 0.45),
    ])

    /// Two thin chevrons sliding away from the hotspot in the direction the content scrolls.
    public static func scroll(direction: String) -> CursorActionEffect {
        let unit: CGVector
        switch direction.lowercased() {
        case "up": unit = CGVector(dx: 0, dy: 1)
        case "down": unit = CGVector(dx: 0, dy: -1)
        case "left": unit = CGVector(dx: -1, dy: 0)
        case "right": unit = CGVector(dx: 1, dy: 0)
        default: return CursorActionEffect(marks: [])
        }
        let marks = [0.0, 0.09].map { delay in
            CursorEffectMark(
                style: .chevron(dx: unit.dx, dy: unit.dy, lineWidth: 1.75),
                fromRadius: 4.5,
                toRadius: 4.5,
                fromOffset: CGVector(dx: unit.dx * 9, dy: unit.dy * 9),
                toOffset: CGVector(dx: unit.dx * 21, dy: unit.dy * 21),
                alpha: 0.85,
                delay: delay,
                duration: 0.38,
                fadeIn: 0.2
            )
        }
        return CursorActionEffect(marks: marks)
    }
}

/// The trail a drag leaves while the button is held: an anchor ring where it went down,
/// a thin line to the cursor, and the press disc riding under the cursor.
public enum CursorDragTrailStyle {
    public static let lineWidth: CGFloat = 2
    public static let lineAlpha: CGFloat = 0.32
    public static let anchorRadius: CGFloat = 6
    public static let anchorAlpha: CGFloat = 0.6
    public static let discRadius: CGFloat = 9
    public static let discAlpha: CGFloat = 0.18
    public static let pressScale: CGFloat = CursorActionEffect.pressScale
    public static let fadeOut: TimeInterval = 0.28
    /// Room around the path for the anchor ring, disc and release pulse.
    public static let padding: CGFloat = 48
}

extension ActionOverlayKind {
    /// The effect played when the cursor lands for this action.
    public var effect: CursorActionEffect {
        switch self {
        case let .click(button, clicks): .click(button: button, clicks: clicks)
        case .accessibilityAction: .click(button: .left, clicks: 1)
        case .secondaryAction: .click(button: .right, clicks: 1)
        case .hover, .focusElement: .focus
        case let .scroll(direction): .scroll(direction: direction)
        case .drag: .release
        }
    }
}
