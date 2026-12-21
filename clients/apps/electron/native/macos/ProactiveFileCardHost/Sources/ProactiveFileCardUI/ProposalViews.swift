import AppKit
import ProactiveFileCardCore
import SwiftUI

/// The parts of the proposal surface the pointer can act on.
enum ProposalTarget: Hashable {
    /// A card's or the pill's whole face.
    case primary(String)
    /// A card's ×, there only while the pointer is on the card.
    case dismiss(String)
    /// The undo card's face.
    case undo
    /// A card's `···`, there only while the pointer is on the card.
    case menu(String)
    /// The open menu's choices.
    case menuChoice(ProposalMenuChoice)
    /// The sheet's controls.
    case preview(PreviewControl)
    /// The surface itself, where it shows no control (the sheet's words, its bar, the open menu's edge): it takes
    /// the click so nothing below gets it, and does nothing with it.
    case surface
}

/// The controls of a draft's sheet.
enum PreviewControl: Hashable {
    case menu, close
    /// Reading, the bar's Refine; refining, the field.
    case input
    case send
    case copy, insert, createTask
    /// The draft's body: it takes the pointer only to scroll.
    case body
}

/// Every reported part of the surface, for measuring (and for the pointer, ProposalTarget).
enum ProposalPart: String, Hashable, CaseIterable {
    case row, mark, title, subtitle, primary, dismiss, menu
    case menuPopOut, menuPause, menuMute, menuPlate
    case close, input, send, copy, insert, createTask, body
}

extension PreviewControl {
    var part: ProposalPart {
        switch self {
        case .menu: .menu
        case .close: .close
        case .input: .input
        case .send: .send
        case .copy: .copy
        case .insert: .insert
        case .createTask: .createTask
        case .body: .body
        }
    }
}

/// Which corner of the panel the surface keeps while it grows or shrinks: the window's corner (bottom-right),
/// just below a selection (its top-left), or just above one (its bottom-left).
enum SurfacePin: Equatable {
    case corner, belowSelection, aboveSelection

    var alignment: Alignment {
        switch self {
        case .corner: .bottomTrailing
        case .belowSelection: .topLeading
        case .aboveSelection: .bottomLeading
        }
    }

    var leading: Bool { self != .corner }
    var top: Bool { self == .belowSelection }
}

/// What the proposal surface shows and how the pointer is over it. The host view owns the pointer; SwiftUI only
/// draws.
@MainActor
final class ProposalModel: ObservableObject {
    @Published private(set) var content: ProposalsContent?
    /// Rows the person closed: gone at once, before Main's next list.
    @Published private(set) var dismissed: Set<String> = []
    /// Rows whose time ran out here: gone, and kept out while Main still lists them.
    @Published private(set) var expired: Set<String> = []
    /// Rows whose Task was asked for: their mark turns until Main's next list.
    @Published private(set) var pending: Set<String> = []
    /// When the undo's window ends, on the wall clock.
    @Published private(set) var undoExpiresAt: Date?
    @Published var undoExpired = false
    @Published var hovered: ProposalTarget?
    @Published var pressed: ProposalTarget?
    @Published var reduceMotion = false
    @Published var increasedContrast = false
    /// The draft's sheet, while the surface is grown into it (and while it shrinks back).
    @Published private(set) var preview: ProposalExpandedPreview?
    /// The sheet is wanted: the surface grows to it, or shrinks back to the rows.
    @Published private(set) var expanded = false
    /// How far the surface has grown from its first card (0) to its sheet (1).
    @Published var morph: Double = 0
    /// The corner the surface keeps (ProposalController sets it as it places the surface).
    @Published var pin: SurfacePin = .corner
    /// The side of the selection the sheet grew on: kept while it is open.
    var lockedSide: SelectionSide?
    /// The most the sheet may be tall on that side (ProposalController sets it from the screen).
    var previewHeightCap: CGFloat?
    /// Whose `···` menu is open: a row's id, or `previewMenuOwner`.
    @Published private(set) var menuOwner: String?
    /// The sheet's bar is the refine field (Refine was pressed), not its actions.
    @Published var refining = false
    /// What the person typed to refine the draft.
    @Published var inputText = ""
    /// The refine field has the keyboard.
    @Published var inputFocused = false
    /// The real editor (ProposalController's NSTextField) lies over the drawn field and draws the words.
    @Published var editorShown = false
    /// Copy was just pressed: it says Copied for a moment.
    @Published var copied = false
    /// How far the draft's body is scrolled, in points.
    @Published var bodyOffset: CGFloat = 0
    /// The draft's body as laid out, in points.
    var bodyContentHeight: CGFloat = 0 {
        didSet { if bodyContentHeight != oldValue { partsChanged?() } }
    }
    /// Renders for review hold the clock here and draw the ring still.
    var frozenNow: Date?
    /// Where each part of the sheet and the menu was laid out, in the surface's own space (top-left origin).
    var parts: [String: [ProposalPart: CGRect]] = [:] {
        didSet { partsChanged?() }
    }
    /// The parts, or the draft's height, were laid out again (ProposalController puts the real editor back over the
    /// field, and lets go of a kept scroll the draft no longer needs).
    var partsChanged: (() -> Void)?
    /// A control pressed through assistive tech, which has no pointer to follow.
    var activate: ((ProposalTarget) -> Void)?
    /// The sheet's height while the draft is coming or being refined: it only grows then (see keepPreviewHeight).
    @Published var keptPreviewHeight: CGFloat = 0

    static let previewMenuOwner = "preview"

    var strings: ProposalStrings { ProposalStrings(locale: content?.locale ?? "") }

    /// Every row Main gave: its proposals, without the ones closed here, and the undo while its window lasts.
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

    /// By a selection: the pill.
    var isPill: Bool { content?.selectionRect != nil }

