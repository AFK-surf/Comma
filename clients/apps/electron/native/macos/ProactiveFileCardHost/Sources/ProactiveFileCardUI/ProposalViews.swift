import AppKit
import ProactiveFileCardCore
import SwiftUI

/// The parts of the proposal rows the pointer can act on.
enum ProposalTarget: Hashable {
    case primary(String)
    case dismiss(String)
    case undo
}

/// Every reported part of a row, for measuring (and for the pointer, ProposalTarget).
enum ProposalPart: String, Hashable, CaseIterable {
    case row, mark, title, subtitle, primary, dismiss
}

/// What the proposal rows show and how the pointer is over them. The host view
/// owns the pointer; SwiftUI only draws.
@MainActor
final class ProposalModel: ObservableObject {
    @Published private(set) var content: ProposalsContent?
    /// Rows the person closed: gone at once, before Main's next list.
    @Published private(set) var dismissed: Set<String> = []
    /// Rows whose time ran out here: gone, and kept out while Main still lists them.
    @Published private(set) var expired: Set<String> = []
    /// Rows whose Task was asked for: their action turns until Main's next list.
    @Published private(set) var pending: Set<String> = []
    /// When the undo's window ends, on the wall clock.
    @Published private(set) var undoExpiresAt: Date?
    @Published var undoExpired = false {
        didSet { keepWidth() }
    }
    @Published var hovered: ProposalTarget?
    @Published var pressed: ProposalTarget?
    @Published var reduceMotion = false
    @Published var increasedContrast = false
    /// Renders for review hold the clock here and draw the ring still.
    var frozenNow: Date?
    /// Where each part of each row was laid out, in the rows' own space (top-left origin).
    var parts: [String: [ProposalPart: CGRect]] = [:]
    /// A control pressed through assistive tech, which has no pointer to follow.
    var activate: ((ProposalTarget) -> Void)?
    /// The rows' width while any of them stays on screen: it grows to fit, and never narrows
    /// when a row's words change (its state, its action) or a row leaves.
    @Published private(set) var keptWidth: CGFloat = 0
    private var keptRows: Set<String> = []

    /// The rows as drawn: Main's proposals, without the ones closed here, and the
    /// undo while its window lasts.
    var rows: [ProposalRow] {
        guard let content else { return [] }
        var rows = content.items.filter { !dismissed.contains($0.id) && !expired.contains($0.id) }.map { item -> ProposalRow in
            var shown = item
            if pending.contains(item.id), shown.state == nil { shown.state = .applying }
            return .item(shown)
        }
        if let undo = content.undo, !undoExpired { rows.append(.undo(undo)) }
        return rows
    }

    /// The window's room for the rows: its width less 16pt each side.
    var room: CGFloat {
        guard let window = content?.anchorRect else { return .infinity }
        return CGFloat(window.width) - 2 * ProposalPlacementSolver.windowInset
    }

    var layout: ProposalLayout { ProposalLayout(rows: rows, kept: keptWidth, room: room) }

    private func keepWidth() {
        let rows = self.rows
        let ids = Set(rows.map(\.id))
        let natural = ProposalLayout.natural(rows)
        keptWidth = ids.isDisjoint(with: keptRows) ? natural : max(keptWidth, natural)
        keptRows = ids
    }
    var contentSize: CGSize { layout.size }
    var fieldSize: CGSize { ProposalField.size(content: contentSize) }
    var isEmpty: Bool { rows.isEmpty }

    /// Main's list replaces whatever was decided here: it already knows.
    func load(_ content: ProposalsContent, now: Date) {
        let undoChanged = content.undo != self.content?.undo
        self.content = content
        dismissed = []
        pending = []
        // Main forgets a row that ran out once it hears so; until then it stays gone here.
        expired.formIntersection(content.items.map(\.id))
        if undoChanged {
            undoExpiresAt = content.undo.map { now.addingTimeInterval(TimeInterval($0.remainingMs) / 1000) }
            undoExpired = content.undo.map { $0.remainingMs <= 0 } ?? false
        }
        if let hovered, !targets.contains(hovered) { self.hovered = nil }
        if let pressed, !targets.contains(pressed) { self.pressed = nil }
        keepWidth()
    }

