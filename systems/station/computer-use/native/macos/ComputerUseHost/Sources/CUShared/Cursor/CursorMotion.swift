import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// The agent cursor's glide: a critically damped spring, stepped in closed form so any frame interval gives the same
/// path. Changing the target mid-glide keeps the cursor's velocity, so it bends toward the new point instead of
/// stopping and starting again; it never overshoots a target it is heading for. AppKit points, y-up.
public struct CursorGlide: Equatable, Sendable {
    public private(set) var position: CGPoint
    public private(set) var velocity: CGVector
    public private(set) var target: CGPoint
    /// Spring rate (1/s), set from the distance whenever the target changes.
    public private(set) var omega: Double

    /// Closer than this, and slower than `restSpeed`, the cursor is at rest on its target.
    static let restDistance: CGFloat = 0.25
    static let restSpeed: CGFloat = 4
    /// Close enough for an action's effect to play where the cursor landed.
    static let arrivalDistance: CGFloat = 1.5

    public init(at point: CGPoint) {
        position = point
        velocity = .zero
        target = point
        omega = Self.rate(forDistance: 0)
    }

    /// When the cursor lands (within `arrivalDistance`): short hops are quick (about 120–140 ms under 120 pt), long
    /// glides and entrances unfold over up to about 320 ms.
    public static func arrivalTime(forDistance distance: CGFloat) -> TimeInterval {
        let u = min(max((Double(distance) - 40) / 960, 0), 1)
        return 0.12 + 0.2 * (u * u * (3 - 2 * u))
    }

    /// The spring rate that lands a glide from rest over `distance` in `arrivalTime`: from rest the distance left
    /// is `(1 + x) e^-x` of it at `x = omega * t`.
    static func rate(forDistance distance: CGFloat, arrivingWithin limit: TimeInterval = .infinity) -> Double {
        let left = Double(arrivalDistance) / max(Double(distance), Double(arrivalDistance) * 2)
        var lo = 0.0, hi = 40.0
        for _ in 0 ..< 40 {
            let x = (lo + hi) / 2
            if (1 + x) * exp(-x) > left { lo = x } else { hi = x }
        }
        return max(hi, 1) / min(arrivalTime(forDistance: distance), limit)
    }

    public var isAtRest: Bool {
        position == target && velocity == .zero
    }

    public var hasArrived: Bool {
        hypot(position.x - target.x, position.y - target.y) < Self.arrivalDistance
    }

    public mutating func place(at point: CGPoint) {
        position = point
        velocity = .zero
        target = point
    }

    /// Heads for `newTarget`, landing within `limit` seconds at the latest.
    public mutating func retarget(_ newTarget: CGPoint, arrivingWithin limit: TimeInterval = .infinity) {
        target = newTarget
        let dx = newTarget.x - position.x
        let dy = newTarget.y - position.y
        let distance = hypot(dx, dy)
        omega = Self.rate(forDistance: distance, arrivingWithin: limit)
        guard distance > 0 else { return }
        // Speed toward the target beyond omega * distance would carry the cursor past it.
        let ux = dx / distance
        let uy = dy / distance
        let toward = velocity.dx * ux + velocity.dy * uy
        let limit = CGFloat(omega) * distance
        if toward > limit {
            velocity.dx -= (toward - limit) * ux
            velocity.dy -= (toward - limit) * uy
        }
    }

    public mutating func advance(by dt: TimeInterval) {
        guard !isAtRest, dt > 0 else { return }
        let w = omega
        let decay = exp(-w * dt)
        func axis(_ offset: CGFloat, _ speed: CGFloat) -> (CGFloat, CGFloat) {
            let x0 = Double(offset)
            let v0 = Double(speed)
            let c = v0 + w * x0
            return (CGFloat((x0 + c * dt) * decay), CGFloat((v0 - w * c * dt) * decay))
        }
        let (x, vx) = axis(position.x - target.x, velocity.dx)
        let (y, vy) = axis(position.y - target.y, velocity.dy)
        if hypot(x, y) < Self.restDistance, hypot(vx, vy) < Self.restSpeed {
            place(at: target)
            return
        }
        position = CGPoint(x: target.x + x, y: target.y + y)
        velocity = CGVector(dx: vx, dy: vy)
    }

