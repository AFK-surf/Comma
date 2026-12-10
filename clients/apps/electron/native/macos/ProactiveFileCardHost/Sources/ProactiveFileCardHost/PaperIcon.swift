import ProactiveFileCardCore
import SwiftUI

/// A document as a sheet of paper with its top-right corner folded over: the
/// glyph of what it holds in quiet grey at its middle, its type under that.
/// Drawn as vectors, so it is sharp at any scale and needs no artwork files.
struct PaperIcon: View {
    let glyph: FileGlyph
    let label: String
    /// The sheet's size; its shadow draws outside it.
    var size: CGSize = CardMetrics.paperSize
    @Environment(\.colorScheme) private var colorScheme

    @Environment(\.displayScale) private var displayScale

    /// Room the shadow needs around the sheet.
    private static let bleed: CGFloat = 4

    var body: some View {
        let palette = CardPalette.of(colorScheme).paper
        // At 1× the type label would be 4 pixels tall: too small to read, so
        // the glyph alone says what the file is.
        let shownLabel = displayScale < 2 && size.height <= 40 ? "" : label
        Canvas { context, _ in
            let sheet = CGRect(origin: CGPoint(x: Self.bleed, y: Self.bleed), size: size)
            PaperDrawing(sheet: sheet, palette: palette, glyph: glyph, label: shownLabel).draw(in: &context)
        }
        .frame(width: size.width + Self.bleed * 2, height: size.height + Self.bleed * 2)
        .padding(-Self.bleed)
        .accessibilityHidden(true)
    }
}

/// The paper icon's geometry, as shares of the sheet's width so that every
/// size keeps the same proportions; the label and glyph size optically.
struct PaperDrawing {
    let sheet: CGRect
    let palette: PaperPalette
    let glyph: FileGlyph
    let label: String

    private var width: CGFloat { sheet.width }
    private var corner: CGFloat { width * 0.11 }
    private var fold: CGFloat { width * 0.34 }
    private var tipRadius: CGFloat { width * 0.07 }

    func draw(in context: inout GraphicsContext) {
        let page = pagePath()
        let flap = flapPath()

        for layer in palette.shadows {
            context.drawLayer { layerContext in
                layerContext.addFilter(.shadow(color: layer.color, radius: layer.radius, x: 0, y: layer.y))
                layerContext.fill(page, with: .color(palette.pageBottom))
            }
        }
        context.fill(
            page,
            with: .linearGradient(
                Gradient(colors: [palette.pageTop, palette.pageBottom]),
                startPoint: CGPoint(x: sheet.midX, y: sheet.minY),
                endPoint: CGPoint(x: sheet.midX, y: sheet.maxY)
            )
        )

        drawGlyph(in: &context)
        drawLabel(in: &context)

        // The folded corner lifts off the page: its shadow falls down and to
        // the left, and stays on the page.
        context.drawLayer { layerContext in
            layerContext.clip(to: page)
            layerContext.addFilter(.shadow(
                color: palette.flapShadow, radius: width * 0.05, x: -width * 0.02, y: width * 0.04
            ))
            layerContext.fill(flap, with: .color(palette.flapTip))
        }
        let foldMid = CGPoint(x: sheet.maxX - fold / 2, y: sheet.minY + fold / 2)
        let tip = CGPoint(x: sheet.maxX - fold, y: sheet.minY + fold)
        context.fill(
            flap,
            with: .linearGradient(
                Gradient(colors: [palette.flapNearFold, palette.flapTip]),
                startPoint: foldMid,
                endPoint: tip
            )
        )

        let hairline = max(0.5, width * 0.012)
        context.stroke(page, with: .color(palette.edge), lineWidth: hairline)
        // Only the flap's two inner edges: its long side is the page's own edge.
        context.stroke(flapCrease(), with: .color(palette.edge.opacity(0.6)), lineWidth: hairline)
    }

    /// Where the fold meets the top edge and the right edge. The page and the
    /// flap share both points exactly, unrounded, so the flap's corners land on
    /// the page's edges with no step between them.
    private var foldOnTop: CGPoint { CGPoint(x: sheet.maxX - fold, y: sheet.minY) }
    private var foldOnSide: CGPoint { CGPoint(x: sheet.maxX, y: sheet.minY + fold) }
    private var foldTip: CGPoint { CGPoint(x: sheet.maxX - fold, y: sheet.minY + fold) }

    func pagePath() -> Path {
        let (x0, y0, x1, y1) = (sheet.minX, sheet.minY, sheet.maxX, sheet.maxY)
        var path = Path()
        path.move(to: CGPoint(x: x0 + corner, y: y0))
        path.addLine(to: foldOnTop)
        path.addLine(to: foldOnSide)
        path.addArc(tangent1End: CGPoint(x: x1, y: y1), tangent2End: CGPoint(x: x0, y: y1), radius: corner)
        path.addArc(tangent1End: CGPoint(x: x0, y: y1), tangent2End: CGPoint(x: x0, y: y0), radius: corner)
        path.addArc(tangent1End: CGPoint(x: x0, y: y0), tangent2End: foldOnTop, radius: corner)
        path.closeSubpath()
        return path
    }