    /// The rows the surface shows: by a selection, the first proposal alone (or the undo); at the corner, the
    /// undo first (it is the most immediate), then the proposals, three at most.
    var shownRows: [ProposalRow] {
        let rows = self.rows
        let undo = rows.filter { if case .undo = $0 { true } else { false } }
        let items = rows.filter { if case .item = $0 { true } else { false } }
        if isPill { return Array((items.isEmpty ? undo : items).prefix(1)) }
        return Array((undo + items).prefix(ProposalMetrics.maxCards))
    }

    /// The rows as drawn now: under the pointer, the pill is wider by its `···` and ×.
    var layout: ProposalLayout {
        ProposalLayout(rows: shownRows, mode: isPill ? .pill : .deck, opened: isPill && activeRowID != nil)
    }

    /// The window's room for the surface: its width less 16pt each side.
    var surfaceRoom: CGFloat {
        guard let window = content?.anchorRect else { return .infinity }
        return CGFloat(window.width) - 2 * ProposalPlacementSolver.windowInset
    }

    /// The rows' box: the pill as wide as it opens under the pointer (it is placed with that room, so its `···` and ×
    /// stay on screen by any edge; at rest the room to its right is empty and takes no pointer), or the deck spread
    /// (the panel keeps that room while tucked too).
    var pillSize: CGSize { ProposalLayout(rows: shownRows, mode: isPill ? .pill : .deck, opened: isPill).size }

    /// The row the pointer is on (its face or its `···` / ×), or whose menu is open.
    var activeRowID: String? {
        for target in [pressed, hovered].compactMap({ $0 }) {
            switch target {
            case let .primary(id), let .menu(id), let .dismiss(id): return ProposalRow.itemID(id)
            case .undo: return shownRows.first { if case .undo = $0 { true } else { false } }?.id
            default: continue
            }
        }
        if let menuOwner, menuOwner != Self.previewMenuOwner { return ProposalRow.itemID(menuOwner) }
        return nil
    }

    /// The deck spreads while the pointer is on it or one of its menus is open.
    var deckSpread: Bool {
        guard !isPill, shownRows.count > 1 else { return false }
        if activeRowID != nil { return true }
        switch hovered {
        case .menuChoice?: return true
        case .surface?: return !expanded
        default: return false
        }
    }

    /// Card `id`'s frame in the surface's space.
    func cardRect(_ rowID: String) -> CGRect? {
        guard let index = shownRows.firstIndex(where: { $0.id == rowID }) else { return nil }
        return layout.cardRect(index, spread: deckSpread)
    }

    /// The sheet: 384pt wide (the window's room, down to 260), as tall as the draft needs between 260 and 480
    /// (132 while it is being drafted; less where the side it grew on has less room).
    var previewSize: CGSize {
        let width = previewWidth
        let natural = preview.map { Self.naturalPreviewHeight($0, width: width) } ?? SurfaceMetrics.previewMinHeight
        let height = max(natural, keptPreviewHeight)
        return CGSize(width: width, height: previewHeightCap.map { min(height, $0) } ?? height)
    }

    var previewWidth: CGFloat {
        max(SurfaceMetrics.minSheetWidth, min(SurfaceMetrics.previewWidth, surfaceRoom.rounded(.down)))
    }

