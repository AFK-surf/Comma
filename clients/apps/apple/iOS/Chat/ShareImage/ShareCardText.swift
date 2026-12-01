import Foundation

/// How the selected words meet the text beside them on a share card.
enum ShareJoin: Equatable { case inline, inlineSpace, paragraph }

/// A selection in a message with the text around it in the same bubble, as the share card takes it.
struct SelectionShare: Equatable {
    var selectedText: String
    var beforeContext = ""
    var afterContext = ""
    var beforeJoin = ShareJoin.paragraph
    var afterJoin = ShareJoin.paragraph
}

/// What one share card shows: the selection, and about two lines of the text before and after it.
struct ShareCardSlice: Equatable {
    var beforeContext: String
    var beforeJoin: ShareJoin
    var selectedText: String
    var afterContext: String
    var afterJoin: ShareJoin
}

/// The share card's text rules, the same as the desktop's (`shareTextLayout.ts`): how much one card holds, and how
/// the context around a selection is cut.
enum ShareCardText {
    /// The visible characters one card holds. A longer selection is refused with a toast, not split.
    static let maxChars = 600
    /// About two lines of context above and below the selection.
    static let contextMaxUnits = 42.0

    private static let paragraphBreakUnits = 22.0
    private static let singleBreakUnits = 10.0

    private static func isWideGlyph(_ code: UInt32) -> Bool {
        (0x1100...0x115F).contains(code) || (0x2E80...0xA4CF).contains(code) || (0xAC00...0xD7A3).contains(code)
            || (0xF900...0xFAFF).contains(code) || (0xFE10...0xFE6F).contains(code) || (0xFF00...0xFF60).contains(code)
            || (0x20000...0x3FFFF).contains(code)
    }

    private static func units(_ char: Character) -> Double {
        guard let code = char.unicodeScalars.first?.value else { return 0 }
        if char.isNewline { return singleBreakUnits }
        if isWideGlyph(code) { return 1 }
        if char.isWhitespace { return 0.35 }
        return 0.55
    }

    /// The visual length in CJK-width units; a blank line between paragraphs counts as a gap.
    static func measureUnits(_ text: String) -> Double {
        let chars = Array(text)
        var total = 0.0
        var index = 0
        while index < chars.count {
            if chars[index] == "\n", index + 1 < chars.count, chars[index + 1] == "\n" {
                total += paragraphBreakUnits
                while index < chars.count, chars[index] == "\n" { index += 1 }
                continue
            }
            total += units(chars[index])
            index += 1
        }
        return total
    }

    /// The visible, non-whitespace characters.
    static func countDisplayChars(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { $1.properties.isWhitespace ? $0 : $0 + 1 }
    }

    static func exceedsLimit(_ text: String) -> Bool { countDisplayChars(text) > maxChars }

    private static func isStrongBreak(_ char: Character?) -> Bool { char.map { "。！？.!?\n".contains($0) } ?? false }
    private static func isSoftBreak(_ char: Character?) -> Bool {
        char.map { "，；：、,;:".contains($0) || $0.isWhitespace } ?? false
    }
    private static func isLatinWord(_ char: Character?) -> Bool {
        guard let char, char.unicodeScalars.count == 1, let scalar = char.unicodeScalars.first, scalar.isASCII else { return false }
        return scalar.properties.isAlphabetic || ("0"..."9").contains(char) || "_'-".contains(char)
    }

    private static func takePrefix(_ text: String, maxUnits: Double) -> String {
        let chars = Array(text)
        var total = 0.0
        var cut = chars.count
        for index in chars.indices {
            let char = chars[index]
            let next = total + (char == "\n" && index + 1 < chars.count && chars[index + 1] == "\n" ? paragraphBreakUnits : units(char))
            if next > maxUnits, index > 0 {
                cut = index
                break
            }
            total = next
        }
        guard cut < chars.count else { return text }

        func at(_ index: Int) -> Character? { chars.indices.contains(index) ? chars[index] : nil }
        let minWindow = max(1, Int((Double(cut) * 0.72).rounded(.down)))
        var paragraph = -1, sentence = -1, soft = -1
        var index = cut
        while index >= minWindow {
            let previous = at(index - 1), current = at(index)
            if previous == "\n", at(index - 2) == "\n", paragraph == -1 { paragraph = index }
            if isStrongBreak(previous), sentence == -1 { sentence = index }
            if isSoftBreak(previous), soft == -1 { soft = index }
            if soft == -1, isLatinWord(previous), !isLatinWord(current) { soft = index }
            index -= 1
        }
        var resolved = paragraph != -1 ? paragraph : sentence != -1 ? sentence : soft != -1 ? soft : cut
        if resolved > 1, isLatinWord(at(resolved - 1)), isLatinWord(at(resolved)) {
            var walk = resolved
            while walk > minWindow, isLatinWord(at(walk - 1)) { walk -= 1 }
            if walk > minWindow { resolved = walk }
        }
        return String(chars[..<resolved]).trimmedEnd
    }

