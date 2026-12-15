import CoreGraphics
@testable import CUBackground
import Foundation
import ImageIO
import XCTest

/// A window's screenshot is a JPEG within the model's byte cap, and keys sent to the whole system never hold off the
/// user's own. (In this suite so the native-test filter of client-checks runs it.)
extension AccessibilityTreeWalkTests {
    func testAScreenshotIsAJPEGWithinTheCap() throws {
        let width = 1536, height = 960
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        // Noise over half of it: the first two qualities are over the cap, the last is under it.
        context.setFillColor(gray: 0.95, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var seed: UInt32 = 7
        for y in stride(from: 0, to: height / 2, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                context.setFillColor(red: CGFloat(seed & 0xFF) / 255, green: CGFloat(seed >> 8 & 0xFF) / 255,
                                     blue: CGFloat(seed >> 16 & 0xFF) / 255, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 4, height: 4))
            }
        }
        let image = try XCTUnwrap(context.makeImage())

        let data = try XCTUnwrap(BackgroundWindowCapture.encodeJPEGData(image))
        XCTAssertLessThanOrEqual(data.count, BackgroundWindowCapture.maxJPEGBytes)
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8])
        XCTAssertEqual(Array(data.suffix(2)), [0xFF, 0xD9])
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, nil)
        })
        XCTAssertEqual([decoded.width, decoded.height], [width, height])
    }

    func testGlobalKeysNeverHoldOffTheUsersOwn() throws {
        let source = try XCTUnwrap(GlobalKeyDispatcher.makeInputEventSource())
        XCTAssertEqual(source.localEventsSuppressionInterval, 0)
    }
}