    /// The corner beyond the fold, turned over onto the page: a triangle with
    /// its long side on the fold and its rounded tip toward the page's middle.
    func flapPath() -> Path {
        var path = Path()
        path.move(to: foldOnTop)
        path.addLine(to: foldOnSide)
        path.addArc(tangent1End: foldTip, tangent2End: foldOnTop, radius: tipRadius)
        path.addLine(to: foldOnTop)
        path.closeSubpath()
        return path
    }

    /// The flap's two inner edges, from the top edge round its tip to the right edge.
    func flapCrease() -> Path {
        var path = Path()
        path.move(to: foldOnTop)
        path.addArc(tangent1End: foldTip, tangent2End: foldOnSide, radius: tipRadius)
        path.addLine(to: foldOnSide)
        return path
    }

    // MARK: Glyph and label

    /// The glyph's box: centred just above the sheet's middle (0.48 of its
    /// height, as iOS draws it), clear of the fold above and the label below.
    private var glyphSize: CGFloat {
        let large = min(max((sheet.height - 36) / 84, 0), 1)
        return width * (0.46 - 0.08 * large)
    }

    private var glyphCenter: CGPoint {
        let large = min(max((sheet.height - 36) / 84, 0), 1)
        // Low enough to clear the folded corner's shadow, high enough to clear the label.
        return CGPoint(x: sheet.midX, y: sheet.minY + sheet.height * (label.isEmpty ? 0.5 : 0.48 + 0.01 * large))
    }

    private var stroke: CGFloat { max(1, glyphSize * 0.085) }

    private func drawLabel(in context: inout GraphicsContext) {
        guard !label.isEmpty else { return }
        // Small sheets keep the type readable; large ones keep it quiet.
        let fontSize = max(5.5, sheet.height * 0.09)
        let text = Text(label)
            .font(.system(size: fontSize, weight: .semibold))
            .tracking(fontSize * 0.02)
            .foregroundStyle(palette.label)
        context.draw(text, at: CGPoint(x: sheet.midX, y: sheet.minY + sheet.height * 0.835), anchor: .center)
    }

