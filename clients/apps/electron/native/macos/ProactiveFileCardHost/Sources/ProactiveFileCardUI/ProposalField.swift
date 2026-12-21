import AppKit
import CoreGraphics
import ProactiveFileCardCore

/// The room the panel keeps around the proposal surface, in points of the panel (top-left
/// origin): enough for the floating face's three-layer shadow on every side, and, while a `···`
/// menu is open, for the part of the menu past the surface (below it, or above it).
///
/// The surface is solid (SurfacePlate): nothing behind it is blurred or sampled, so the
/// room is only ever drawn by the shadows, and the pointer passes through all of it.
enum ProposalField {
    /// `point_ask.pion`'s `point_shadow_insets`: room for the dark floating shadow (40pt blur, 18pt down) on every
    /// side, so the panel never cuts it.
    static let shadowSide: CGFloat = 64
    static let shadowTop: CGFloat = 40
    static let shadowBottom: CGFloat = 96

    /// The panel's insets around the surface, with an open menu's room above it, below it or left of it.
    static func insets(menuAbove: CGFloat = 0, menuBelow: CGFloat = 0, menuLeft: CGFloat = 0) -> NSEdgeInsets {
        NSEdgeInsets(
            top: shadowTop + menuAbove, left: max(shadowSide, menuLeft + shadowTop),
            bottom: max(shadowBottom, menuBelow + shadowTop), right: shadowSide
        )
    }

    static var insets: NSEdgeInsets { insets() }

    static func size(content: CGSize) -> CGSize {
        let insets = insets()
        return CGSize(width: content.width + insets.left + insets.right, height: content.height + insets.top + insets.bottom)
    }
}