    /// Words as drawn: without Markdown's emphasis and code marks.
    static func shown(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "__", with: "")
    }

    /// The sheet's chrome and its body's estimated height.
    static func naturalPreviewHeight(_ preview: ProposalExpandedPreview, width: CGFloat) -> CGFloat {
        if preview.streaming, preview.bodyMarkdown.isEmpty { return SurfaceMetrics.draftingHeight }
        let column = max(width - 2 * SurfaceMetrics.previewInset, 100)
        var body: CGFloat = 0
        let blocks = DraftBlock.parse(preview.bodyMarkdown, droppingTitle: preview.title)
        for (index, block) in blocks.enumerated() {
            // (DraftBodyView's gaps: 14 by a table, 6 between points, else 10)
            if index > 0 {
                switch (blocks[index - 1], block) {
                case (.table, _), (_, .table): body += 14
                case (.bullet, .bullet): body += 6
                default: body += 10
                }
            }
            switch block {
            case let .heading(_, text):
                body += max(1, (CardMetrics.textWidth(shown(text), size: SurfaceMetrics.bodySize, weight: .medium) / column).rounded(.up)) * 19
            case let .paragraph(text), let .bullet(text, _):
                body += max(1, (CardMetrics.textWidth(shown(text), size: SurfaceMetrics.bodySize, weight: .regular) / (column - 14)).rounded(.up)) * 18.5
            case let .table(header, rows):
                // The draft's table: a 28pt head and its 1pt rule, each row 33pt (its first cell's extra lines more).
                let table = DraftTable(header: header, rows: rows, palette: .light, width: column)
                let first = max(column - table.fixedWidth, 1)
                body += column - table.fixedWidth < DraftTable.minFirst
                    // (each row as lines; a head without rows, the head itself)
                    ? (rows.isEmpty && !header.isEmpty ? CGFloat(header.count) * 18 + 18
                        : CGFloat(rows.count) * (CGFloat(max(header.count, 1)) * 18 + 18))
                    : 28 + rows.reduce(0) { sum, row in
                        let lines = max(1, (CardMetrics.textWidth(shown(row.first ?? ""), size: SurfaceMetrics.bodySize, weight: .regular) / first).rounded(.up))
                        return sum + 17 + lines * 16
                    }
            }
        }
        // What follows the draft: the thinking bubble (10, 2, 40 and its 7pt tail), the quiet line, or the actions'
        // 28pt capsules, 10pt under it; a refusal's line.
        var waiting: CGFloat = preview.streaming || preview.steerBusy ? 59 : !preview.verified ? 26 : 38
        if let error = preview.steerError, !error.isEmpty { waiting += 24 }
        let height = (SurfaceMetrics.previewChrome + max(body + waiting, 40)).rounded(.up)
        return min(max(height, SurfaceMetrics.previewMinHeight), SurfaceMetrics.previewMaxHeight)
    }

    /// The surface as it is meant to be: the sheet's while it is wanted, else the rows'.
    var contentSize: CGSize { expanded && preview != nil ? previewSize : pillSize }

    /// The open menu opens up (there was no room below its `···`): ProposalController decides as it opens it.
    @Published var menuOpensUp = false

    /// The `···` the open menu hangs from, in the surface's space.
    var menuAnchor: CGRect? {
        guard let menuOwner else { return nil }
        if menuOwner == Self.previewMenuOwner {
            if let laid = parts[ProposalPartsKey.previewRow]?[.menu] { return laid }
            // The bar's ··· sits 12pt in from the right, then 2pt before the ×.
            // The header's `···` sits `space_xl` in from the end, then its gap before the ×, on the header's middle.
            let size = SurfaceMetrics.barButton
            let maxX = previewSize.width - SurfaceMetrics.previewInset - size - SurfaceMetrics.barButtonGap
            return CGRect(x: maxX - size, y: SurfaceMetrics.barTop + (SurfaceMetrics.barHeight - size) / 2, width: size, height: size)
        }
        guard let card = cardRect(ProposalRow.itemID(menuOwner)) else { return nil }
        return layout.controlRects(card).menu
    }

    var menuHasDivider: Bool { menuOwner == Self.previewMenuOwner && menuChoices.count > 1 }

    var menuHeight: CGFloat { SurfaceMetrics.menuHeight(items: menuChoices.count, divider: menuHasDivider) }

    /// Where the open menu's top is, in the surface's space: 6pt below its `···`, or ending 6pt above it.
    var menuTop: CGFloat {
        guard let anchor = menuAnchor else { return 0 }
        if menuLeftward, let owner = menuOwner, let card = cardRect(ProposalRow.itemID(owner)) {
            // Beside the deck: its foot on its card's foot, never above the deck's top (the panel keeps its frame).
            return max(0, card.maxY - menuHeight)
        }
        return menuOpensUp ? anchor.minY - SurfaceMetrics.menuGap - menuHeight : anchor.maxY + SurfaceMetrics.menuGap
    }

    /// A corner deck's card menu opens to the deck's left, beside it: over the cards it would cover the others'
    /// words. The pill's and the card's own (opened) menus hang below or above their `···`.
    var menuLeftward: Bool {
        guard let owner = menuOwner, owner != Self.previewMenuOwner else { return false }
        return deckKeepsMenuRoom
    }

    /// The screen has room left of the deck for its cards' menu (ProposalController sets it with the panel's frame).
    var menuCanOpenLeft = true

    /// A corner deck of more than one card, with room on the screen at its left: its cards' menu opens there.
    var deckKeepsMenuRoom: Bool {
        !isPill && shownRows.count > 1 && !(expanded && preview != nil) && menuCanOpenLeft
    }

    /// The menu's leading edge in the surface's space.
    var menuLeft: CGFloat {
        let width = SurfaceMetrics.menuWidth(room: surfaceRoom)
        if menuLeftward { return -width - SurfaceMetrics.menuGap }
        guard let anchor = menuAnchor else { return 0 }
        return max(0, anchor.maxX - width)
    }

    /// The room a corner deck keeps on its left for its cards' menu, open or not: the panel never grows or shrinks
    /// as the menu comes and goes, so nothing on it moves for a frame. The room takes no pointer.
    var menuRoomLeft: CGFloat {
        guard deckKeepsMenuRoom else { return 0 }
        return SurfaceMetrics.menuWidth(room: surfaceRoom) + SurfaceMetrics.menuGap
    }

    /// How much of the open menu lies above and below the surface: the panel's room for it.
    var menuRoomAbove: CGFloat { menuOwner == nil || menuAnchor == nil ? 0 : max(0, -menuTop) }
    var menuRoomBelow: CGFloat {
        guard menuOwner != nil, menuAnchor != nil else { return 0 }
        return max(0, menuTop + menuHeight - contentSize.height)
    }

    /// The panel's room around the surface: the shadows', and the open menu's.
    var insets: NSEdgeInsets {
        ProposalField.insets(menuAbove: menuRoomAbove, menuBelow: menuRoomBelow, menuLeft: menuRoomLeft)
    }

    var isEmpty: Bool { rows.isEmpty }

    /// Some row can grow in place into its draft's sheet (a text R row).
    var canGrowIntoPreview: Bool {
        shownRows.contains { row in
            guard case let .item(item) = row, item.lane == .result, item.draftId != nil else { return false }
            return item.artifactKind == nil || item.artifactKind == "prd"
        }
    }

    /// The open menu's choices: from the sheet, Open in window first; then pause, and mute when the row says which
    /// site. Never Dismiss: the × beside the `···` does that.
    var menuChoices: [ProposalMenuChoice] {
        guard menuOwner != nil else { return [] }
        return choices(for: menuOwner)
    }

    /// A menu's choices: Open in window on the sheet's; pause only where Main acts on it (`canPause`); mute where the
    /// row says which site.
    func choices(for owner: String?) -> [ProposalMenuChoice] {
        guard let owner else { return [] }
        var choices: [ProposalMenuChoice] = owner == Self.previewMenuOwner ? [.popOut] : []
        if content?.canPause == true { choices.append(.pause) }
        let host = owner == Self.previewMenuOwner ? preview?.siteHost : item(owner)?.siteHost
        if host != nil { choices.append(.mute) }
        return choices
    }

    /// A row's `···` is there only when its menu would offer something.
    func hasMenu(_ id: String) -> Bool { !choices(for: id).isEmpty }

    /// The site the open menu would mute.
    var menuSiteHost: String? {
        guard let menuOwner else { return nil }
        if menuOwner == Self.previewMenuOwner { return preview?.siteHost }
        return item(menuOwner)?.siteHost
    }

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
        if let menuOwner, menuOwner != Self.previewMenuOwner, item(menuOwner) == nil { self.menuOwner = nil }
        if let hovered, !targets.contains(hovered) { self.hovered = nil }
        if let pressed, !targets.contains(pressed) { self.pressed = nil }
    }

    /// The window the rows belong to moved: the same rows, anchored anew.
    func reanchor(_ anchor: AnchorRect, targetWindowNumber: Int?) {
        guard var content else { return }
        content.anchorRect = anchor
        // The window moved: the text in it with it, so the selection no longer says where it is.
        content.selectionRect = nil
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
        preview = nil
        expanded = false
        morph = 0
        menuOwner = nil
        menuOpensUp = false
        lockedSide = nil
        previewHeightCap = nil
        inputText = ""
        inputFocused = false
        refining = false
        copied = false
        bodyOffset = 0
        bodyContentHeight = 0
        keptPreviewHeight = 0
    }

    func dismiss(_ id: String) {
        dismissed.insert(id)
        hovered = nil
        pressed = nil
        if menuOwner == id { menuOwner = nil }
    }

    func markPending(_ id: String) {
        pending.insert(id)
    }

    func expire(_ id: String) {
        expired.insert(id)
        if case let .primary(hovered)? = hovered, hovered == id { self.hovered = nil }
        if case let .dismiss(hovered)? = hovered, hovered == id { self.hovered = nil }
        if case let .menu(hovered)? = hovered, hovered == id { self.hovered = nil }
        if menuOwner == id { menuOwner = nil }
    }

    // MARK: The menu

    func openMenu(_ owner: String?) {
        menuOwner = owner
        if hovered.map({ if case .menuChoice = $0 { true } else { false } }) == true { hovered = nil }
    }

    // MARK: The preview

    /// The surface grows into `preview` (its morph is the caller's animation).
    func expand(_ preview: ProposalExpandedPreview) {
        let same = self.preview?.itemId == preview.itemId
        self.preview = preview
        expanded = true
        menuOwner = nil
        if !same {
            inputText = ""
            bodyOffset = 0
            keptPreviewHeight = 0
            copied = false
            refining = false
        }
        keepPreviewHeight()
    }

    func updatePreview(_ patch: ProposalPreviewPatch) {
        guard let preview, preview.itemId == patch.itemId else { return }
        self.preview = preview.updated(by: patch)
        keepPreviewHeight()
        clampBodyOffset()
    }

    /// The preview is no longer wanted: the surface shrinks back to the rows.
    func collapse() {
        expanded = false
        inputFocused = false
        refining = false
        if menuOwner == Self.previewMenuOwner { menuOwner = nil }
        if case .preview? = hovered { hovered = nil }
        if case .preview? = pressed { pressed = nil }
    }

    /// Once the surface is back at its rows, the preview is let go.
    func dropPreview() {
        guard !expanded else { return }
        preview = nil
        lockedSide = nil
        previewHeightCap = nil
        keptPreviewHeight = 0
        bodyOffset = 0
        inputText = ""
        copied = false
    }

    /// While the draft is coming or being refined, the sheet keeps the height it reached, so it never jumps as words
    /// arrive. Once the draft settles, it fits its words again: shorter after a refinement, never left with an empty
    /// foot.
    private func keepPreviewHeight() {
        guard let preview else { return }
        let natural = Self.naturalPreviewHeight(preview, width: previewWidth)
        keptPreviewHeight = preview.streaming || preview.steerBusy ? max(keptPreviewHeight, natural) : natural
    }

    /// The visible height of the draft's body, when it has been laid out.
    var bodyViewport: CGFloat { parts[ProposalPartsKey.previewRow]?[.body]?.height ?? 0 }

    /// The draft is longer than its room: only then has a scroll over it anything to move.
    var bodyScrollable: Bool { bodyContentHeight > bodyViewport + 1 }

    func scrollBody(by delta: CGFloat) -> Bool {
        let limit = max(0, bodyContentHeight - bodyViewport)
        guard limit > 0 else { return false }
        bodyOffset = min(max(0, bodyOffset - delta), limit)
        return true
    }

    func clampBodyOffset() {
        bodyOffset = min(bodyOffset, max(0, bodyContentHeight - bodyViewport))
    }

    func item(_ id: String) -> ProposalItem? {
        rows.lazy.compactMap { row -> ProposalItem? in
            if case let .item(item) = row, item.id == id { return item }
            return nil
        }.first
    }

    /// Every control on screen, the topmost first.
    var targets: [ProposalTarget] {
        var targets: [ProposalTarget] = []
        if menuOwner != nil { targets += menuChoices.map { .menuChoice($0) } }
        if expanded, preview != nil {
            // The composer is always there; the draft's actions only once it is whole, checked and not being refined
            // (until then they are not drawn at all).
            targets += [.preview(.menu), .preview(.close), .preview(.input), .preview(.send)]
            if preview?.actionsUnlocked == true {
                targets.append(.preview(.copy))
                // Insert back only where Main can put the draft back.
                if preview?.canInsertBack == true { targets.append(.preview(.insert)) }
                targets.append(.preview(.createTask))
            }
            targets.append(.preview(.body))
        } else {
            // The `···` and × of the card under the pointer, then the cards' faces, front first (tucked, the
            // front card's alone).
            if let active = activeRowID, let row = shownRows.first(where: { $0.id == active }), case let .item(item) = row {
                if hasMenu(item.id) { targets.append(.menu(item.id)) }
                targets.append(.dismiss(item.id))
            }
            let faces = deckSpread || isPill ? shownRows : Array(shownRows.prefix(1))
            targets += faces.map { row in
                switch row {
                case let .item(item): .primary(item.id)
                case .undo: .undo
                }
            }
        }
        // Last, under every control: the surface where it shows none.
        if menuOwner != nil || (expanded && preview != nil) { targets.append(.surface) }
        return targets
    }

    /// A control's frame in the surface's space.
    func region(_ target: ProposalTarget) -> CGRect? {
        switch target {
        case let .primary(id): return cardRect(ProposalRow.itemID(id))
        case let .dismiss(id): return cardRect(ProposalRow.itemID(id)).map { layout.controlRects($0).dismiss }
        case let .menu(id): return cardRect(ProposalRow.itemID(id)).map { layout.controlRects($0).menu }
        case .undo: return shownRows.first { if case .undo = $0 { true } else { false } }.flatMap { cardRect($0.id) }
        case let .menuChoice(choice): return parts[ProposalPartsKey.menuRow]?[choice.part]
        case let .preview(control):
            let part = parts[ProposalPartsKey.previewRow]?[control.part]
            switch control {
            case .copy, .insert, .createTask:
                // The draft's actions scroll with it: only what of them shows in the draft's room takes a press, never
                // what is scrolled out of it (or lies below the card).
                guard let part, let body = parts[ProposalPartsKey.previewRow]?[.body] else { return nil }
                let shown = part.intersection(body)
                return shown.isNull || shown.isEmpty ? nil : shown
            default:
                return part
            }
        case .surface: return nil
        }
    }

    /// Whether a control can take a press now: a Task on its way takes none, and the draft's actions wait until it
    /// is whole and checked.
    func isEnabled(_ target: ProposalTarget) -> Bool {
        switch target {
        case let .primary(id): return item(id).map { $0.state != .applying && !$0.primaryActionLabel.isEmpty } ?? false
        case let .dismiss(id): return item(id) != nil
        case let .menu(id): return item(id) != nil && hasMenu(id)
        case .undo: return content?.undo != nil && !undoExpired
        case let .menuChoice(choice): return menuOwner != nil && menuChoices.contains(choice)
        case .surface: return false
        case let .preview(control):
            guard let preview, expanded else { return false }
            switch control {
            case .menu, .close: return true
            case .input: return !preview.steerBusy && !preview.streaming
            case .send:
                return !preview.steerBusy && !preview.streaming
                    && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .copy, .createTask: return preview.actionsUnlocked
            case .insert: return preview.canInsertBack && preview.actionsUnlocked
            case .body: return false
            }
        }
    }
}

