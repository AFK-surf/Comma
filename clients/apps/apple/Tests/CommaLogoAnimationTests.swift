import SwiftUI
import XCTest
@testable import Comma

final class CommaLogoAnimationTests: XCTestCase {
    func testBezierInterpolationAndMonotonicZoom() {
        // x(t) = 2.785t^3 - 4.095t^2 + 2.31t; at x = 0.5, y(t) = 0.5959707024857342.
        let expectedProgress = 0.5959707024857342
        let mid = CommaLogoAnimationValues.animationFrame(elapsed: 1.0)
        let actualProgress = (mid.zoom - 1) / (CommaLogoAnimationMetrics.finalZoom - 1)
        XCTAssertEqual(actualProgress, expectedProgress, accuracy: 1e-5)
        XCTAssertEqual(mid.translationX / CommaLogoAnimationMetrics.finalTranslation.width, expectedProgress, accuracy: 1e-5)
        XCTAssertEqual(mid.translationY / CommaLogoAnimationMetrics.finalTranslation.height, expectedProgress, accuracy: 1e-5)

        var previous = CommaLogoAnimationValues.animationFrame(elapsed: 0)
        for step in 1...200 {
            let current = CommaLogoAnimationValues.animationFrame(elapsed: Double(step) / 100)
            XCTAssertGreaterThan(current.zoom, previous.zoom)
            XCTAssertGreaterThanOrEqual(current.nestedScale, previous.nestedScale)
            XCTAssertGreaterThanOrEqual(current.nestedOpacity, previous.nestedOpacity)
            previous = current
        }
    }

    func testOutgoingRingStaysSolidUntilFinalExitWindow() {
        // Regression: the old 0.80..0.97s fade made the ring turn grey while still covering >40% of the mark.
        for t in [0.0, 0.5, 0.8, 0.9, 0.97, 1.0, 1.02] {
            XCTAssertEqual(CommaLogoAnimationValues.animationFrame(elapsed: t).ringOpacity, 1, accuracy: 1e-6)
        }
        let exitMid = CommaLogoAnimationValues.animationFrame(elapsed: 1.035)
        XCTAssertGreaterThan(exitMid.ringOpacity, 0)
        XCTAssertLessThan(exitMid.ringOpacity, 1)
        XCTAssertEqual(CommaLogoAnimationValues.animationFrame(elapsed: 1.05).ringOpacity, 0, accuracy: 1e-6)
    }

    func testNestedCommaSuppressesSubPixelPinholeThenFadesIn() {
        XCTAssertEqual(CommaLogoAnimationValues.animationFrame(elapsed: 0.0).nestedOpacity, 0)
        XCTAssertEqual(CommaLogoAnimationValues.animationFrame(elapsed: 0.5).nestedOpacity, 0)
        let emerging = CommaLogoAnimationValues.animationFrame(elapsed: 0.72)
        XCTAssertGreaterThan(emerging.nestedOpacity, 0)
        XCTAssertLessThan(emerging.nestedOpacity, 1)
        XCTAssertEqual(CommaLogoAnimationValues.animationFrame(elapsed: 0.9).nestedOpacity, 1, accuracy: 1e-6)
    }

    func testHoldAndCycleWrap() {
        let end = CommaLogoAnimationValues.animationFrame(elapsed: 2.0)
        let hold = CommaLogoAnimationValues.animationFrame(elapsed: 3.1)
        XCTAssertEqual(end, hold)
        let wrapped = CommaLogoAnimationValues.animationFrame(elapsed: CommaLogoAnimationMetrics.cycleDuration)
        XCTAssertEqual(wrapped, CommaLogoAnimationValues.animationFrame(elapsed: 0))
        let negative = CommaLogoAnimationValues.animationFrame(elapsed: -0.4)
        XCTAssertEqual(negative, CommaLogoAnimationValues.animationFrame(elapsed: 3.0))

        // Continuous cadence (used by launch loading) maintains constant perceived zoom velocity
        // across the entire cycle with no static ease-in/ease-out dead zone and wraps seamlessly.
        let cycle = CommaLogoAnimationMetrics.continuousCycleDuration
        let continuousWrap = CommaLogoAnimationValues.animationFrame(
            elapsed: cycle + 0.35,
            cadence: .continuous()
        )
        let continuousBase = CommaLogoAnimationValues.animationFrame(
            elapsed: 0.35,
            cadence: .continuous()
        )
        XCTAssertEqual(continuousWrap.zoom, continuousBase.zoom, accuracy: 1e-6)
        XCTAssertEqual(continuousWrap.nestedScale, continuousBase.nestedScale, accuracy: 1e-6)

        // Every 0.1 s step in continuous mode must visibly advance zoom (constant log-zoom rate).
        let expectedRatio = pow(Double(CommaLogoAnimationMetrics.finalZoom), 0.1 / cycle)
        for step in 0..<13 {
            let a = CommaLogoAnimationValues.animationFrame(elapsed: Double(step) * 0.1, cadence: .continuous())
            let b = CommaLogoAnimationValues.animationFrame(elapsed: Double(step + 1) * 0.1, cadence: .continuous())
            XCTAssertEqual(Double(b.zoom / a.zoom), expectedRatio, accuracy: 1e-5)
        }
    }

    @MainActor
    func testApertureIsTrueTransparentCutout() throws {
        // At t = 2.0, the ring between the outer disk and nested comma sits near (420, 500) in 730-space.
        // True destinationOut cutout must leave alpha == 0 there on a transparent canvas.
        let size: CGFloat = 200
        let renderer = ImageRenderer(
            content: CommaLogoFrame(values: .animationFrame(elapsed: 2.0), ink: .black)
                .frame(width: size, height: size)
        )
        renderer.scale = 1
        let cgImage = try XCTUnwrap(renderer.cgImage)
        let data = try XCTUnwrap(cgImage.dataProvider?.data)
        let bytes = CFDataGetBytePtr(data)!
        let bytesPerRow = cgImage.bytesPerRow
        let px = Int(round(400.0 / 730.0 * Double(size)))
        let py = Int(round(520.0 / 730.0 * Double(size)))
        let alpha = bytes[py * bytesPerRow + px * 4 + 3]
        XCTAssertEqual(alpha, 0, "Nested aperture must be truly transparent, not painted over with a solid background color")
    }
}