    /// The sprite's canvas heading (y-down) for this velocity: it leans into the motion, and settles back to its
    /// resting orientation as it slows down.
    public static func heading(for velocity: CGVector, dock: CGFloat = ActionOverlayApproachConstants.cursorDockHeading) -> CGFloat {
        let speed = hypot(velocity.dx, velocity.dy)
        guard speed > 1 else { return dock }
        let weight = min(1, speed / 900)
        var delta = atan2(-velocity.dy, velocity.dx) - dock
        delta = atan2(sin(delta), cos(delta))
        return dock + delta * weight
    }
}

/// What the cursor does from frame to frame: a glide, or the picture of a held-button drag (a glide to its start,
/// a press, the stroke, a release). Pure: the daemon and offscreen renders step the same values.
public struct CursorMotion: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        /// The cursor landed on the target of a glide.
        case arrived(CGPoint)
        /// A drag's button went down at its start.
        case pressed(start: CGPoint, end: CGPoint)
        case dragged(CGPoint, progress: CGFloat)
        case released(CGPoint)
    }

    private struct Drag: Equatable, Sendable {
        let start: CGPoint
        let end: CGPoint
        var strokeStartedAt: TimeInterval?
        var strokeDuration: TimeInterval
        var pressed = false
    }

    /// At most this share of a drag's time goes to gliding to its start; the rest is the press and the stroke, so
    /// the picture takes about as long as the drag itself.
    public static let dragApproachShare = 0.35

    public private(set) var glide: CursorGlide
    private var drag: Drag?
    private var arrivalOwed = false
    public let strokeDuration: TimeInterval

    public init(at point: CGPoint, strokeDuration: TimeInterval = ActionOverlayTiming.dragDuration) {
        glide = CursorGlide(at: point)
        self.strokeDuration = strokeDuration
    }

    public var isMoving: Bool {
        drag != nil || !glide.isAtRest
    }

    public var isDragging: Bool {
        drag != nil
    }

    /// Where the cursor is to be shown if the motion stops now: a glide's target, or where a drag picture has got to.
    public var restingPoint: CGPoint {
        drag == nil ? glide.target : glide.position
    }

    public mutating func place(at point: CGPoint) {
        drag = nil
        arrivalOwed = false
        glide.place(at: point)
    }

    /// Turns toward `target` from wherever the cursor is. A drag picture still under way is finished first (its
    /// press and release are returned), so no drag goes by without being shown.
    @discardableResult
    public mutating func glide(to target: CGPoint) -> [Event] {
        let finished = finishDrag()
        arrivalOwed = true
        glide.retarget(target)
        return finished
    }

    /// Starts the picture of a drag: a glide to `start` (within its share of the drag's time), the press, the stroke
    /// over the time left, the release.
    @discardableResult
    public mutating func drag(from start: CGPoint, to end: CGPoint) -> [Event] {
        let finished = finishDrag()
        arrivalOwed = false
        let approach = min(
            CursorGlide.arrivalTime(forDistance: hypot(start.x - glide.position.x, start.y - glide.position.y)),
            strokeDuration * Self.dragApproachShare
        )
        let far = hypot(start.x - glide.position.x, start.y - glide.position.y) >= CursorGlide.arrivalDistance
        drag = Drag(start: start, end: end, strokeDuration: strokeDuration - (far ? approach : 0))
        glide.retarget(start, arrivingWithin: strokeDuration * Self.dragApproachShare)
        return finished
    }

    private mutating func finishDrag() -> [Event] {
        guard let current = drag else { return [] }
        drag = nil
        return (current.pressed ? [] : [.pressed(start: current.start, end: current.end)])
            + [.dragged(current.end, progress: 1), .released(current.end)]
    }

    /// Moves `dt` seconds on to `now` and says what happened on the way.
    public mutating func step(to now: TimeInterval, by dt: TimeInterval) -> [Event] {
        guard var current = drag else {
            glide.advance(by: dt)
            if arrivalOwed, glide.hasArrived {
                arrivalOwed = false
                return [.arrived(glide.target)]
            }
            return []
        }
        guard let startedAt = current.strokeStartedAt else {
            glide.advance(by: dt)
            guard glide.hasArrived else { return [] }
            glide.place(at: current.start)
            current.strokeStartedAt = now
            current.pressed = true
            drag = current
            return [.pressed(start: current.start, end: current.end)]
        }
        let progress = current.strokeDuration > 0 ? min(1, CGFloat((now - startedAt) / current.strokeDuration)) : 1
        let eased = cursorStrokeEase(progress)
        let point = CGPoint(
            x: current.start.x + (current.end.x - current.start.x) * eased,
            y: current.start.y + (current.end.y - current.start.y) * eased
        )
        glide.place(at: point)
        guard progress >= 1 else { return [.dragged(point, progress: eased)] }
        drag = nil
        return [.dragged(point, progress: 1), .released(current.end)]
    }
}