    /// The last `maxUnits` of the text before the selection, so it runs into the selection's first word.
    static func trimBefore(_ context: String, maxUnits: Double = contextMaxUnits) -> String {
        let trimmed = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if measureUnits(trimmed) <= maxUnits { return trimmed }

        let chars = Array(trimmed)
        func at(_ index: Int) -> Character? { chars.indices.contains(index) ? chars[index] : nil }
        var total = 0.0
        var start = 0
        var index = chars.count - 1
        while index >= 0 {
            total += chars[index] == "\n" && at(index - 1) == "\n" ? paragraphBreakUnits : units(chars[index])
            if total >= maxUnits {
                start = index
                break
            }
            index -= 1
        }
        // Not in the middle of a Latin word: on to the next word.
        if start > 0, isLatinWord(at(start - 1)), isLatinWord(at(start)) {
            var walk = start
            let limit = min(chars.count - 1, start + 18)
            while walk < limit, isLatinWord(at(walk)) { walk += 1 }
            while walk < limit, chars[walk] == " " { walk += 1 }
            if walk < chars.count { start = walk }
        }
        // Nor on the punctuation the cut left in front.
        while start < chars.count - 1, chars[start].isWhitespace || "，。！？；：、.,!?;:".contains(chars[start]) { start += 1 }
        return String(chars[start...]).trimmedStart
    }

    /// The first `maxUnits` of the text after the selection, cut at a sentence or word end.
    static func trimAfter(_ context: String, maxUnits: Double = contextMaxUnits) -> String {
        let trimmed = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if measureUnits(trimmed) <= maxUnits { return trimmed }
        return takePrefix(trimmed, maxUnits: maxUnits)
    }

    static func plan(_ share: SelectionShare) -> ShareCardSlice {
        let before = trimBefore(share.beforeContext)
        let after = trimAfter(share.afterContext)
        return ShareCardSlice(beforeContext: before, beforeJoin: before.isEmpty ? .paragraph : share.beforeJoin,
                              selectedText: share.selectedText.trimmingCharacters(in: .whitespacesAndNewlines),
                              afterContext: after, afterJoin: after.isEmpty ? .paragraph : share.afterJoin)
    }

    /// What a line break in a bubble's selectable text stands for.
    enum Breaks {
        /// Each line is a block of the message (a paragraph, a heading, a list item): blocks are apart on the card.
        case blocks
        /// Lines the writer broke (a person's message, code, a table's rows): they stay lines.
        case lines
    }

    /// The selection `range` of a bubble's `text` with the text around it; nil when it covers no words.
    static func selection(in text: String, range: NSRange, breaks: Breaks) -> SelectionShare? {
        let source = text as NSString
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= source.length else { return nil }
        let rawBefore = normalized(source.substring(to: range.location), breaks: breaks)
        let rawSelected = normalized(source.substring(with: range), breaks: breaks)
        let rawAfter = normalized(source.substring(from: NSMaxRange(range)), breaks: breaks)
        let selected = rawSelected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else { return nil }
        let before = rawBefore.trimmingCharacters(in: .whitespacesAndNewlines)
        let after = rawAfter.trimmingCharacters(in: .whitespacesAndNewlines)

        func join(empty: Bool, _ left: String, _ right: String) -> ShareJoin {
            if empty || left.trimmedEnd(keeping: "\n").hasSuffix("\n") || right.trimmedStart(keeping: "\n").hasPrefix("\n") {
                return .paragraph
            }
            return left.last == " " || right.first == " " ? .inlineSpace : .inline
        }
        return SelectionShare(selectedText: selected, beforeContext: before, afterContext: after,
                              beforeJoin: join(empty: before.isEmpty, rawBefore, rawSelected),
                              afterJoin: join(empty: after.isEmpty, rawSelected, rawAfter))
    }

    private static func normalized(_ raw: String, breaks: Breaks) -> String {
        var text = raw.replacingOccurrences(of: "\r\n?", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "[ \\t\\x0B\\x0C\\u00A0]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " *\\n *", with: "\n", options: .regularExpression)
        if breaks == .blocks { text = text.replacingOccurrences(of: "\\n+", with: "\n\n", options: .regularExpression) }
        return text.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
    }
}

private extension String {
    var trimmedEnd: String {
        var view = self[...]
        while let last = view.last, last.isWhitespace { view = view.dropLast() }
        return String(view)
    }

    var trimmedStart: String { String(drop { $0.isWhitespace }) }

    /// Without the trailing whitespace other than `kept`.
    func trimmedEnd(keeping kept: Character) -> Substring {
        var view = self[...]
        while let last = view.last, last.isWhitespace, last != kept { view = view.dropLast() }
        return view
    }

    func trimmedStart(keeping kept: Character) -> Substring { drop { $0.isWhitespace && $0 != kept } }
}
