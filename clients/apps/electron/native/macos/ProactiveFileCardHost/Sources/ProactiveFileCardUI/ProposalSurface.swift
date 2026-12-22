import AppKit
import ProactiveFileCardCore
import SwiftUI

// The proposal surface in Comma's own look (`comma_tokens/src/tokens_made.pion`, `comma_ui`, `point_ask.pion`): a quiet
// pill by what the person reads, a tucked deck of cards at the window's edge, and, opened, Comma's floating card with
// its 44pt header, the draft (Comma's thinking bubble while it is drafted, Comma's tables), and one bar of Comma
// buttons. Every color is a token's; nothing behind the surface is blurred or sampled.

/// The surface's geometry, in points (Comma's tokens where it has one).
enum SurfaceMetrics {
    /// `radius_2xl` the opened card, `radius_xl` a card, `radius_xl` the menu, `radius_md` a button, `radius_sm` an
    /// icon button and a menu row.
    static let outerRadius: CGFloat = 16
    static let cardRadius: CGFloat = 12
    static let menuRadius: CGFloat = 12
    static let buttonRadius: CGFloat = 8
    static let iconRadius: CGFloat = 6
    /// Kept for the rows' padding inside the surface box: the cards carry their own.
    static let paddingX: CGFloat = 0
    static let paddingY: CGFloat = 0
    /// `border_width_0_5` and `border_width_default`.
    static let hairline: CGFloat = 0.5
    static let border: CGFloat = 1
    /// The card: 400pt wide (Comma's point-to-ask panel is at most 420; the window's room down to 260), 260 to 480
    /// tall; drafting, a compact 165 (the header, 14pt, the 40pt thinking bubble and its 7pt tail, 6pt, the composer).
    static let previewWidth: CGFloat = 400
    static let previewMaxHeight: CGFloat = 480
    static let previewMinHeight: CGFloat = 260
    static let draftingHeight: CGFloat = 165
    static let minSheetWidth: CGFloat = 260
    /// Inside the sheet: the words' sides (`space_xl`), the header (`router_header_height`, its title and buttons on
    /// its middle line, `space_xl` in at both ends, a 1pt `border_secondary` rule under it), the gap under it.
    static let previewInset: CGFloat = 16
    static let barTop: CGFloat = 0
    static let barHeight: CGFloat = 44
    static let barButton: CGFloat = 28
    static let barButtonGap: CGFloat = 4
    static let bodyTop: CGFloat = 12
    static let bodyBottom: CGFloat = 6
    /// The composer's room at the card's foot: 4pt over the 38pt pill, 12pt under it (no rule above it).
    static let composerTop: CGFloat = 4
    static let composerBottom: CGFloat = 12
    static var footerHeight: CGFloat { composerTop + composerHeight + composerBottom }
    /// Comma's composer (`point_composer`'s `composer_face`): 38pt (`tw(9.5)`), `rounded-[19px]`, 12pt in at its
    /// start (`space_lg`), 4pt at its end (`space_xs`) around the 30pt round send (`round_button`).
    static let composerHeight: CGFloat = 38
    static let composerRadius: CGFloat = 19
    static let composerLeading: CGFloat = 12
    static let composerTrailing: CGFloat = 4
    /// The composer's sides: on the card's 16pt rail (`space_xl`), with its title, its draft and its actions.
    static let composerInset: CGFloat = 16
    /// Comma's `Size::Xs` button: 32 high (`space_4xl`), `px-md` (12), `radius_md`; a tertiary words-only one `px` 8.
    /// The draft's actions are Comma's bubble actions: 28pt (`h-7`) capsules, 12pt words.
    static let footerButton: CGFloat = 32
    static let actionHeight: CGFloat = 28
    static let buttonPad: CGFloat = 12
    static let tertiaryPad: CGFloat = 8
    static let composerSend: CGFloat = 30
    static let gap: CGFloat = 8
    /// Comma's thinking bubble (`point_ask.pion`): 40 high (`space_5xl`), `rounded 20`, `13 × 10` in, `space_sm`
    /// between its mark (`space_xl`) and its words; its tail 16 × 10, 8 in from its outer side, 7 below its foot.
    static let bubbleHeight: CGFloat = 40
    static let bubbleRadius: CGFloat = 20
    static let bubbleMark: CGFloat = 16
    static let tailWidth: CGFloat = 16
    static let tailHeight: CGFloat = 10
    static let tailInset: CGFloat = 8
    static let tailHang: CGFloat = 7
    /// The menu over a `···` (`context_menu.pion`): `radius_xl`, 6pt in, 32pt rows (`radius_sm`, `px-md`, a 16pt
    /// glyph `gap-md` before its words), a 1pt rule with 6pt over and under.
    static let menuWidth: CGFloat = 228
    static let menuItemHeight: CGFloat = 32
    static let menuDivider: CGFloat = 13
    static let menuPaddingY: CGFloat = 6
    static let menuPaddingX: CGFloat = 6
    static let menuGap: CGFloat = 6

    /// Narrower than this, Refine is its glyph alone.
    static func stacksControls(width: CGFloat) -> Bool { width < 300 }

    /// The menu keeps its width whatever it hangs from (a narrow pill too), within the window's room.
    static func menuWidth(room: CGFloat) -> CGFloat { min(menuWidth, max(180, room - 8)) }
    /// What a menu item keeps around its words: the plate's sides, the row's, its 16pt glyph and the 8pt gap.
    static var menuItemChrome: CGFloat { 2 * menuPaddingX + 2 * 8 + 16 + 8 }

    static func menuHeight(items: Int, divider: Bool = false) -> CGFloat {
        CGFloat(items) * menuItemHeight + 2 * menuPaddingY + (divider ? menuDivider : 0)
    }

    /// The sheet's fixed parts around its body: the header, the gap under it, the body's foot room, the bar.
    static var previewChrome: CGFloat { barTop + barHeight + bodyTop + bodyBottom + footerHeight }

    static let titleSize: CGFloat = 13
    static let previewTitleSize: CGFloat = 15
    static let bodySize: CGFloat = 13
    static let quietSize: CGFloat = 12
    static let labelSize: CGFloat = 11.5
}

/// One CSS shadow layer as SwiftUI draws it: `radius` is half the CSS blur (spread aside).
struct ShadowSpec {
    let color: Color
    let radius: CGFloat
    let y: CGFloat
}