extension ProposalRow {
    static func itemID(_ id: String) -> String { "item:\(id)" }
}

// MARK: - The surface

/// The surface: the rows (a pill, or a deck of cards) and, when a draft is opened, its sheet growing from the
/// first card to its full size, pinned to the corner it keeps; the rows fade out over the first part of the
/// growth and the sheet's words come in over the rest, never words over words. A `···` menu floats by it.
struct ProposalStackView: View {
    @ObservedObject var model: ProposalModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = SurfacePalette.of(colorScheme, increasedContrast: model.increasedContrast)
        let layout = model.layout
        let box = model.preview != nil && model.expanded ? model.previewSize : (model.preview != nil ? model.previewSize : layout.size)
        let front = layout.cardRect(0, spread: false).size
        let rowsAlpha = 1 - min(max(model.morph / 0.4, 0), 1)
        ZStack(alignment: model.pin.alignment) {
            if rowsAlpha > 0 {
                ProposalDeckView(model: model, layout: layout, palette: palette)
                    .frame(width: layout.width, height: layout.height)
                    .opacity(rowsAlpha)
            }
            if let preview = model.preview {
                MorphSurface(
                    progress: model.morph, pill: front, full: model.previewSize, pin: model.pin.alignment,
                    radius: layout.mode == .pill ? ProposalMetrics.pillHeight / 2 : SurfaceMetrics.cardRadius,
                    palette: palette
                ) {
                    ProposalPreviewView(model: model, preview: preview, palette: palette, size: model.previewSize)
                }
            }
        }
        .frame(width: box.width, height: box.height, alignment: model.pin.alignment)
        .overlay(alignment: .topLeading) {
            if model.menuOwner != nil, model.menuAnchor != nil {
                let width = SurfaceMetrics.menuWidth(room: model.surfaceRoom)
                ProposalMenuView(
                    choices: model.menuChoices, siteHost: model.menuSiteHost, strings: model.strings, width: width,
                    hovered: { if case let .menuChoice(choice)? = model.hovered { choice } else { nil } }(),
                    palette: palette
                )
                // Its trailing edge on its `···`'s, 6pt below it (above it where there is no room below); a corner
                // deck's, beside the deck on its left, its foot on its card's.
                .offset(x: model.menuLeft, y: model.menuTop)
                // It comes and goes where it stands, fading: its place never springs across the cards while the
                // panel makes or gives back its room.
                .transaction { $0.animation = nil }
                .transition(.opacity.animation(.easeOut(duration: model.reduceMotion ? 0.1 : 0.14)))
            }
        }
        .animation(model.reduceMotion ? .easeOut(duration: 0.1) : .spring(response: 0.22, dampingFraction: 0.9), value: model.menuOwner)
        // The sheet grows as the draft comes and fits a shorter settled draft again, on a critically damped spring
        // (the panel keeps the larger room until it has: ProposalController.relayout).
        .animation(model.reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 1), value: model.previewSize.height)
        .coordinateSpace(name: ProposalPartsKey.space)
        .onPreferenceChange(ProposalPartsKey.self) { parts in
            MainActor.assumeIsolated { model.parts = parts }
        }
        .accessibilityElement(children: .contain)
    }
}