    /// The window the rows belong to moved: the same rows, anchored anew.
    func reanchor(_ anchor: AnchorRect, targetWindowNumber: Int?) {
        guard var content else { return }
        content.anchorRect = anchor
        if let targetWindowNumber { content.targetWindowNumber = targetWindowNumber }
        self.content = content
    }

    func clear() {
        content = nil
        dismissed = []
        expired = []
        pending = []
        undoExpiresAt = nil
        undoExpired = false
        hovered = nil
        pressed = nil
        parts = [:]
        keptWidth = 0
        keptRows = []
    }

    func dismiss(_ id: String) {
        dismissed.insert(id)
        hovered = nil
        pressed = nil
        keepWidth()
    }

    func markPending(_ id: String) {
        pending.insert(id)
        keepWidth()
    }

    func expire(_ id: String) {
        expired.insert(id)
        if case let .primary(hovered)? = hovered, hovered == id { self.hovered = nil }
        if case let .dismiss(hovered)? = hovered, hovered == id { self.hovered = nil }
        keepWidth()
    }

    func item(_ id: String) -> ProposalItem? {
        rows.lazy.compactMap { row -> ProposalItem? in
            if case let .item(item) = row, item.id == id { return item }
            return nil
        }.first
    }

    /// Every control on screen.
    var targets: [ProposalTarget] {
        rows.flatMap { row -> [ProposalTarget] in
            switch row {
            case let .item(item):
                item.primaryActionLabel.isEmpty ? [.dismiss(item.id)] : [.primary(item.id), .dismiss(item.id)]
            case .undo: [.undo]
            }
        }
    }

    /// A control's frame in the rows' space.
    func region(_ target: ProposalTarget) -> CGRect? {
        switch target {
        case let .primary(id): parts[ProposalRow.itemID(id)]?[.primary]
        case let .dismiss(id): parts[ProposalRow.itemID(id)]?[.dismiss]
        case .undo: rows.first { if case .undo = $0 { true } else { false } }.flatMap { parts[$0.id]?[.primary] }
        }
    }

    /// Whether a control can take a press now: a Task on its way takes none.
    func isEnabled(_ target: ProposalTarget) -> Bool {
        switch target {
        case let .primary(id): item(id).map { $0.state != .applying && !$0.primaryActionLabel.isEmpty } ?? false
        case let .dismiss(id): item(id) != nil
        case .undo: content?.undo != nil && !undoExpired
        }
    }
}

extension ProposalRow {
    static func itemID(_ id: String) -> String { "item:\(id)" }
}

/// The rows: a mark, the words, an optional action (omitted when its label is empty)
/// and a ×, over the field behind them (FieldLayers). No container and no separators.
struct ProposalStackView: View {
    @ObservedObject var model: ProposalModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = CardPalette.of(colorScheme, increasedContrast: model.increasedContrast)
        let layout = model.layout
        VStack(spacing: ProposalMetrics.rowGap) {
            ForEach(layout.rows) { row in
                Group {
                    switch row {
                    case let .item(item):
                        ProposalItemRow(item: item, model: model, palette: palette)
                    case let .undo(undo):
                        ProposalUndoRow(
                            undo: undo, expiresAt: model.undoExpiresAt, frozenNow: model.frozenNow,
                            model: model, palette: palette
                        )
                    }
                }
                .reportPart(row.id, .row)
                .transition(model.reduceMotion ? .opacity : .blurSwap)
            }
        }
        .frame(width: layout.width, height: layout.height, alignment: .top)
        .animation(
            model.reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 1),
            value: layout.rows.map(\.id)
        )
        .coordinateSpace(name: ProposalPartsKey.space)
        .onPreferenceChange(ProposalPartsKey.self) { parts in
            MainActor.assumeIsolated { model.parts = parts }
        }
        .accessibilityElement(children: .contain)
    }
}

/// One proposal: its mark in the shared slot, its title over why it is offered
/// (or why its Task was not made), its optional action (omitted when its label is empty) and the ×.
struct ProposalItemRow: View {
    let item: ProposalItem
    @ObservedObject var model: ProposalModel
    let palette: CardPalette

