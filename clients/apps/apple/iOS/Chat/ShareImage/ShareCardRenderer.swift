import CoreText
import UIKit

/// A rendered share card: the picture, its size in the card's own units, and where its two store codes are.
struct ShareCardImage {
    let image: UIImage
    let size: CGSize
    let iosCode: CGRect
    let androidCode: CGRect
}

/**
 * Draws the share card of a selection, the desktop's card (`renderShareCardCanvas.ts`) on the same grid: a 440-unit
 * page with 40-unit margins, the date, the selection in ink with the context around it fading into the paper, and a
 * footer with the Task's title, Comma's lockup and the two store codes. The colours are fixed: an exported picture
 * has no theme. Text is set in the system face, which is the app's.
 */
@MainActor enum ShareCardRenderer {
    private static let paper = UIColor(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF5 / 255, alpha: 1)
    private static let ink = UIColor(red: 0x1A / 255, green: 0x1B / 255, blue: 0x1E / 255, alpha: 1)
    private static let inkSecondary = UIColor(red: 0x4A / 255, green: 0x4C / 255, blue: 0x50 / 255, alpha: 1)
    private static let meta = UIColor(red: 0x7F / 255, green: 0x82 / 255, blue: 0x86 / 255, alpha: 1)
    private static func context(alpha: CGFloat) -> UIColor { UIColor(red: 182 / 255, green: 184 / 255, blue: 187 / 255, alpha: alpha) }
    private static let plateHairline = UIColor(red: 26 / 255, green: 27 / 255, blue: 30 / 255, alpha: 0.08)

    static let pageWidth: CGFloat = 440
    private static let margin: CGFloat = 40
    private static let contentWidth = pageWidth - margin * 2
    private static let column: CGFloat = 78
    private static let gutter: CGFloat = 16
    private static let minPageHeight: CGFloat = 560
    private static let headerBaseline = margin + 8
    private static let qrSide: CGFloat = 68
    private static let qrPlatePad: CGFloat = 8
    private static let qrGap: CGFloat = 8
    /// Free space between the body's fade and the footer: no rule, the fade parts them.
    private static let footerGap: CGFloat = 17
    private static let plateWidth = qrPlatePad * 2 + qrSide * 2 + qrGap
    private static let plateHeight = qrPlatePad * 2 + qrSide
    private static let plateRight = margin + contentWidth
    private static let plateX = plateRight - plateWidth
    private static let footerChrome = footerGap + plateHeight + margin
    /// A selection this short (a few words) is set larger and never wrapped mid-phrase.
    private static let shortSelectionUnits = 16.0

    private struct BodyType {
        let fontSize: CGFloat, lineHeight: CGFloat, paragraphGap: CGFloat
    }

    /// Type scales with the passage: a short line reads as a headline, a long one as text.
    private static func bodyType(_ slice: ShareCardSlice) -> BodyType {
        switch ShareCardText.measureUnits(slice.selectedText) {
        case ...shortSelectionUnits: BodyType(fontSize: 22, lineHeight: 36, paragraphGap: 14)
        case ...48: BodyType(fontSize: 20, lineHeight: 34, paragraphGap: 14)
        case ...120: BodyType(fontSize: 19, lineHeight: 33, paragraphGap: 14)
        case ...320: BodyType(fontSize: 17.5, lineHeight: 31, paragraphGap: 13)
        default: BodyType(fontSize: 16, lineHeight: 28.5, paragraphGap: 12)
        }
    }

    // MARK: Lines

    struct Segment: Equatable {
        var text: String
        var selected: Bool
    }

    struct Line: Equatable {
        var segments: [Segment]
        var paragraphEnd: Bool
        var hasSelected: Bool { segments.contains(where: \.selected) }
        var text: String { segments.map(\.text).joined() }
    }

    private struct Glyph {
        var char: Character
        var selected: Bool
    }

    private struct Token {
        var glyphs: [Glyph]
        var isSpace = false
        var isNewline = false
        var text: String { String(glyphs.map(\.char)) }
    }