/// Comma's colors for one appearance, every one a token of `tokens_made.pion` (light / dark).
struct SurfacePalette {
    let dark: Bool
    /// `main_panel_bg`: the floating card, the pill, the cards.
    let plate: Color
    /// `border_primary`: the card's 1pt edge, the menu's 0.5pt one.
    let border: Color
    /// `border_secondary`: the header's and the bar's rules, the pill's and the cards' edge.
    let hairline: Color
    /// `text_primary`, `text_secondary`, `text_tertiary` (quiet words), `text_quaternary` (under the shine).
    let ink: Color
    let sub: Color
    let faint: Color
    let quaternary: Color
    /// `bg_secondary_hover`: a card or the pill under the pointer.
    let hover: Color
    /// `sidebar_bg_item`: an icon button under the pointer (`close_button_node`).
    let iconHover: Color
    /// The menu: `bg_popup_secondary`, `border_primary`, `bg_quaternary` under the pointer, `text_secondary` words,
    /// `fg_secondary` glyph under the pointer.
    let menuPlate: Color
    let menuBorder: Color
    let menuHover: Color
    let menuInk: Color
    let menuIconHover: Color
    /// `fg_success_primary`, `text_warning_primary`, `text_error_primary`.
    let success: Color
    let warning: Color
    let error: Color
    /// Markdown: `markdown_text_primary`, `markdown_bg_message` (the thinking bubble), `markdown_bg_tool` (a table's
    /// ground), `markdown_bg_table` (its head), `markdown_border_table`, inline code's ground and words.
    let mdText: Color
    let mdMessage: Color
    let mdTool: Color
    let mdTable: Color
    let mdTableBorder: Color
    let codeGround: Color
    let codeInk: Color
    /// `Hierarchy::Primary`: `button_primary_bg` (`_hover`), `button_primary_border` (`_hover`), `button_primary_fg`.
    let primaryFill: Color
    let primaryFillHover: Color
    let primaryEdge: Color
    let primaryEdgeHover: Color
    let primaryInk: Color
    /// `Hierarchy::SecondaryGray`: `button_secondary_bg`, `bg_secondary` under the hand, `button_secondary_border`,
    /// `button_secondary_fg`, `text_primary` under the hand.
    let secondaryFill: Color
    let secondaryFillHover: Color
    let secondaryEdge: Color
    let secondaryInk: Color
    /// `Hierarchy::TertiaryGray`: `button_tertiary_bg_hover`, `button_tertiary_fg` (`_hover`).
    let tertiaryFillHover: Color
    let tertiaryInk: Color
    let tertiaryInkHover: Color
    /// Disabled: `bg_disabled`, `border_secondary`, `text_disabled`.
    let disabledFill: Color
    let disabledEdge: Color
    let disabledInk: Color
    /// `point_floating_shadow` (the opened card), `shadow_md` (the pill, the cards), `shadow_lg` (the menu),
    /// `shadow_xs` (a raised button).
    let floating: [ShadowSpec]
    let raised: [ShadowSpec]
    let menuShadows: [ShadowSpec]
    let buttonShadows: [ShadowSpec]

    var title: Color { ink }
    var body: Color { ink }

    static func of(_ scheme: ColorScheme, increasedContrast: Bool = false) -> SurfacePalette {
        let palette = scheme == .dark ? dark : light
        return increasedContrast ? palette.increased : palette
    }

    static func hex(_ value: UInt32, _ opacity: Double = 1) -> Color {
        Color(
            .sRGB, red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255, opacity: opacity
        )
    }

    /// A CSS shadow color `0xRRGGBBAA`.
    static func rgba(_ value: UInt32) -> Color { hex(value >> 8, Double(value & 0xFF) / 255) }

    static let light = SurfacePalette(
        dark: false, plate: hex(0xFDFDFD), border: hex(0xDFE0E2), hairline: hex(0xF1F1F2),
        ink: hex(0x1A1B1D), sub: hex(0x494C50), faint: hex(0x5B5E62), quaternary: hex(0x7F8286),
        hover: hex(0xF5F5F6), iconHover: hex(0xDFE0E2),
        menuPlate: hex(0xFFFFFF), menuBorder: hex(0xDFE0E2), menuHover: hex(0xF1F1F2), menuInk: hex(0x494C50),
        menuIconHover: hex(0x494C50),
        success: hex(0x079455), warning: hex(0xF79009), error: hex(0xD92D20),
        mdText: hex(0x1A1B1D), mdMessage: hex(0xF1F1F2), mdTool: hex(0xFFFFFF), mdTable: hex(0xF5F5F6),
        mdTableBorder: hex(0xDFE0E2), codeGround: hex(0xF1F1F2), codeInk: hex(0x912018),
        primaryFill: hex(0x205BFF), primaryFillHover: hex(0x1040F2), primaryEdge: hex(0x1040F2),
        primaryEdgeHover: hex(0x092FC0), primaryInk: hex(0xFFFFFF),
        secondaryFill: hex(0xFFFFFF), secondaryFillHover: hex(0xFAFAFA), secondaryEdge: hex(0xDFE0E2),
        secondaryInk: hex(0x212326),
        tertiaryFillHover: hex(0xFAFAFA), tertiaryInk: hex(0x5B5E62), tertiaryInkHover: hex(0x494C50),
        disabledFill: hex(0xF5F5F6), disabledEdge: hex(0xF1F1F2), disabledInk: hex(0xB6B8BB),
        floating: [
            ShadowSpec(color: rgba(0x10182829), radius: 16, y: 12), ShadowSpec(color: rgba(0x1018281A), radius: 6, y: 4),
            ShadowSpec(color: rgba(0x10182814), radius: 1.5, y: 1),
        ],
        raised: [ShadowSpec(color: rgba(0x1018280F), radius: 2, y: 2), ShadowSpec(color: rgba(0x1018281A), radius: 4, y: 4)],
        menuShadows: [ShadowSpec(color: rgba(0x10182808), radius: 3, y: 4), ShadowSpec(color: rgba(0x10182814), radius: 8, y: 12)],
        buttonShadows: [ShadowSpec(color: rgba(0x1018280D), radius: 1, y: 1)]
    )

    static let dark = SurfacePalette(
        dark: true, plate: hex(0x18191B), border: hex(0x393B3F), hairline: hex(0x26282B),
        ink: hex(0xF6F6F7), sub: hex(0xD0D1D3), faint: hex(0xA3A5A9), quaternary: hex(0xA3A5A9),
        hover: hex(0x26282B), iconHover: hex(0x212326),
        menuPlate: hex(0x2C2E31), menuBorder: hex(0x393B3F), menuHover: hex(0x393B3F), menuInk: hex(0xD0D1D3),
        menuIconHover: hex(0xD0D1D3),
        success: hex(0x17B26A), warning: hex(0xFDB022), error: hex(0xF97066),
        mdText: hex(0xF6F6F7), mdMessage: hex(0x333538), mdTool: hex(0x18191B), mdTable: hex(0x333538),
        mdTableBorder: hex(0x494C50), codeGround: hex(0x212326), codeInk: hex(0xF97066),
        primaryFill: hex(0x205BFF), primaryFillHover: hex(0x1040F2), primaryEdge: hex(0x1040F2),
        primaryEdgeHover: hex(0x092FC0), primaryInk: hex(0xFFFFFF),
        secondaryFill: hex(0x18191B), secondaryFillHover: hex(0x18191B), secondaryEdge: hex(0x333538),
        secondaryInk: hex(0xD0D1D3),
        tertiaryFillHover: hex(0x2C2E31), tertiaryInk: hex(0xA3A5A9), tertiaryInkHover: hex(0xECEDEE),
        disabledFill: hex(0x26282B), disabledEdge: hex(0x26282B), disabledInk: hex(0x7E8185),
        floating: [
            ShadowSpec(color: rgba(0x0000008F), radius: 20, y: 18), ShadowSpec(color: rgba(0x00000066), radius: 8, y: 6),
            ShadowSpec(color: rgba(0x00000052), radius: 1.5, y: 1),
        ],
        raised: [ShadowSpec(color: rgba(0x0000005C), radius: 2, y: 2), ShadowSpec(color: rgba(0x0000007A), radius: 4, y: 4)],
        menuShadows: [ShadowSpec(color: rgba(0x0000003D), radius: 3, y: 4), ShadowSpec(color: rgba(0x00000066), radius: 8, y: 12)],
        buttonShadows: [ShadowSpec(color: rgba(0x00000052), radius: 1, y: 1)]
    )