/// The sheet at a point of its growth from the first card: its size and corners follow `progress`, its words fade
/// in over the second half. Animatable, so a spring on `morph` draws every frame.
struct MorphSurface<Content: View>: View, @preconcurrency Animatable {
    var progress: Double
    let pill: CGSize
    let full: CGSize
    var pin: Alignment = .bottomTrailing
    var radius: CGFloat = SurfaceMetrics.cardRadius
    let palette: SurfacePalette
    @ViewBuilder let content: () -> Content

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let p = CGFloat(progress)
        let width = pill.width + (full.width - pill.width) * p
        let height = pill.height + (full.height - pill.height) * p
        let corner = radius + (SurfaceMetrics.outerRadius - radius) * min(max(p, 0), 1)
        let alpha = min(max((progress - 0.35) / 0.5, 0), 1)
        // The sheet hangs from its top-left as it grows: its title is whole from its first frame.
        content()
            .frame(width: full.width, height: full.height, alignment: .top)
            .opacity(alpha)
            .frame(width: max(width, 1), height: max(height, 1), alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .background(SurfacePlate(palette: palette, radius: corner))
            .opacity(min(1, max(progress, 0) * 6))
    }
}

/// The rows: the pill alone, or the deck of cards, the first in front at the foot and the others tucked behind it
/// (5pt of each showing), spread 6pt apart while the pointer is on them.
struct ProposalDeckView: View {
    @ObservedObject var model: ProposalModel
    let layout: ProposalLayout
    let palette: SurfacePalette