    var body: some View {
        let id = ProposalRow.itemID(item.id)
        HStack(spacing: 0) {
            ProposalMark(item: item)
                .frame(width: ProposalMetrics.slot, height: ProposalMetrics.slot)
                .reportPart(id, .mark)
                .padding(.trailing, CardMetrics.visualGap)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: CardMetrics.titleSize, weight: .medium))
                    .foregroundStyle(palette.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .reportPart(id, .title)
                if !item.shownSubtitle.isEmpty {
                    SwappingText(text: item.shownSubtitle, reduceMotion: model.reduceMotion)
                        .font(.system(size: CardMetrics.subtitleSize))
                        .foregroundStyle(palette.subtitle)
                        .reportPart(id, .subtitle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, CardMetrics.textGap)
            .accessibilityElement(children: .combine)

            if !item.primaryActionLabel.isEmpty {
                CardPrimaryButton(
                    label: item.primaryActionLabel,
                    hovered: model.hovered == .primary(item.id) && item.state != .applying,
                    pressed: model.pressed == .primary(item.id) && model.hovered == .primary(item.id),
                    reduceMotion: model.reduceMotion,
                    outlined: model.increasedContrast,
                    palette: palette,
                    busy: item.state == .applying
                )
                .reportPart(id, .primary)
                .accessibilityAction { model.activate?(.primary(item.id)) }
                .transition(.blurSwap)
            }

            CardDismissButton(
                label: item.dismissLabel.isEmpty ? CardStrings.dismiss : item.dismissLabel,
                hovered: model.hovered == .dismiss(item.id),
                pressed: model.pressed == .dismiss(item.id) && model.hovered == .dismiss(item.id),
                palette: palette
            )
            .reportPart(id, .dismiss)
            .accessibilityAction { model.activate?(.dismiss(item.id)) }
            .padding(.leading, item.primaryActionLabel.isEmpty ? 0 : CardMetrics.dismissGap)
        }
        .animation(model.reduceMotion ? nil : .easeOut(duration: 0.22), value: item.primaryActionLabel.isEmpty)
        .padding(.vertical, CardMetrics.inset)
        .frame(height: ProposalMetrics.rowHeight)
    }
}

/// The undo of a discarded draft: its time left as a ring in the marks' slot,
/// what happened, and the way back, its action in line with the others'.
struct ProposalUndoRow: View {
    let undo: ProposalUndo
    let expiresAt: Date?
    let frozenNow: Date?
    @ObservedObject var model: ProposalModel
    let palette: CardPalette

    var body: some View {
        let id = ProposalRow.undo(undo).id
        HStack(spacing: 0) {
            ProposalRing(expiresAt: expiresAt, frozenNow: frozenNow, palette: palette)
                .frame(width: ProposalMetrics.ring, height: ProposalMetrics.ring)
                .frame(width: ProposalMetrics.slot, height: ProposalMetrics.slot)
                .reportPart(id, .mark)
                .padding(.trailing, CardMetrics.visualGap)

            Text(undo.label)
                .font(.system(size: CardMetrics.titleSize, weight: .medium))
                .foregroundStyle(palette.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .reportPart(id, .title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, CardMetrics.textGap)

            CardPrimaryButton(
                label: undo.undoLabel,
                hovered: model.hovered == .undo,
                pressed: model.pressed == .undo && model.hovered == .undo,
                reduceMotion: model.reduceMotion,
                outlined: model.increasedContrast,
                palette: palette
            )
            .reportPart(id, .primary)
            .accessibilityAction { model.activate?(.undo) }

            // The ×s' column stays, so every action ends at the same x.
            Color.clear
                .frame(width: CardMetrics.dismissSize, height: CardMetrics.dismissSize)
                .padding(.leading, CardMetrics.dismissGap)
                .accessibilityHidden(true)
        }
        .padding(.vertical, CardMetrics.inset)
        .frame(height: ProposalMetrics.rowHeight)
    }
}

/// A row's mark: an R row's draft sheet with its ready dot, a T row's badge,
/// and in place of either, once its Task was not made, a quiet amber mark.
struct ProposalMark: View {
    let item: ProposalItem
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if item.state == .failed {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: ProposalMetrics.failedMark, weight: .regular))
                    .foregroundStyle(ProposalPalette.failed(dark: colorScheme == .dark))
                    .transition(.blurSwap)
            } else if item.lane == .result {
                let glyph: FileGlyph = switch item.artifactKind {
                case "image": .image
                case "demo": .design
                default: .document
                }
                PaperIcon(glyph: glyph, label: "", readyDot: true, draft: true)
                    .frame(width: CardMetrics.paperSize.width, height: CardMetrics.paperSize.height)
                    .transition(.blurSwap)
            } else {
                TaskBadge()
                    .transition(.blurSwap)
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 1), value: item.state)
        .accessibilityHidden(true)
    }
}