    /// Increase Contrast: edges and rules take the tertiary words' ink, quiet words the secondary's.
    var increased: SurfacePalette {
        SurfacePalette(
            dark: dark, plate: plate, border: faint, hairline: faint.opacity(0.6), ink: ink, sub: ink, faint: sub,
            quaternary: sub, hover: hover, iconHover: iconHover, menuPlate: menuPlate, menuBorder: faint,
            menuHover: menuHover, menuInk: ink, menuIconHover: menuIconHover, success: success, warning: warning,
            error: error, mdText: mdText, mdMessage: mdMessage, mdTool: mdTool, mdTable: mdTable, mdTableBorder: faint,
            codeGround: codeGround, codeInk: codeInk, primaryFill: primaryFill, primaryFillHover: primaryFillHover,
            primaryEdge: primaryEdge, primaryEdgeHover: primaryEdgeHover, primaryInk: primaryInk,
            secondaryFill: secondaryFill, secondaryFillHover: secondaryFillHover, secondaryEdge: faint,
            secondaryInk: ink, tertiaryFillHover: tertiaryFillHover, tertiaryInk: sub, tertiaryInkHover: ink,
            disabledFill: disabledFill, disabledEdge: faint, disabledInk: sub, floating: floating, raised: raised,
            menuShadows: menuShadows, buttonShadows: buttonShadows
        )
    }
}

/// The host's own words, in the app's language (Main says which; else the system's).
struct ProposalStrings {
    let chinese: Bool

    init(locale: String) {
        let tag = locale.isEmpty ? (Locale.preferredLanguages.first ?? "en") : locale
        chinese = tag.lowercased().hasPrefix("zh")
    }

    var more: String { chinese ? "更多" : "More" }
    var pause: String { chinese ? "暂停 30 分钟" : "Pause 30m" }
    func mute(_ host: String) -> String { chinese ? "静音 \(host)" : "Mute \(host)" }
    var dismiss: String { chinese ? "关闭" : "Dismiss" }
    var popOut: String { chinese ? "在窗口中打开" : "Open in window" }
    var collapse: String { chinese ? "收起" : "Collapse" }
    var copy: String { chinese ? "复制" : "Copy" }
    var copied: String { chinese ? "已复制" : "Copied" }
    var insert: String { chinese ? "插回原文" : "Insert back" }
    var createTask: String { chinese ? "转成 Task" : "Make a Task" }
    var refine: String { chinese ? "微调…" : "Refine…" }
    var refining: String { chinese ? "正在微调…" : "Refining…" }
    var placeholder: String { chinese ? "想怎么改？" : "How should it change?" }
    var send: String { chinese ? "发送" : "Send" }
    var instructionTooLong: String { chinese ? "修改要求请控制在 500 字节内" : "Keep instructions under 500 bytes." }
    var streaming: String { chinese ? "正在起草…" : "Drafting…" }
    var unverified: String { chinese ? "暂未核验，可在窗口中打开" : "Not verified — open in window" }
    var open: String { chinese ? "打开" : "Open" }
}

// MARK: - Paper

/// Shadow layers drawn under a shape, each on its own (never a shadow of a shadow).
struct ShadowStack<S: Shape>: View {
    let shape: S
    let layers: [ShadowSpec]
    let ground: Color

    var body: some View {
        ZStack {
            ForEach(Array(layers.enumerated()), id: \.offset) { _, layer in
                shape.fill(ground).shadow(color: layer.color, radius: layer.radius, y: layer.y)
            }
        }
    }
}

/// Comma's face (`comma_ui::face`): a ground, an edge and its shadows. The opened card by default
/// (`point_floating_face`: `main_panel_bg`, 1pt `border_primary`, the three floating layers); the pill and the cards
/// give their own (`border_secondary`, `shadow_md`).
struct SurfacePlate: View {
    let palette: SurfacePalette
    var radius: CGFloat = SurfaceMetrics.outerRadius
    var face: Color?
    var edge: Color?
    var shadows: [ShadowSpec]?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            shape.fill(face ?? palette.plate)
            shape.strokeBorder(edge ?? palette.border, lineWidth: SurfaceMetrics.border)
        }
        .background(ShadowStack(shape: shape, layers: shadows ?? palette.floating, ground: face ?? palette.plate))
        .accessibilityHidden(true)
    }
}

/// Comma's button hierarchies the sheet uses (`comma_ui/src/button.pion`).
enum ButtonHierarchy {
    case primary, secondaryGray, tertiaryGray
}

/// Comma's `button_node` at `Size::Xs`: 32 high, `radius_md`, `px-md` (8 for a words-only tertiary), 13pt medium,
/// held at 0.97. Primary and SecondaryGray stand raised (a 1pt edge, `shadow_xs`, their surface's inner light:
/// `.comma-btn-surface-primary`'s white 10%→0 sheen and 1px white 20% top light, `-secondary`'s white 72% top light
/// (dark 0.5px white 8%); held, an inner shade instead). Disabled: `bg_disabled`, `border_secondary`, `text_disabled`,
/// flat.
struct SurfaceButton: View {
    let label: String
    var symbol: String?
    /// The symbol's own ink (Copied's check, `fg_success_primary`).
    var symbolInk: Color?
    var hierarchy: ButtonHierarchy = .secondaryGray
    let hovered: Bool
    let pressed: Bool
    var enabled = true
    var busy = false
    /// Comma's bubble action: a 28pt capsule (`h-7 rounded-full`), 12pt words, `px` 12 (Primary) or 10.
    var capsule = false
    var fills = false
    let palette: SurfacePalette

