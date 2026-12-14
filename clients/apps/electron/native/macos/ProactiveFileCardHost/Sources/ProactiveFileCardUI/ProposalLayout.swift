import AppKit
import ProactiveFileCardCore

/// The proposal rows' geometry, in points: the file suggestion's row (CardMetrics)
/// stacked. Every row's mark is centred in one 36pt slot, so the draft sheet,
/// the Task badge, a failed row's mark and the undo's ring share one vertical
/// axis and every row's words start at the same x; every row's action ends at
/// the same x, the ×s' column beside them.
enum ProposalMetrics {
    static let rowHeight: CGFloat = CardMetrics.height
    /// The breathing room between rows.
    static let rowGap: CGFloat = 8
    static let slot: CGFloat = CardMetrics.thumbnail
    /// The Task badge: about the draft sheet's area (28×36), so the same weight.
    static let badge: CGFloat = 32
    static let badgeRadius: CGFloat = 7.5
    /// A failed row's mark and the undo's ring.
    static let failedMark: CGFloat = 20
    static let ring: CGFloat = 18
    /// The rows are as wide as the widest needs, between these: at the widest, a title keeps
    /// about 40 Latin or 20 CJK characters beside its row's action, in that language's words.
    static let minWidth: CGFloat = CardMetrics.minWidth
    static let maxWidth: CGFloat = 420

    static var textX: CGFloat { slot + CardMetrics.visualGap }

    /// Everything in a row but its words: the slot, the gaps, the optional action (omitted
    /// when `actionLabel` is nil), and the ×'s column (kept by the undo row too, so the actions line up).
    static func fixed(actionLabel: String?) -> CGFloat {
        let action = actionLabel.map { CardMetrics.buttonWidth($0) + CardMetrics.dismissGap } ?? 0
        return slot + CardMetrics.visualGap + CardMetrics.textGap + action + CardMetrics.dismissSize
    }

    static func height(rows: Int) -> CGFloat {
        CGFloat(rows) * rowHeight + CGFloat(max(rows - 1, 0)) * rowGap
    }

    static func rowTop(_ index: Int) -> CGFloat { CGFloat(index) * (rowHeight + rowGap) }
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

/// The rows in order: the proposals as Main ranks them, then the undo, the
/// most immediate, nearest the window's corner.
struct ProposalLayout: Equatable {
    let rows: [ProposalRow]
    let width: CGFloat

    /// The width the rows' words need, within the limits; a longer title ends in an ellipsis.
    static func natural(_ rows: [ProposalRow]) -> CGFloat {
        var needed: CGFloat = 0
        for row in rows {
            let words = max(
                CardMetrics.textWidth(row.title, size: CardMetrics.titleSize, weight: .medium),
                CardMetrics.textWidth(row.subtitle, size: CardMetrics.subtitleSize, weight: .regular)
            )
            needed = max(needed, (ProposalMetrics.fixed(actionLabel: row.actionLabel) + words).rounded(.up))
        }
        return min(max(needed, ProposalMetrics.minWidth), ProposalMetrics.maxWidth)
    }

    /// `rows`, at least `kept` wide (rows on screen never narrow), and no wider than the
    /// window's `room` (its width less 16pt each side), never under the minimum.
    init(rows: [ProposalRow], kept: CGFloat = 0, room: CGFloat = .infinity) {
        self.rows = rows
        width = max(ProposalMetrics.minWidth, min(max(Self.natural(rows), kept), room.rounded(.down)))
    }

    var height: CGFloat { ProposalMetrics.height(rows: rows.count) }
    var size: CGSize { CGSize(width: width, height: height) }

    func rowRect(_ index: Int) -> CGRect {
        CGRect(x: 0, y: ProposalMetrics.rowTop(index), width: width, height: ProposalMetrics.rowHeight)
    }
}
