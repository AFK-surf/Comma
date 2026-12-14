import Foundation

/// Plain-text ordered-list continuation on newline (`1. item` -> `2. `, empty `2. ` -> exit).
public enum OrderedListContinuation {
    /// Computes the ordered-list edit for inserting a newline replacing `range` in `text`,
    /// or `nil` when the current line does not start with an ordered-list prefix.
    public static func applyNewline(in text: String, replacing range: Range<String.Index>) -> ComposerEdit? {
        guard let valid = ComposerTrigger.validated(range, in: text) else { return nil }
        let from = valid.lowerBound
        let to = valid.upperBound

        var lineStart = from
        while lineStart > text.startIndex {
            let prev = text.index(before: lineStart)
            if text[prev] == "\n" { break }
            lineStart = prev
        }
        var lineEnd = to
        while lineEnd < text.endIndex, text[lineEnd] != "\n" {
            lineEnd = text.index(after: lineEnd)
        }

        var index = lineStart
        while index < from, isInlineSpace(text[index]) {
            index = text.index(after: index)
        }
        let indentEnd = index

        var number = 0
        var digits = 0
        while index < from {
            let scalars = text[index].unicodeScalars
            guard scalars.count == 1, let scalar = scalars.first,
                  scalar.value >= 0x30, scalar.value <= 0x39 else { break }
            digits += 1
            if digits > 9 { return nil }
            number = number * 10 + Int(scalar.value - 0x30)
            index = text.index(after: index)
        }
        guard digits > 0, index < from, text[index] == "." else { return nil }
        index = text.index(after: index)
        guard index < from, text[index] == " " else { return nil }
        let itemStart = text.index(after: index)

        if from == to,
           isBlankSpan(text[itemStart..<from]),
           isBlankSpan(text[to..<lineEnd]) {
            return replacing(lineStart..<lineEnd, in: text, with: "")
        }

        let indent = text[lineStart..<indentEnd]
        return replacing(from..<to, in: text, with: "\n\(indent)\(number + 1). ")
    }

    /// Detects a single `"\n"` insertion between `old` and `new` (e.g. from a software keyboard)
    /// and applies `applyNewline(in:replacing:)`, returning `nil` for any other edit.
    /// When `caretAfter` is provided (the collapsed caret in `new` after the edit), it resolves
    /// ambiguous newline insertions at the end of a non-final line (e.g. `"1. first|\n2. second"`).
    public static func continueAfterSingleNewline(
        from old: String,
        to new: String,
        caretAfter: String.Index? = nil
    ) -> ComposerEdit? {
        guard old != new else { return nil }
        var oldPre = old.startIndex
        var newPre = new.startIndex
        while oldPre < old.endIndex, newPre < new.endIndex, old[oldPre] == new[newPre] {
            oldPre = old.index(after: oldPre)
            newPre = new.index(after: newPre)
        }
        var oldPost = old.endIndex
        var newPost = new.endIndex
        while oldPost > oldPre, newPost > newPre {
            let prevOld = old.index(before: oldPost)
            let prevNew = new.index(before: newPost)
            guard old[prevOld] == new[prevNew] else { break }
            oldPost = prevOld
            newPost = prevNew
        }
        guard new[newPre..<newPost] == "\n" else { return nil }
        if let rawCaret = caretAfter,
           let validCaret = ComposerTrigger.validated(rawCaret..<rawCaret, in: new)?.lowerBound,
           validCaret > new.startIndex {
            let insNew = new.index(before: validCaret)
            if new[insNew] == "\n" {
                let prefixLen = new.distance(from: new.startIndex, to: insNew)
                let suffixLen = new.distance(from: validCaret, to: new.endIndex)
                if prefixLen + suffixLen <= old.count {
                    let insOldStart = old.index(old.startIndex, offsetBy: prefixLen)
                    let insOldEnd = old.index(old.endIndex, offsetBy: -suffixLen)
                    if insOldStart <= insOldEnd,
                       old[..<insOldStart] == new[..<insNew],
                       old[insOldEnd...] == new[validCaret...] {
                        return applyNewline(in: old, replacing: insOldStart..<insOldEnd)
                    }
                }
            }
        }
        return applyNewline(in: old, replacing: oldPre..<oldPost)
    }

    private static func isInlineSpace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    private static func isBlankSpan(_ slice: Substring) -> Bool {
        slice.allSatisfy(isInlineSpace)
    }

    private static func replacing(_ range: Range<String.Index>, in text: String, with insertion: String) -> ComposerEdit {
        var result = String(text[..<range.lowerBound]) + insertion
        let offset = result.utf8.count
        result += text[range.upperBound...]
        let seam = result.utf8.index(result.utf8.startIndex, offsetBy: offset)
        var caret = result.endIndex
        while caret > seam { caret = result.index(before: caret) }
        return ComposerEdit(text: result, caret: caret)
    }
}
