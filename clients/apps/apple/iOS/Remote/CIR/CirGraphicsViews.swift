import SwiftUI

// MARK: - Semantic Tone & Paint Palette (strictly backed by CommaTheme tokens)

enum CirTone: String, Equatable, Sendable {
    case neutral, brand, info, success, warning, error, muted

    init(raw: String?) {
        switch raw?.lowercased() {
        case "brand", "accent": self = .brand
        case "info": self = .info
        case "success", "positive", "good": self = .success
        case "warning", "amber", "caution": self = .warning
        case "error", "danger", "negative", "bad": self = .error
        case "muted": self = .muted
        default: self = .neutral
        }
    }

    var foreground: Color {
        switch self {
        case .neutral: CommaTheme.textPrimary
        case .muted: CommaTheme.textTertiary
        case .brand, .info: CommaTheme.brandSolid
        case .success: CommaTheme.successPrimary
        case .warning: CommaTheme.textWarning
        case .error: CommaTheme.errorPrimary
        }
    }

    var washBackground: Color {
        switch self {
        case .neutral, .muted: CommaTheme.bgTertiary
        case .brand, .info: CommaTheme.brandSolid.opacity(0.12)
        case .success: CommaTheme.successPrimary.opacity(0.12)
        case .warning: CommaTheme.textWarning.opacity(0.14)
        case .error: CommaTheme.errorPrimary.opacity(0.12)
        }
    }
}

enum CirPaintResolver {
    static func resolve(light: String?, dark: String?, isDark: Bool, fallback: Color? = nil) -> Color? {
        let chosen: String?
        if isDark, let dark, CirSecurity.isSafePaint(dark) {
            chosen = dark
        } else if let light, CirSecurity.isSafePaint(light) {
            chosen = light
        } else {
            return fallback
        }
        guard let paint = chosen else { return fallback }
        switch paint {
        case "none": return nil
        case "neutral", "fg", "fg-primary": return CommaTheme.textPrimary
        case "fg-secondary": return CommaTheme.textSecondary
        case "muted", "fg-muted", "fg-tertiary": return CommaTheme.textTertiary
        case "brand", "accent", "info": return CommaTheme.brandSolid
        case "success": return CommaTheme.successPrimary
        case "warning": return CommaTheme.textWarning
        case "error": return CommaTheme.errorPrimary
        case "bg", "bg-primary": return CommaTheme.bgPrimary
        case "bg-secondary": return CommaTheme.bgSecondary
        default:
            if paint.hasPrefix("#") {
                return parseHexColor(paint) ?? fallback
            }
            return fallback
        }
    }

    private static func parseHexColor(_ hex: String) -> Color? {
        let clean = String(hex.dropFirst())
        guard clean.count == 6 || clean.count == 8, let value = UInt64(clean, radix: 16) else { return nil }
        if clean.count == 6 {
            let r = Double((value >> 16) & 0xFF) / 255.0
            let g = Double((value >> 8) & 0xFF) / 255.0
            let b = Double(value & 0xFF) / 255.0
            return Color(red: r, green: g, blue: b)
        } else {
            let r = Double((value >> 24) & 0xFF) / 255.0
            let g = Double((value >> 16) & 0xFF) / 255.0
            let b = Double((value >> 8) & 0xFF) / 255.0
            let a = Double(value & 0xFF) / 255.0
            return Color(red: r, green: g, blue: b, opacity: a)
        }
    }
}

// MARK: - Chart (Bar / Grouped Multi-Series Bar / Line / Sparkline / Dots) in SwiftUI Canvas

struct CirChartSeries: Equatable, Sendable {
    let name: String
    let values: [Double]
    let tone: CirTone
}

struct CirChartView: View {
    enum ChartKind: String { case bar, line, dots }

    let kind: ChartKind
    let title: String?
    let unit: String?
    let labels: [String]
    let values: [Double]
    let fromValues: [Double]?
    let maxOverride: Double?
    let highlight: String?
    let tone: CirTone
    let series: [CirChartSeries]
    let size: CirSize

    private static let seriesPalette: [Color] = [
        CommaTheme.brandSolid, CommaTheme.successPrimary, CommaTheme.textWarning, CommaTheme.agentAvatar,
    ]

    private var isMicro: Bool {
        size == .small || (size.isTile && labels.count <= 14 && series.isEmpty && title == nil)
    }

    private var effectiveSeries: [CirChartSeries] {
        if !series.isEmpty { return series }
        return [CirChartSeries(name: title ?? "", values: values, tone: tone == .neutral ? .brand : tone)]
    }

    private var chartHeight: CGFloat {
        if size == .small { return 54 }
        if size == .medium { return 84 }
        if isMicro { return 72 }
        return 132
    }

