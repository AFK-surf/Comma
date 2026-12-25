import SwiftUI
import CommaCore

/// Agent Markdown in bubbles, from the tree the client core parsed (`MarkdownTree`), following the desktop
/// `MarkdownStream` "bubbles" presentation: consecutive prose shares one bubble, code blocks and tables get their own,
/// and a thematic break starts a new bubble.
struct MarkdownBubbles: View {
    let slots: [MarkdownSlot]
    let tail: Bool
    var compact = false
    /// Trailing inset reserved for prose, code, and screen cards; tables span the full available width.
    var trailingBubbleInset: CGFloat = 0
    @Environment(\.assistantBubbleFill) private var fill
    /// Set while this message's text is selected in: each bubble then shows its words as one selectable text.
    @Environment(\.messageSelection) private var selection

    /// The bubbles of a message's tree; `parts` are the message's, which the tree's Task chips name.
    init(tree: NSArray, parts: [ChatPart], tail: Bool, compact: Bool = false, trailingBubbleInset: CGFloat = 0) {
        slots = Self.slots(tree: tree, parts: parts, style: MarkdownStyle(compact: compact))
        self.tail = tail
        self.compact = compact
        self.trailingBubbleInset = trailingBubbleInset
    }

    /// The slots of a message's tree, each Task chip as the part of `parts` it names.
    static func slots(tree: NSArray, parts: [ChatPart], style: MarkdownStyle) -> [MarkdownSlot] {
        MarkdownTree.slots(tree, style: style) { key in
            guard let index = MarkdownTree.partIndex(key), parts.indices.contains(index) else { return nil }
            switch parts[index] {
            case .task(let id, _, let title, let section, let unavailable):
                return unavailable ? .words(String(localized: "Task unavailable"))
                    : .task(id: id, title: title ?? String(localized: "Task"), bucket: section.map { TaskBucket(section: $0) })
            case .interactive: return nil
            case .markdown(let text): return .words(text)
            // The card follows the message's bubbles (`QuestionCard`).
            case .question, .miniApp, .other: return nil
            }
        }
    }

    /// Plain words in one bubble, for a message the core gave no tree.
    init(text: String, tail: Bool, compact: Bool = false, trailingBubbleInset: CGFloat = 0) {
        slots = text.isEmpty ? [] : [.prose([.paragraph(AttributedString(text))])]
        self.tail = tail
        self.compact = compact
        self.trailingBubbleInset = trailingBubbleInset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                let last = index == slots.count - 1
                switch slot {
                case .prose(let blocks):
                    ChatBubbleSurface(fill: fill, tail: tail && last ? .leading : .none, radius: radius) {
                        Group {
                            if let selection {
                                SelectableBubbleText(text: SelectableMessageText.prose(blocks), first: index == 0, controller: selection)
                            } else {
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(blocks.enumerated()), id: \.offset) { position, block in
                                        MarkdownBlockView(block: block, style: style)
                                            .padding(.top, position == 0 ? 0 : style.spacing(before: block, after: blocks[position - 1]))
                                    }
                                }
                            }
                        }
                        .padding(padding)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .messageBubbleContextMenu(radius: radius)
                    .messageMeasure()
                    .padding(.trailing, trailingBubbleInset)
                case .code(let language, let text):
                    ChatBubbleSurface(fill: CommaTheme.markdownTable, tail: tail && last ? .leading : .none, radius: radius) {
                        if let selection {
                            // A long line wraps while it is selected in, so the selection reaches all of it.
                            VStack(alignment: .leading, spacing: 6) {
                                if let language, !language.isEmpty {
                                    Text(language.lowercased()).font(.footnote.weight(.medium))
                                        .foregroundStyle(CommaTheme.textQuaternary)
                                }
                                SelectableBubbleText(text: SelectableMessageText.code(text), first: index == 0, breaks: .lines, controller: selection)
                            }
                            .padding(padding)
                            .fixedSize(horizontal: false, vertical: true)
                        } else {
                            // A long line scrolls to the bubble's edge, which clips it, rather than stopping inside the padding.
                            MarkdownCodeView(language: language, code: text, style: style, inset: padding)
                                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                                .selectableMessageText()
                        }
                    }
                    .messageBubbleContextMenu(radius: radius)
                    .padding(.trailing, trailingBubbleInset)
                case .table(let table):
                    // Tables span full conversation width with their own border, without a bubble shell or tail.
                    Group {
                        if let selection, SelectableMessageText.liesOnGrid(table) {
                            MarkdownTableView(table: table, style: style, cornerRadius: 12,
                                              selection: selection, takesSelection: index == 0)
                        } else if let selection {
                            // The cells of a row on one line, a tab between them: a selection runs across cells and rows.
                            let rows = SelectableMessageText.table(table)
                            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                            SelectableBubbleText(text: rows.text, first: index == 0, breaks: .lines, controller: selection)
                                .frame(minWidth: rows.width, alignment: .leading)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(CommaTheme.markdownSurface, in: shape)
                                .overlay(shape.strokeBorder(CommaTheme.markdownBorder, lineWidth: 0.5))
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            MarkdownTableView(table: table, style: style, cornerRadius: 12)
                                .selectableMessageText()
                        }
                    }
                    .messageBubbleContextMenu(radius: 12)
                case .screen(let link):
                    ScreenLinkCard(link: link)
                        .messageBubbleContextMenu(radius: radius)
                        .padding(.trailing, trailingBubbleInset)
                }
            }
        }
    }

    private var style: MarkdownStyle { MarkdownStyle(compact: compact) }
    private var radius: CGFloat { compact ? 16 : CommaTheme.bubbleRadius }
    private var padding: EdgeInsets {
        compact ? EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10) : CommaTheme.bubblePadding
    }
}