    var body: some View {
        let shape = RoundedRectangle(
            cornerRadius: capsule ? SurfaceMetrics.actionHeight / 2 : SurfaceMetrics.buttonRadius, style: .continuous
        )
        let height = capsule ? SurfaceMetrics.actionHeight : SurfaceMetrics.footerButton
        let textSize: CGFloat = capsule ? 12 : SurfaceMetrics.bodySize
        let pad: CGFloat = capsule ? (hierarchy == .primary ? 12 : 10)
            : hierarchy == .tertiaryGray ? SurfaceMetrics.tertiaryPad : SurfaceMetrics.buttonPad
        let hand = (hovered || pressed) && enabled
        let fill: Color, edge: Color, ink: Color
        if !enabled {
            // (a raised one on `bg_disabled` in its `border_secondary` edge; a tertiary one its words alone)
            (fill, edge, ink) = hierarchy == .tertiaryGray
                ? (palette.tertiaryFillHover.opacity(0), .clear, palette.disabledInk)
                : (palette.disabledFill, palette.disabledEdge, palette.disabledInk)
        } else {
            switch hierarchy {
            case .primary:
                (fill, edge, ink) = hand
                    ? (palette.primaryFillHover, palette.primaryEdgeHover, palette.primaryInk)
                    : (palette.primaryFill, palette.primaryEdge, palette.primaryInk)
            case .secondaryGray:
                (fill, edge, ink) = hand
                    ? (palette.secondaryFillHover, palette.secondaryEdge, palette.ink)
                    : (palette.secondaryFill, palette.secondaryEdge, palette.secondaryInk)
            case .tertiaryGray:
                (fill, edge, ink) = hand
                    ? (palette.tertiaryFillHover, .clear, palette.tertiaryInkHover)
                    : (palette.tertiaryFillHover.opacity(0), .clear, palette.tertiaryInk)
            }
        }
        let raised = enabled && hierarchy != .tertiaryGray
        let held = pressed && enabled
        return HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(symbolInk ?? ink)
            }
            Text(label).font(.system(size: textSize, weight: .medium)).lineLimit(1).fixedSize()
        }
        .foregroundStyle(ink)
        .opacity(busy ? 0 : 1)
        .overlay { if busy { CardSpinner(color: ink).frame(width: 11, height: 11) } }
        .padding(.horizontal, pad)
        .frame(maxWidth: fills ? .infinity : nil)
        .frame(height: height)
        .background {
            ZStack {
                if raised && !held {
                    ShadowStack(shape: shape, layers: palette.buttonShadows, ground: fill)
                }
                shape.fill(fill)
                if raised {
                    surface(shape, held: held)
                }
            }
        }
        .overlay(shape.strokeBorder(edge, lineWidth: hierarchy == .tertiaryGray ? 0 : SurfaceMetrics.border))
        .scaleEffect(held ? 0.97 : 1)
        // The label, its box and its edge move as one: a parent's spring never pulls the words off the box.
        .geometryGroup()
        .animation(.easeOut(duration: 0.12), value: hovered)
        .animation(.easeOut(duration: 0.08), value: pressed)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
    }

    /// The raised surface's inner light (or, held, its inner shade), clipped to the button.
    @ViewBuilder
    private func surface(_ shape: RoundedRectangle, held: Bool) -> some View {
        if held {
            shape.fill(.clear)
                .overlay(alignment: .top) {
                    LinearGradient(
                        colors: [Color.black.opacity(hierarchy == .primary ? 0.18 : 0.06), .clear],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 3)
                }
                .clipShape(shape)
        } else if hierarchy == .primary {
            LinearGradient(colors: [Color.white.opacity(0.1), Color.white.opacity(0)], startPoint: .top, endPoint: .bottom)
                .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.2)).frame(height: 1) }
                .clipShape(shape)
        } else {
            shape.fill(.clear)
                .overlay(alignment: .top) {
                    Rectangle().fill(Color.white.opacity(palette.dark ? 0.08 : 0.72)).frame(height: palette.dark ? 0.5 : 1)
                }
                .clipShape(shape)
        }
    }
}

/// Comma's `close_button_node` (a TertiaryGray icon-only `Size::Xs` button): clear at rest in `text_tertiary`,
/// `sidebar_bg_item` and `text_primary` under the pointer, `radius_sm`, held at 0.94.
struct SurfaceIconButton: View {
    let symbol: String
    let label: String
    let hovered: Bool
    let pressed: Bool
    var size: CGFloat = 22
    var weight: Font.Weight = .medium
    var glyph: CGFloat = 12
    let palette: SurfacePalette

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: glyph, weight: weight))
            .foregroundStyle(hovered || pressed ? palette.ink : palette.faint)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: SurfaceMetrics.iconRadius, style: .continuous)
                    .fill(hovered || pressed ? palette.iconHover : .clear)
            )
            .scaleEffect(pressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: hovered)
            .animation(.easeOut(duration: 0.08), value: pressed)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Comma's marks

/// An SVG path's `d` (M, L, H, V, C, A, Z, absolute and relative) as a CGPath, arcs as cubic curves: Comma's marks
/// drawn as vectors, sharp at any scale.
enum SVGPath {
    static func cgPath(_ d: String) -> CGPath {
        let path = CGMutablePath()
        var tokens: [String] = []
        var number = ""
        func flush() { if !number.isEmpty { tokens.append(number); number = "" } }
        for ch in d {
            if ch.isLetter && ch != "e" && ch != "E" {
                flush(); tokens.append(String(ch))
            } else if ch == "-" {
                if let last = number.last, last == "e" || last == "E" { number.append(ch) } else { flush(); number.append(ch) }
            } else if ch == "." {
                if number.contains(".") && !(number.last == "e" || number.last == "E") { flush() }
                number.append(ch)
            } else if ch == "," || ch == " " || ch == "\n" || ch == "\t" {
                flush()
            } else {
                number.append(ch)
            }
        }
        flush()
        var index = 0
        var command: Character = "M"
        var current = CGPoint.zero
        var start = CGPoint.zero
        func next() -> CGFloat {
            defer { index += 1 }
            return index < tokens.count ? CGFloat(Double(tokens[index]) ?? 0) : 0
        }
        // Arc flags may run together ("01" is two flags).
        func flag() -> Bool {
            guard index < tokens.count else { return false }
            let t = tokens[index]
            if t.count > 1, t.hasPrefix("0") || t.hasPrefix("1") {
                tokens[index] = String(t.dropFirst())
                if tokens[index].hasPrefix(".") { tokens[index] = "0" + tokens[index] }
                return t.hasPrefix("1")
            }
            index += 1
            return t == "1"
        }
        while index < tokens.count {
            if let c = tokens[index].first, tokens[index].count == 1, c.isLetter {
                command = c
                index += 1
                if c == "Z" || c == "z" {
                    path.closeSubpath()
                    current = start
                    continue
                }
            }
            let relative = command.isLowercase
            let base = relative ? current : .zero
            switch command.uppercased() {
            case "M":
                current = CGPoint(x: base.x + next(), y: base.y + next())
                start = current
                path.move(to: current)
                command = relative ? "l" : "L"
            case "L":
                current = CGPoint(x: base.x + next(), y: base.y + next())
                path.addLine(to: current)
            case "H":
                current = CGPoint(x: (relative ? current.x : 0) + next(), y: current.y)
                path.addLine(to: current)
            case "V":
                current = CGPoint(x: current.x, y: (relative ? current.y : 0) + next())
                path.addLine(to: current)
            case "C":
                let c1 = CGPoint(x: base.x + next(), y: base.y + next())
                let c2 = CGPoint(x: base.x + next(), y: base.y + next())
                current = CGPoint(x: base.x + next(), y: base.y + next())
                path.addCurve(to: current, control1: c1, control2: c2)
            case "A":
                let rx = abs(next()), ry = abs(next()), angle = next()
                let large = flag(), sweep = flag()
                let end = CGPoint(x: base.x + next(), y: base.y + next())
                arc(path, from: current, to: end, rx: rx, ry: ry, angle: angle, large: large, sweep: sweep)
                current = end
            default:
                index += 1
            }
        }
        return path
    }