    var body: some View {
        let allSeries = effectiveSeries
        let flat = allSeries.flatMap(\.values) + (fromValues ?? [])
        let bounds: (min: Double, max: Double) = {
            let dataMin = flat.min() ?? 0
            let dataMax = flat.max() ?? 1
            if kind == .line && maxOverride == nil && dataMax > dataMin {
                let pad = (dataMax - dataMin) * 0.18
                return (dataMin - pad, dataMax + pad)
            }
            let lo = min(0, dataMin)
            return (lo, max(maxOverride ?? dataMax, lo + 1e-6))
        }()
        let minVal = bounds.min
        let maxVal = bounds.max
        let span = max(maxVal - minVal, 1e-6)

        VStack(alignment: .leading, spacing: isMicro ? 4 : 8) {
            if let title, !title.isEmpty, size != .small {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(1)
                    if let unit, !unit.isEmpty {
                        Text(verbatim: unit)
                            .font(.caption)
                            .foregroundStyle(CommaTheme.textTertiary)
                    }
                    Spacer(minLength: 0)
                }
            }

            if flat.isEmpty {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(CommaTheme.bgTertiary)
                    .frame(height: chartHeight)
            } else {
                Canvas { ctx, canvasSize in
                    let strokeW: CGFloat = isMicro ? 2 : 2.25
                    let dotR: CGFloat = kind == .dots ? 4.5 : 3.2
                    // Inset horizontal plot bounds so rightmost/leftmost endpoint dots & strokes are never clipped.
                    let padX: CGFloat = (kind == .bar) ? 0 : max(6, dotR + strokeW)
                    let padTop: CGFloat = 6
                    let padBottom: CGFloat = 5
                    let plotHeight = max(1, canvasSize.height - padTop - padBottom)
                    let plotWidth = max(1, canvasSize.width - padX * 2)

                    func yFor(_ v: Double) -> CGFloat {
                        let norm = (v - minVal) / span
                        return padTop + plotHeight * CGFloat(1.0 - max(0, min(1, norm)))
                    }

                    let baseY = kind == .line ? (padTop + plotHeight) : yFor(0)
                    var baseline = Path()
                    baseline.move(to: CGPoint(x: padX, y: baseY))
                    baseline.addLine(to: CGPoint(x: padX + plotWidth, y: baseY))
                    ctx.stroke(baseline, with: .color(CommaTheme.borderSecondary), lineWidth: 1)

                    switch kind {
                    case .bar:
                        let categoryCount = max(1, allSeries.map(\.values.count).max() ?? 0)
                        let seriesCount = max(1, allSeries.count)
                        let groupGap: CGFloat = categoryCount > 16 ? 2 : 6
                        let innerGap: CGFloat = seriesCount > 1 ? 2 : 0
                        let groupW = max(3, (plotWidth - groupGap * CGFloat(categoryCount - 1)) / CGFloat(categoryCount))
                        let barW = max(2, (groupW - innerGap * CGFloat(seriesCount - 1)) / CGFloat(seriesCount))

                        for i in 0..<categoryCount {
                            let groupX = padX + CGFloat(i) * (groupW + groupGap)
                            for (si, s) in allSeries.enumerated() {
                                guard i < s.values.count else { continue }
                                let v = s.values[i]
                                let lo = (seriesCount == 1 && fromValues != nil && i < (fromValues?.count ?? 0)) ? fromValues![i] : 0
                                let yTop = yFor(max(v, lo))
                                let yBot = yFor(min(v, lo))
                                let h = max(2, yBot - yTop)
                                let x = groupX + CGFloat(si) * (barW + innerGap)
                                let rect = CGRect(x: x, y: yTop, width: barW, height: h)
                                let isHi = highlight != nil && i < labels.count && labels[i] == highlight
                                let barColor: Color
                                if seriesCount == 1 && highlight != nil {
                                    barColor = isHi ? (tone == .neutral ? CommaTheme.brandSolid : tone.foreground) : CommaTheme.borderPrimary
                                } else if s.tone != .neutral {
                                    barColor = s.tone.foreground
                                } else {
                                    barColor = Self.seriesPalette[si % Self.seriesPalette.count]
                                }
                                let r = min(4, barW / 2)
                                ctx.fill(Path(roundedRect: rect, cornerRadius: r), with: .color(barColor))
                            }
                        }

                    case .line:
                        for (si, s) in allSeries.enumerated() {
                            guard !s.values.isEmpty else { continue }
                            let strokeColor = (si == 0 && s.tone != .neutral) ? s.tone.foreground : Self.seriesPalette[si % Self.seriesPalette.count]
                            let count = s.values.count
                            let stepX = count > 1 ? plotWidth / CGFloat(count - 1) : 0
                            var path = Path()
                            var area = Path()
                            for i in 0..<count {
                                let x = count > 1 ? (padX + CGFloat(i) * stepX) : (padX + plotWidth / 2)
                                let pt = CGPoint(x: x, y: yFor(s.values[i]))
                                if i == 0 {
                                    path.move(to: pt)
                                    area.move(to: CGPoint(x: pt.x, y: baseY))
                                    area.addLine(to: pt)
                                } else {
                                    path.addLine(to: pt)
                                    area.addLine(to: pt)
                                }
                            }
                            if si == 0 && allSeries.count == 1 && count > 1 {
                                area.addLine(to: CGPoint(x: padX + CGFloat(count - 1) * stepX, y: baseY))
                                area.closeSubpath()
                                ctx.fill(
                                    area,
                                    with: .linearGradient(
                                        Gradient(colors: [strokeColor.opacity(0.20), strokeColor.opacity(0.01)]),
                                        startPoint: CGPoint(x: 0, y: padTop),
                                        endPoint: CGPoint(x: 0, y: baseY)
                                    )
                                )
                            }
                            ctx.stroke(
                                path,
                                with: .color(strokeColor),
                                style: StrokeStyle(lineWidth: strokeW, lineCap: .round, lineJoin: .round)
                            )
                            if let lastVal = s.values.last, count > 1 {
                                let endPt = CGPoint(x: padX + CGFloat(count - 1) * stepX, y: yFor(lastVal))
                                ctx.fill(
                                    Path(ellipseIn: CGRect(x: endPt.x - 3, y: endPt.y - 3, width: 6, height: 6)),
                                    with: .color(strokeColor)
                                )
                            }
                        }

                    case .dots:
                        let primary = allSeries.first?.values ?? []
                        let count = max(1, primary.count)
                        let stepX = count > 1 ? plotWidth / CGFloat(count - 1) : 0
                        let dotColor = (allSeries.first?.tone ?? .brand).foreground
                        for i in 0..<primary.count {
                            let x = count > 1 ? (padX + CGFloat(i) * stepX) : (padX + plotWidth / 2)
                            let y = yFor(primary[i])
                            let isHi = highlight != nil && i < labels.count && labels[i] == highlight
                            let r: CGFloat = isHi ? 4.5 : 3.2
                            ctx.fill(
                                Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                                with: .color(isHi ? CommaTheme.brandSolid : dotColor)
                            )
                        }
                    }
                }
                .frame(height: chartHeight)
            }

            if !labels.isEmpty && !isMicro {
                HStack(spacing: 4) {
                    Text(verbatim: labels.first ?? "")
                    Spacer(minLength: 0)
                    if labels.count >= 3 {
                        Text(verbatim: labels[labels.count / 2])
                        Spacer(minLength: 0)
                    }
                    if labels.count >= 2 {
                        Text(verbatim: labels.last ?? "")
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(CommaTheme.textTertiary)
                .lineLimit(1)
            }

            if series.count > 1 && size != .small {
                HStack(spacing: 12) {
                    ForEach(Array(series.prefix(4).enumerated()), id: \.offset) { idx, s in
                        let col = s.tone != .neutral ? s.tone.foreground : Self.seriesPalette[idx % Self.seriesPalette.count]
                        HStack(spacing: 4) {
                            Circle().fill(col).frame(width: 6, height: 6)
                            Text(verbatim: s.name)
                                .font(.caption)
                                .foregroundStyle(CommaTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Progress (Linear / Stepped / Multi-Segment)

struct CirProgressSegment: Equatable, Sendable {
    let label: String
    let value: Double
    let valueText: String?
    let tone: CirTone
}

struct CirProgressView: View {
    let label: String?
    let value: Double
    let maxVal: Double
    let valueText: String?
    let tone: CirTone
    let steps: Int?
    let segments: [CirProgressSegment]
    let size: CirSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if label != nil || valueText != nil {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let label, !label.isEmpty {
                        Text(verbatim: label)
                            .font(.subheadline)
                            .foregroundStyle(CommaTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let valueText, !valueText.isEmpty {
                        Text(verbatim: valueText)
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(CommaTheme.textPrimary)
                            .lineLimit(1)
                    }
                }
            }

            if !segments.isEmpty {
                let total = max(segments.reduce(0) { $0 + max(0, $1.value) }, 1e-6)
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { idx, seg in
                            let share = max(0, seg.value) / total
                            let segColor = seg.tone == .neutral ? segmentDefaultColor(idx) : seg.tone.foreground
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(segColor)
                                .frame(width: max(3, (geo.size.width - CGFloat(max(0, segments.count - 1)) * 2) * share))
                        }
                    }
                }
                .frame(height: 8)
                .clipShape(Capsule())

                if size != .small {
                    HStack(spacing: 12) {
                        ForEach(Array(segments.prefix(4).enumerated()), id: \.offset) { idx, seg in
                            let segColor = seg.tone == .neutral ? segmentDefaultColor(idx) : seg.tone.foreground
                            HStack(spacing: 4) {
                                Circle().fill(segColor).frame(width: 6, height: 6)
                                Text(verbatim: seg.label)
                                    .font(.caption)
                                    .foregroundStyle(CommaTheme.textSecondary)
                                    .lineLimit(1)
                                if let vt = seg.valueText, !vt.isEmpty {
                                    Text(verbatim: vt)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(CommaTheme.textTertiary)
                                }
                            }
                        }
                    }
                }
            } else if let steps, steps > 1, steps <= 20 {
                let ratio = max(0, min(1, value / max(maxVal, 1e-6)))
                let filled = CirSafeInt.clamped((ratio * Double(steps)).rounded(), min: 0, max: steps)
                let fillCol = tone == .neutral ? CommaTheme.brandSolid : tone.foreground
                HStack(spacing: 3) {
                    ForEach(0..<steps, id: \.self) { idx in
                        Capsule()
                            .fill(idx < filled ? fillCol : CommaTheme.bgQuaternary)
                            .frame(height: 6)
                    }
                }
            } else {
                let fraction = max(0, min(1, value / max(maxVal, 1e-6)))
                let fillCol = tone == .neutral ? CommaTheme.brandSolid : tone.foreground
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(CommaTheme.bgQuaternary)
                        Capsule()
                            .fill(fillCol)
                            .frame(width: max(fraction > 0 ? 6 : 0, geo.size.width * fraction))
                    }
                }
                .frame(height: 7)
            }
        }
    }

    private func segmentDefaultColor(_ idx: Int) -> Color {
        let palette: [Color] = [CommaTheme.brandSolid, CommaTheme.successPrimary, CommaTheme.textWarning, CommaTheme.agentAvatar]
        return palette[idx % palette.count]
    }
}

// MARK: - Gauge (Arc / Ring) in SwiftUI Canvas

struct CirGaugeView: View {
    let value: Double
    let minVal: Double
    let maxVal: Double
    let valueText: String?
    let label: String?
    let ends: [String]
    let isArc: Bool
    let tone: CirTone
    let size: CirSize

    private var diameter: CGFloat {
        switch size {
        case .small: 68
        case .medium: 84
        default: 96
        }
    }

    var body: some View {
        let span = max(maxVal - minVal, 1e-6)
        let fraction = max(0, min(1, (value - minVal) / span))
        let fillCol = tone == .neutral ? CommaTheme.brandSolid : tone.foreground
        let lineW: CGFloat = size == .small ? 7 : 8.5

        VStack(spacing: 4) {
            ZStack {
                Canvas { ctx, sz in
                    let center = CGPoint(x: sz.width / 2, y: isArc ? sz.height * 0.78 : sz.height / 2)
                    let radius = max(10, min(sz.width, isArc ? sz.height * 1.45 : sz.height) / 2 - lineW)
                    let startAngle: Angle = isArc ? .degrees(180) : .degrees(-90)
                    let sweep: Double = isArc ? 180 : 360

                    var track = Path()
                    track.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: .degrees(startAngle.degrees + sweep), clockwise: false)
                    ctx.stroke(track, with: .color(CommaTheme.bgQuaternary), style: StrokeStyle(lineWidth: lineW, lineCap: .round))

                    if fraction > 0.001 {
                        var prog = Path()
                        prog.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: .degrees(startAngle.degrees + sweep * fraction), clockwise: false)
                        ctx.stroke(prog, with: .color(fillCol), style: StrokeStyle(lineWidth: lineW, lineCap: .round))
                    }
                }
                .frame(width: diameter, height: isArc ? diameter * 0.62 : diameter)

                VStack(spacing: 1) {
                    Text(verbatim: valueText ?? CirVM.formatFiniteNumber(value))
                        .font((size == .small ? Font.subheadline : Font.headline).weight(.semibold).monospacedDigit())
                        .foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    if let label, !label.isEmpty, !isArc {
                        Text(verbatim: label)
                            .font(.caption2)
                            .foregroundStyle(CommaTheme.textTertiary)
                            .lineLimit(1)
                    }
                }
                .offset(y: isArc ? diameter * 0.10 : 0)
            }

            if let label, !label.isEmpty, isArc {
                Text(verbatim: label)
                    .font(.caption)
                    .foregroundStyle(CommaTheme.textSecondary)
                    .lineLimit(1)
            }

            if ends.count >= 2 && size != .small {
                HStack {
                    Text(verbatim: ends[0])
                    Spacer(minLength: 4)
                    Text(verbatim: ends[1])
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(CommaTheme.textTertiary)
                .frame(width: diameter)
            }
        }
    }
}

// MARK: - RangeBar

struct CirRangeItem: Equatable, Sendable {
    let label: String
    let start: Double
    let end: Double
    let tone: CirTone
    let meta: String?
}

struct CirRangeBarView: View {
    let label: String?
    let minVal: Double
    let maxVal: Double
    let ticks: [String]
    let ranges: [CirRangeItem]

    var body: some View {
        let span = max(maxVal - minVal, 1e-6)
        VStack(alignment: .leading, spacing: 8) {
            if let label, !label.isEmpty {
                Text(verbatim: label)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(CommaTheme.textPrimary)
            }
            ForEach(Array(ranges.enumerated()), id: \.offset) { _, item in
                let lo = max(0, min(1, (min(item.start, item.end) - minVal) / span))
                let hi = max(lo, min(1, (max(item.start, item.end) - minVal) / span))
                let barColor = item.tone == .neutral ? CommaTheme.brandSolid : item.tone.foreground
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: item.label)
                            .font(.subheadline)
                            .foregroundStyle(CommaTheme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if let meta = item.meta, !meta.isEmpty {
                            Text(verbatim: meta)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(CommaTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(CommaTheme.bgQuaternary)
                            Capsule()
                                .fill(barColor)
                                .frame(width: max(6, geo.size.width * (hi - lo)))
                                .offset(x: geo.size.width * lo)
                        }
                    }
                    .frame(height: 6)
                }
            }
            if !ticks.isEmpty {
                HStack {
                    ForEach(Array(ticks.enumerated()), id: \.offset) { idx, tick in
                        if idx > 0 { Spacer(minLength: 0) }
                        Text(verbatim: tick)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(CommaTheme.textTertiary)
                    }
                }
            }
        }
    }
}

// MARK: - Safe CIR SVG Renderer & Termination-Guaranteed Path Parser

enum CirSvgPathParser {
    private static let cmdSet = CharacterSet(charactersIn: "MmLlHhVvCcSsQqTtAaZz")
    private static let skipSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))

