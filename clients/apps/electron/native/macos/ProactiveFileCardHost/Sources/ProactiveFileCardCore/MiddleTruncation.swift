import CoreGraphics

/// A file name shortened in its middle, as the card shows a long one: its
/// start and its end stay, with "…" between, and the type stays whole. The cut
/// falls between words (at a space, dash, underscore or dot) where one fits,
/// else between letters; either way no lone letter is left beside the "…"
/// where another cut fits.
public enum MiddleTruncation {
    public static let ellipsis = "…"

    /// - Parameters:
    ///   - width: the room the name has.
    ///   - measure: the width a string takes in the name's font.
    public static func fit(_ name: String, width: CGFloat, measure: (String) -> CGFloat) -> String {
        guard measure(name) > width else { return name }
        let characters = Array(name)
        // The type: the last dot's part, if the name has more before it.
        var stemEnd = characters.count
        if let dot = characters.lastIndex(of: "."), dot > 0, characters.count - dot <= 9 {
            stemEnd = dot
        }
        let stem = Array(characters[..<stemEnd])
        let type = String(characters[stemEnd...])
        func shown(_ head: Int, _ tail: Int) -> String {
            let start = String(stem[..<head]).trimmingTrailingBreaks()
            let end = String(stem[(stem.count - tail)...]).trimmingLeadingBreaks()
            return start + ellipsis + end + type
        }

        // Places a cut may fall: just after a break, counted from the start
        // (head lengths) and from the end (tail lengths).
        let breaks = stem.indices.filter { isBreak(stem[$0]) }
        let heads = breaks.map { $0 + 1 }.filter { $0 > 0 && $0 < stem.count }
        let tails = breaks.map { stem.count - $0 - 1 }.filter { $0 > 0 && $0 < stem.count }
        if let wordCut = bestCut(heads: heads, tails: tails, stemCount: stem.count, fits: { measure(shown($0, $1)) <= width }) {
            return shown(wordCut.head, wordCut.tail)
        }
        // No break fits: cut between letters, keeping as much of each end,
        // and where it can, no lone letter by the "…" ("S…t 14.32.png").
        func leavesLoneLetter(_ head: Int, _ tail: Int) -> Bool {
            let start = String(stem[..<head]).trimmingTrailingBreaks()
            let end = String(stem[(stem.count - tail)...]).trimmingLeadingBreaks()
            return start.split(whereSeparator: isBreak).last?.count == 1
                || end.split(whereSeparator: isBreak).first?.count == 1
        }
        let letters = Array(1..<max(stem.count, 1))
        func fits(_ head: Int, _ tail: Int) -> Bool { measure(shown(head, tail)) <= width }
        if let letterCut = bestCut(
            heads: letters, tails: letters, stemCount: stem.count, fits: { !leavesLoneLetter($0, $1) && fits($0, $1) }
        ) ?? bestCut(heads: letters, tails: letters, stemCount: stem.count, fits: fits) {
            return shown(letterCut.head, letterCut.tail)
        }
        return ellipsis + type
    }

    /// The cut that keeps the most characters; between equals, the one that
    /// keeps more of the end, where names differ most (dates, numbers).
    private static func bestCut(
        heads: [Int], tails: [Int], stemCount: Int, fits: (Int, Int) -> Bool
    ) -> (head: Int, tail: Int)? {
        var best: (head: Int, tail: Int)?
        for head in heads {
            for tail in tails where head + tail < stemCount && fits(head, tail) {
                if let current = best {
                    let kept = head + tail, currentKept = current.head + current.tail
                    if kept < currentKept || (kept == currentKept && tail <= current.tail) { continue }
                }
                best = (head, tail)
            }
        }
        return best
    }

    static func isBreak(_ character: Character) -> Bool {
        character == " " || character == "-" || character == "_" || character == "." || character == "\u{00A0}"
    }
}

private extension String {
    func trimmingTrailingBreaks() -> String {
        var result = self
        while let last = result.last, MiddleTruncation.isBreak(last) { result.removeLast() }
        return result
    }

    func trimmingLeadingBreaks() -> String {
        var result = Substring(self)
        while let first = result.first, MiddleTruncation.isBreak(first) { result.removeFirst() }
        return String(result)
    }
}