/// Asks to start a Task: a squircle in the capsule's own material (a light
/// tint of the field, no shadow) holding one quiet line glyph, so it weighs
/// what a file weighs and never reads as a colored tag.
struct TaskBadge: View {
    var side: CGFloat = ProposalMetrics.badge
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(
            cornerRadius: ProposalMetrics.badgeRadius * side / ProposalMetrics.badge, style: .continuous
        )
        ZStack {
            shape.fill(dark ? Color.white.opacity(0.1) : Color.black.opacity(0.055))
            shape.strokeBorder(dark ? Color.white.opacity(0.1) : Color.black.opacity(0.07), lineWidth: 0.5)
            Image(systemName: "checklist")
                .font(.system(size: side * 0.44, weight: .medium))
                .foregroundStyle(dark ? CardPalette.gray(0.8) : CardPalette.gray(0.3))
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// The undo's time left: a ring that empties evenly to the end of its window,
/// read from the clock for each frame drawn, so it is right however late it
/// first draws.
struct ProposalRing: View {
    /// The undo window Main runs (the ring is full at its start).
    static let window: TimeInterval = 10

    let expiresAt: Date?
    let frozenNow: Date?
    let palette: CardPalette

    func fraction(at now: Date) -> Double {
        guard let expiresAt else { return 0 }
        return min(1, max(0, expiresAt.timeIntervalSince(now) / Self.window))
    }

    var body: some View {
        Group {
            if let frozenNow {
                ring(fraction(at: frozenNow))
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    ring(fraction(at: context.date))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func ring(_ fraction: Double) -> some View {
        let line = StrokeStyle(lineWidth: 2, lineCap: .round)
        return ZStack {
            Circle().stroke(palette.subtitle.opacity(0.22), style: line)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(palette.subtitle, style: line)
                .rotationEffect(.degrees(-90))
        }
        .padding(1)
    }
}

enum ProposalPalette {
    /// A failed row's mark: amber that reads at 3:1 on the field either way.
    static func failed(dark: Bool) -> Color {
        dark
            ? Color(.sRGB, red: 1, green: 0.7, blue: 0.2, opacity: 1)
            : Color(.sRGB, red: 0.85, green: 0.48, blue: 0, opacity: 1)
    }
}

/// The panel's content: the rows at their place in the field, which reaches
/// past them on every side (ProposalField.insets), pinned to the bottom-right
/// corner as the rows are: rows that come and go never slide the others.
struct ProposalRoot: View {
    @ObservedObject var model: ProposalModel

    var body: some View {
        ProposalStackView(model: model)
            .padding(.trailing, ProposalField.insets.right)
            .padding(.bottom, ProposalField.insets.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}

// MARK: - Parts

struct ProposalPartsKey: PreferenceKey {
    static let space = "proactive-proposals"
    static let defaultValue: [String: [ProposalPart: CGRect]] = [:]

    static func reduce(value: inout [String: [ProposalPart: CGRect]], nextValue: () -> [String: [ProposalPart: CGRect]]) {
        for (row, parts) in nextValue() {
            value[row, default: [:]].merge(parts) { _, new in new }
        }
    }
}

private extension View {
    func reportPart(_ row: String, _ part: ProposalPart) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ProposalPartsKey.self,
                    value: [row: [part: proxy.frame(in: .named(ProposalPartsKey.space))]]
                )
            }
        )
    }
}