    /// An SVG elliptical arc as cubic curves (the endpoint-to-center conversion of SVG 1.1, F.6.5).
    private static func arc(
        _ path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, rx: CGFloat, ry: CGFloat, angle: CGFloat,
        large: Bool, sweep: Bool
    ) {
        guard rx > 0, ry > 0, p0 != p1 else { path.addLine(to: p1); return }
        let phi = angle * .pi / 180, cosP = cos(phi), sinP = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosP * dx + sinP * dy, y1 = -sinP * dx + cosP * dy
        var rx = rx, ry = ry
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var coef = sqrt(max(0, num / den))
        if large == sweep { coef = -coef }
        let cx1 = coef * rx * y1 / ry, cy1 = -coef * ry * x1 / rx
        let cx = cosP * cx1 - sinP * cy1 + (p0.x + p1.x) / 2
        let cy = sinP * cx1 + cosP * cy1 + (p0.y + p1.y) / 2
        func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let a = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
            return a
        }
        let theta1 = ang(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = ang((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep, delta > 0 { delta -= 2 * .pi }
        if sweep, delta < 0 { delta += 2 * .pi }
        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / CGFloat(segments)
        let k = 4 / 3 * tan(step / 4)
        func point(_ t: CGFloat) -> CGPoint {
            CGPoint(x: cx + rx * cos(t) * cosP - ry * sin(t) * sinP, y: cy + rx * cos(t) * sinP + ry * sin(t) * cosP)
        }
        func derivative(_ t: CGFloat) -> CGPoint {
            CGPoint(x: -rx * sin(t) * cosP - ry * cos(t) * sinP, y: -rx * sin(t) * sinP + ry * cos(t) * cosP)
        }
        var t = theta1
        for _ in 0..<segments {
            let t2 = t + step
            let a = point(t), b = point(t2), da = derivative(t), db = derivative(t2)
            path.addCurve(
                to: b, control1: CGPoint(x: a.x + k * da.x, y: a.y + k * da.y),
                control2: CGPoint(x: b.x - k * db.x, y: b.y - k * db.y)
            )
            t = t2
        }
    }
}

/// A path of Comma's (`icons_made.pion`), in its own view box, scaled to the shape's rect.
struct CommaPathShape: Shape {
    let path: Path
    let viewBox: CGSize

    func path(in rect: CGRect) -> Path {
        path.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: rect.width / viewBox.width, y: rect.height / viewBox.height)
        )
    }
}

/// Comma's vector marks (`comma_icons/src/icons_made.pion`).
enum CommaMarks {
    /// `comma_product_mark` (20 × 20).
    static let productMark = Path(SVGPath.cgPath(
        "M10 2a8 8 0 0 1 7.81 9.732c-.04.177-.29.19-.372.03a4.3 4.3 0 0 0-1.67-1.752 4.3 4.3 0 0 0-5.875 1.575 4.3 4.3 0 0 0 1.575 5.874l.057.033c.159.088.138.336-.04.37A8 8 0 1 1 10 2Zm1.399 10.27a2.87 2.87 0 0 1 3.92-1.05 2.87 2.87 0 0 1 1.142 3.749l.005.005a3.786 3.786 0 0 1-.096.166 2.868 2.868 0 0 1-.538.673 4.79 4.79 0 0 1-3.314 1.698c-.06.008-.093-.065-.048-.105.28-.253.608-.554.933-.871a2.87 2.87 0 0 1-2.004-4.265Z"
    ))
    /// `chat_message_tail` (24 × 14).
    static let messageTail = Path(SVGPath.cgPath(
        "M21.8078 0C20.0078 1 19.7594 6.40089 23.4997 12.4998C24.2565 13.7338 23.6023 13.9471 21.4402 13.7338C13.9997 12.9998 9.00268 3.99981 0 3.99981C0.00810194 3.99979 13.0078 0.499757 13.0078 0.499757C15.5075 1.01693 21.8078 0 21.8078 0Z"
    ))
}

/// Comma's product mark, `side` across, in `ink`, as a vector.
struct CommaProductMark: View {
    var side: CGFloat = SurfaceMetrics.bubbleMark
    let ink: Color

    var body: some View {
        CommaPathShape(path: CommaMarks.productMark, viewBox: CGSize(width: 20, height: 20))
            .fill(ink)
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// Comma's composer colors (`tokens_made.pion`, light / dark): `ai_input_panel_bg_input` face, 1pt `border_primary`
/// edge, `shadow_xs` (`shadow_dark_xs`), `text_primary` words, `text_placeholder`, `fg_brand_primary` caret; the send
/// is `button_primary_bg` (`_hover`) with `ai_input_panel_icon_fg`, or `ai_input_panel_bg_disabled` with
/// `ai_input_panel_icon_disabled`; busy, `ai_input_panel_icon_primary`.
struct ComposerPalette {
    let face: Color
    let edge: Color
    let shadow: Color
    let text: Color
    let placeholder: Color
    let caret: Color
    let send: Color
    let sendHover: Color
    let sendIcon: Color
    let disabled: Color
    let disabledIcon: Color
    let busyIcon: Color

    static func hex(_ value: UInt32, _ alpha: Double = 1) -> Color { SurfacePalette.hex(value, alpha) }

    static let light = ComposerPalette(
        face: hex(0xFFFFFF), edge: hex(0xDFE0E2), shadow: Color(.sRGB, red: 16 / 255, green: 24 / 255, blue: 40 / 255, opacity: 0x0D / 255),
        text: hex(0x1A1B1D), placeholder: hex(0xB6B8BB), caret: hex(0x092FC0),
        send: hex(0x205BFF), sendHover: hex(0x1040F2), sendIcon: hex(0xFFFFFF),
        disabled: hex(0xF5F5F6), disabledIcon: hex(0xDFE0E2), busyIcon: hex(0x7F8286)
    )

    static let dark = ComposerPalette(
        face: hex(0x26282B), edge: hex(0x333538), shadow: Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0x52 / 255),
        text: hex(0xF6F6F7), placeholder: hex(0x7E8185), caret: hex(0x1040F2),
        send: hex(0x205BFF), sendHover: hex(0x1040F2), sendIcon: hex(0xFFFFFF),
        disabled: hex(0x333538), disabledIcon: hex(0x494C50), busyIcon: hex(0xB6B8BB)
    )

    static func of(dark: Bool) -> ComposerPalette { dark ? .dark : .light }
}

/// Comma's composer face: the 38pt pill, its 1pt edge and its `shadow_xs` (0, 1, blur 2).
struct ComposerFace: View {
    let palette: ComposerPalette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SurfaceMetrics.composerRadius, style: .continuous)
        shape.fill(palette.face)
            .overlay(shape.strokeBorder(palette.edge, lineWidth: 1))
            .shadow(color: palette.shadow, radius: 1, y: 1)
    }
}