    var body: some View {
        let spread = model.deckSpread
        ZStack(alignment: .topLeading) {
            ForEach(Array(layout.rows.enumerated().reversed()), id: \.element.id) { index, row in
                let rect = layout.cardRect(index, spread: spread)
                let scale = spread || layout.mode == .pill ? 1 : ProposalMetrics.tuckScale[min(index, 2)]
                ProposalCardView(
                    row: row, model: model, palette: palette, pill: layout.mode == .pill,
                    faceShown: index == 0 || spread, active: model.activeRowID == row.id
                )
                .frame(width: layout.width, height: layout.cardHeight)
                .scaleEffect(scale, anchor: .top)
                .offset(y: rect.minY)
                .transition(model.reduceMotion ? .opacity : .blurSwap)
            }
        }
        .frame(width: layout.width, height: layout.height, alignment: .topLeading)
        .animation(
            model.reduceMotion ? .easeOut(duration: 0.12)
                // Spreading is a critically damped spring; tucking back is quicker.
                : spread ? .spring(response: 0.3, dampingFraction: 1) : .spring(response: 0.22, dampingFraction: 1),
            value: spread
        )
        // The pill opens to its right for its `···` and ×, and closes back, on the same quiet spring.
        .animation(model.reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 1), value: layout.width)
        .animation(model.reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 1), value: layout.rows.map(\.id))
    }
}

/// One card (or the pill): a bare glyph and the words; the whole face acts. Under the pointer it lightens and its
/// `···` and × come in at its end; a made Task shows a quiet Open ↗ there instead.
struct ProposalCardView: View {
    let row: ProposalRow
    @ObservedObject var model: ProposalModel
    let palette: SurfacePalette
    let pill: Bool
    /// Tucked behind the first, a card shows only its edge.
    let faceShown: Bool
    let active: Bool

    var body: some View {
        let radius = pill ? ProposalMetrics.pillHeight / 2 : SurfaceMetrics.cardRadius
        let strings = model.strings
        ZStack {
            // Comma's pill and card face: `main_panel_bg`, a 1pt `border_secondary` edge, `shadow_md`.
            SurfacePlate(palette: palette, radius: radius, edge: palette.hairline, shadows: palette.raised)
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(active ? palette.hover : .clear)
            if faceShown {
                HStack(spacing: 0) {
                    glyph
                        .padding(.trailing, ProposalMetrics.glyphGap)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title)
                            .font(.system(size: SurfaceMetrics.titleSize, weight: .medium))
                            .tracking(-0.1)
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if !pill, !row.subtitle.isEmpty {
                            SwappingText(text: row.subtitle, reduceMotion: model.reduceMotion)
                                .font(.system(size: SurfaceMetrics.labelSize))
                                .foregroundStyle(palette.faint)
                        }
                    }
                    // Under the pointer the words end before the `···` and ×, a gap short of them: a long title
                    // ends in … there, never under them.
                    .padding(.trailing, controlsReserve)
                    // (in the same frame as the controls: the hover's ease is the tint's alone)
                    .animation(nil, value: active)
                    Spacer(minLength: 0)
                    rest(strings)
                }
                .padding(.horizontal, ProposalMetrics.cardInset)
                .transition(.opacity)
                .overlay(alignment: .trailing) {
                    if active, case let .item(item) = row {
                        controls(item, strings, radius: radius)
                    }
                }
            }
        }
        .animation(.easeOut(duration: 0.14), value: active)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            switch row {
            case let .item(item): model.activate?(.primary(item.id))
            case .undo: model.activate?(.undo)
            }
        }
    }

    /// The room the words leave at their end for the controls while the pointer is on the card.
    private var controlsReserve: CGFloat {
        guard active, case let .item(item) = row else { return 0 }
        return ProposalMetrics.controlsReserve(hasMenu: model.hasMenu(item.id), pill: pill)
    }

    @ViewBuilder
    private var glyph: some View {
        let size = pill ? ProposalMetrics.pillGlyph : ProposalMetrics.cardGlyph
        Group {
            switch row {
            case let .item(item):
                if item.state == .applying {
                    CardSpinner(color: palette.sub).frame(width: size - 2, height: size - 2)
                } else if item.state == .failed {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: size, weight: .regular))
                        .foregroundStyle(palette.warning)
                } else {
                    Image(systemName: item.lane == .result ? (item.format ?? .prd).symbol : "checklist")
                        .font(.system(size: size, weight: .regular))
                        .foregroundStyle(palette.sub)
                }
            case .undo:
                ProposalRing(expiresAt: model.undoExpiresAt, frozenNow: model.frozenNow, ink: palette.sub)
                    .frame(width: size, height: size)
            }
        }
        .frame(width: size + 2, height: size + 2)
        .accessibilityHidden(true)
    }

    /// What the card says at its end at rest: a made Task's quiet Open ↗, the undo's Undo.
    @ViewBuilder
    private func rest(_ strings: ProposalStrings) -> some View {
        switch row {
        case let .item(item):
            // Under the pointer the `···` and × take the end: Open ↗ steps aside for them.
            if item.state == .created, !active {
                Text("\(item.primaryActionLabel.isEmpty ? strings.open : item.primaryActionLabel) ↗")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.sub)
                    .padding(.leading, 10)
            }
        case let .undo(undo):
            Text(undo.undoLabel)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.ink)
                .padding(.leading, 10)
        }
    }

    /// Under the pointer, the `···` and × come in at the card's end, over its words' end, which fade under them.
    private func controls(_ item: ProposalItem, _ strings: ProposalStrings, radius: CGFloat) -> some View {
        let face = palette.plate
        return HStack(spacing: ProposalMetrics.menuGap) {
            if model.hasMenu(item.id) {
                SurfaceIconButton(
                    symbol: "ellipsis", label: strings.more,
                    hovered: model.hovered == .menu(item.id) || model.menuOwner == item.id,
                    pressed: model.pressed == .menu(item.id), size: ProposalMetrics.iconButton, glyph: 12, palette: palette
                )
            }
            SurfaceIconButton(
                symbol: "xmark", label: item.dismissLabel.isEmpty ? strings.dismiss : item.dismissLabel,
                hovered: model.hovered == .dismiss(item.id), pressed: model.pressed == .dismiss(item.id),
                size: ProposalMetrics.iconButton, glyph: 10.5, palette: palette
            )
        }
        .padding(.leading, 22)
        .padding(.trailing, pill ? 6 : 8)
        .frame(maxHeight: .infinity)
        .background(
            LinearGradient(
                stops: [.init(color: face.opacity(0), location: 0), .init(color: face, location: 0.4)],
                startPoint: .leading, endPoint: .trailing
            )
            .overlay(
                LinearGradient(
                    stops: [.init(color: palette.hover.opacity(0), location: 0), .init(color: palette.hover, location: 0.4)],
                    startPoint: .leading, endPoint: .trailing
                )
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        // In and out with the words' room, in the same frame: never half over a title that has already widened.
        .transition(.identity)
    }
}

extension DeliverableFormat {
    /// The mark's line glyph.
    var symbol: String {
        switch self {
        case .comparison: "tablecells"
        case .summary: "text.alignleft"
        case .replyDraft: "arrowshape.turn.up.left"
        case .prd: "doc.text"
        case .prototype: "square.on.square"
        case .image: "photo"
        }
    }
}

/// The undo's time left: a ring that empties evenly to the end of its window, read from the clock for each frame
/// drawn, so it is right however late it first draws.
struct ProposalRing: View {
    /// The undo window Main runs (the ring is full at its start).
    static let window: TimeInterval = 10

    let expiresAt: Date?
    let frozenNow: Date?
    let ink: Color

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
        let line = StrokeStyle(lineWidth: 1.5, lineCap: .round)
        return ZStack {
            Circle().stroke(ink.opacity(0.22), style: line)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(ink, style: line)
                .rotationEffect(.degrees(-90))
        }
        .padding(1)
    }
}


