import AppKit
import ProactiveFileCardCore
import SwiftUI

/// The parts of the content the pointer can act on.
package enum CardTarget: Hashable {
    /// The file itself: dragging it carries the file out.
    case visual
    case primary
    case dismiss
}

/// Every part of the content whose frame is reported: the targets, and the
/// two lines of words (for measuring them in snapshots).
package enum CardPart: Hashable {
    case visual
    case title
    case subtitle
    case primary
    case dismiss
}

/// What the suggestion shows and how the pointer is over it. The host view
/// owns the pointer; SwiftUI only draws.
@MainActor
package final class CardModel: ObservableObject {
    @Published package private(set) var content: CardContent?
    @Published package private(set) var thumbnail: NSImage?
    @Published package var actionMode: ActionMode = .attach
    @Published package var primaryActionLabel = "" {
        didSet { refreshName() }
    }
    /// Replaces the reason once the mode changes, saying why.
    @Published package var notice: String?
    @Published package var hovered: CardTarget?
    @Published package var pressed: CardTarget?
    @Published package var dragging = false
    @Published package var opensUpward = true
    @Published package var reduceMotion = false
    @Published package var increasedContrast = false
    /// Set when a card is shown, from what it says (CardMetrics.width).
    @Published package var contentWidth: CGFloat = CardMetrics.minWidth {
        didSet { refreshName() }
    }
    /// The name as it fits the content's width, cut between words.
    @Published package private(set) var shownName = ""
    /// Where each part was laid out, in the content's own space (top-left origin).
    package var regions: [CardPart: CGRect] = [:]
    /// A control pressed through assistive tech, which has no pointer to follow.
    var activate: ((CardTarget) -> Void)?

    package init() {}

    package var insets: NSEdgeInsets { FieldMetrics.insets(opensUpward: opensUpward) }
    package var contentSize: CGSize { CardMetrics.contentSize(width: contentWidth) }
    package var fieldSize: CGSize { FieldMetrics.size(content: contentSize, insets: insets) }
    package var canDrag: Bool { content?.canDrag ?? false }

    package func load(_ content: CardContent) {
        if content.thumbnailPNG != self.content?.thumbnailPNG {
            thumbnail = content.fileKind == .image ? content.thumbnailPNG.flatMap(NSImage.init(data:)) : nil
        } else if content.fileKind != .image {
            thumbnail = nil
        }
        self.content = content
        actionMode = content.actionMode
        primaryActionLabel = content.primaryActionLabel
        notice = nil
        hovered = nil
        pressed = nil
        dragging = false
        refreshName()
    }

    /// The text in the box moved: only where the card goes against it changes.
    func updateAnchoring(_ placement: AnchorPlacement) {
        guard case let .anchored(rect, _, winNo) = content?.placementSpec else { return }
        content?.placementSpec = .anchored(anchorRect: rect, placement: placement, targetWindowNumber: winNo)
    }

    package func updateThumbnail(_ data: Data) {
        guard var current = content, current.fileKind == .image, let image = NSImage(data: data) else { return }
        current.thumbnailPNG = data
        content = current
        thumbnail = image
        refreshName()
    }

    func clear() {
        content = nil
        thumbnail = nil
        notice = nil
        hovered = nil
        pressed = nil
        dragging = false
        regions = [:]
        shownName = ""
    }

    package var subtitle: String {
        if let notice, !notice.isEmpty { return notice }
        return content?.reason ?? ""
    }

    var dismissLabel: String {
        guard let label = content?.dismissLabel, !label.isEmpty else { return CardStrings.dismiss }
        return label
    }

    private func refreshName() {
        guard let content else { return }
        let name = CardMetrics.fittedName(for: content, label: primaryActionLabel, width: contentWidth)
        if name != shownName { shownName = name }
    }
}