    private func drawGlyph(in context: inout GraphicsContext) {
        let size = glyphSize
        let center = glyphCenter
        let ink = GraphicsContext.Shading.color(palette.glyph)
        let line = StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round)
        let box = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)

        switch glyph {
        case .audio:
            // A waveform: seven bars, loudest in the middle.
            let heights: [CGFloat] = [0.32, 0.58, 0.84, 1, 0.76, 0.54, 0.3]
            let bar = size * 0.078
            let gap = (size * 1.02 - bar * CGFloat(heights.count)) / CGFloat(heights.count - 1)
            let total = bar * CGFloat(heights.count) + gap * CGFloat(heights.count - 1)
            for (index, share) in heights.enumerated() {
                let height = size * share
                let x = center.x - total / 2 + CGFloat(index) * (bar + gap)
                let rect = CGRect(x: x, y: center.y - height / 2, width: bar, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: bar / 2), with: ink)
            }
        case .document:
            // Lines of text, the last one short, clear of the folded corner.
            let widths: [CGFloat] = [0.84, 0.84, 0.84, 0.5]
            let step = size * 0.25
            let top = center.y - step * CGFloat(widths.count - 1) / 2
            let start = center.x - size * 0.42 + stroke / 2
            for (index, share) in widths.enumerated() {
                let y = top + CGFloat(index) * step
                var path = Path()
                path.move(to: CGPoint(x: start, y: y))
                path.addLine(to: CGPoint(x: start + (size - stroke) * share, y: y))
                context.stroke(path, with: ink, style: line)
            }
        case .table:
            let frame = CGRect(x: box.minX, y: center.y - size * 0.4, width: size, height: size * 0.8)
                .insetBy(dx: stroke / 2, dy: stroke / 2)
            var grid = Path(roundedRect: frame, cornerRadius: size * 0.12)
            for share in [1.0 / 3, 2.0 / 3] {
                let y = frame.minY + frame.height * share
                grid.move(to: CGPoint(x: frame.minX, y: y))
                grid.addLine(to: CGPoint(x: frame.maxX, y: y))
            }
            let column = frame.minX + frame.width * 0.38
            grid.move(to: CGPoint(x: column, y: frame.minY))
            grid.addLine(to: CGPoint(x: column, y: frame.maxY))
            context.stroke(grid, with: ink, style: line)
        case .slides:
            // A screen on a stand.
            let screen = CGRect(x: box.minX, y: center.y - size * 0.44, width: size, height: size * 0.64)
                .insetBy(dx: stroke / 2, dy: stroke / 2)
            var path = Path(roundedRect: screen, cornerRadius: size * 0.1)
            path.move(to: CGPoint(x: center.x, y: screen.maxY))
            path.addLine(to: CGPoint(x: center.x, y: center.y + size * 0.4))
            path.move(to: CGPoint(x: center.x - size * 0.2, y: center.y + size * 0.4))
            path.addLine(to: CGPoint(x: center.x + size * 0.2, y: center.y + size * 0.4))
            context.stroke(path, with: ink, style: line)
        case .archive:
            // A zip: teeth down the middle, then the pull.
            let tooth = CGSize(width: size * 0.2, height: size * 0.11)
            let rows = 5
            let top = center.y - size * 0.52
            for row in 0..<rows {
                let x = row.isMultiple(of: 2) ? center.x - tooth.width : center.x
                let rect = CGRect(x: x, y: top + CGFloat(row) * size * 0.14, width: tooth.width, height: tooth.height)
                context.fill(Path(roundedRect: rect, cornerRadius: tooth.height * 0.3), with: ink)
            }
            let pullTop = top + CGFloat(rows) * size * 0.14 + size * 0.02
            let pull = CGRect(x: center.x - size * 0.17, y: pullTop, width: size * 0.34, height: size * 0.36)
                .insetBy(dx: stroke / 2, dy: stroke / 2)
            var path = Path(roundedRect: pull, cornerRadius: size * 0.08)
            path.move(to: CGPoint(x: center.x, y: pull.minY + pull.height * 0.42))
            path.addLine(to: CGPoint(x: center.x, y: pull.maxY - pull.height * 0.24))
            context.stroke(path, with: ink, style: line)
        case .video:
            let ring = box.insetBy(dx: stroke / 2, dy: stroke / 2)
            context.stroke(Path(ellipseIn: ring), with: ink, style: line)
            let height = size * 0.4
            let triangle = roundedTriangle(
                left: center.x - height * 0.36, right: center.x + height * 0.5,
                top: center.y - height / 2, bottom: center.y + height / 2, radius: size * 0.05
            )
            context.fill(triangle, with: ink)
        case .image:
            let frame = CGRect(x: box.minX, y: center.y - size * 0.4, width: size, height: size * 0.8)
                .insetBy(dx: stroke / 2, dy: stroke / 2)
            context.stroke(Path(roundedRect: frame, cornerRadius: size * 0.13), with: ink, style: line)
            var hills = Path()
            let points: [(CGFloat, CGFloat)] = [(0.12, 0.84), (0.4, 0.5), (0.58, 0.7), (0.7, 0.58), (0.88, 0.84)]
            for (index, point) in points.enumerated() {
                let position = CGPoint(x: frame.minX + frame.width * point.0, y: frame.minY + frame.height * point.1)
                if index == 0 { hills.move(to: position) } else { hills.addLine(to: position) }
            }
            context.stroke(hills, with: ink, style: line)
            let sun = size * 0.085
            context.fill(
                Path(ellipseIn: CGRect(
                    x: frame.minX + frame.width * 0.7 - sun, y: frame.minY + frame.height * 0.3 - sun,
                    width: sun * 2, height: sun * 2
                )),
                with: ink
            )
        case .design:
            // Two shapes overlapping, as on a canvas.
            let side = size * 0.6
            let circle = CGRect(x: box.minX, y: box.minY + size * 0.04, width: side, height: side)
                .insetBy(dx: stroke / 2, dy: stroke / 2)
            let square = CGRect(x: box.maxX - side, y: box.maxY - side - size * 0.04, width: side, height: side)
                .insetBy(dx: stroke / 2, dy: stroke / 2)
            context.stroke(Path(ellipseIn: circle), with: ink, style: line)
            context.stroke(Path(roundedRect: square, cornerRadius: side * 0.18), with: ink, style: line)
        case .code:
            var path = Path()
            path.move(to: CGPoint(x: center.x - size * 0.2, y: center.y - size * 0.27))
            path.addLine(to: CGPoint(x: center.x - size * 0.47, y: center.y))
            path.addLine(to: CGPoint(x: center.x - size * 0.2, y: center.y + size * 0.27))
            path.move(to: CGPoint(x: center.x + size * 0.2, y: center.y - size * 0.27))
            path.addLine(to: CGPoint(x: center.x + size * 0.47, y: center.y))
            path.addLine(to: CGPoint(x: center.x + size * 0.2, y: center.y + size * 0.27))
            path.move(to: CGPoint(x: center.x + size * 0.08, y: center.y - size * 0.36))
            path.addLine(to: CGPoint(x: center.x - size * 0.08, y: center.y + size * 0.36))
            context.stroke(path, with: ink, style: line)
        case .font:
            let text = Text("Aa")
                .font(.system(size: size * 0.78, weight: .semibold))
                .foregroundStyle(palette.glyph)
            context.draw(text, at: center, anchor: .center)
        case .blank:
            break
        }
    }

    private func roundedTriangle(left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat, radius: CGFloat) -> Path {
        let a = CGPoint(x: left, y: top)
        let b = CGPoint(x: right, y: (top + bottom) / 2)
        let c = CGPoint(x: left, y: bottom)
        var path = Path()
        path.move(to: CGPoint(x: left, y: (top + bottom) / 2))
        path.addArc(tangent1End: a, tangent2End: b, radius: radius)
        path.addArc(tangent1End: b, tangent2End: c, radius: radius)
        path.addArc(tangent1End: c, tangent2End: a, radius: radius)
        path.closeSubpath()
        return path
    }
}
