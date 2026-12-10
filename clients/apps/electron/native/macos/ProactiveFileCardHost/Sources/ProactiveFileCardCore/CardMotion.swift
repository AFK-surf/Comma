/// How the suggestion enters and leaves. Nothing moves or changes size: it
/// materializes, the blur behind it gathering as the content fades in, both
/// on one Core Animation curve, and goes the same way, faster. Reduce Motion
/// changes nothing here, as there is no motion to reduce; following a box
/// that moved jumps instead.
public enum CardMotion {
    /// Entering: a strong ease-out, quick to show, soft to settle.
    public static let enterDuration = 0.22
    public static let enterCurve = (0.23, 1.0, 0.32, 1.0)
    /// Leaving because of the person or Main: shorter, a gentler ease-out, so
    /// it is seen to go rather than blink out.
    public static let exitDuration = 0.15
    public static let exitCurve = (0.2, 0.6, 0.35, 1.0)
    /// Leaving because it was left alone: an even fade the pointer can still
    /// take back, no longer than any other exit.
    public static let timeoutExitDuration = 0.16
    public static let timeoutExitCurve = (0.25, 0.1, 0.25, 1.0)
    /// Following a box that moved or grew: a critically damped spring this quick.
    public static let followResponse = 0.32

    /// A cubic Bézier timing curve's value at `time` (0…1), as Core Animation
    /// evaluates `CAMediaTimingFunction(controlPoints:)`.
    public static func progress(at time: Double, curve: (Double, Double, Double, Double)) -> Double {
        let t = min(max(time, 0), 1)
        // Solve x(s) = t for s by Newton's method, then return y(s).
        func bezier(_ s: Double, _ p1: Double, _ p2: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * s * p1 + 3 * u * s * s * p2 + s * s * s
        }
        func slope(_ s: Double, _ p1: Double, _ p2: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * p1 + 6 * u * s * (p2 - p1) + 3 * s * s * (1 - p2)
        }
        var s = t
        for _ in 0..<8 {
            let error = bezier(s, curve.0, curve.2) - t
            let d = slope(s, curve.0, curve.2)
            if abs(error) < 1e-7 || d == 0 { break }
            s = min(max(s - error / d, 0), 1)
        }
        return bezier(s, curve.1, curve.3)
    }
}
