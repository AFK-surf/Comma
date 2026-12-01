import SwiftUI

/// Endless recursive zoom into the Comma mark while Comma is thinking or loading.
///
/// Renders at the display's native refresh rate (60/120 Hz) with a true transparent
/// cutout (`destinationOut`) so the mark reads cleanly on any surface, including
/// translucent Liquid Glass.
struct CommaLogoAnimation: View {
    var ink: Color = CommaTheme.textPrimary
    var paused = false
    /// Aligns the animated mark's outer bounds to `CommaMark.svg`'s optical inset
    /// so cross-fading between static `CommaMark` and `CommaLogoAnimation` has no size jump.
    var opticalInset = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cycleStart: Date?
    @State private var accumulatedElapsed: TimeInterval = 0

    var body: some View {
        Group {
            if reduceMotion {
                CommaLogoFrame(values: .init(), ink: ink, opticalInset: opticalInset)
            } else {
                TimelineView(.animation(paused: paused)) { timeline in
                    let elapsed: TimeInterval = {
                        guard !paused, let start = cycleStart else { return accumulatedElapsed }
                        return accumulatedElapsed + max(0, timeline.date.timeIntervalSince(start))
                    }()
                    CommaLogoFrame(
                        values: .animationFrame(elapsed: elapsed),
                        ink: ink,
                        opticalInset: opticalInset
                    )
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onAppear {
            if !paused, cycleStart == nil {
                cycleStart = Date()
            }
        }
        .onChange(of: paused) { _, isPaused in
            if isPaused {
                if let start = cycleStart {
                    accumulatedElapsed += max(0, Date().timeIntervalSince(start))
                    cycleStart = nil
                }
            } else if cycleStart == nil {
                cycleStart = Date()
            }
        }
        .accessibilityHidden(true)
    }
}

struct CommaLogoFrame: View {
    let values: CommaLogoAnimationValues
    let ink: Color
    var opticalInset = false

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            let side = min(size.width, size.height)
            let squareOrigin = CGPoint(
                x: (size.width - side) / 2,
                y: (size.height - side) / 2
            )
            let targetRect: CGRect
            if opticalInset {
                let inset = CommaLogoAnimationMetrics.markOpticalRect
                targetRect = CGRect(
                    x: squareOrigin.x + inset.minX * side,
                    y: squareOrigin.y + inset.minY * side,
                    width: inset.width * side,
                    height: inset.height * side
                )
            } else {
                targetRect = CGRect(x: squareOrigin.x, y: squareOrigin.y, width: side, height: side)
            }

            let canvasScale = min(targetRect.width, targetRect.height) / CommaLogoAnimationMetrics.canvasSize
            let canvasOffset = CGPoint(
                x: targetRect.minX + (targetRect.width - CommaLogoAnimationMetrics.canvasSize * canvasScale) / 2,
                y: targetRect.minY + (targetRect.height - CommaLogoAnimationMetrics.canvasSize * canvasScale) / 2
            )

            // Isolate into a transparency layer so `.destinationOut` punches a true
            // transparent aperture without disturbing whatever sits behind the mark.
            context.drawLayer { layerContext in
                layerContext.translateBy(x: canvasOffset.x, y: canvasOffset.y)
                layerContext.scaleBy(x: canvasScale, y: canvasScale)
                layerContext.clip(to: Self.maskPath)

                let sceneTransform = CGAffineTransform(
                    a: values.zoom,
                    b: 0,
                    c: 0,
                    d: values.zoom,
                    tx: values.translationX,
                    ty: values.translationY
                )

                if values.ringOpacity > 0 {
                    layerContext.fill(
                        Self.logoPath.applying(sceneTransform),
                        with: .color(ink.opacity(values.ringOpacity))
                    )
                }

                // Draw the zooming comma: once the growing aperture reaches within
                // 2 * tipFilletRadius of the comma's outer edge (nestedScale >= ~0.547),
                // replace the plain circle difference with an analytical filleted
                // crescent so the two opening tips stay smoothly rounded at every frame.
                if let filletedCrescent = Self.filletedCrescentPath(nestedScale: values.nestedScale) {
                    layerContext.fill(filletedCrescent.applying(sceneTransform), with: .color(ink))
                } else {
                    if values.tailProgress >= 1 {
                        layerContext.fill(Self.commaPath.applying(sceneTransform), with: .color(ink))
                    } else if values.tailProgress <= 0 {
                        layerContext.fill(Self.commaBodyPath.applying(sceneTransform), with: .color(ink))
                    } else {
                        layerContext.fill(
                            Self.morphedCommaPath(tailProgress: values.tailProgress).applying(sceneTransform),
                            with: .color(ink)
                        )
                    }

                    if values.nestedOpacity > 0, values.nestedScale > 0 {
                        let aperture = Self.apertureCirclePath(nestedScale: values.nestedScale)
                        layerContext.blendMode = .destinationOut
                        layerContext.fill(
                            aperture.applying(sceneTransform),
                            with: .color(.black.opacity(values.nestedOpacity))
                        )
                        layerContext.blendMode = .normal
                    }
                }

                if values.nestedOpacity > 0, values.nestedScale > 0 {
                    let nestedTransform = CGAffineTransform(
                        translationX: CommaLogoAnimationMetrics.nestedAnchor.x,
                        y: CommaLogoAnimationMetrics.nestedAnchor.y
                    )
                    .scaledBy(x: values.nestedScale, y: values.nestedScale)
                    .translatedBy(
                        x: -CommaLogoAnimationMetrics.nestedAnchor.x,
                        y: -CommaLogoAnimationMetrics.nestedAnchor.y
                    )

                    let recursiveTransform = CGAffineTransform(
                        translationX: CommaLogoAnimationMetrics.nestedAnchor.x,
                        y: CommaLogoAnimationMetrics.nestedAnchor.y
                    )
                    .scaledBy(
                        x: CommaLogoAnimationMetrics.recursiveScale,
                        y: CommaLogoAnimationMetrics.recursiveScale
                    )
                    .translatedBy(
                        x: -CommaLogoAnimationMetrics.recursiveSourceCenter.x,
                        y: -CommaLogoAnimationMetrics.recursiveSourceCenter.y
                    )

                    let combinedTransform = recursiveTransform
                        .concatenating(nestedTransform)
                        .concatenating(sceneTransform)

                    layerContext.fill(
                        Self.commaPath.applying(combinedTransform),
                        with: .color(ink.opacity(values.nestedOpacity))
                    )
                }
            }
        }
    }

    private static func apertureCircle(nestedScale s: CGFloat) -> (center: CGPoint, radius: CGFloat) {
        let anchor = CommaLogoAnimationMetrics.nestedAnchor
        let fullCenter = CommaLogoAnimationMetrics.apertureCenterAtFull
        let center = CGPoint(
            x: anchor.x + s * (fullCenter.x - anchor.x),
            y: anchor.y + s * (fullCenter.y - anchor.y)
        )
        let radius = s * CommaLogoAnimationMetrics.apertureRadiusAtFull
        return (center, radius)
    }

    private static func apertureCirclePath(nestedScale s: CGFloat) -> Path {
        let (c, r) = apertureCircle(nestedScale: s)
        return Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
    }

    /// Exact circle-circle difference with tangent circular fillets of radius `tipFilletRadius`
    /// on both opening tips. Returns `nil` while the aperture is still completely inside the
    /// comma body (`d + R2 <= R1 - 2 * rf`).
    private static func filletedCrescentPath(nestedScale s: CGFloat) -> Path? {
        guard s > 0 else { return nil }
        let o1 = CommaLogoAnimationMetrics.commaBodyCenter
        let r1 = CommaLogoAnimationMetrics.commaBodyRadius
        let (o2, r2) = apertureCircle(nestedScale: s)
        let rf = CommaLogoAnimationMetrics.tipFilletRadius

        let dx = o2.x - o1.x
        let dy = o2.y - o1.y
        let d = hypot(dx, dy)
        guard d > 1e-4, d + r2 > r1 - 2 * rf else { return nil }

        let a = r1 - rf
        let b = r2 + rf
        let x = (a * a - b * b + d * d) / (2 * d)
        let hSquared = a * a - x * x
        guard hSquared > 1e-6 else { return nil }
        let h = sqrt(hSquared)

        let ux = dx / d
        let uy = dy / d
        let vx = -uy
        let vy = ux

        // Lower-left (+v) and upper-right (-v) fillet centers in y-down coordinates.
        let fLower = CGPoint(x: o1.x + x * ux + h * vx, y: o1.y + x * uy + h * vy)
        let fUpper = CGPoint(x: o1.x + x * ux - h * vx, y: o1.y + x * uy - h * vy)

        let angO1ToLower = atan2(fLower.y - o1.y, fLower.x - o1.x)
        let angO1ToUpper = atan2(fUpper.y - o1.y, fUpper.x - o1.x)
        let angUpperToO2 = atan2(o2.y - fUpper.y, o2.x - fUpper.x)
        let angO2ToUpper = atan2(fUpper.y - o2.y, fUpper.x - o2.x)
        let angO2ToLower = atan2(fLower.y - o2.y, fLower.x - o2.x)
        let angLowerToO2 = atan2(o2.y - fLower.y, o2.x - fLower.x)

        return Path { path in
            // Outer circular body sweeping from lower-left tip around left & top to upper-right tip.
            path.addArc(
                center: o1,
                radius: r1,
                startAngle: .radians(angO1ToLower),
                endAngle: .radians(angO1ToUpper),
                clockwise: false
            )
            // Upper-right rounded end-cap.
            path.addArc(
                center: fUpper,
                radius: rf,
                startAngle: .radians(angO1ToUpper),
                endAngle: .radians(angUpperToO2),
                clockwise: false
            )
            // Inner concave aperture arc sweeping back to lower-left tip.
            path.addArc(
                center: o2,
                radius: r2,
                startAngle: .radians(angO2ToUpper),
                endAngle: .radians(angO2ToLower),
                clockwise: true
            )
            // Lower-left rounded end-cap.
            path.addArc(
                center: fLower,
                radius: rf,
                startAngle: .radians(angLowerToO2),
                endAngle: .radians(angO1ToLower),
                clockwise: false
            )
            path.closeSubpath()
        }
    }

    private static let commaBodyPath = Path(
        ellipseIn: CGRect(
            x: CommaLogoAnimationMetrics.commaBodyCenter.x - CommaLogoAnimationMetrics.commaBodyRadius,
            y: CommaLogoAnimationMetrics.commaBodyCenter.y - CommaLogoAnimationMetrics.commaBodyRadius,
            width: CommaLogoAnimationMetrics.commaBodyRadius * 2,
            height: CommaLogoAnimationMetrics.commaBodyRadius * 2
        )
    )

    /// Morphs `commaPath` (`tailProgress == 1`) smoothly into `commaBodyPath` (`tailProgress == 0`)
    /// by keeping the tail's outer (lower) edge anchored and tangent at the fixed right-bottom
    /// circle seam (~+47.2°) while the tip glides straight up-and-right into the circular contour.
    private static func morphedCommaPath(tailProgress p: CGFloat) -> Path {
        let center = CommaLogoAnimationMetrics.commaBodyCenter
        let bodyRadius = CommaLogoAnimationMetrics.commaBodyRadius
        let commaRadius: CGFloat = 130.84
        let radius = bodyRadius + (commaRadius - bodyRadius) * p

        // Exact angles of P6 (lower-right tangent seam) and P9 (inner notch) on `commaPath`.
        let seamAngle = atan2(630.594 - center.y, 631.448 - center.x)
        let notchAngle = atan2(663.529 - center.y, 520.570 - center.x)

        let seamPoint = CGPoint(
            x: center.x + radius * cos(seamAngle),
            y: center.y + radius * sin(seamAngle)
        )
        let notchPoint = CGPoint(
            x: center.x + radius * cos(notchAngle),
            y: center.y + radius * sin(notchAngle)
        )

        // Exact cubic Bezier approximation of the circular arc from `seamAngle` to `notchAngle`.
        let k = (4.0 / 3.0) * tan((notchAngle - seamAngle) / 4.0)
        let arcControl1 = CGPoint(
            x: seamPoint.x + k * radius * (-sin(seamAngle)),
            y: seamPoint.y + k * radius * cos(seamAngle)
        )
        let arcControl2 = CGPoint(
            x: notchPoint.x - k * radius * (-sin(notchAngle)),
            y: notchPoint.y - k * radius * cos(notchAngle)
        )

        func lerp(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * p, y: a.y + (b.y - a.y) * p)
        }

        let outerControl1 = lerp(arcControl1, CGPoint(x: 600.921, y: 662.613))
        let outerControl2 = lerp(arcControl2, CGPoint(x: 550.308, y: 698.191))
        let tipStart = lerp(notchPoint, CGPoint(x: 480.175, y: 708.083))
        let tipControl1 = lerp(notchPoint, CGPoint(x: 477.447, y: 708.468))
        let tipControl2 = lerp(notchPoint, CGPoint(x: 475.903, y: 705.159))
        let tipEnd = lerp(notchPoint, CGPoint(x: 477.946, y: 703.310))
        let innerControl1 = lerp(notchPoint, CGPoint(x: 490.729, y: 691.748))
        let innerControl2 = lerp(notchPoint, CGPoint(x: 505.726, y: 678.045))

        return Path { path in
            // Circular body sweeping from notch around left, top, and right to the fixed seam.
            path.addArc(
                center: center,
                radius: radius,
                startAngle: .radians(notchAngle),
                endAngle: .radians(seamAngle),
                clockwise: false
            )
            // Outer (lower) tail edge: always starts tangentially at `seamPoint`.
            path.addCurve(to: tipStart, control1: outerControl1, control2: outerControl2)
            // Rounded tail tip.
            path.addCurve(to: tipEnd, control1: tipControl1, control2: tipControl2)
            // Inner (upper) tail edge back to `notchPoint`.
            path.addCurve(to: notchPoint, control1: innerControl1, control2: innerControl2)
            path.closeSubpath()
        }
    }