    /// Parses SVG path `d` covering all standard commands (`M/m`, `L/l`, `H/h`, `V/v`, `C/c`, `S/s`, `Q/q`, `T/t`, `A/a`, `Z/z`).
    /// Strictly guarantees termination on any input (including malformed `"S."`, `"Z."`, `"M0,0S--1,2"`):
    /// every iteration must strictly advance `scanner.currentIndex` or immediately return.
    static func parse(_ d: String) -> Path {
        var path = Path()
        let scanner = Scanner(string: d)
        scanner.charactersToBeSkipped = skipSet
        var cur = CGPoint.zero
        var start = CGPoint.zero
        var lastCubicCtrl: CGPoint?
        var lastQuadCtrl: CGPoint?
        var cmd: Character?

        func readNum() -> CGFloat? {
            var val: Double = 0
            guard scanner.scanDouble(&val), val.isFinite else { return nil }
            return CGFloat(val)
        }

        func readFlag() -> Bool? {
            // SVG arc flags can be compact `0` or `1` without whitespace (e.g. `A 10 10 0 01 20 20`)
            while !scanner.isAtEnd, let ch = scanner.string[scanner.currentIndex].unicodeScalars.first, skipSet.contains(ch) {
                scanner.currentIndex = scanner.string.index(after: scanner.currentIndex)
            }
            guard !scanner.isAtEnd else { return nil }
            let ch = scanner.string[scanner.currentIndex]
            if ch == "0" || ch == "1" {
                scanner.currentIndex = scanner.string.index(after: scanner.currentIndex)
                return ch == "1"
            }
            return nil
        }

        while !scanner.isAtEnd {
            let before = scanner.currentIndex
            while !scanner.isAtEnd {
                let c = scanner.string[scanner.currentIndex]
                if c == "," || c == " " || c == "\t" || c == "\n" || c == "\r" {
                    scanner.currentIndex = scanner.string.index(after: scanner.currentIndex)
                } else {
                    break
                }
            }
            guard !scanner.isAtEnd else { break }
            let nextChar = scanner.string[scanner.currentIndex]
            if nextChar.unicodeScalars.count == 1,
               let scalar = nextChar.unicodeScalars.first,
               cmdSet.contains(scalar) {
                scanner.currentIndex = scanner.string.index(after: scanner.currentIndex)
                cmd = nextChar
                if nextChar == "Z" || nextChar == "z" {
                    path.closeSubpath()
                    cur = start
                    lastCubicCtrl = nil
                    lastQuadCtrl = nil
                    continue
                }
            }
            guard let active = cmd else { return path }

            switch active {
            case "M", "m":
                guard let x = readNum(), let y = readNum() else { return path }
                cur = (active == "m") ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                start = cur
                path.move(to: cur)
                cmd = (active == "m") ? "l" : "L"
                lastCubicCtrl = nil; lastQuadCtrl = nil

            case "L", "l":
                guard let x = readNum(), let y = readNum() else { return path }
                cur = (active == "l") ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: cur)
                lastCubicCtrl = nil; lastQuadCtrl = nil

            case "H", "h":
                guard let x = readNum() else { return path }
                cur = CGPoint(x: active == "h" ? cur.x + x : x, y: cur.y)
                path.addLine(to: cur)
                lastCubicCtrl = nil; lastQuadCtrl = nil

            case "V", "v":
                guard let y = readNum() else { return path }
                cur = CGPoint(x: cur.x, y: active == "v" ? cur.y + y : y)
                path.addLine(to: cur)
                lastCubicCtrl = nil; lastQuadCtrl = nil

            case "C", "c":
                guard let x1 = readNum(), let y1 = readNum(),
                      let x2 = readNum(), let y2 = readNum(),
                      let x = readNum(), let y = readNum() else { return path }
                let rel = (active == "c")
                let c1 = rel ? CGPoint(x: cur.x + x1, y: cur.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = rel ? CGPoint(x: cur.x + x2, y: cur.y + y2) : CGPoint(x: x2, y: y2)
                let end = rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: end, control1: c1, control2: c2)
                cur = end
                lastCubicCtrl = c2; lastQuadCtrl = nil

            case "S", "s":
                guard let x2 = readNum(), let y2 = readNum(),
                      let x = readNum(), let y = readNum() else { return path }
                let rel = (active == "s")
                let c1: CGPoint
                if let prev = lastCubicCtrl {
                    c1 = CGPoint(x: 2 * cur.x - prev.x, y: 2 * cur.y - prev.y)
                } else {
                    c1 = cur
                }
                let c2 = rel ? CGPoint(x: cur.x + x2, y: cur.y + y2) : CGPoint(x: x2, y: y2)
                let end = rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: end, control1: c1, control2: c2)
                cur = end
                lastCubicCtrl = c2; lastQuadCtrl = nil

            case "Q", "q":
                guard let x1 = readNum(), let y1 = readNum(),
                      let x = readNum(), let y = readNum() else { return path }
                let rel = (active == "q")
                let c1 = rel ? CGPoint(x: cur.x + x1, y: cur.y + y1) : CGPoint(x: x1, y: y1)
                let end = rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: end, control: c1)
                cur = end
                lastQuadCtrl = c1; lastCubicCtrl = nil

