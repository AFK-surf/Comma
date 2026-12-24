import SwiftUI

// Timing, optical alignment, and frame values for `CommaLogoAnimation`.

enum CommaLogoAnimationMetrics {
    static let canvasSize: CGFloat = 730
    static let zoomDuration = 2.0
    static let holdDuration = 1.4
    static let cycleDuration = zoomDuration + holdDuration
    /// Cycle duration for continuous endless zoom (used during cold-start launch loading so every
    /// visible frame is immediately in motion with no ease-in/ease-out dead zone).
    static let continuousCycleDuration = 1.4
    static let nestedDelay = zoomDuration * 0.01
    static let finalZoom: CGFloat = 2.7756653992
    static let finalTranslation = CGSize(width: -1140.7984790875, height: -1118.5931558935)
    static let nestedAnchor = CGPoint(x: 606.44863, y: 595.56644)
    static let recursiveScale: CGFloat = 0.3602739726
    static let recursiveSourceCenter = CGPoint(x: 542.5, y: 534.5)
    /// The outgoing ring exits `maskPath` at ~1.05s. Fading only its final 30 ms
    /// keeps the ring solid while it sweeps across the mark and still prevents a
    /// stray 1px hairline at 16pt.
    static let ringFadeStart = 1.02
    static let ringFadeEnd = 1.05
    /// Scale window over which the nested comma and its cutout fade in, hiding
    /// sub-pixel pinhole flicker while the nested mark is still < 1.5pt wide.
    static let nestedFadeStart: CGFloat = 0.08
    static let nestedFadeEnd: CGFloat = 0.22
    /// Time window (seconds) over which the zooming comma's bottom tail smoothly
    /// flattens into the circular body while keeping its lower edge tangent at the
    /// fixed right-bottom seam, delayed until zoom visibly accelerates and finishing
    /// right before the crescent opens at ~0.99s.
    static let tailRetractStart = 0.48
    static let tailRetractEnd = 0.95
    /// Exact circular body of the zooming comma in 0..730 local space (maps to
    /// `logoPath`'s 365.205-radius disk under `finalZoom` + `finalTranslation`).
    static let commaBodyCenter = CGPoint(x: 542.573856, y: 534.573856)
    static let commaBodyRadius: CGFloat = 131.573856
    /// Exact aperture circle at `nestedScale = 1` in local comma space.
    static let apertureCenterAtFull = CGPoint(
        x: nestedAnchor.x + recursiveScale * (530.35544005 - recursiveSourceCenter.x),
        y: nestedAnchor.y + recursiveScale * (535.69550225 - recursiveSourceCenter.y)
    )
    static let apertureRadiusAtFull: CGFloat = recursiveScale * 196.33236187
    /// Rounded end-cap fillet radius matching `logoPath`'s ~8.51-unit caps in 730-space.
    static let tipFilletRadius: CGFloat = 8.51 / finalZoom
    /// Normalized bounding box of the static `CommaMark.svg` (48×48 viewBox,
    /// mark spanning x: 3.75..44.3086, y: 4.44182..45.0004). Used when the
    /// animation cross-fades with `CommaMark` so there is no size jump.
    static let markOpticalRect = CGRect(
        x: 3.75 / 48,
        y: 4.44182 / 48,
        width: 40.5586 / 48,
        height: 40.5586 / 48
    )
}

enum CommaLogoAnimationCadence: Sendable, Equatable {
    /// Eased 2.0 s zoom (`cubic-bezier(0.77, 0, 0.175, 1)`) followed by a 1.4 s rest (Thinking / RouterMark).
    case pulsed
    /// Constant perceived zoom velocity (`finalZoom^u`) with seamless endless wrap and no dead zone (LaunchLoading).
    case continuous(cycleDuration: TimeInterval = CommaLogoAnimationMetrics.continuousCycleDuration)
}

struct CommaLogoAnimationValues: Sendable, Equatable {
    var zoom: CGFloat = 1
    var translationX: CGFloat = 0
    var translationY: CGFloat = 0
    var nestedScale: CGFloat = 0
    var nestedOpacity: CGFloat = 0
    /// 1 while the zooming comma shows its full tail; smoothly eases to 0 over
    /// `tailRetractStart..tailRetractEnd` as the tail shrinks into its upper-right root.
    var tailProgress: CGFloat = 1
    /// The outgoing logo's outer disk; stays 1.0 until its final 30 ms exit.
    var ringOpacity: CGFloat = 1

    static func animationFrame(
        elapsed rawElapsed: TimeInterval,
        cadence: CommaLogoAnimationCadence = .pulsed
    ) -> Self {
        switch cadence {
        case .pulsed:
            return pulsedFrame(elapsed: rawElapsed)
        case .continuous(let cycleDuration):
            return continuousFrame(elapsed: rawElapsed, cycleDuration: cycleDuration)
        }
    }

