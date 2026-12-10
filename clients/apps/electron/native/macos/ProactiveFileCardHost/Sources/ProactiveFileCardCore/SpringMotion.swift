import CoreGraphics
import Foundation

/// A critically damped spring (damping ratio 1, no overshoot) on a point, one
/// spring per axis, as Apple moves things it repositions. It has no duration:
/// a new target only changes where it is going, and it carries on from where
/// it is, at the speed it has, so a box that keeps moving is followed
/// smoothly however often it moves.
public struct SpringMotion: Equatable, Sendable {
    /// How quickly it arrives, in seconds (Apple's "response").
    public var response: Double
    public private(set) var position: CGPoint
    public private(set) var velocity: CGVector
    public var target: CGPoint

    public init(position: CGPoint, response: Double = 0.32) {
        self.response = response
        self.position = position
        velocity = CGVector(dx: 0, dy: 0)
        target = position
    }

    /// Close enough to rest to stop: within a quarter point, slower than a point a second.
    public var isSettled: Bool {
        abs(position.x - target.x) < 0.25 && abs(position.y - target.y) < 0.25
            && abs(velocity.dx) < 1 && abs(velocity.dy) < 1
    }

    /// Advances by `dt` seconds, exactly (the closed form, so any frame rate
    /// gives the same path). Once settled it rests on the target.
    public mutating func step(_ dt: Double) {
        guard dt > 0 else { return }
        let omega = 2 * Double.pi / response
        let (x, vx) = Self.axis(Double(position.x), Double(velocity.dx), Double(target.x), omega, dt)
        let (y, vy) = Self.axis(Double(position.y), Double(velocity.dy), Double(target.y), omega, dt)
        position = CGPoint(x: x, y: y)
        velocity = CGVector(dx: vx, dy: vy)
        if isSettled {
            position = target
            velocity = CGVector(dx: 0, dy: 0)
        }
    }

    /// x(t) = target + (c1 + c2·t)·e^(−ωt), with c1 = x0 − target, c2 = v0 + ω·c1.
    private static func axis(
        _ x0: Double, _ v0: Double, _ target: Double, _ omega: Double, _ t: Double
    ) -> (Double, Double) {
        let c1 = x0 - target
        let c2 = v0 + omega * c1
        let decay = exp(-omega * t)
        let x = target + (c1 + c2 * t) * decay
        let v = (c2 - omega * (c1 + c2 * t)) * decay
        return (x, v)
    }
}
