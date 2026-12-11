import AppKit
import CoreGraphics
import ProactiveFileCardCore

/// The proposal rows' one field (FieldLayers, as the file suggestion's), in
/// points of the panel (top-left origin).
///
/// The blur spreads from the rows' outer envelope, a rounded rectangle around
/// every row with 22pt corners (one row gives exactly the file suggestion's
/// stadium), and fades over 36pt to the left and above, geometrically (`falloff`):
/// a line of the page near the rows keeps about as much of its contrast at its top
/// as at its bottom, so it goes soft as a whole, never sharp above and gone below.
/// The rows sit 16pt inside the window's bottom-right corner, so to the right
/// and below the field fades out 2pt short of the window's edges, as the file
/// suggestion's does toward the message box: from 12pt inside the rows, over
/// 26pt. The blur layer itself and the mist fade on the same envelope, unsquared,
/// so the first step of the blur is never a visible line; the luminance halo
/// hugs the rows themselves (their marks, words, actions and ×s), so the
/// thin undo ring and the Task badge's glyph keep their contrast too.
enum ProposalField {
    static let envelopeRadius: CGFloat = 22
    /// How far the luminance halo reaches above and below the rows' core.
    static let haloReachAbove: CGFloat = 40
    /// To the window's right and bottom edges.
    static var nearApron: CGFloat { ProposalPlacementSolver.windowInset - 2 }

    /// Room around the rows, in the panel's top-left terms.
    static var insets: NSEdgeInsets {
        NSEdgeInsets(top: FieldMetrics.apron, left: FieldMetrics.apron, bottom: nearApron, right: nearApron)
    }

    static func size(content: CGSize) -> CGSize {
        FieldMetrics.size(content: content, insets: insets)
    }

    /// The blur's strength and its layer's alpha at `t` of the apron: an exponential fall
    /// (each 11pt or so takes at most half of what is left of a line's contrast), its last
    /// fifth rounded off to zero slope so nothing marks where the field ends.
    static func falloff(_ t: Double) -> Double {
        let k = 2.5
        let clamped = min(1, max(0, t))
        let fall = (exp(-k * clamped) - exp(-k)) / (1 - exp(-k))
        let tail = clamped > 0.8 ? FieldMetrics.ramp((clamped - 0.8) / 0.2) : 0
        return fall * (1 - tail)
    }

    /// A mask's strength at a point of the field.
    static func strength(_ mask: FieldMetrics.Mask, atX x: CGFloat, y: CGFloat, content: CGSize) -> Double {
        let insets = insets
        let origin = CGPoint(x: insets.left, y: insets.top)
        // Toward the window's right and bottom edges: a fade from inside the rows.
        let inset = mask == .halo ? FieldMetrics.haloInset : FieldMetrics.coreInset
        let reach = inset + nearApron
        let towardRight = x - (origin.x + content.width - inset)
        let towardBottom = y - (origin.y + content.height - inset)
        let right = towardRight > 0 ? 1 - FieldMetrics.ramp(Double(towardRight / reach)) : 1
        let bottom = towardBottom > 0 ? 1 - FieldMetrics.ramp(Double(towardBottom / reach)) : 1
        let near = right * bottom
        switch mask {
        case .blur, .edge, .tint:
            // Distance outside the envelope (a rounded rectangle).
            let radius = min(envelopeRadius, content.height / 2, content.width / 2)
            let qx = abs(x - (origin.x + content.width / 2)) - (content.width / 2 - radius)
            let qy = abs(y - (origin.y + content.height / 2)) - (content.height / 2 - radius)
            let d = max(hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius, 0)
            let t = Double(d / FieldMetrics.apron)
            switch mask {
            case .edge:
                // The blur layer fades in over the whole apron with the blur itself.
                // `variableBlur` does not start from nothing where its mask is faint: it
                // steps to a first, visible radius, which would show as a line where the
                // layer's own alpha jumped to 1. Faded with it, that step is never seen.
                return falloff(t) * near
            case .tint:
                return (1 - FieldMetrics.ramp(t)) * near
            default:
                return falloff(t / Double(FieldMetrics.blurReach)) * near
            }
        case .halo:
            let core = CGRect(x: origin.x - 2, y: origin.y + 5, width: content.width + 4, height: content.height - 10)
            let corner: CGFloat = 10
            let dx = max(core.minX + corner - x, x - (core.maxX - corner), 0)
            let dy = max(core.minY + corner - y, y - (core.maxY - corner), 0)
            // Above and below it reaches further (to the field's top, 41pt from its core), so
            // over a line of the page near the rows the pull eases as gently as the blur; to
            // the side it keeps the file suggestion's reach, gone well inside the field.
            let d = max(hypot(dx, dy * FieldMetrics.haloReach / Self.haloReachAbove) - corner, 0)
            return (1 - FieldMetrics.ramp(Double(d / FieldMetrics.haloReach))) * near
        }
    }

    /// A mask as an image, `scale` pixels a point: white with that alpha, premultiplied.
    static func mask(_ mask: FieldMetrics.Mask, content: CGSize, scale: CGFloat) -> CGImage? {
        let size = size(content: content)
        let width = Int((size.width * scale).rounded(.up))
        let height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            let y = (CGFloat(row) + 0.5) / scale
            for column in 0..<width {
                let x = (CGFloat(column) + 0.5) / scale
                let value = UInt8((strength(mask, atX: x, y: y, content: content) * 255).rounded())
                let offset = (row * width + column) * 4
                bytes[offset] = value
                bytes[offset + 1] = value
                bytes[offset + 2] = value
                bytes[offset + 3] = value
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    static func masks(content: CGSize, scale: CGFloat) -> FieldMetrics.Masks {
        FieldMetrics.Masks(
            blur: mask(.blur, content: content, scale: scale),
            edge: mask(.edge, content: content, scale: scale),
            halo: mask(.halo, content: content, scale: scale),
            tint: mask(.tint, content: content, scale: scale)
        )
    }
}