    private static func pulsedFrame(elapsed rawElapsed: TimeInterval) -> Self {
        let cycle = CommaLogoAnimationMetrics.cycleDuration
        var elapsed = rawElapsed.truncatingRemainder(dividingBy: cycle)
        if elapsed < 0 { elapsed += cycle }

        guard elapsed < CommaLogoAnimationMetrics.zoomDuration else {
            return .init(
                zoom: CommaLogoAnimationMetrics.finalZoom,
                translationX: CommaLogoAnimationMetrics.finalTranslation.width,
                translationY: CommaLogoAnimationMetrics.finalTranslation.height,
                nestedScale: 1,
                nestedOpacity: 1,
                tailProgress: 0,
                ringOpacity: 0
            )
        }

        let zoomProgress = easedProgress(elapsed / CommaLogoAnimationMetrics.zoomDuration)
        let nestedScale: CGFloat
        if elapsed <= CommaLogoAnimationMetrics.nestedDelay {
            nestedScale = 0
        } else {
            nestedScale = easedProgress(
                (elapsed - CommaLogoAnimationMetrics.nestedDelay)
                    / (CommaLogoAnimationMetrics.zoomDuration
                        - CommaLogoAnimationMetrics.nestedDelay)
            )
        }

        let ringFade = (elapsed - CommaLogoAnimationMetrics.ringFadeStart)
            / (CommaLogoAnimationMetrics.ringFadeEnd - CommaLogoAnimationMetrics.ringFadeStart)
        let nestedFade = smoothstep(
            nestedScale,
            from: CommaLogoAnimationMetrics.nestedFadeStart,
            to: CommaLogoAnimationMetrics.nestedFadeEnd
        )
        let tailProgress = 1 - smoothstep(
            CGFloat(elapsed),
            from: CGFloat(CommaLogoAnimationMetrics.tailRetractStart),
            to: CGFloat(CommaLogoAnimationMetrics.tailRetractEnd)
        )

        return .init(
            zoom: 1 + (CommaLogoAnimationMetrics.finalZoom - 1) * zoomProgress,
            translationX: CommaLogoAnimationMetrics.finalTranslation.width * zoomProgress,
            translationY: CommaLogoAnimationMetrics.finalTranslation.height * zoomProgress,
            nestedScale: nestedScale,
            nestedOpacity: nestedFade,
            tailProgress: tailProgress,
            ringOpacity: 1 - CGFloat(min(max(ringFade, 0), 1))
        )
    }

    private static func continuousFrame(elapsed rawElapsed: TimeInterval, cycleDuration: TimeInterval) -> Self {
        let cycle = max(0.2, cycleDuration)
        var elapsed = rawElapsed.truncatingRemainder(dividingBy: cycle)
        if elapsed < 0 { elapsed += cycle }

        let u = elapsed / cycle
        let finalZoom = Double(CommaLogoAnimationMetrics.finalZoom)
        let zoom = CGFloat(pow(finalZoom, u))
        let zoomProgress = (zoom - 1) / (CommaLogoAnimationMetrics.finalZoom - 1)

        let uNested = max(0, (u - 0.01) / 0.99)
        let nestedZoom = CGFloat(pow(finalZoom, uNested))
        let nestedScale = (nestedZoom - 1) / (CommaLogoAnimationMetrics.finalZoom - 1)

        let nestedFade = smoothstep(
            nestedScale,
            from: CommaLogoAnimationMetrics.nestedFadeStart,
            to: CommaLogoAnimationMetrics.nestedFadeEnd
        )
        // Match the exact geometric zoomProgress thresholds of the pulsed curve so the tail
        // retracts before the crescent opens and the outgoing ring fades right as it leaves maskPath.
        let tailProgress = 1 - smoothstep(zoomProgress, from: 0.048, to: 0.478)
        let ringOpacity = 1 - smoothstep(zoomProgress, from: 0.635, to: 0.686)

        return .init(
            zoom: zoom,
            translationX: CommaLogoAnimationMetrics.finalTranslation.width * zoomProgress,
            translationY: CommaLogoAnimationMetrics.finalTranslation.height * zoomProgress,
            nestedScale: nestedScale,
            nestedOpacity: nestedFade,
            tailProgress: tailProgress,
            ringOpacity: ringOpacity
        )
    }

    private static func smoothstep(_ value: CGFloat, from edge0: CGFloat, to edge1: CGFloat) -> CGFloat {
        let t = min(max((value - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Solves the source animation's `cubic-bezier(0.77, 0, 0.175, 1)` using
    /// Newton-Raphson with a bisection fallback for guaranteed convergence.
    private static func easedProgress(_ progress: Double) -> CGFloat {
        let target = min(max(progress, 0), 1)
        if target == 0 { return 0 }
        if target == 1 { return 1 }

        // x(t) = 3(1-t)^2 t * 0.77 + 3(1-t) t^2 * 0.175 + t^3
        //      = 2.785 t^3 - 4.095 t^2 + 2.31 t
        var t = target
        for _ in 0..<6 {
            let x = ((2.785 * t - 4.095) * t + 2.31) * t - target
            if abs(x) < 1e-7 { break }
            let dx = (8.355 * t - 8.19) * t + 2.31
            guard abs(dx) > 1e-6 else { break }
            t = min(max(t - x / dx, 0), 1)
        }

        // Fallback bisection if Newton step didn't reach tolerance.
        let residual = ((2.785 * t - 4.095) * t + 2.31) * t - target
        if abs(residual) >= 1e-6 {
            var lower = 0.0
            var upper = 1.0
            for _ in 0..<20 {
                let mid = (lower + upper) * 0.5
                let x = ((2.785 * mid - 4.095) * mid + 2.31) * mid
                if x < target { lower = mid } else { upper = mid }
            }
            t = (lower + upper) * 0.5
        }

        // y(t) = 3(1-t) t^2 * 1 + t^3 = (3 - 2t) t^2
        return CGFloat((3 - 2 * t) * t * t)
    }
}
