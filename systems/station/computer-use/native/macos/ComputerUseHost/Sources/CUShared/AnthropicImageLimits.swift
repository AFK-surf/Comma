import CoreGraphics
import Foundation

/// Vision-API image limits that the agent's screenshots must fit inside:
/// long edge ≤ 1536 px (aligned with server-side `SalixMedia.ImageInput` so
/// screenshots pass through without FFmpeg downscaling or coordinate drift),
/// total area ≤ 0.6 binary megapixels (0.6 × 1024² = 629_145).
///
/// Both modes size their screenshots with `fittedSize`, so the image the
/// model sees is the image its coordinates are mapped against.
public enum AnthropicImageLimits {
    public static let maxLongEdgePixels: Int = 1536
    public static let maxPixelArea: Int = 629_145

    /// The largest size with the source's aspect ratio that fits both
    /// limits; the source size itself when it already fits.
    public static func fittedSize(width: Int, height: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (max(1, width), max(1, height)) }
        let w = CGFloat(width)
        let h = CGFloat(height)
        let longEdgeScale = CGFloat(maxLongEdgePixels) / max(w, h)
        let areaScale = sqrt(CGFloat(maxPixelArea) / (w * h))
        let scale = min(1.0, min(longEdgeScale, areaScale))
        if scale >= 1.0 { return (width, height) }
        return (
            width: max(1, Int((w * scale).rounded())),
            height: max(1, Int((h * scale).rounded()))
        )
    }
}