// MARK: - The sheet

/// A ready draft opened in place, as Comma's point-to-ask card (`PointToAskSurface.tsx`): its header, the draft, and
/// Comma's composer always at its foot (no rule, no second bar). While the draft is written, Comma's thinking bubble;
/// once it is whole and checked, one line of 28pt capsules under it (Make a Task, Copy, Insert back); not yet checked,
/// a quiet line; being refined, the bubble again. No disabled button is ever drawn.
struct ProposalPreviewView: View {
    @ObservedObject var model: ProposalModel
    let preview: ProposalExpandedPreview
    let palette: SurfacePalette
    let size: CGSize

    private var id: String { ProposalPartsKey.previewRow }
    private var inset: CGFloat { SurfaceMetrics.previewInset }

    var body: some View {
        let strings = model.strings
        VStack(spacing: 0) {
            bar(strings)
                .padding(.top, SurfaceMetrics.barTop)
            well(strings)
                .padding(.top, SurfaceMetrics.bodyTop)
            composer(strings)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    private func hovered(_ control: PreviewControl) -> Bool { model.hovered == .preview(control) }
    private func pressed(_ control: PreviewControl) -> Bool {
        model.pressed == .preview(control) && model.hovered == .preview(control)
    }

    /// Comma's card header (`point_ask.pion`): `router_header_height`, `space_xl` in at both ends, the title in 15pt
    /// medium, the `···` and Comma's close button (`close_button_node`, 28 across) at its end, a 1pt `border_secondary`
    /// rule under it.
    private func bar(_ strings: ProposalStrings) -> some View {
        HStack(spacing: SurfaceMetrics.gap) {
            Text(preview.title)
                .font(.system(size: SurfaceMetrics.previewTitleSize, weight: .medium))
                .tracking(-0.225)
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            HStack(spacing: SurfaceMetrics.barButtonGap) {
                SurfaceIconButton(
                    symbol: "ellipsis", label: strings.more,
                    hovered: hovered(.menu) || model.menuOwner == ProposalModel.previewMenuOwner,
                    pressed: pressed(.menu), size: SurfaceMetrics.barButton, glyph: 14, palette: palette
                )
                .reportPart(id, .menu)
                SurfaceIconButton(
                    symbol: "xmark", label: strings.collapse, hovered: hovered(.close), pressed: pressed(.close),
                    size: SurfaceMetrics.barButton, glyph: 13, palette: palette
                )
                .reportPart(id, .close)
            }
        }
        .padding(.horizontal, inset)
        .frame(height: SurfaceMetrics.barHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.hairline).frame(height: SurfaceMetrics.border) }
    }

    /// The draft and what follows it: it takes the room left, scrolls in it, and fades out at its foot while more of
    /// it lies below.
    private func well(_ strings: ProposalStrings) -> some View {
        let more = model.bodyContentHeight > model.bodyViewport + 1
            && model.bodyOffset + model.bodyViewport < model.bodyContentHeight - 1
        return Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    if preview.streaming, preview.bodyMarkdown.isEmpty {
                        thinking(strings.streaming)
                    } else {
                        DraftBodyView(
                            blocks: DraftBlock.parse(preview.bodyMarkdown, droppingTitle: preview.title), palette: palette,
                            width: size.width - 2 * inset
                        )
                        after(strings)
                    }
                    if let error = preview.steerError, !error.isEmpty, !preview.steerBusy {
                        Text(error)
                            .font(.system(size: SurfaceMetrics.labelSize))
                            .foregroundStyle(palette.error)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, inset)
                .padding(.bottom, SurfaceMetrics.bodyBottom)
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: BodyHeightKey.self, value: proxy.size.height)
                    }
                )
                .offset(y: -model.bodyOffset)
            }
            .overlay(alignment: .bottom) {
                if more {
                    // An eased fade, never a hard cut through a line.
                    LinearGradient(
                        stops: [
                            .init(color: palette.plate.opacity(0), location: 0),
                            .init(color: palette.plate.opacity(0.35), location: 0.35),
                            .init(color: palette.plate.opacity(0.8), location: 0.7),
                            .init(color: palette.plate, location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 18)
                    .allowsHitTesting(false)
                }
            }
            .clipped()
            .reportPart(id, .body)
            .onPreferenceChange(BodyHeightKey.self) { height in
                MainActor.assumeIsolated {
                    model.bodyContentHeight = height
                    model.clampBodyOffset()
                }
            }
            .animation(.easeOut(duration: 0.18), value: preview.streaming || !preview.verified || preview.steerBusy)
    }

    /// Under the draft: the bubble while more comes or it is refined, a quiet line until it is checked, else its
    /// actions.
    @ViewBuilder
    private func after(_ strings: ProposalStrings) -> some View {
        if preview.streaming {
            thinking(strings.streaming).padding(.top, 10)
        } else if preview.steerBusy {
            thinking(strings.refining).padding(.top, 10)
        } else if !preview.verified {
            // Here and not checked (or not come): nothing turns, and nothing to press yet.
            Text(strings.unverified)
                .font(.system(size: SurfaceMetrics.labelSize))
                .foregroundStyle(palette.faint)
                .padding(.top, 10)
        } else if preview.actionsUnlocked {
            actions(strings).padding(.top, 10)
        }
    }

    /// Comma's thinking bubble with its mark and the shining words.
    private func thinking(_ text: String) -> some View {
        ThinkingBubble(text: text, palette: palette, still: still)
            .padding(.top, 2)
            .transition(.opacity)
    }

    /// Held still for a picture (the clock held) or where motion is reduced.
    private var still: Bool { model.reduceMotion || model.frozenNow != nil }

    /// The checked draft's actions, as Comma's bubble actions: 28pt capsules 6pt apart, Make a Task in Primary, Copy
    /// (its glyph, then Copied with a green check on Main's word) and Insert back in SecondaryGray.
    private func actions(_ strings: ProposalStrings) -> some View {
        HStack(spacing: 6) {
            SurfaceButton(
                label: strings.createTask, hierarchy: .primary, hovered: hovered(.createTask),
                pressed: pressed(.createTask), capsule: true, palette: palette
            )
            .reportPart(id, .createTask)
            SurfaceButton(
                label: model.copied ? strings.copied : strings.copy, symbol: model.copied ? "checkmark" : "doc.on.doc",
                symbolInk: model.copied ? palette.success : nil, hierarchy: .secondaryGray, hovered: hovered(.copy),
                pressed: pressed(.copy), capsule: true, palette: palette
            )
            .reportPart(id, .copy)
            if preview.canInsertBack {
                SurfaceButton(
                    label: strings.insert, hierarchy: .secondaryGray, hovered: hovered(.insert),
                    pressed: pressed(.insert), capsule: true, palette: palette
                )
                .reportPart(id, .insert)
            }
        }
        .transition(.opacity)
    }

    /// Comma's composer, always at the card's foot (12pt in, 4pt over it, 12pt under it): a click on it is the field.
    private func composer(_ strings: ProposalStrings) -> some View {
        let composer = ComposerPalette.of(dark: palette.dark)
        return HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                // While the real editor lies over it, it draws the words.
                if !model.editorShown {
                    Text(model.inputText.isEmpty ? strings.placeholder : model.inputText)
                        .font(.system(size: SurfaceMetrics.bodySize))
                        .foregroundStyle(model.inputText.isEmpty ? composer.placeholder : composer.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .reportPart(id, .input)
            ComposerSendButton(
                ready: model.isEnabled(.preview(.send)), busy: preview.steerBusy, hovered: hovered(.send),
                pressed: pressed(.send), label: strings.send, palette: composer
            )
            .contentShape(Circle())
            .reportPart(id, .send)
        }
        .padding(.leading, SurfaceMetrics.composerLeading)
        .padding(.trailing, SurfaceMetrics.composerTrailing)
        .frame(height: SurfaceMetrics.composerHeight)
        .background(ComposerFace(palette: composer))
        .padding(.horizontal, SurfaceMetrics.composerInset)
        .padding(.top, SurfaceMetrics.composerTop)
        .padding(.bottom, SurfaceMetrics.composerBottom)
        // One geometry: as the card springs to a new height, the field moves with its pill.
        .geometryGroup()
    }
}

struct BodyHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The panel's content: the surface pinned to the panel's corner it keeps (`SurfacePin`), inside the shadows' and
/// the menu's room (ProposalField): rows that come and go never slide the others.
struct ProposalRoot: View {
    @ObservedObject var model: ProposalModel

    var body: some View {
        let insets = model.insets
        ProposalStackView(model: model)
            .padding(EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.pin.alignment)
    }
}

// MARK: - Parts

struct ProposalPartsKey: PreferenceKey {
    static let space = "proactive-proposals"
    /// The parts of the sheet and of the open menu.
    static let previewRow = "preview"
    static let menuRow = "menu"
    static let defaultValue: [String: [ProposalPart: CGRect]] = [:]

    static func reduce(value: inout [String: [ProposalPart: CGRect]], nextValue: () -> [String: [ProposalPart: CGRect]]) {
        for (row, parts) in nextValue() {
            value[row, default: [:]].merge(parts) { _, new in new }
        }
    }
}

extension View {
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