            case "T", "t":
                guard let x = readNum(), let y = readNum() else { return path }
                let rel = (active == "t")
                let c1: CGPoint
                if let prev = lastQuadCtrl {
                    c1 = CGPoint(x: 2 * cur.x - prev.x, y: 2 * cur.y - prev.y)
                } else {
                    c1 = cur
                }
                let end = rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: end, control: c1)
                cur = end
                lastQuadCtrl = c1; lastCubicCtrl = nil

            case "A", "a":
                guard let rx = readNum(), let ry = readNum(),
                      let rot = readNum(),
                      let largeArc = readFlag(), let sweep = readFlag(),
                      let x = readNum(), let y = readNum() else { return path }
                let rel = (active == "a")
                let end = rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                addSvgArc(to: &path, from: cur, to: end, rx: rx, ry: ry, xAxisRotationDeg: rot, largeArc: largeArc, sweep: sweep)
                cur = end
                lastCubicCtrl = nil; lastQuadCtrl = nil

            default:
                return path
            }

            // Hard termination guard: never allow a zero-progress iteration.
            if scanner.currentIndex <= before {
                return path
            }
        }
        return path
    }

    /// Standard SVG F.6.5 endpoint-to-center elliptical arc approximation using cubic Bezier segments.
    private static func addSvgArc(
        to path: inout Path,
        from p1: CGPoint,
        to p2: CGPoint,
        rx rawRx: CGFloat,
        ry rawRy: CGFloat,
        xAxisRotationDeg: CGFloat,
        largeArc: Bool,
        sweep: Bool
    ) {
        if p1 == p2 { return }
        var rx = abs(rawRx), ry = abs(rawRy)
        guard rx > 1e-6, ry > 1e-6 else {
            path.addLine(to: p2)
            return
        }
        let phi = Double(xAxisRotationDeg) * .pi / 180.0
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx2 = Double(p1.x - p2.x) / 2.0
        let dy2 = Double(p1.y - p2.y) / 2.0
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        var rxD = Double(rx), ryD = Double(ry)
        let lambda = (x1p * x1p) / (rxD * rxD) + (y1p * y1p) / (ryD * ryD)
        if lambda > 1.0 {
            let s = sqrt(lambda)
            rxD *= s; ryD *= s
            rx = CGFloat(rxD); ry = CGFloat(ryD)
        }
        let rx2 = rxD * rxD, ry2 = ryD * ryD
        let x1p2 = x1p * x1p, y1p2 = y1p * y1p
        let num = max(0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
        let den = max(1e-9, rx2 * y1p2 + ry2 * x1p2)
        let coef = (largeArc == sweep ? -1.0 : 1.0) * sqrt(num / den)
        let cxp = coef * (rxD * y1p / ryD)
        let cyp = coef * (-ryD * x1p / rxD)

        let cx = cosPhi * cxp - sinPhi * cyp + Double(p1.x + p2.x) / 2.0
        let cy = sinPhi * cxp + cosPhi * cyp + Double(p1.y + p2.y) / 2.0

        func vecAngle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let mag = max(1e-9, sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy))
            let angle = acos(max(-1.0, min(1.0, dot / mag)))
            return (ux * vy - uy * vx < 0) ? -angle : angle
        }

        let theta1 = vecAngle(1, 0, (x1p - cxp) / rxD, (y1p - cyp) / ryD)
        var dTheta = vecAngle((x1p - cxp) / rxD, (y1p - cyp) / ryD, (-x1p - cxp) / rxD, (-y1p - cyp) / ryD)
        if !sweep && dTheta > 0 { dTheta -= 2.0 * .pi }
        if sweep && dTheta < 0 { dTheta += 2.0 * .pi }

        let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2.0))))
        let delta = dTheta / Double(segments)
        let alpha = (4.0 / 3.0) * tan(delta / 4.0)

        func mapPt(_ a: Double) -> CGPoint {
            let px = rxD * cos(a), py = ryD * sin(a)
            return CGPoint(x: cosPhi * px - sinPhi * py + cx, y: sinPhi * px + cosPhi * py + cy)
        }
        func mapTan(_ a: Double) -> CGPoint {
            let tx = -rxD * sin(a), ty = ryD * cos(a)
            return CGPoint(x: cosPhi * tx - sinPhi * ty, y: sinPhi * tx + cosPhi * ty)
        }

        var t = theta1
        for _ in 0..<segments {
            let nextT = t + delta
            let a1 = mapPt(t), a2 = mapPt(nextT)
            let d1 = mapTan(t), d2 = mapTan(nextT)
            let c1 = CGPoint(x: a1.x + CGFloat(alpha) * d1.x, y: a1.y + CGFloat(alpha) * d1.y)
            let c2 = CGPoint(x: a2.x - CGFloat(alpha) * d2.x, y: a2.y - CGFloat(alpha) * d2.y)
            path.addCurve(to: a2, control1: c1, control2: c2)
            t = nextT
        }
    }
}

