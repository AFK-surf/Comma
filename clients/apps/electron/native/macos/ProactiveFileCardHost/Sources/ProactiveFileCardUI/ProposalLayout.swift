import AppKit
import ProactiveFileCardCore

/// The proposal surface's geometry, in points, from what it is for:
///
/// - By a selection, the person is reading or writing: one quiet pill, 34pt tall, as wide as its title needs
///   (148 to 288pt), the first proposal only.
/// - At the window's corner, proposals are a glance at the edge of sight: cards 268×44, the first one whole and
///   the others tucked 5pt behind it (54pt in all for three), spread 6pt apart while the pointer is on them.
///
/// A card or the pill is its own control (its whole face acts); its `···` and × appear only while the pointer is
/// on it, and take the pointer only then.
enum ProposalMetrics {
    /// The corner's cards.
    static let cardWidth: CGFloat = 268
    static let rowHeight: CGFloat = 44
    /// Between spread cards.
    static let rowGap: CGFloat = 6
    /// How far each card behind the first shows above it while tucked, and how much smaller it is.
    static let tuckPeek: CGFloat = 5
    static let tuckScale: [CGFloat] = [1, 0.96, 0.92]
    static let maxCards = 3
    /// The selection's pill.
    static let pillHeight: CGFloat = 34
    static let pillMinWidth: CGFloat = 148
    static let pillMaxWidth: CGFloat = 288
    /// Inside a card or the pill: the glyph, the gap to the words, the sides.
    static let cardInset: CGFloat = 14
    static let glyphGap: CGFloat = 10
    static let cardGlyph: CGFloat = 15
    static let pillGlyph: CGFloat = 13.5
    /// The `···` and × that appear under the pointer.
    static let iconButton: CGFloat = 22
    static let menuGap: CGFloat = 2
    static var controls: CGFloat { 2 * iconButton + menuGap }
    /// How much the pill grows under the pointer: its `···` and × and their 6pt end, less the 14pt end at rest.
    static var pillControlsRoom: CGFloat { controls + 6 - cardInset + glyphGap }
    /// Kept for the rows' least and most width, which the cards now fix.
    static let minWidth: CGFloat = pillMinWidth
    static let maxWidth: CGFloat = cardWidth

    /// What a card's words leave at their end while its `···` and × show: the controls (× alone without a menu),
    /// their end inset (8pt, the pill's 6), and an 8pt gap, less the 14pt the words already keep.
    static func controlsReserve(hasMenu: Bool, pill: Bool) -> CGFloat {
        let controls = hasMenu ? self.controls : iconButton
        return controls + (pill ? 6 : 8) + 8 - cardInset
    }

    static func rowTop(_ index: Int) -> CGFloat { CGFloat(index) * (rowHeight + rowGap) }

    /// The pill's width for its title (13pt medium) with its glyph and sides.
    static func pillWidth(title: String) -> CGFloat {
        let words = CardMetrics.textWidth(title, size: 13, weight: .medium)
        // The glyph's frame is 2pt wider than the glyph; 2pt more for the words' rounding.
        let natural = (cardInset + pillGlyph + 2 + glyphGap + words + 2 + cardInset).rounded(.up)
        return min(max(natural, pillMinWidth), pillMaxWidth)
    }
}

/// One row as it is drawn.
enum ProposalRow: Equatable, Identifiable {
    case item(ProposalItem)
    case undo(ProposalUndo)

    var id: String {
        switch self {
        case let .item(item): "item:\(item.id)"
        case let .undo(undo): "undo:\(undo.draftId):\(undo.rowGeneration ?? 0)"
        }
    }

    var title: String {
        switch self {
        case let .item(item): item.title
        case let .undo(undo): undo.label
        }
    }

    var subtitle: String {
        switch self {
        case let .item(item): item.shownSubtitle
        case .undo: ""
        }
    }

    var actionLabel: String? {
        switch self {
        case let .item(item): item.primaryActionLabel.isEmpty ? nil : item.primaryActionLabel
        case let .undo(undo): undo.undoLabel
        }
    }
}

/// The rows as the surface shows them: a pill by a selection, else a deck of cards at the corner.
struct ProposalLayout: Equatable {
    enum Mode: Equatable { case pill, deck }

    let rows: [ProposalRow]
    let mode: Mode
    /// The surface's box: the pill, or the deck spread (the panel keeps that room; tucked, the deck uses its foot).
    let width: CGFloat

    /// `opened`: the pointer is on the pill, which grows to its right to make room for its `···` and × beside its
    /// title (they never cover it). The cards keep their width: their controls come in over their words' end.
    init(rows: [ProposalRow], mode: Mode, opened: Bool = false) {
        self.rows = rows
        self.mode = mode
        width = mode == .pill
            ? ProposalMetrics.pillWidth(title: rows.first?.title ?? "") + (opened ? ProposalMetrics.pillControlsRoom : 0)
            : ProposalMetrics.cardWidth
    }

    var cardHeight: CGFloat { mode == .pill ? ProposalMetrics.pillHeight : ProposalMetrics.rowHeight }

    var height: CGFloat {
        guard !rows.isEmpty else { return cardHeight }
        return CGFloat(rows.count) * cardHeight + CGFloat(rows.count - 1) * ProposalMetrics.rowGap
    }

    var size: CGSize { CGSize(width: width, height: height) }
    var surfaceSize: CGSize { size }

    /// The deck's height while tucked: the first card and 5pt of each behind it.
    var tuckedHeight: CGFloat { cardHeight + CGFloat(max(rows.count - 1, 0)) * ProposalMetrics.tuckPeek }

    /// Where card `index` is in the box (top-left origin): the first at the foot; spread, the others above it
    /// 6pt apart; tucked, behind it.
    func cardRect(_ index: Int, spread: Bool) -> CGRect {
        let foot = height - cardHeight
        if mode == .pill || spread {
            return CGRect(x: 0, y: foot - CGFloat(index) * (cardHeight + ProposalMetrics.rowGap), width: width, height: cardHeight)
        }
        let scale = ProposalMetrics.tuckScale[min(index, ProposalMetrics.tuckScale.count - 1)]
        let w = width * scale, h = cardHeight * scale
        return CGRect(x: (width - w) / 2, y: foot - CGFloat(index) * ProposalMetrics.tuckPeek, width: w, height: h)
    }

    /// A card's `···` and × (right side, centred on its height).
    func controlRects(_ card: CGRect) -> (menu: CGRect, dismiss: CGRect) {
        let size = ProposalMetrics.iconButton
        let y = card.midY - size / 2
        let dismiss = CGRect(x: card.maxX - (mode == .pill ? 6 : 8) - size, y: y, width: size, height: size)
        let menu = dismiss.offsetBy(dx: -(size + ProposalMetrics.menuGap), dy: 0)
        return (menu, dismiss)
    }
}