/// Comma's `composer_send` (`round_button`): a 30pt circle with the 16pt up arrow; brand blue with words to send,
/// the panel's disabled grey without; a small spinner while a refinement runs. A press scales it to 0.94
/// (`motion_scale_action_pressed`).
struct ComposerSendButton: View {
    let ready: Bool
    let busy: Bool
    let hovered: Bool
    var pressed = false
    let label: String
    let palette: ComposerPalette

    var body: some View {
        let live = ready && !busy
        ZStack {
            Circle().fill(live ? (hovered ? palette.sendHover : palette.send) : palette.disabled)
            if busy {
                CardSpinner(color: palette.busyIcon).frame(width: 11, height: 11)
            } else {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(live ? palette.sendIcon : palette.disabledIcon)
            }
        }
        .frame(width: SurfaceMetrics.composerSend, height: SurfaceMetrics.composerSend)
        .scaleEffect(pressed && live ? 0.94 : 1)
        .animation(.easeOut(duration: 0.12), value: live)
        .animation(.easeOut(duration: 0.12), value: hovered)
        .animation(.easeOut(duration: 0.08), value: pressed)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - The menu

/// What a `···` offers. Opened from the sheet, Open in window first; from a card or the pill, the pause and the
/// mute only: the × beside it already dismisses.
enum ProposalMenuChoice: String, Hashable, CaseIterable {
    case popOut, pause, mute
}

/// Comma's context menu (`context_menu.pion`, `floating.pion` `menu_row_look`): `bg_popup_secondary`, `radius_xl`,
/// 0.5pt `border_primary`, `shadow_lg`, 6pt in; 32pt rows (`radius_sm`, `px-md`), a 16pt glyph `gap-md` before
/// 13pt medium `text_secondary` words, `bg_quaternary` and an `fg_secondary` glyph under the pointer; a 1pt
/// `border_secondary` rule after Open in window.
struct ProposalMenuView: View {
    let choices: [ProposalMenuChoice]
    let siteHost: String?
    let strings: ProposalStrings
    var width: CGFloat = SurfaceMetrics.menuWidth
    let hovered: ProposalMenuChoice?
    let palette: SurfacePalette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SurfaceMetrics.menuRadius, style: .continuous)
        VStack(spacing: 0) {
            ForEach(choices, id: \.self) { choice in
                let on = hovered == choice
                HStack(spacing: 8) {
                    Image(systemName: symbol(choice))
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(on ? palette.menuIconHover : palette.faint)
                        .frame(width: 16, height: 16)
                    Text(label(choice))
                        .font(.system(size: SurfaceMetrics.titleSize, weight: .medium))
                        .foregroundStyle(palette.menuInk)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: SurfaceMetrics.menuItemHeight)
                .background(
                    RoundedRectangle(cornerRadius: SurfaceMetrics.iconRadius, style: .continuous)
                        .fill(on ? palette.menuHover : .clear)
                )
                .reportPart(ProposalPartsKey.menuRow, choice.part)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                if choice == .popOut, choices.count > 1 {
                    Rectangle().fill(palette.hairline).frame(height: SurfaceMetrics.border)
                        .frame(height: SurfaceMetrics.menuDivider)
                }
            }
        }
        .padding(.horizontal, SurfaceMetrics.menuPaddingX)
        .padding(.vertical, SurfaceMetrics.menuPaddingY)
        .frame(width: width)
        .reportPart(ProposalPartsKey.menuRow, .menuPlate)
        .background(ZStack {
            ShadowStack(shape: shape, layers: palette.menuShadows, ground: palette.menuPlate)
            shape.fill(palette.menuPlate)
        })
        .overlay(shape.strokeBorder(palette.menuBorder, lineWidth: SurfaceMetrics.hairline))
    }

    private func symbol(_ choice: ProposalMenuChoice) -> String {
        switch choice {
        case .popOut: "arrow.up.right"
        case .pause: "pause"
        case .mute: "speaker.slash"
        }
    }

    private func label(_ choice: ProposalMenuChoice) -> String {
        switch choice {
        case .popOut: strings.popOut
        case .pause: strings.pause
        case .mute: strings.mute(siteHost ?? "")
        }
    }
}

extension ProposalMenuChoice {
    var part: ProposalPart {
        switch self {
        case .popOut: .menuPopOut
        case .pause: .menuPause
        case .mute: .menuMute
        }
    }
}

// MARK: - Markdown

/// The few blocks a draft is made of: headings, tables, list items and paragraphs.
enum DraftBlock: Equatable {
    case heading(level: Int, text: String)
    case table(header: [String], rows: [[String]])
    case bullet(text: String, marker: String)
    case paragraph(String)

    /// The blocks, without a first heading that only repeats `title` (case and spaces aside): the bar says it.
    static func parse(_ markdown: String, droppingTitle title: String) -> [DraftBlock] {
        var blocks = parse(markdown)
        if case let .heading(_, text)? = blocks.first,
           text.trimmingCharacters(in: .whitespaces).lowercased() == title.trimmingCharacters(in: .whitespaces).lowercased() {
            blocks.removeFirst()
        }
        return blocks
    }

    static func parse(_ markdown: String) -> [DraftBlock] {
        var blocks: [DraftBlock] = []
        var paragraph: [String] = []
        var table: [[String]] = []
        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }
        func flushTable() {
            if let header = table.first { blocks.append(.table(header: header, rows: Array(table.dropFirst()))) }
            table = []
        }
        for raw in markdown.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("|") {
                flushParagraph()
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                // The rule under a table's header row.
                if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-:".contains($0) } }) { continue }
                table.append(cells)
                continue
            }
            flushTable()
            if line.isEmpty {
                flushParagraph()
            } else if line.hasPrefix("#") {
                flushParagraph()
                let level = line.prefix { $0 == "#" }.count
                blocks.append(.heading(level: min(level, 3), text: line.dropFirst(level).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                flushParagraph()
                blocks.append(.bullet(text: String(line.dropFirst(2)), marker: "•"))
            } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
                      line[line.index(after: dot)...].hasPrefix(" ") {
                flushParagraph()
                blocks.append(.bullet(
                    text: line[line.index(after: dot)...].trimmingCharacters(in: .whitespaces),
                    marker: String(line[...dot])
                ))
            } else {
                paragraph.append(line)
            }
        }
        flushParagraph()
        flushTable()
        return blocks
    }
}