    private static func startsNoLine(_ char: Character?) -> Bool { char.map { "，。！？；：、）》」』】”’…—.,!?;:)]}".contains($0) } ?? false }
    private static func endsNoLine(_ char: Character?) -> Bool { char.map { "（《「『【“‘([{".contains($0) } ?? false }
    private static func isLatinToken(_ char: Character) -> Bool {
        guard char.unicodeScalars.count == 1, let scalar = char.unicodeScalars.first, scalar.isASCII else { return false }
        return scalar.properties.isAlphabetic || ("0"..."9").contains(char) || "_@#%&+/'-".contains(char)
    }

    /// The card's text as paragraphs of glyphs, each selected or context. A blank line parts paragraphs; a single
    /// break stays a break in its paragraph.
    private static func paragraphs(_ slice: ShareCardSlice) -> [[Glyph]] {
        var raw: [Glyph] = []
        func push(_ join: ShareJoin) {
            switch join {
            case .paragraph: raw += [Glyph(char: "\n", selected: false), Glyph(char: "\n", selected: false)]
            case .inlineSpace: raw.append(Glyph(char: " ", selected: false))
            case .inline: break
            }
        }
        if !slice.beforeContext.isEmpty {
            raw += slice.beforeContext.map { Glyph(char: $0, selected: false) }
            push(slice.beforeJoin)
        }
        raw += slice.selectedText.map { Glyph(char: $0, selected: true) }
        if !slice.afterContext.isEmpty {
            push(slice.afterJoin)
            raw += slice.afterContext.map { Glyph(char: $0, selected: false) }
        }
        var out: [[Glyph]] = []
        var current: [Glyph] = []
        var index = 0
        while index < raw.count {
            if raw[index].char == "\n", index + 1 < raw.count, raw[index + 1].char == "\n" {
                if !current.isEmpty { out.append(current) }
                current = []
                while index < raw.count, raw[index].char == "\n" { index += 1 }
                continue
            }
            current.append(raw[index])
            index += 1
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    private static func tokens(_ glyphs: [Glyph], keepSelectedTogether: Bool) -> [Token] {
        var out: [Token] = []
        var index = 0
        while index < glyphs.count {
            let glyph = glyphs[index]
            if glyph.char == "\n" {
                out.append(Token(glyphs: [glyph], isNewline: true))
                index += 1
            } else if keepSelectedTogether, glyph.selected {
                // A selection of a few words wraps as one unit.
                var group: [Glyph] = []
                while index < glyphs.count, glyphs[index].selected, glyphs[index].char != "\n" {
                    group.append(glyphs[index])
                    index += 1
                }
                out.append(Token(glyphs: group))
            } else if glyph.char == " " || glyph.char == "\t" {
                while index < glyphs.count, glyphs[index].char == " " || glyphs[index].char == "\t" { index += 1 }
                out.append(Token(glyphs: [Glyph(char: " ", selected: glyph.selected)], isSpace: true))
            } else if isLatinToken(glyph.char) {
                var group: [Glyph] = []
                while index < glyphs.count, isLatinToken(glyphs[index].char) {
                    group.append(glyphs[index])
                    index += 1
                }
                out.append(Token(glyphs: group))
            } else {
                out.append(Token(glyphs: [glyph]))
                index += 1
            }
        }
        return out
    }

    /// Keeps a paragraph from ending on fewer than three letters by pulling the line above's last glyphs down,
    /// never splitting a Latin word or leaving closing punctuation at a line's start.
    private static func avoidShortLastLine(_ lines: inout [[Glyph]], maxWidth: CGFloat, width: (String) -> CGFloat) {
        guard lines.count >= 2 else { return }
        func letters(_ line: [Glyph]) -> Int { line.count { $0.char.isLetter || $0.char.isNumber } }
        var above = lines[lines.count - 2]
        var last = lines[lines.count - 1]
        if letters(last) >= 3 || last.contains(where: { isLatinToken($0.char) }) { return }
        let keep = above.count
        while letters(last) < 3 || startsNoLine(last.first?.char) {
            guard let moved = above.last, above.count > keep - 4, above.count >= 6 else { break }
            if isLatinToken(moved.char) || moved.char == " " { break }
            last.insert(above.removeLast(), at: 0)
        }
        guard letters(last) >= 3, !startsNoLine(last.first?.char), width(String(last.map(\.char))) <= maxWidth else { return }
        lines[lines.count - 2] = above
        lines[lines.count - 1] = last
    }

    /// The card's lines for `slice` in `font`, each no wider than `maxWidth`.
    static func lines(_ slice: ShareCardSlice, font: UIFont, maxWidth: CGFloat) -> [Line] {
        var widths: [String: CGFloat] = [:]
        func width(_ text: String) -> CGFloat {
            if let known = widths[text] { return known }
            let measured = CGFloat(CTLineGetTypographicBounds(line(text, font: font), nil, nil, nil))
            widths[text] = measured
            return measured
        }
        let keepSelectedTogether = ShareCardText.measureUnits(slice.selectedText) <= shortSelectionUnits
        let all = paragraphs(slice)
        var out: [Line] = []
        for (paragraphIndex, paragraph) in all.enumerated() {
            var rows: [[Glyph]] = []
            var current: [Glyph] = []
            // A line is measured whole: the system sets a full-width mark narrower at a line's edge than inside it,
            // so the widths of a line's parts do not add up to the line's.
            func fits(_ more: String) -> Bool { width(String(current.map(\.char)) + more) <= maxWidth }
            func flush() {
                while current.last?.char == " " { current.removeLast() }
                if !current.isEmpty { rows.append(current) }
                current = []
            }
            func push(_ token: Token) {
                if token.glyphs.count > 1, width(token.text) > maxWidth {
                    // An unbroken token wider than the measure breaks per glyph.
                    for glyph in token.glyphs {
                        if !current.isEmpty, !fits(String(glyph.char)) { flush() }
                        current.append(glyph)
                    }
                    return
                }
                current += token.glyphs
            }
            for token in tokens(paragraph, keepSelectedTogether: keepSelectedTogether) {
                if token.isNewline {
                    flush()
                    continue
                }
                if token.isSpace, current.isEmpty { continue }
                if current.isEmpty || fits(token.text) {
                    push(token)
                    continue
                }
                // Closing punctuation hangs at the line's end instead of starting a line.
                if token.glyphs.count == 1, startsNoLine(token.glyphs[0].char) {
                    current += token.glyphs
                    flush()
                    continue
                }
                // An opening bracket moves down with the text it opens.
                var carry: Glyph?
                if current.count > 1, endsNoLine(current.last?.char) { carry = current.removeLast() }
                flush()
                if let carry { current.append(carry) }
                if !token.isSpace { push(token) }
            }
            flush()
            avoidShortLastLine(&rows, maxWidth: maxWidth, width: width)
            for (rowIndex, row) in rows.enumerated() {
                var segments: [Segment] = []
                for glyph in row {
                    if let last = segments.indices.last, segments[last].selected == glyph.selected {
                        segments[last].text.append(glyph.char)
                    } else {
                        segments.append(Segment(text: String(glyph.char), selected: glyph.selected))
                    }
                }
                out.append(Line(segments: segments, paragraphEnd: rowIndex == rows.count - 1 && paragraphIndex < all.count - 1))
            }
        }
        return out
    }

    /// `text` on at most `maxLines` lines of `maxWidth`, the last ending in an ellipsis when it does not fit.
    private static func wrap(_ text: String, font: UIFont, maxWidth: CGFloat, maxLines: Int) -> [String] {
        func width(_ text: String) -> CGFloat { CGFloat(CTLineGetTypographicBounds(line(text, font: font), nil, nil, nil)) }
        let cleaned = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !cleaned.isEmpty else { return [] }
        var out: [String] = []
        var current = ""
        for char in cleaned {
            if width(current + String(char)) <= maxWidth || current.isEmpty {
                current.append(char)
                continue
            }
            if out.count == maxLines - 1 {
                var cut = current.trimmingCharacters(in: .whitespaces)
                while cut.count > 1, width(cut + "…") > maxWidth { cut = String(cut.dropLast()).trimmingCharacters(in: .whitespaces) }
                out.append(cut + "…")
                return out
            }
            out.append(current.trimmingCharacters(in: .whitespaces))
            current = char == " " ? "" : String(char)
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { out.append(rest) }
        return Array(out.prefix(maxLines))
    }

    // MARK: Drawing

    /// Marks a row's selected words, so the row is one line of text whose runs know which they are.
    private static let selectedKey = NSAttributedString.Key("surf.comma.shareCard.selected")

    /// A row of the body as one line: the selection and the context beside it are spaced as one text.
    private static func line(_ row: Line, font: UIFont) -> CTLine {
        let text = NSMutableAttributedString()
        for segment in row.segments {
            text.append(NSAttributedString(string: segment.text, attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                selectedKey: segment.selected,
            ]))
        }
        return CTLineCreateWithAttributedString(text)
    }

    private static func line(_ text: String, font: UIFont, tracking: CGFloat = 0) -> CTLine {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        if tracking != 0 { attributes[.kern] = tracking }
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    /// Draws `line` with its baseline's start at `point`, in the context's fill colour.
    private static func draw(_ line: CTLine, at point: CGPoint, in context: CGContext) {
        context.textPosition = point
        CTLineDraw(line, context)
    }

    /// How a body row's context words are filled: one grey, or the grey's ramp from alpha `from` at `top` to `to`
    /// at `bottom`.
    private enum ContextFill {
        case solid
        case ramp(top: CGFloat, bottom: CGFloat, from: CGFloat, to: CGFloat)
    }

    /// Draws a body row at `point`: its selected words in ink, its context words in `fill`. A ramp fills the glyphs'
    /// outlines; a glyph with none (an emoji) is drawn as it is, half faded.
    private static func draw(_ line: CTLine, at point: CGPoint, context fill: ContextFill, in context: CGContext) {
        let outlines = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let value = attributes[kCTFontAttributeName as String] else { continue }
            let font = value as! CTFont
            let selected = attributes[selectedKey.rawValue] as? Bool ?? false
            guard !selected, case .ramp(_, _, let from, let to) = fill else {
                context.setFillColor((selected ? ink : self.context(alpha: 1)).cgColor)
                context.textPosition = point
                CTRunDraw(run, context, CFRange(location: 0, length: 0))
                continue
            }
            if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
                context.saveGState()
                context.setAlpha((from + to) / 2)
                context.textPosition = point
                CTRunDraw(run, context, CFRange(location: 0, length: 0))
                context.restoreGState()
                continue
            }
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            for index in 0..<count {
                guard let glyph = CTFontCreatePathForGlyph(font, glyphs[index], nil) else { continue }
                // A glyph's outline has y up; the page's y is down.
                outlines.addPath(glyph, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: point.x + positions[index].x,
                                                                    ty: point.y - positions[index].y))
            }
        }
        guard !outlines.isEmpty, case .ramp(let top, let bottom, let from, let to) = fill else { return }
        context.saveGState()
        context.addPath(outlines)
        context.clip()
        drawRamp(top: top, bottom: bottom, from: from, to: to, in: context)
        context.restoreGState()
    }