/// Markdown on the app type ladder (see `CommaTheme.messageFont`), so bubbles follow Dynamic Type: prose at the body
/// size, a first-level heading at the 20pt title size, other headings at the body size in semibold.
struct MarkdownStyle {
    var compact = false
    var inTable = false
    var body: Font { .body }
    /// SF Mono reads larger than SF Pro at one size, so code, inline or in a block, sits a step below the prose.
    var code: Font { .subheadline.monospaced() }
    var inlineCode: Font { inTable ? .footnote.monospaced() : code }
    /// Digits one width, so a column's numbers line up.
    var table: Font { .subheadline.monospacedDigit() }
    /// The style of a table's cells, whose inline code sits a step below the table's own text.
    var cells: MarkdownStyle { var style = self; style.inTable = true; return style }

    func heading(_ level: Int) -> Font {
        level == 1 ? .title3.weight(.semibold) : .headline
    }

    /// Between a list's items.
    var itemSpacing: CGFloat { compact ? 7 : 10 }

    /// Desktop rhythm over the space a text's lines keep between them, which its last line leaves out: blocks stand
    /// clearly further apart than lines, and a heading nearer to what it opens than to what it follows. `nested` blocks,
    /// in a list's item or a quote, stand as near as items do.
    func spacing(before block: MarkdownBlock, after previous: MarkdownBlock, nested: Bool = false) -> CGFloat {
        if case .heading = previous { return compact ? 5 : 8 }
        if case .heading = block { return compact ? 16 : 22 }
        return nested ? itemSpacing : compact ? 10 : 14
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let style: MarkdownStyle
    var listDepth = 0
    @Environment(\.inlineTaskStore) private var taskStore
    /// An inline Task's status icon, the desktop's 20pt at the body size.
    @ScaledMetric(relativeTo: .body) private var taskIconSide: CGFloat = 20

    var body: some View {
        switch block {
        case .paragraph(let value):
            let text = inlineText(value)
            // Selection is set on the text, not the bubble, so the pills beneath it keep their renderer.
            text.font(style.body).foregroundStyle(CommaTheme.textPrimary)
                .lineSpacing(CommaTheme.replyLineSpacing)
                .selectableMessageText()
                .inlineTaskPills(text.font(style.body), has: MarkdownInline.namesTask(value), iconSide: taskIconSide,
                                 lineSpacing: CommaTheme.replyLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let value):
            let text = inlineText(value)
            text.font(style.heading(level)).foregroundStyle(CommaTheme.textPrimary)
                .selectableMessageText()
                .inlineTaskPills(text.font(style.heading(level)), has: MarkdownInline.namesTask(value), iconSide: taskIconSide)
                .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let start, let items):
            MarkdownListView(items: items, ordered: ordered, start: start, depth: listDepth, style: style)
        case .quote(let blocks):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2).fill(CommaTheme.markdownBorder).frame(width: 4)
                MarkdownNestedBlocks(blocks: blocks, style: style)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let language, let code):
            MarkdownCodeView(language: language, code: code, style: style)
                .padding(10)
                .background(CommaTheme.markdownTable, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .selectableMessageText()
        case .table(let table):
            MarkdownTableView(table: table, style: style, cornerRadius: 12).selectableMessageText()
        case .divider:
            Rectangle().fill(CommaTheme.markdownBorder).frame(height: 0.5)
        }
    }

    private func inlineText(_ value: AttributedString) -> SwiftUI.Text {
        MarkdownInline.text(value, iconSide: taskIconSide, summary: taskStore.map { store in { store.taskSummary(id: $0) } })
    }
}