/// Inline Markdown in a line of the draft: emphasis in 600 `ink`; inline code in Comma's
/// `markdown_text_inline_code` on `markdown_bg_inline_code`.
func inlineMarkdown(
    _ text: String, size: CGFloat = SurfaceMetrics.bodySize, ink: Color? = nil, palette: SurfacePalette? = nil
) -> AttributedString {
    var string = (try? AttributedString(
        markdown: text, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    )) ?? AttributedString(text)
    for run in string.runs {
        guard let intent = run.inlinePresentationIntent else { continue }
        if intent.contains(.stronglyEmphasized) {
            string[run.range].font = .system(size: size, weight: .semibold)
            if let ink { string[run.range].foregroundColor = ink }
        }
        if intent.contains(.code), let palette {
            string[run.range].font = .system(size: size * 0.92, design: .monospaced)
            string[run.range].foregroundColor = palette.codeInk
            string[run.range].backgroundColor = palette.codeGround
        }
    }
    return string
}

/// The draft in Comma's markdown: `markdown_text_primary` words (13/20), small round marks, Comma's tables, 14pt
/// between a table and the words after it.
struct DraftBodyView: View {
    let blocks: [DraftBlock]
    let palette: SurfacePalette
    /// The room the draft has across (its tables lay out to it).
    var width: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                content(block)
                    .padding(.top, index == 0 ? 0 : gap(before: block, after: blocks[index - 1]))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gap(before block: DraftBlock, after previous: DraftBlock) -> CGFloat {
        if case .table = previous { return 14 }
        if case .table = block { return 14 }
        if case .bullet = block, case .bullet = previous { return 6 }
        return 10
    }

    @ViewBuilder
    private func content(_ block: DraftBlock) -> some View {
        switch block {
        case let .heading(_, text):
            Text(inlineMarkdown(text, size: SurfaceMetrics.bodySize, palette: palette))
                .font(.system(size: SurfaceMetrics.bodySize, weight: .semibold))
                .foregroundStyle(palette.mdText)
        case let .paragraph(text):
            Text(inlineMarkdown(text, ink: palette.mdText, palette: palette))
                .font(.system(size: SurfaceMetrics.bodySize))
                .foregroundStyle(palette.mdText)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)
        case let .bullet(text, marker):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if marker == "•" {
                    Circle().fill(palette.faint).frame(width: 3.5, height: 3.5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3.5 }
                } else {
                    Text(marker).font(.system(size: SurfaceMetrics.bodySize).monospacedDigit()).foregroundStyle(palette.faint)
                }
                Text(inlineMarkdown(text, ink: palette.mdText, palette: palette))
                    .font(.system(size: SurfaceMetrics.bodySize))
                    .foregroundStyle(palette.mdText)
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case let .table(header, rows):
            DraftTable(header: header, rows: rows, palette: palette, width: width)
        }
    }
}

/// The draft's table, set as Comma's draft preview sets one: no frame, no filled head, no box in the card. Its head
/// in 12pt medium `text_tertiary` over a 1pt `border_primary` rule; its rows in 13pt, each over a 1pt
/// `border_secondary` rule but the last; the first column in `text_primary`, taking the room left and wrapping in it
/// whole; the others in `text_secondary` tabular digits, as wide as their words, 14pt apart. Where the first column
/// would keep less than `minFirst`, each row stands as its own small group of lines.
struct DraftTable: View {
    let header: [String]
    let rows: [[String]]
    let palette: SurfacePalette
    /// The room across; with it, a table whenever its first column keeps `minFirst`, else each row as lines.
    var width: CGFloat?

    static let minFirst: CGFloat = 80
    static let columnGap: CGFloat = 14
    static let headPad: CGFloat = 6
    static let rowPad: CGFloat = 8
    static let headSize: CGFloat = 12

    /// What the table needs besides its first column: the other columns' words and the 14pt between columns.
    var fixedWidth: CGFloat {
        let count = max(columns, 1)
        var total = Self.columnGap * CGFloat(count - 1)
        for column in 1..<max(count, 1) { total += width(column) }
        return total
    }

    var body: some View {
        if let width {
            if width - fixedWidth >= Self.minFirst { table } else { blocks }
        } else {
            ViewThatFits(in: .horizontal) {
                table
                blocks
            }
        }
    }

    private var columns: Int { max(header.count, rows.map(\.count).max() ?? 0) }

    private func cell(_ row: [String], _ column: Int) -> String { column < row.count ? row[column] : "" }

    func width(_ column: Int) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: SurfaceMetrics.bodySize, weight: .regular)
        let head = NSFont.systemFont(ofSize: Self.headSize, weight: .medium)
        let widths = [(cell(header, column) as NSString).size(withAttributes: [.font: head]).width.rounded(.up)]
            + rows.map { (cell($0, column) as NSString).size(withAttributes: [.font: font]).width.rounded(.up) }
        return (widths.max() ?? 0) + 2
    }

    private func line(_ texts: [String], header isHeader: Bool) -> some View {
        let count = max(columns, 1)
        let size = isHeader ? Self.headSize : SurfaceMetrics.bodySize
        let weight: Font.Weight = isHeader ? .medium : .regular
        return HStack(alignment: .firstTextBaseline, spacing: Self.columnGap) {
            // (the first column takes the room left and wraps in it, whole: never cut)
            Text(inlineMarkdown(texts.first ?? "", ink: palette.ink, palette: palette))
                .font(.system(size: size, weight: weight))
                .foregroundStyle(isHeader ? palette.faint : palette.ink)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(1..<count, id: \.self) { column in
                Text(inlineMarkdown(column < texts.count ? texts[column] : "", ink: palette.ink, palette: palette))
                    .font(.system(size: size, weight: weight).monospacedDigit())
                    .foregroundStyle(isHeader ? palette.faint : palette.sub)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: width(column), alignment: .leading)
            }
        }
        .padding(.vertical, isHeader ? Self.headPad : Self.rowPad)
    }

    private var table: some View {
        VStack(spacing: 0) {
            line(header, header: true)
            Rectangle().fill(palette.border).frame(height: SurfaceMetrics.border)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                line(row, header: false)
                if index < rows.count - 1 {
                    Rectangle().fill(palette.hairline).frame(height: SurfaceMetrics.border)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var blocks: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A head without rows still says its columns.
            if rows.isEmpty, !header.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(header.enumerated()), id: \.offset) { column, text in
                        Text(inlineMarkdown(text, ink: palette.mdText, palette: palette))
                            .font(.system(size: column == 0 ? SurfaceMetrics.bodySize : SurfaceMetrics.quietSize, weight: column == 0 ? .semibold : .regular))
                            .foregroundStyle(column == 0 ? palette.mdText : palette.faint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                VStack(alignment: .leading, spacing: 3) {
                    Text(inlineMarkdown(cell(row, 0), ink: palette.mdText, palette: palette))
                        .font(.system(size: SurfaceMetrics.bodySize, weight: .semibold))
                        .foregroundStyle(palette.mdText)
                    ForEach(1..<max(header.count, row.count, 1), id: \.self) { column in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(inlineMarkdown(cell(header, column))).foregroundStyle(palette.faint)
                            Text(inlineMarkdown(cell(row, column))).foregroundStyle(palette.mdText)
                        }
                        .font(.system(size: SurfaceMetrics.quietSize).monospacedDigit())
                    }
                }
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                if index < rows.count - 1 {
                    Rectangle().fill(palette.hairline).frame(height: SurfaceMetrics.border)
                }
            }
        }
    }
}

