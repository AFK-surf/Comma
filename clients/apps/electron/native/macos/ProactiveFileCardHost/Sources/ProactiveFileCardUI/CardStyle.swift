import AppKit
import ProactiveFileCardCore
import SwiftUI

/// The suggestion's geometry, in points. There is no card: the content floats
/// over a field of blur behind it (FieldLayers), and only its controls take
/// the pointer.
package enum CardMetrics {
    /// The content's height: a 36pt picture or sheet with 4pt above and below.
    package static let height: CGFloat = 44
    package static let inset: CGFloat = 4
    /// A picture's square.
    package static let thumbnail: CGFloat = 36
    package static let thumbnailRadius: CGFloat = 8
    /// The paper icon: a sheet's proportions, the thumbnail's height.
    package static let paperSize = CGSize(width: 28, height: 36)
    package static let visualGap: CGFloat = 10
    package static let textGap: CGFloat = 10
    /// The system's type ramp: headline-ish name, caption reason, control label.
    static let titleSize: CGFloat = 13
    static let subtitleSize: CGFloat = 11
    static let buttonTextSize: CGFloat = 12
    /// The action is a light capsule; it brightens under the pointer.
    static let buttonHeight: CGFloat = 24
    static let buttonPadding: CGFloat = 9
    static let dismissSize: CGFloat = 18
    /// Between the capsule and the ×'s circle; each control's target reaches
    /// half of it, so neither covers the other.
    static let dismissGap: CGFloat = 6
    /// How far past a control its target reaches, at most.
    static let targetSlop: CGFloat = 4
    /// The content is as wide as its words need, between these.
    static let minWidth: CGFloat = 200
    static let maxWidth: CGFloat = 288

    package static func visualWidth(_ content: CardContent) -> CGFloat {
        content.fileKind == .image && content.thumbnailPNG != nil ? thumbnail : paperSize.width
    }

    static func buttonWidth(_ label: String) -> CGFloat {
        textWidth(label, size: buttonTextSize, weight: .medium) + buttonPadding * 2
    }

    /// The width that shows the name, the reason and the action whole, within
    /// the limits; a longer name shortens in its middle.
    package static func width(for content: CardContent) -> CGFloat {
        let title = textWidth(content.fileName, size: titleSize, weight: .medium)
        let subtitle = textWidth(content.reason, size: subtitleSize, weight: .regular)
        let fixed = visualWidth(content) + visualGap + textGap
            + buttonWidth(content.primaryActionLabel) + dismissGap + dismissSize
        let natural = (fixed + max(title, subtitle)).rounded(.up)
        guard natural > maxWidth else { return max(natural, minWidth) }
        // The name is shortened: the content is as wide as what it then shows,
        // so the words keep 10pt from the action whatever the name.
        let shown = MiddleTruncation.fit(content.fileName, width: maxWidth - fixed) {
            textWidth($0, size: titleSize, weight: .medium)
        }
        let fitted = fixed + max(textWidth(shown, size: titleSize, weight: .medium), subtitle)
        return min(max(fitted.rounded(.up), minWidth), maxWidth)
    }

    /// The room the name has in content `width` wide.
    static func titleWidth(for content: CardContent, label: String, width: CGFloat) -> CGFloat {
        width - visualWidth(content) - visualGap - textGap - buttonWidth(label) - dismissGap - dismissSize
    }

    /// The name as it fits, cut between words (MiddleTruncation).
    static func fittedName(for content: CardContent, label: String, width: CGFloat) -> String {
        let room = titleWidth(for: content, label: label, width: width)
        return MiddleTruncation.fit(content.fileName, width: room) {
            textWidth($0, size: titleSize, weight: .medium)
        }
    }

    static func textWidth(_ text: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        // Whole points, as SwiftUI lays text out.
        return (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    package static func contentSize(width: CGFloat) -> CGSize { CGSize(width: width, height: height) }
}

struct ShadowLayer {
    let color: Color
    let radius: CGFloat
    let y: CGFloat
}

/// Colors for one appearance. Nothing sits under the words but the field, so
/// every color here reads at 4.5:1 or more (3:1 for the ×) against the darkest
/// (light) or lightest (dark) luminance the field lets through under them
/// (FieldTone.limit).
package struct CardPalette {
    package let title: Color
    package let subtitle: Color
    package let action: Color
    package let actionFill: Color
    package let actionFillHover: Color
    package let actionFillPressed: Color
    package let dismissGlyph: Color
    package let dismissGlyphHover: Color
    package let dismissFillHover: Color
    package let paper: PaperPalette
    package let thumbnailEdge: Color
    let thumbnailShadow: ShadowLayer

    package static func of(_ scheme: ColorScheme, increasedContrast: Bool = false) -> CardPalette {
        switch (scheme == .dark, increasedContrast) {
        case (false, false): .light
        case (true, false): .dark
        case (false, true): .lightIncreased
        case (true, true): .darkIncreased
        }
    }

    static func gray(_ value: Double, blue: Double = 0.008) -> Color {
        Color(.sRGB, red: value, green: value, blue: min(1, value + blue), opacity: 1)
    }

    static let light = CardPalette(
        title: gray(0.05),
        subtitle: gray(0.16),
        // On the capsule, which darkens the field a little more.
        action: .black,
        actionFill: .black.opacity(0.1),
        actionFillHover: .black.opacity(0.15),
        actionFillPressed: .black.opacity(0.21),
        dismissGlyph: gray(0.26, blue: 0.02),
        dismissGlyphHover: gray(0.114),
        dismissFillHover: .black.opacity(0.08),
        paper: .light,
        thumbnailEdge: .black.opacity(0.1),
        thumbnailShadow: ShadowLayer(color: .black.opacity(0.16), radius: 1.5, y: 0.75)
    )

    static let dark = CardPalette(
        title: gray(0.961),
        subtitle: gray(0.88),
        action: .white,
        actionFill: .white.opacity(0.12),
        actionFillHover: .white.opacity(0.19),
        actionFillPressed: .white.opacity(0.25),
        dismissGlyph: gray(0.72, blue: 0.02),
        dismissGlyphHover: gray(0.961),
        dismissFillHover: .white.opacity(0.12),
        paper: .dark,
        thumbnailEdge: .white.opacity(0.14),
        thumbnailShadow: ShadowLayer(color: .black.opacity(0.45), radius: 1.5, y: 0.75)
    )

    static let lightIncreased = CardPalette(
        title: .black,
        subtitle: gray(0.08),
        action: .black,
        actionFill: .black.opacity(0.12),
        actionFillHover: .black.opacity(0.18),
        actionFillPressed: .black.opacity(0.24),
        dismissGlyph: gray(0.12),
        dismissGlyphHover: .black,
        dismissFillHover: .black.opacity(0.12),
        paper: .light,
        thumbnailEdge: .black.opacity(0.3),
        thumbnailShadow: ShadowLayer(color: .black.opacity(0.2), radius: 1.5, y: 0.75)
    )

    static let darkIncreased = CardPalette(
        title: .white,
        subtitle: gray(0.95),
        action: .white,
        actionFill: .white.opacity(0.18),
        actionFillHover: .white.opacity(0.26),
        actionFillPressed: .white.opacity(0.32),
        dismissGlyph: gray(0.88),
        dismissGlyphHover: .white,
        dismissFillHover: .white.opacity(0.16),
        paper: .dark,
        thumbnailEdge: .white.opacity(0.35),
        thumbnailShadow: ShadowLayer(color: .black.opacity(0.5), radius: 1.5, y: 0.75)
    )
}

/// The paper icon's materials: a soft sheet, a folded corner a shade lighter
/// than the page, and a glyph and type label in grey that reads at 3:1 on it.
package struct PaperPalette {
    package let pageTop: Color
    package let pageBottom: Color
    package let edge: Color
    package let flapNearFold: Color
    package let flapTip: Color
    package let flapShadow: Color
    package let glyph: Color
    package let label: Color
    let shadows: [ShadowLayer]

    static let light = PaperPalette(
        pageTop: Color(red: 0.993, green: 0.993, blue: 0.996),
        pageBottom: Color(red: 0.952, green: 0.952, blue: 0.964),
        edge: .black.opacity(0.1),
        flapNearFold: .white,
        flapTip: Color(red: 0.968, green: 0.968, blue: 0.976),
        flapShadow: .black.opacity(0.2),
        glyph: Color(red: 0.54, green: 0.54, blue: 0.56),
        label: Color(red: 0.5, green: 0.5, blue: 0.52),
        shadows: [
            ShadowLayer(color: .black.opacity(0.12), radius: 1.5, y: 0.75),
            ShadowLayer(color: .black.opacity(0.07), radius: 0.4, y: 0.25),
        ]
    )

    static let dark = PaperPalette(
        pageTop: Color(red: 0.353, green: 0.353, blue: 0.375),
        pageBottom: Color(red: 0.298, green: 0.298, blue: 0.322),
        edge: .white.opacity(0.12),
        flapNearFold: Color(red: 0.46, green: 0.46, blue: 0.482),
        flapTip: Color(red: 0.388, green: 0.388, blue: 0.41),
        flapShadow: .black.opacity(0.5),
        glyph: Color(red: 0.72, green: 0.72, blue: 0.745),
        label: Color(red: 0.68, green: 0.68, blue: 0.705),
        shadows: [
            ShadowLayer(color: .black.opacity(0.5), radius: 2, y: 1),
            ShadowLayer(color: .black.opacity(0.35), radius: 0.4, y: 0.25),
        ]
    )
}