/// The blocks of a list's item or a quote.
private struct MarkdownNestedBlocks: View {
    let blocks: [MarkdownBlock]
    let style: MarkdownStyle
    var listDepth = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { position, child in
                MarkdownBlockView(block: child, style: style, listDepth: listDepth)
                    .padding(.top, position == 0 ? 0 : style.spacing(before: child, after: blocks[position - 1], nested: true))
            }
        }
    }
}

/// Bullets cycle disc → circle → square with depth; ordered markers use tabular digits.
struct MarkdownListView: View {
    let items: [MarkdownListItem]
    let ordered: Bool
    let start: Int
    let depth: Int
    let style: MarkdownStyle

    var body: some View {
        VStack(alignment: .leading, spacing: style.itemSpacing) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    marker(index, item)
                    MarkdownNestedBlocks(blocks: item.blocks, style: style, listDepth: depth + 1)
                }
            }
        }
        .padding(.leading, depth == 0 ? 2 : 0)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func marker(_ index: Int, _ item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            // A hidden digit carries the item's first baseline; the box is drawn on its line.
            Text(verbatim: "0").font(style.body).hidden()
                .frame(minWidth: 18)
                .overlay { MarkdownCheckbox(checked: checked) }
        } else if ordered {
            Text("\(start + index).").font(style.body.monospacedDigit()).foregroundStyle(CommaTheme.textPrimary)
                .frame(minWidth: 18, alignment: .trailing)
        } else {
            Text(["•", "◦", "▪"][min(depth, 2)]).font(style.body).foregroundStyle(CommaTheme.textPrimary)
                .frame(minWidth: 12)
        }
    }
}

/// A GFM task-list box: a hairline rounded square, filled with a check when done, as on the desktop.
private struct MarkdownCheckbox: View {
    let checked: Bool
    /// The box grows with the text it sits in.
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 16

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        ZStack {
            if checked {
                shape.fill(CommaTheme.markdownLink)
                CentralIcon("icon-check", size: 14, relativeTo: .body).foregroundStyle(.white)
            } else {
                shape.strokeBorder(CommaTheme.textQuaternary, lineWidth: 1.5)
            }
        }
        .frame(width: side, height: side)
        .accessibilityElement()
        .accessibilityLabel(checked ? Text("Checked") : Text("Unchecked"))
    }
}

struct MarkdownCodeView: View {
    let language: String?
    let code: String
    let style: MarkdownStyle
    /// Padding inside a bubble of its own. The code scrolls under it, so a line too long to show runs on to the
    /// bubble's edge and reads as cut off there, as text under a scroll edge does.
    var inset = EdgeInsets()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let language, !language.isEmpty {
                Text(language.lowercased()).font(.footnote.weight(.medium))
                    .foregroundStyle(CommaTheme.textQuaternary)
                    .padding(.leading, inset.leading).padding(.trailing, inset.trailing)
            }
            // As wide as its longest line; a scroll view only for a line wider than the bubble.
            ViewThatFits(in: .horizontal) {
                text.padding(.leading, inset.leading).padding(.trailing, inset.trailing)
                ScrollView(.horizontal, showsIndicators: false) { text }
                    .contentMargins(.leading, inset.leading, for: .scrollContent)
                    .contentMargins(.trailing, inset.trailing, for: .scrollContent)
            }
        }
        .padding(.top, inset.top).padding(.bottom, inset.bottom)
    }

    private var text: some View {
        Text(code)
            .font(style.code)
            .foregroundStyle(CommaTheme.textPrimary)
            .fixedSize(horizontal: true, vertical: true)
    }
}

/// GFM table on the desktop surface: header row on the table background, hairline row dividers, horizontal scrolling
/// when the columns are wider than the bubble.
struct MarkdownTableView: View {
    let table: MarkdownTable
    let style: MarkdownStyle
    /// Standalone surface radius, matching desktop `--radius-xl`.
    var cornerRadius: CGFloat = 12
    /// Set while the table's message is selected in and its rows lie on the grid as lines
    /// (`SelectableMessageText.liesOnGrid`): the grid then holds the rows as one selectable text in place of its cells'.
    var selection: MessageSelectionController? = nil
    /// The message's first bubble, which takes the selection when it starts.
    var takesSelection = false
    /// The columns' spans in the grid, which place the selectable text's cells.
    @State private var columns: [Int: ClosedRange<CGFloat>] = [:]