/// Smootherstep: a drag stroke starts and ends at rest.
public func cursorStrokeEase(_ t: CGFloat) -> CGFloat {
    let x = min(max(t, 0), 1)
    return x * x * x * (x * (x * 6 - 15) + 10)
}

/// Decides which clock drives a frame: the display link while it calls, else the timer, which stands by at a low
/// rate beside a live link and steps up to 120 Hz when the link stops calling (a window off screen), and back down
/// when it calls again. Two clocks never tick the same frame.
struct CursorFrameArbiter: Equatable, Sendable {
    static let frame = 1.0 / 120

    let hasLink: Bool
    private(set) var timerAtFullRate: Bool
    private var lastLinkFrame: CFTimeInterval
    private var lastTick: CFTimeInterval

    init(hasLink: Bool, now: CFTimeInterval) {
        self.hasLink = hasLink
        timerAtFullRate = !hasLink
        lastLinkFrame = now
        lastTick = now
    }

    /// Whether the link's frame at `now` ticks.
    mutating func linkFired(at now: CFTimeInterval) -> Bool {
        lastLinkFrame = now
        if hasLink { timerAtFullRate = false }
        return claim(now)
    }

    /// Whether the timer's wake at `now` ticks.
    mutating func timerFired(at now: CFTimeInterval) -> Bool {
        if hasLink, !timerAtFullRate {
            guard now - lastLinkFrame > 2.5 * Self.frame else { return false }
            timerAtFullRate = true
        }
        return claim(now)
    }

    private mutating func claim(_ now: CFTimeInterval) -> Bool {
        guard now - lastTick >= Self.frame / 2 else { return false }
        lastTick = now
        return true
    }
}

/// Calls `tick` on every frame while running, locked to 120 Hz: the panel's display link (which runs at the screen's
/// own rate where it cannot reach 120), and a timer that takes over at 120 Hz whenever the link is missing or stops
/// calling (see `CursorFrameArbiter`). Stopped, it costs nothing: the cursor stops it as soon as it is at rest.
@MainActor
public final class CursorFrameDriver {
    public nonisolated static let frameRate: Float = 120
    public static let timerInterval: DispatchTimeInterval = .nanoseconds(8_333_333)
    static let standbyInterval: DispatchTimeInterval = .milliseconds(25)

    @MainActor
    private final class Target: NSObject {
        weak var driver: CursorFrameDriver?

        /// Display links call on the main thread.
        @objc func frame(_: CADisplayLink) {
            driver?.linkFrame()
        }
    }

    private let tick: () -> Void
    private let target = Target()
    private var link: CADisplayLink?
    private var timer: DispatchSourceTimer?
    private var arbiter = CursorFrameArbiter(hasLink: false, now: 0)
    private var timerAtFullRate = false

    public init(tick: @escaping () -> Void) {
        self.tick = tick
        target.driver = self
    }

    public var isRunning: Bool {
        link != nil || timer != nil
    }

    /// Starts on `window`'s display link where there is one; a running driver keeps going.
    public func start(on window: NSWindow?) {
        guard !isRunning else { return }
        if let window {
            let link = window.displayLink(target: target, selector: #selector(Target.frame(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: Self.frameRate, maximum: Self.frameRate, preferred: Self.frameRate)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        arbiter = CursorFrameArbiter(hasLink: link != nil, now: CACurrentMediaTime())
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.arbiter.timerFired(at: CACurrentMediaTime()) { self.tick() }
                self.pace()
            }
        }
        self.timer = timer
        timerAtFullRate = !arbiter.timerAtFullRate
        pace()
        timer.resume()
    }

    public func stop() {
        link?.invalidate()
        link = nil
        timer?.cancel()
        timer = nil
    }

    private func linkFrame() {
        if arbiter.linkFired(at: CACurrentMediaTime()) { tick() }
        pace()
    }

    /// Sets the timer to 120 Hz or to standby, as the arbiter says.
    private func pace() {
        guard let timer, timerAtFullRate != arbiter.timerAtFullRate else { return }
        timerAtFullRate = arbiter.timerAtFullRate
        let interval = timerAtFullRate ? Self.timerInterval : Self.standbyInterval
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(1))
    }
}