struct CirSvgView: View {
    let viewBox: String
    let width: CGFloat?
    let height: CGFloat?
    let ariaLabel: String?
    let shapes: [CirValue]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let box = CirSecurity.parseViewBox(viewBox) {
            let aspect = CGFloat(box.width / box.height)
            let isDark = colorScheme == .dark
            Canvas { ctx, canvasSize in
                let scaleX = canvasSize.width / CGFloat(box.width)
                let scaleY = canvasSize.height / CGFloat(box.height)
                let scale = min(scaleX, scaleY)
                let dx = (canvasSize.width - CGFloat(box.width) * scale) / 2 - CGFloat(box.x) * scale
                let dy = (canvasSize.height - CGFloat(box.height) * scale) / 2 - CGFloat(box.y) * scale
                ctx.translateBy(x: dx, y: dy)
                ctx.scaleBy(x: scale, y: scale)
                var count = 0
                for sh in shapes {
                    guard CirSecurity.isSafeSvgShape(sh, count: &count, depth: 0) else { continue }
                    drawShape(sh, in: &ctx, isDark: isDark, scale: scale)
                }
            }
            .frame(maxWidth: width ?? .infinity)
            .frame(height: height)
            .aspectRatio(height == nil ? aspect : nil, contentMode: .fit)
            .frame(maxHeight: height ?? 240)
            .accessibilityLabel(ariaLabel ?? String(localized: "Graphic"))
        }
    }

    private func drawShape(_ val: CirValue, in ctx: inout GraphicsContext, isDark: Bool, scale: CGFloat) {
        guard let obj = val.objectValue, let type = obj["type"]?.stringValue else { return }
        let opacity = obj["opacity"]?.numberValue ?? 1.0
        let fillColor = CirPaintResolver.resolve(
            light: obj["fill"]?.stringValue,
            dark: obj["darkFill"]?.stringValue,
            isDark: isDark,
            fallback: nil
        )
        let strokeColor = CirPaintResolver.resolve(
            light: obj["stroke"]?.stringValue,
            dark: obj["darkStroke"]?.stringValue,
            isDark: isDark,
            fallback: nil
        )
        let strokeWidth = CGFloat(obj["strokeWidth"]?.numberValue ?? 1.5) / max(scale, 0.25)
        let lineCap: CGLineCap = switch obj["strokeLinecap"]?.stringValue {
        case "butt": .butt
        case "square": .square
        default: .round
        }
        let lineJoin: CGLineJoin = switch obj["strokeLinejoin"]?.stringValue {
        case "miter": .miter
        case "bevel": .bevel
        default: .round
        }
        let dash: [CGFloat] = (obj["strokeDasharray"]?.stringValue ?? "")
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .compactMap { Double($0).map { CGFloat($0) } }
        let strokeStyle = StrokeStyle(lineWidth: strokeWidth, lineCap: lineCap, lineJoin: lineJoin, dash: dash)
        let fillStyle = FillStyle(eoFill: obj["fillRule"]?.stringValue == "evenodd")

        ctx.drawLayer { layer in
            layer.opacity = opacity
            switch type {
            case "G":
                if let tf = obj["transform"]?.stringValue,
                   let ops = CirSecurity.parseSvgTransforms(tf) {
                    for op in ops {
                        switch op.fn {
                        case "translate":
                            layer.translateBy(x: CGFloat(op.args[0]), y: CGFloat(op.args.count > 1 ? op.args[1] : 0))
                        case "scale":
                            layer.scaleBy(x: CGFloat(op.args[0]), y: CGFloat(op.args.count > 1 ? op.args[1] : op.args[0]))
                        case "rotate":
                            if op.args.count >= 3 {
                                layer.translateBy(x: CGFloat(op.args[1]), y: CGFloat(op.args[2]))
                                layer.rotate(by: .degrees(op.args[0]))
                                layer.translateBy(x: -CGFloat(op.args[1]), y: -CGFloat(op.args[2]))
                            } else {
                                layer.rotate(by: .degrees(op.args[0]))
                            }
                        default:
                            break
                        }
                    }
                }
                for child in obj["children"]?.arrayValue ?? [] {
                    drawShape(child, in: &layer, isDark: isDark, scale: scale)
                }
            case "Circle":
                let cx = CGFloat(obj["cx"]?.numberValue ?? 0)
                let cy = CGFloat(obj["cy"]?.numberValue ?? 0)
                let r = CGFloat(obj["r"]?.numberValue ?? 0)
                let path = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                if let fillColor { layer.fill(path, with: .color(fillColor), style: fillStyle) }
                if let strokeColor { layer.stroke(path, with: .color(strokeColor), style: strokeStyle) }
            case "Rect":
                let x = CGFloat(obj["x"]?.numberValue ?? 0)
                let y = CGFloat(obj["y"]?.numberValue ?? 0)
                let w = CGFloat(obj["width"]?.numberValue ?? 0)
                let h = CGFloat(obj["height"]?.numberValue ?? 0)
                let rx = CGFloat(obj["rx"]?.numberValue ?? obj["ry"]?.numberValue ?? 0)
                let path = rx > 0
                    ? Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: rx)
                    : Path(CGRect(x: x, y: y, width: w, height: h))
                if let fillColor { layer.fill(path, with: .color(fillColor), style: fillStyle) }
                if let strokeColor { layer.stroke(path, with: .color(strokeColor), style: strokeStyle) }
            case "Line":
                var path = Path()
                path.move(to: CGPoint(x: obj["x1"]?.numberValue ?? 0, y: obj["y1"]?.numberValue ?? 0))
                path.addLine(to: CGPoint(x: obj["x2"]?.numberValue ?? 0, y: obj["y2"]?.numberValue ?? 0))
                if let strokeColor { layer.stroke(path, with: .color(strokeColor), style: strokeStyle) }
            case "Polyline", "Polygon":
                let nums = (obj["points"]?.stringValue ?? "")
                    .split(whereSeparator: { $0 == "," || $0.isWhitespace })
                    .compactMap { Double($0) }
                var path = Path()
                var i = 0
                while i + 1 < nums.count {
                    let pt = CGPoint(x: nums[i], y: nums[i + 1])
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                    i += 2
                }
                if type == "Polygon" && nums.count >= 4 { path.closeSubpath() }
                if let fillColor { layer.fill(path, with: .color(fillColor), style: fillStyle) }
                if let strokeColor { layer.stroke(path, with: .color(strokeColor), style: strokeStyle) }
            case "Path":
                if let d = obj["d"]?.stringValue {
                    let path = CirSvgPathParser.parse(d)
                    if let fillColor { layer.fill(path, with: .color(fillColor), style: fillStyle) }
                    if let strokeColor { layer.stroke(path, with: .color(strokeColor), style: strokeStyle) }
                }
            case "Text":
                let x = CGFloat(obj["x"]?.numberValue ?? 0)
                let y = CGFloat(obj["y"]?.numberValue ?? 0)
                let str = obj["text"]?.stringValue ?? ""
                let fontSize = CGFloat(obj["size"]?.numberValue ?? 10)
                let textColor = fillColor ?? CommaTheme.textPrimary
                let anchor: UnitPoint = switch obj["anchor"]?.stringValue {
                case "middle": .center
                case "end": .trailing
                default: .leading
                }
                let resolved = layer.resolve(
                    Text(verbatim: str)
                        .font(.system(size: fontSize).monospacedDigit())
                        .foregroundStyle(textColor)
                )
                layer.draw(resolved, at: CGPoint(x: x, y: y), anchor: anchor)
            default:
                break
            }
        }
    }
}