    private static let maskPath = Path { path in
        path.move(to: CGPoint(x: 365, y: 0))
        path.addCurve(
            to: CGPoint(x: 730, y: 365),
            control1: CGPoint(x: 566.584, y: 0),
            control2: CGPoint(x: 730, y: 163.416)
        )
        path.addLine(to: CGPoint(x: 730, y: 395))
        path.addCurve(
            to: CGPoint(x: 395, y: 730),
            control1: CGPoint(x: 730, y: 580.015),
            control2: CGPoint(x: 580.015, y: 730)
        )
        path.addLine(to: CGPoint(x: 365, y: 730))
        path.addCurve(
            to: CGPoint(x: 0, y: 365),
            control1: CGPoint(x: 163.416, y: 730),
            control2: CGPoint(x: 0, y: 566.584)
        )
        path.addCurve(
            to: CGPoint(x: 365, y: 0),
            control1: CGPoint(x: 0, y: 163.416),
            control2: CGPoint(x: 163.416, y: 0)
        )
        path.closeSubpath()
    }

    private static let logoPath = Path { path in
        path.move(to: CGPoint(x: 365.205, y: 0))
        path.addCurve(
            to: CGPoint(x: 730.411, y: 365.205), control1: CGPoint(x: 566.902, y: 0),
            control2: CGPoint(x: 730.411, y: 163.508))
        path.addCurve(
            to: CGPoint(x: 721.737, y: 444.273), control1: CGPoint(x: 730.411, y: 392.364),
            control2: CGPoint(x: 727.389, y: 418.813))
        path.addCurve(
            to: CGPoint(x: 704.742, y: 445.605), control1: CGPoint(x: 719.941, y: 452.362),
            control2: CGPoint(x: 708.534, y: 452.973))
        path.addCurve(
            to: CGPoint(x: 628.529, y: 365.681), control1: CGPoint(x: 688.107, y: 413.29),
            control2: CGPoint(x: 662.342, y: 385.203))
        path.addCurve(
            to: CGPoint(x: 360.331, y: 437.565), control1: CGPoint(x: 534.639, y: 311.479),
            control2: CGPoint(x: 414.537, y: 343.676))
        path.addCurve(
            to: CGPoint(x: 432.215, y: 705.722), control1: CGPoint(x: 306.144, y: 531.45),
            control2: CGPoint(x: 338.338, y: 651.516))
        path.addCurve(
            to: CGPoint(x: 434.82, y: 707.198), control1: CGPoint(x: 433.08, y: 706.222),
            control2: CGPoint(x: 433.949, y: 706.715))
        path.addCurve(
            to: CGPoint(x: 432.968, y: 724.093), control1: CGPoint(x: 442.064, y: 711.222),
            control2: CGPoint(x: 441.112, y: 722.559))
        path.addCurve(
            to: CGPoint(x: 365.205, y: 730.411), control1: CGPoint(x: 411.011, y: 728.229),
            control2: CGPoint(x: 388.362, y: 730.411))
        path.addCurve(
            to: CGPoint(x: 0, y: 365.205), control1: CGPoint(x: 163.51, y: 730.411),
            control2: CGPoint(x: 0.00300803, y: 566.9))
        path.addCurve(
            to: CGPoint(x: 365.205, y: 0), control1: CGPoint(x: 0.000195125, y: 163.508),
            control2: CGPoint(x: 163.508, y: 0.000175857))
        path.closeSubpath()
    }