/// The content: the file, its name and why it is offered, one action and the
/// ×. No container: it floats over the field behind it (FieldLayers).
package struct CardView: View {
    @ObservedObject package var model: CardModel
    @Environment(\.colorScheme) private var colorScheme

    package init(model: CardModel) {
        self.model = model
    }

    package var body: some View {
        let palette = CardPalette.of(colorScheme, increasedContrast: model.increasedContrast)
        let dragPressed = model.canDrag && model.pressed == .visual && !model.dragging
        if let content = model.content {
            HStack(spacing: 0) {
                CardVisual(
                    content: content,
                    thumbnail: model.thumbnail,
                    // With Reduce Motion the open hand alone says it can be dragged.
                    lifted: model.canDrag && model.hovered == .visual && model.pressed == nil
                        && !model.dragging && !model.reduceMotion,
                    pressed: dragPressed,
                    dimmed: model.dragging
                )
                .reportRegion(.visual)
                .padding(.trailing, CardMetrics.visualGap)
                .accessibilityElement()
                .accessibilityLabel(Self.fileDescription(content))

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.shownName)
                        .font(.system(size: CardMetrics.titleSize, weight: .medium))
                        .foregroundStyle(palette.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .reportRegion(.title)
                        .opacity(model.dragging ? 0.35 : (dragPressed ? 0.78 : 1))
                        .animation(.easeOut(duration: 0.1), value: dragPressed)
                        .animation(.easeOut(duration: 0.15), value: model.dragging)
                    SwappingText(text: model.subtitle, reduceMotion: model.reduceMotion)
                        .font(.system(size: CardMetrics.subtitleSize))
                        .foregroundStyle(palette.subtitle)
                        .reportRegion(.subtitle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, CardMetrics.textGap)
                .accessibilityElement(children: .combine)

                CardPrimaryButton(
                    label: model.primaryActionLabel,
                    hovered: model.hovered == .primary,
                    pressed: model.pressed == .primary && model.hovered == .primary,
                    reduceMotion: model.reduceMotion,
                    outlined: model.increasedContrast,
                    palette: palette
                )
                .reportRegion(.primary)
                .accessibilityAction { model.activate?(.primary) }

                CardDismissButton(
                    label: model.dismissLabel,
                    hovered: model.hovered == .dismiss,
                    pressed: model.pressed == .dismiss && model.hovered == .dismiss,
                    palette: palette
                )
                .reportRegion(.dismiss)
                .accessibilityAction { model.activate?(.dismiss) }
                .padding(.leading, CardMetrics.dismissGap)
            }
            .padding(.vertical, CardMetrics.inset)
            .frame(width: model.contentWidth, height: CardMetrics.height)
            .coordinateSpace(name: CardRegionsKey.space)
            .onPreferenceChange(CardRegionsKey.self) { regions in
                MainActor.assumeIsolated { model.regions = regions }
            }
            .accessibilityElement(children: .contain)
        }
    }

    static func fileDescription(_ content: CardContent) -> String {
        [content.fileName, content.sourceLabel, content.ageLabel]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

/// The panel's content: the suggestion at its place in the field, which
/// reaches past it on every side (FieldMetrics.insets).
struct CardRoot: View {
    @ObservedObject var model: CardModel

    var body: some View {
        CardView(model: model)
            .padding(.trailing, model.insets.right)
            .padding(.top, model.insets.top)
            // Pinned to the panel's top-right, as the suggestion sits on the
            // box's trailing end: content that widens in place grows to the
            // left and never slides, even for the frame before the panel does.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
    }
}

// MARK: - Parts

/// The file as a picture: its own pixels when it is an image with a preview,
/// the paper icon otherwise. Pressed, it gives a little at once; hovered, it
/// lifts a little, the cue that it can be dragged out; while dragged, it fades.
struct CardVisual: View {
    let content: CardContent
    let thumbnail: NSImage?
    var lifted = false
    var pressed = false
    var dimmed = false

    var body: some View {
        Group {
            if content.fileKind == .image, content.thumbnailPNG != nil, let thumbnail {
                CardThumbnail(image: thumbnail)
            } else {
                let type = Self.fileType(content)
                PaperIcon(glyph: FileGlyph(fileExtension: type), label: FileGlyph.label(forExtension: type))
            }
        }
        .frame(width: CardMetrics.visualWidth(content), height: CardMetrics.thumbnail)
        .scaleEffect(lifted ? 1.04 : 1)
        .opacity(dimmed ? 0.35 : (pressed ? 0.78 : 1))
        .animation(.easeOut(duration: 0.1), value: pressed)
        .animation(.spring(response: 0.28, dampingFraction: 1), value: lifted)
        .animation(.easeOut(duration: 0.15), value: dimmed)
    }

    static func fileType(_ content: CardContent) -> String {
        if !content.fileExtension.isEmpty { return content.fileExtension }
        let name = content.fileName as NSString
        return name.pathExtension
    }
}

/// The dragged icon component: the file's visual with a subtle lifted shadow.
package struct CardDragIcon: View {
    let content: CardContent
    let thumbnail: NSImage?
    @Environment(\.colorScheme) private var colorScheme

    static let padding: CGFloat = 10

    package var body: some View {
        CardVisual(content: content, thumbnail: thumbnail)
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.42 : 0.18),
                radius: 4, x: 0, y: 2
            )
            .padding(Self.padding)
    }
}

/// The dragged filename pill: compact rounded capsule matching the card's title.
package struct CardDragLabel: View {
    let name: String
    let increasedContrast: Bool
    @Environment(\.colorScheme) private var colorScheme

    static let horizontalPadding: CGFloat = 7
    static let verticalPadding: CGFloat = 2.5
    static let shadowPadding: CGFloat = 5
    static let inset = CGSize(
        width: horizontalPadding + shadowPadding,
        height: verticalPadding + shadowPadding
    )

    package var body: some View {
        let palette = CardPalette.of(colorScheme, increasedContrast: increasedContrast)
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let fill: Color = dark
            ? Color(.sRGB, red: 0.17, green: 0.17, blue: 0.19, opacity: increasedContrast ? 0.96 : 0.92)
            : Color(.sRGB, white: 1, opacity: increasedContrast ? 0.96 : 0.92)
        let stroke: Color = dark
            ? .white.opacity(increasedContrast ? 0.30 : 0.14)
            : .black.opacity(increasedContrast ? 0.24 : 0.10)
        Text(name)
            .font(.system(size: CardMetrics.titleSize, weight: .medium))
            .foregroundStyle(palette.title)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, Self.verticalPadding)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(stroke, lineWidth: increasedContrast ? 1 : 0.5))
            .shadow(color: .black.opacity(dark ? 0.45 : 0.16), radius: 3, x: 0, y: 1.5)
            .padding(Self.shadowPadding)
    }
}