    /// Sizes naturally to its columns when they fit, and expands to full width with horizontal scrolling when wider.
    /// The outline is on what shows, so a scrolled table keeps its corners.
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ViewThatFits(in: .horizontal) {
            grid.fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal, showsIndicators: false) { grid }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .background(CommaTheme.markdownSurface)
        .clipShape(shape)
        .overlay(shape.strokeBorder(CommaTheme.markdownBorder, lineWidth: 0.5))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var grid: some View {
        // Cells start at the top of their row, as on the desktop, so a short cell sits on a long one's first line.
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(table.head.enumerated()), id: \.offset) { column, cell in
                    cellView(cell, bold: true, alignment: alignment(column))
                        .background(GeometryReader { cell in
                            let frame = cell.frame(in: .named(Self.gridSpace))
                            Color.clear.preference(key: TableColumnsKey.self, value: [column: frame.minX...frame.maxX])
                        })
                }
            }
            .background(CommaTheme.markdownTable)
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                Divider()
                    .overlay(CommaTheme.markdownBorder)
                    .gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                        cellView(cell, bold: false, alignment: alignment(column))
                    }
                }
            }
        }
        .coordinateSpace(.named(Self.gridSpace))
        .onPreferenceChange(TableColumnsKey.self) { value in
            MainActor.assumeIsolated { columns = value }
        }
        .overlay(alignment: .topLeading) {
            if let selection, columns.count == table.head.count {
                // A cell's words are 12pt inside its column, where the text's leading edge is.
                let spans = (0..<columns.count).compactMap { columns[$0] }.map { ($0.lowerBound)...($0.upperBound - 24) }
                SelectableBubbleText(text: SelectableMessageText.table(table, columns: spans).text, first: takesSelection,
                                     breaks: .lines, controller: selection)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private static let gridSpace = "markdownTableGrid"

    private func alignment(_ column: Int) -> MarkdownTable.Alignment {
        table.alignments.indices.contains(column) ? table.alignments[column] : .leading
    }

    private func cellView(_ cell: AttributedString, bold: Bool, alignment: MarkdownTable.Alignment) -> some View {
        TableCellLayout(alignment: alignment == .trailing ? .trailing : alignment == .center ? .center : .leading) {
            Text(cell)
                .font(style.table.weight(bold ? .semibold : .regular))
                .foregroundStyle(CommaTheme.textPrimary)
                .multilineTextAlignment(alignment == .trailing ? .trailing : alignment == .center ? .center : .leading)
                .lineLimit(nil)
                .opacity(selection == nil ? 1 : 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

private struct TableColumnsKey: PreferenceKey {
    static let defaultValue: [Int: ClosedRange<CGFloat>] = [:]
    static func reduce(value: inout [Int: ClosedRange<CGFloat>], nextValue: () -> [Int: ClosedRange<CGFloat>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// A table cell's text, as wide as its words between 60 and 220pt and as tall as they are at that width, whatever
/// width the grid asks about: a longer cell wraps at 220pt instead of ending in an ellipsis on one line.
private struct TableCellLayout: Layout {
    var minWidth: CGFloat = 60
    var maxWidth: CGFloat = 220
    var alignment: HorizontalAlignment

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let natural = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? text.sizeThatFits(.unspecified).width
        let width = min(max(natural, minWidth), maxWidth)
        return CGSize(width: width, height: text.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let x: CGFloat = alignment == .trailing ? 1 : alignment == .center ? 0.5 : 0
        subviews.first?.place(at: CGPoint(x: bounds.minX + bounds.width * x, y: bounds.minY), anchor: UnitPoint(x: x, y: 0),
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// The inline parts of the app's own Markdown-like text (a member's message, a routine's prose): emphasis, code and
/// links, read by Foundation, and a Task mention's `[Title](comma:task/<id>)` as the link `MarkdownInline.text` draws.
enum MarkdownInline {}

extension EnvironmentValues {
    /// The assistant bubble's fill; an open reply thread deepens it over its blurred backdrop.
    @Entry var assistantBubbleFill: Color = CommaTheme.bubbleAssistant
}