    private static let commaPath = Path { path in
        path.move(to: CGPoint(x: 429.061, y: 468.826))
        path.addCurve(
            to: CGPoint(x: 608.03, y: 420.871), control1: CGPoint(x: 465.24, y: 406.162),
            control2: CGPoint(x: 545.367, y: 384.693))
        path.addCurve(
            to: CGPoint(x: 660.141, y: 592.052), control1: CGPoint(x: 668.125, y: 455.568),
            control2: CGPoint(x: 690.333, y: 530.683))
        path.addCurve(
            to: CGPoint(x: 660.366, y: 592.27), control1: CGPoint(x: 660.216, y: 592.125),
            control2: CGPoint(x: 660.291, y: 592.197))
        path.addCurve(
            to: CGPoint(x: 656.801, y: 598.406), control1: CGPoint(x: 659.322, y: 594.203),
            control2: CGPoint(x: 658.133, y: 596.254))
        path.addCurve(
            to: CGPoint(x: 655.986, y: 599.84), control1: CGPoint(x: 656.532, y: 598.885),
            control2: CGPoint(x: 656.261, y: 599.364))
        path.addCurve(
            to: CGPoint(x: 631.448, y: 630.594), control1: CGPoint(x: 649.213, y: 611.571),
            control2: CGPoint(x: 640.898, y: 621.858))
        path.addCurve(
            to: CGPoint(x: 480.175, y: 708.083), control1: CGPoint(x: 600.921, y: 662.613),
            control2: CGPoint(x: 550.308, y: 698.191))
        path.addCurve(
            to: CGPoint(x: 477.946, y: 703.31), control1: CGPoint(x: 477.447, y: 708.468),
            control2: CGPoint(x: 475.903, y: 705.159))
        path.addCurve(
            to: CGPoint(x: 520.57, y: 663.529), control1: CGPoint(x: 490.729, y: 691.748),
            control2: CGPoint(x: 505.726, y: 678.045))
        path.addCurve(
            to: CGPoint(x: 477.015, y: 647.796), control1: CGPoint(x: 505.64, y: 660.994),
            control2: CGPoint(x: 490.898, y: 655.812))
        path.addCurve(
            to: CGPoint(x: 429.061, y: 468.826), control1: CGPoint(x: 414.351, y: 611.617),
            control2: CGPoint(x: 392.882, y: 531.489))
        path.closeSubpath()
    }
}