/// A picture cropped to a continuous-corner square, with a hairline inside its
/// edge that keeps a pale picture from melting into what is behind, and an
/// ordinary shadow: the picture is opaque, so the shadow shows only outside it.
struct CardThumbnail: View {
    let image: NSImage
    var side: CGFloat = CardMetrics.thumbnail
    var radius: CGFloat = CardMetrics.thumbnailRadius
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = CardPalette.of(colorScheme)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(width: side, height: side)
            .clipShape(shape)
            .overlay(shape.strokeBorder(palette.thumbnailEdge, lineWidth: 0.5))
            .compositingGroup()
            .shadow(
                color: palette.thumbnailShadow.color, radius: palette.thumbnailShadow.radius,
                x: 0, y: palette.thumbnailShadow.y
            )
            .accessibilityHidden(true)
    }
}

/// The action: a light capsule that brightens under the pointer and gives a
/// little the moment it is pressed, before the release that acts.
struct CardPrimaryButton: View {
    let label: String
    let hovered: Bool
    let pressed: Bool
    let reduceMotion: Bool
    /// Increase Contrast: a defined edge as well as the fill.
    var outlined = false
    let palette: CardPalette
    /// Its action is on its way: a small spinner turns where the words were,
    /// in a capsule that keeps its width.
    var busy = false

    var body: some View {
        let fill = pressed ? palette.actionFillPressed : hovered ? palette.actionFillHover : palette.actionFill
        let shape = Capsule(style: .continuous)
        // A whole number of points wide, so its ends fall on pixels at 1× too.
        let width = CardMetrics.buttonWidth(label)
        SwappingText(text: label, reduceMotion: reduceMotion)
            .font(.system(size: CardMetrics.buttonTextSize, weight: .medium))
            .foregroundStyle(palette.action)
            .fixedSize()
            .opacity(busy ? 0 : 1)
            .overlay {
                if busy {
                    CardSpinner(color: palette.action)
                        .frame(width: 11, height: 11)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: busy)
            .frame(width: width, height: CardMetrics.buttonHeight)
            .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 1), value: width)
            .background(shape.fill(fill))
            .overlay {
                if outlined { shape.strokeBorder(palette.action.opacity(0.55), lineWidth: 1) }
            }
            .animation(.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.15), value: hovered)
            .animation(.easeOut(duration: 0.1), value: pressed)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
    }
}

/// The ×: a glyph alone at rest, a soft circle under the pointer.
struct CardDismissButton: View {
    let label: String
    let hovered: Bool
    let pressed: Bool
    let palette: CardPalette

    var body: some View {
        Image(systemName: "xmark")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(hovered ? palette.dismissGlyphHover : palette.dismissGlyph)
            .frame(width: CardMetrics.dismissSize, height: CardMetrics.dismissSize)
            .background(Circle().fill(hovered ? palette.dismissFillHover : .clear))
            .animation(.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.15), value: hovered)
            .animation(.easeOut(duration: 0.1), value: pressed)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
    }
}

/// A thin arc that turns while an action is on its way, in the action's ink.
struct CardSpinner: View {
    let color: Color
    @State private var turning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .rotationEffect(.degrees(turning ? 360 : 0))
            .onAppear {
                withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { turning = true }
            }
            .accessibilityHidden(true)
    }
}

/// A line that changes in place: the old words blur out as the new ones blur
/// in, without moving, so a mode change reads as the same suggestion updating.
struct SwappingText: View {
    let text: String
    let reduceMotion: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
                .id(text)
                .transition(reduceMotion ? .opacity : .blurSwap)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 1), value: text)
    }
}

private struct BlurSwapModifier: ViewModifier {
    let blur: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content.blur(radius: blur).opacity(opacity)
    }
}

extension AnyTransition {
    static var blurSwap: AnyTransition {
        .modifier(
            active: BlurSwapModifier(blur: 3, opacity: 0),
            identity: BlurSwapModifier(blur: 0, opacity: 1)
        )
    }
}

/// The ×'s name for assistive tech when Main sends none.
enum CardStrings {
    static var dismiss: String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "关闭" : "Dismiss"
    }
}

// MARK: - Regions

struct CardRegionsKey: PreferenceKey {
    static let space = "proactive-file-card"
    static let defaultValue: [CardPart: CGRect] = [:]

    static func reduce(value: inout [CardPart: CGRect], nextValue: () -> [CardPart: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private extension View {
    func reportRegion(_ part: CardPart) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: CardRegionsKey.self,
                    value: [part: proxy.frame(in: .named(CardRegionsKey.space))]
                )
            }
        )
    }
}