// MARK: - Comma's thinking

/// Comma's shine over words while work runs (`gradientShimmerBand.ts`, `chat.pion` `shine_band_ink`): a band
/// sweeping across them at 105deg in 2000ms on `cubic-bezier(0.76, 0, 0.24, 1)`, 300ms still, then again. Transparent at
/// its ends, the words' own ink 42% toward `brand_300` (`brand_50` after its middle), `brand_300`, `brand_200`,
/// `brand_100` at its middle. Still where motion is reduced or the clock is held (`frozenNow`).
struct ShineText: View {
    let text: String
    var size: CGFloat = SurfaceMetrics.bodySize
    var weight: Font.Weight = .regular
    let base: Color
    let still: Bool

    static let brand300 = SurfacePalette.hex(0x3B7CFF)
    static let brand200 = SurfacePalette.hex(0x619EFF)
    static let brand100 = SurfacePalette.hex(0x8CBFFF)
    static let brand50 = SurfacePalette.hex(0xB8DDFF)
    static let sweep: TimeInterval = 2.0
    static let cycle: TimeInterval = 2.3

    /// The band's half-width: 5pt a character up to 48, scaled to 13/14 (`shine_spread`).
    var spread: CGFloat { min(CGFloat(text.count) * 5, 48) * size / 14 }

    var body: some View {
        let words = Text(text).font(.system(size: size, weight: weight))
        if still {
            words.foregroundStyle(base)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
                words.foregroundStyle(base)
                    .overlay {
                        GeometryReader { proxy in
                            band(width: proxy.size.width, at: context.date)
                        }
                        .mask(words)
                    }
            }
        }
    }

    /// Where the band's middle is now (nil while it rests between sweeps).
    static func middle(width: CGFloat, spread: CGFloat, time: TimeInterval) -> CGFloat? {
        let phase = time.truncatingRemainder(dividingBy: cycle)
        guard phase < sweep else { return nil }
        let k = Self.ease(phase / sweep)
        return -spread + CGFloat(k) * (width + 2 * spread)
    }

    /// `cubic-bezier(0.76, 0, 0.24, 1)` at `t`.
    static func ease(_ t: Double) -> Double {
        UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.76, y: 0), endControlPoint: UnitPoint(x: 0.24, y: 1)).value(at: t)
    }

    private func band(width: CGFloat, at date: Date) -> AnyView {
        guard let middle = Self.middle(width: width, spread: spread, time: date.timeIntervalSinceReferenceDate), width > 0
        else { return AnyView(Color.clear) }
        let mid = spread * 0.72, core = mid * 0.44, inner = core / 3
        func at(_ d: CGFloat) -> CGFloat { min(max((middle + d) / width, 0), 1) }
        let left = mix(base, Self.brand300), right = mix(base, Self.brand50)
        return AnyView(
            LinearGradient(
                stops: [
                    .init(color: left.opacity(0), location: at(-spread)),
                    .init(color: left, location: at(-mid)),
                    .init(color: Self.brand300, location: at(-core)),
                    .init(color: Self.brand200, location: at(-inner)),
                    .init(color: Self.brand100, location: at(0)),
                    .init(color: Self.brand50, location: at(core)),
                    .init(color: right, location: at(mid)),
                    .init(color: right.opacity(0), location: at(spread)),
                ],
                startPoint: .leading, endPoint: .trailing
            )
        )
    }

    /// The words' ink 42% toward a brand color.
    private func mix(_ a: Color, _ b: Color) -> Color {
        let x = NSColor(a).usingColorSpace(.sRGB) ?? .gray, y = NSColor(b).usingColorSpace(.sRGB) ?? .blue
        return Color(
            .sRGB, red: x.redComponent + (y.redComponent - x.redComponent) * 0.42,
            green: x.greenComponent + (y.greenComponent - x.greenComponent) * 0.42,
            blue: x.blueComponent + (y.blueComponent - x.blueComponent) * 0.42, opacity: 1
        )
    }
}

/// Comma's thinking bubble (`point_ask.pion`, `.comma-chat-thinking-bubble`): 40 high, `rounded 20` on
/// `markdown_bg_message`, its tail (`chat_message_tail`, mirrored, someone else's) under its leading corner; Comma's
/// mark and the shining words in it. Its ground breathes, `1 + 0.0125 · (1 − cos 2πφ)` over 3.6s, still where motion is
/// reduced or the clock is held.
struct ThinkingBubble: View {
    let text: String
    let palette: SurfacePalette
    let still: Bool

    var body: some View {
        HStack(spacing: 6) {
            CommaProductMark(side: SurfaceMetrics.bubbleMark, ink: palette.ink)
            ShineText(text: text, base: palette.quaternary, still: still)
                .lineLimit(1)
        }
        .padding(.horizontal, 13)
        .frame(height: SurfaceMetrics.bubbleHeight)
        .background(alignment: .bottomLeading) {
            if still {
                ground(scale: 1)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.6) / 3.6
                    ground(scale: 1 + 0.0125 * (1 - cos(2 * .pi * phase)))
                }
            }
        }
        .padding(.bottom, SurfaceMetrics.tailHang)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func ground(scale: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: SurfaceMetrics.bubbleRadius, style: .continuous)
            .fill(palette.mdMessage)
            .overlay(alignment: .bottomLeading) {
                CommaPathShape(path: CommaMarks.messageTail, viewBox: CGSize(width: 24, height: 14))
                    .fill(palette.mdMessage)
                    .frame(width: SurfaceMetrics.tailWidth, height: SurfaceMetrics.tailHeight)
                    .scaleEffect(x: -1, y: 1)
                    .offset(x: SurfaceMetrics.tailInset, y: SurfaceMetrics.tailHang)
            }
            .scaleEffect(scale)
    }
}