    /// The context colour from alpha `from` at `top` to `to` at `bottom` on an ease-in-out curve, so a fade has no
    /// visible start or end band, drawn through whatever the context is clipped to.
    private static func drawRamp(top: CGFloat, bottom: CGFloat, from: CGFloat, to: CGFloat, in context: CGContext) {
        let steps = 12
        let stops = (0...steps).map { CGFloat($0) / CGFloat(steps) }
        let colors = stops.map { t -> CGColor in
            let eased = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            return self.context(alpha: from + (to - from) * eased).cgColor
        }
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: stops) else { return }
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: bottom),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    /// Where the store codes are on a card `height` tall.
    static func codeRects(height: CGFloat) -> (ios: CGRect, android: CGRect) {
        let y = height - footerChrome + footerGap + qrPlatePad
        return (CGRect(x: plateX + qrPlatePad, y: y, width: qrSide, height: qrSide),
                CGRect(x: plateRight - qrPlatePad - qrSide, y: y, width: qrSide, height: qrSide))
    }

    /// Maximum pixel height for a rendered card bitmap so extreme multi-line selections stay safely inside Metal's
    /// 16,384 px texture limit while normal cards (up to ~4,000 pt tall) render at full 3× scale.
    static let maxPixelHeight: CGFloat = 12_000
    /// Minimum pixel width for each Version 7 (45 × 45) store QR code so Core Image and camera scanners read both
    /// addresses reliably even on extreme multi-line cards scaled below 2×.
    private static let minQRCodePixels: CGFloat = 150

    private struct FooterLayout {
        let chrome: CGFloat
        let plateRect: CGRect
        let iosCode: CGRect
        let androidCode: CGRect
        let titleTop: CGFloat
        let lockupTop: CGFloat
    }

    private static func boundedScale(for height: CGFloat, preferred: CGFloat) -> CGFloat {
        if height * preferred <= maxPixelHeight {
            return preferred
        }
        let integer = floor(maxPixelHeight / height)
        if integer >= 2 {
            return integer
        }
        // Use the full pixel budget without letting IEEE-754 rounding push ceil(height * scale) to maxPixelHeight + 1.
        var continuous = maxPixelHeight / height
        while ceil(height * continuous) > maxPixelHeight {
            continuous = continuous.nextDown
        }
        return continuous
    }

    private static func footerLayout(
        height: CGFloat,
        effectiveScale: CGFloat,
        titleLineCount: Int
    ) -> FooterLayout {
        let lockupHeight: CGFloat = 16
        if qrSide * effectiveScale >= 136 {
            let footerTop = height - footerChrome + footerGap
            let codes = codeRects(height: height)
            return FooterLayout(
                chrome: footerChrome,
                plateRect: CGRect(x: plateX, y: footerTop, width: plateWidth, height: plateHeight),
                iosCode: codes.ios,
                androidCode: codes.android,
                titleTop: footerTop + 12,
                lockupTop: codes.ios.maxY - lockupHeight
            )
        }

        // Preserve >= 150 px per QR code and >= 10 px white quiet zone when the bitmap scale drops below 2×.
        let pad = max(qrPlatePad, ceil(10 / effectiveScale))
        let gap = max(qrGap, ceil(10 / effectiveScale))
        let maxSingleQR = max(qrSide, floor(contentWidth - pad * 2))
        let side = min(maxSingleQR, max(qrSide, ceil(minQRCodePixels / effectiveScale)))
        let sideBySideWidth = side * 2 + gap + pad * 2
        let stackVertically = sideBySideWidth > contentWidth
        let plateW = stackVertically ? (side + pad * 2) : sideBySideWidth
        let plateH = stackVertically ? (side * 2 + gap + pad * 2) : (side + pad * 2)

        let titleHeight: CGFloat = titleLineCount > 0 ? CGFloat(titleLineCount) * 17 + 10 : 0
        let headerBlock = titleHeight + lockupHeight + 14
        let chrome = footerGap + headerBlock + plateH + margin
        let footerTop = height - chrome + footerGap
        let titleTop = footerTop + 12
        let lockupTop = footerTop + titleHeight
        let plateOriginX = margin + floor((contentWidth - plateW) * 0.5)
        let plateOriginY = footerTop + headerBlock
        let plateRect = CGRect(x: plateOriginX, y: plateOriginY, width: plateW, height: plateH)

        let iosCode = CGRect(x: plateOriginX + pad, y: plateOriginY + pad, width: side, height: side)
        let androidCode = stackVertically
            ? CGRect(x: plateOriginX + pad, y: iosCode.maxY + gap, width: side, height: side)
            : CGRect(x: iosCode.maxX + gap, y: plateOriginY + pad, width: side, height: side)

        return FooterLayout(
            chrome: chrome,
            plateRect: plateRect,
            iosCode: iosCode,
            androidCode: androidCode,
            titleTop: titleTop,
            lockupTop: lockupTop
        )
    }

    /// The card for `slice`, `scale` pixels to a unit: 1,320 pixels wide at 3 (automatically scaled down only if an
    /// extreme line count would exceed `maxPixelHeight`, while keeping both store QR codes decodable).
    static func render(_ slice: ShareCardSlice, title: String, date: Date, scale: CGFloat = 3) -> ShareCardImage {
        let type = bodyType(slice)
        let bodyFont = UIFont.systemFont(ofSize: type.fontSize, weight: .regular)
        let rows = lines(slice, font: bodyFont, maxWidth: contentWidth)
        let titleFont = UIFont.systemFont(ofSize: 12, weight: .medium)

        let bodyTop = headerBaseline + 4 + (slice.beforeContext.isEmpty ? 42 : 34)
        let bodyHeight = rows.reduce(CGFloat(0)) { $0 + type.lineHeight + ($1.paragraphEnd ? type.paragraphGap : 0) }
        let titleLinesCompact = wrap(title, font: titleFont, maxWidth: column * 2 + gutter, maxLines: 2)
        let titleLinesWide = wrap(title, font: titleFont, maxWidth: contentWidth, maxLines: 2)

        // Converge card height, bounded pixel scale, and expanded QR footer height together (converges in <= 2 passes).
        var chrome = footerChrome
        var height = ceil(max(minPageHeight, bodyTop + bodyHeight + 36 + chrome))
        var effectiveScale = boundedScale(for: height, preferred: scale)
        var footer = footerLayout(
            height: height,
            effectiveScale: effectiveScale,
            titleLineCount: effectiveScale >= 2 ? titleLinesCompact.count : titleLinesWide.count
        )
        for _ in 0..<3 {
            let nextHeight = ceil(max(minPageHeight, bodyTop + bodyHeight + 36 + footer.chrome))
            let nextScale = boundedScale(for: nextHeight, preferred: scale)
            let nextFooter = footerLayout(
                height: nextHeight,
                effectiveScale: nextScale,
                titleLineCount: nextScale >= 2 ? titleLinesCompact.count : titleLinesWide.count
            )
            chrome = nextFooter.chrome
            height = nextHeight
            effectiveScale = nextScale
            footer = nextFooter
            if abs(nextHeight - ceil(max(minPageHeight, bodyTop + bodyHeight + 36 + nextFooter.chrome))) < 0.5 {
                break
            }
        }

        let naturalHeight = bodyTop + bodyHeight + 36 + chrome
        // A short passage sits just above the optical centre of the free space.
        let bodyShift = (height - naturalHeight) * 0.42
        let titleRows = effectiveScale >= 2 ? titleLinesCompact : titleLinesWide

        let format = UIGraphicsImageRendererFormat()
        format.scale = effectiveScale
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: pageWidth, height: height)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            // Core Text draws with y up; the page's y is down.
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.setFillColor(paper.cgColor)
            context.fill(CGRect(origin: .zero, size: size))

            // Header, on one baseline: the address on the left, the date on the right.
            context.setFillColor(inkSecondary.cgColor)
            draw(line("comma.surf", font: .systemFont(ofSize: 10, weight: .medium)), at: CGPoint(x: margin, y: headerBaseline), in: context)
            let tracking: CGFloat = 0.4
            let dateLine = line(dateLabel(date), font: .monospacedSystemFont(ofSize: 9.5, weight: .medium), tracking: tracking)
            let dateWidth = CGFloat(CTLineGetTypographicBounds(dateLine, nil, nil, nil)) - tracking
            context.setFillColor(meta.cgColor)
            draw(dateLine, at: CGPoint(x: margin + contentWidth - dateWidth, y: headerBaseline), in: context)

            // Body. The selection in ink; the context around it ramps from paper to grey toward the selection, so
            // it reads as the page it was cut from.
            let baselineOffset = type.lineHeight / 2 + type.fontSize * 0.36
            var tops: [CGFloat] = []
            var cursor = bodyTop + bodyShift
            for row in rows {
                tops.append(cursor)
                cursor += type.lineHeight + (row.paragraphEnd ? type.paragraphGap : 0)
            }
            let textBottom = cursor
            let firstSelected = rows.firstIndex(where: \.hasSelected)
            let lastSelected = rows.lastIndex(where: \.hasSelected)
            for (index, row) in rows.enumerated() {
                var fill = ContextFill.solid
                if let firstSelected, firstSelected > 0, index <= firstSelected {
                    fill = .ramp(top: tops[0], bottom: tops[firstSelected], from: 0.12, to: 1)
                } else if let lastSelected, lastSelected < rows.count - 1, index >= lastSelected {
                    fill = .ramp(top: tops[lastSelected] + type.lineHeight, bottom: textBottom, from: 1, to: 0)
                }
                draw(line(row, font: bodyFont), at: CGPoint(x: margin, y: tops[index] + baselineOffset), context: fill, in: context)
            }

            // Footer, on the same paper with no rule. Standard cards place the Task's title and lockup beside the
            // raised QR plate; extreme multi-line cards scaled below 2× expand the QR plate so both store codes stay
            // pixel-decodable.
            context.setFillColor(ink.cgColor)
            var titleBaseline = footer.titleTop
            for row in titleRows {
                draw(line(row, font: titleFont), at: CGPoint(x: margin, y: titleBaseline), in: context)
                titleBaseline += 17
            }

            let lockupHeight: CGFloat = 16
            let lockupScale = lockupHeight / ShareCardArt.lockupSize.height
            context.saveGState()
            context.translateBy(x: margin, y: footer.lockupTop)
            context.scaleBy(x: lockupScale, y: lockupScale)
            context.addPath(ShareCardPath.path(ShareCardArt.lockup))
            context.fillPath()
            context.restoreGState()

            // The store codes share one raised plate.
            let plate = CGPath(roundedRect: footer.plateRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.addPath(plate)
            context.setFillColor(UIColor.white.cgColor)
            context.fillPath()
            context.addPath(plate)
            context.setStrokeColor(plateHairline.cgColor)
            context.setLineWidth(0.5)
            context.strokePath()

            ShareCardCode(bits: ShareCardArt.iosQR, size: ShareCardArt.qrSize)?
                .draw(in: footer.iosCode, mark: .apple, color: ink, context: context)
            ShareCardCode(bits: ShareCardArt.androidQR, size: ShareCardArt.qrSize)?
                .draw(in: footer.androidCode, mark: .android, color: ink, context: context)
        }
        return ShareCardImage(image: image, size: size, iosCode: footer.iosCode, androidCode: footer.androidCode)
    }

    /// `2026.11.27`, in the device's time zone.
    static func dateLabel(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d.%02d.%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// An outline from `ShareCardArt`: absolute `M`, `L`, `H`, `V`, `C` and `Z` commands.
enum ShareCardPath {
    static func path(_ data: String) -> CGPath {
        let path = CGMutablePath()
        var command: Character = "M"
        var numbers: [CGFloat] = []
        var current = CGPoint.zero
        func flush() {
            var rest = numbers[...]
            func take(_ count: Int) -> [CGFloat]? {
                guard rest.count >= count else { return nil }
                defer { rest = rest.dropFirst(count) }
                return Array(rest.prefix(count))
            }
            switch command {
            case "M":
                if let p = take(2) {
                    current = CGPoint(x: p[0], y: p[1])
                    path.move(to: current)
                }
                // Further pairs after a move are lines.
                while let p = take(2) {
                    current = CGPoint(x: p[0], y: p[1])
                    path.addLine(to: current)
                }
            case "L":
                while let p = take(2) {
                    current = CGPoint(x: p[0], y: p[1])
                    path.addLine(to: current)
                }
            case "H":
                while let p = take(1) {
                    current.x = p[0]
                    path.addLine(to: current)
                }
            case "V":
                while let p = take(1) {
                    current.y = p[0]
                    path.addLine(to: current)
                }
            case "C":
                while let p = take(6) {
                    current = CGPoint(x: p[4], y: p[5])
                    path.addCurve(to: current, control1: CGPoint(x: p[0], y: p[1]), control2: CGPoint(x: p[2], y: p[3]))
                }
            case "Z": path.closeSubpath()
            default: break
            }
            numbers = []
        }
        var number = ""
        func endNumber() {
            if let value = Double(number) { numbers.append(CGFloat(value)) }
            number = ""
        }
        for char in data {
            if char.isLetter, char != "e" {
                endNumber()
                flush()
                command = char
                if char == "Z" { flush() }
            } else if char == " " || char == "," {
                endNumber()
            } else if char == "-", !number.isEmpty, number.last != "e" {
                endNumber()
                number = "-"
            } else {
                number.append(char)
            }
        }
        endNumber()
        flush()
        return path
    }
}

/// A store's QR code drawn as the download page draws its own: round data dots, concentric rounded finder squares,
/// solid alignment patterns, and a cleared centre that carries the platform's mark.
struct ShareCardCode {
    enum Mark { case apple, android }

    let size: Int
    private let modules: [Bool]

    init?(bits: String, size: Int) {
        guard let data = Data(base64Encoded: bits), data.count * 8 >= size * size else { return nil }
        self.size = size
        modules = (0..<size * size).map { data[$0 >> 3] & (0x80 >> UInt8($0 & 7)) != 0 }
    }

    private static let finder = 7
    /// Modules cleared around the centre mark, and the modules the mark spans.
    private static let centerClear = 11
    private static let centerMark = 9
    private static let dotRadius: CGFloat = 0.42

    private func isFinder(_ row: Int, _ col: Int) -> Bool {
        let top = row < Self.finder, left = col < Self.finder
        let bottom = row >= size - Self.finder, right = col >= size - Self.finder
        return (top && left) || (top && right) || (bottom && left)
    }

    /// The alignment patterns' centres for this version (ISO/IEC 18004, Annex E).
    private var alignmentCenters: [Int] {
        let version = (size - 17) / 4
        guard version > 1 else { return [] }
        let count = version / 7 + 2
        let step = (version * 8 + count * 3 + 5) / (count * 4 - 4) * 2
        var centers = [6]
        var position = size - 7
        while centers.count < count {
            centers.insert(position, at: 1)
            position -= step
        }
        return centers
    }

    @MainActor func draw(in rect: CGRect, mark: Mark, color: UIColor, context: CGContext) {
        let unit = rect.width / CGFloat(size)
        let clearStart = (size - Self.centerClear) / 2, clearEnd = clearStart + Self.centerClear
        func inCenter(_ row: Int, _ col: Int) -> Bool { (clearStart..<clearEnd).contains(row) && (clearStart..<clearEnd).contains(col) }
        let centers = alignmentCenters
        let alignments = centers.flatMap { row in centers.map { (row, $0) } }.filter { row, col in
            !isFinder(row - 2, col - 2) && !isFinder(row + 2, col + 2) && !isFinder(row - 2, col + 2) && !isFinder(row + 2, col - 2)
                && !inCenter(row, col)
        }
        func inAlignment(_ row: Int, _ col: Int) -> Bool { alignments.contains { abs(row - $0.0) <= 2 && abs(col - $0.1) <= 2 } }

        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: unit, y: unit)
        context.setFillColor(color.cgColor)

        let dots = CGMutablePath()
        for row in 0..<size {
            for col in 0..<size where modules[row * size + col] && !isFinder(row, col) && !inCenter(row, col) && !inAlignment(row, col) {
                dots.addEllipse(in: CGRect(x: CGFloat(col) + 0.5 - Self.dotRadius, y: CGFloat(row) + 0.5 - Self.dotRadius,
                                           width: Self.dotRadius * 2, height: Self.dotRadius * 2))
            }
        }
        context.addPath(dots)
        context.fillPath()

        let squares = CGMutablePath()
        func square(_ x: Int, _ y: Int, _ side: CGFloat, _ radius: CGFloat) {
            squares.addRoundedRect(in: CGRect(x: CGFloat(x), y: CGFloat(y), width: side, height: side), cornerWidth: radius, cornerHeight: radius)
        }
        for (x, y) in [(0, 0), (size - Self.finder, 0), (0, size - Self.finder)] {
            square(x, y, 7, 2)
            square(x + 1, y + 1, 5, 1.4)
            square(x + 2, y + 2, 3, 0.9)
        }
        for (row, col) in alignments {
            square(col - 2, row - 2, 5, 1.4)
            square(col - 1, row - 1, 3, 0.9)
            square(col, row, 1, 0.5)
        }
        context.addPath(squares)
        context.fillPath(using: .evenOdd)
        context.restoreGState()

        let markStart = CGFloat(size - Self.centerMark) / 2 * unit
        let markScale = CGFloat(Self.centerMark) * unit / 24
        context.saveGState()
        context.translateBy(x: rect.minX + markStart, y: rect.minY + markStart)
        context.scaleBy(x: markScale, y: markScale)
        context.setFillColor(color.cgColor)
        switch mark {
        case .apple:
            context.addPath(ShareCardPath.path(ShareCardArt.apple))
            context.fillPath()
        case .android:
            context.addPath(ShareCardPath.path(ShareCardArt.androidHead))
            context.fillPath(using: .evenOdd)
            context.addPath(ShareCardPath.path(ShareCardArt.androidAntennae))
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(2)
            context.setLineCap(.round)
            context.strokePath()
        }
        context.restoreGState()
    }
}
