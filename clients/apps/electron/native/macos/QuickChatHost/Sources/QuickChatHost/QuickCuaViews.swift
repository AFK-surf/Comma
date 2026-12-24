import AppKit
import QuartzCore
import QuickChatCore

/// Quick Control Computer's surfaces, in the light or dark of the system:
/// the step bubbles are solid, slightly translucent capsules with a soft
/// shadow; the listening capsule is frosted glass.
@MainActor
struct QuickCuaPalette: Equatable {
    let surface: NSColor
    /// The listening capsule's tint over the blurred screen.
    let glass: NSColor
    let border: NSColor
    let text: NSColor
    let secondary: NSColor
    let shadowOpacity: Float
    /// The round button's face and glyph.
    let button: NSColor
    let buttonGlyph: NSColor

    static func current(_ appearance: NSAppearance) -> QuickCuaPalette {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? QuickCuaPalette(
                surface: NSColor(white: 0.17, alpha: 0.96), glass: NSColor(white: 0.13, alpha: 0.62),
                border: NSColor(white: 1, alpha: 0.12),
                text: NSColor(white: 1, alpha: 0.92), secondary: NSColor(white: 0.62, alpha: 1),
                shadowOpacity: 0.4, button: NSColor(white: 1, alpha: 0.94), buttonGlyph: NSColor(white: 0.08, alpha: 1)
            )
            : QuickCuaPalette(
                surface: NSColor(white: 0.98, alpha: 0.96), glass: NSColor(white: 1, alpha: 0.6),
                border: NSColor(white: 0, alpha: 0.07),
                text: NSColor(white: 0, alpha: 0.78), secondary: NSColor(white: 0.56, alpha: 1),
                shadowOpacity: 0.16, button: NSColor(white: 0.1, alpha: 1), buttonGlyph: NSColor(white: 1, alpha: 0.96)
            )
    }

    /// A capsule's face: the surface, a hairline and the shadow.
    func dress(_ layer: CALayer, height: CGFloat) {
        layer.backgroundColor = surface.cgColor
        layer.borderColor = border.cgColor
        layer.borderWidth = 0.5
        layer.cornerRadius = height / 2
        layer.cornerCurve = .continuous
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = shadowOpacity
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: -3)
    }
}

/// An SF Symbol drawn in one color, at the layer's scale.
final class SymbolLayer: CALayer {
    private let glyph = CALayer()

    override init() {
        super.init()
        glyph.contentsGravity = .center
        mask = glyph
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func set(_ symbol: String, size: CGFloat, weight: NSFont.Weight = .semibold, color: NSColor, scale: CGFloat) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))!
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyph.frame = bounds
        glyph.contents = image.layerContents(forContentsScale: scale)
        glyph.contentsScale = scale
        backgroundColor = color.cgColor
        CATransaction.commit()
    }
}

/// The listening capsule: frosted glass over what is behind it, "Listening"
/// and one round stop button. The person's words never show here. The button
/// breathes with the voice.
///
/// It comes as a bead of glass the size of the button's circle, which rises
/// and then unfurls to the left into the capsule, the words sliding in after
/// it; it goes the same way back: the words first, then the glass draws in
/// to the bead, which sinks and fades.
///
/// Once the Router runs a Task, the capsule shows its title in place of
/// "Listening": it grows or shrinks on the same spring, about its middle,
/// while the words cross-fade. A title wider than its room scrolls, two copies
/// one after the other, round and round at a steady reading speed, and both
/// edges fade; a band of light sweeps across whatever the words are. The words
/// sit in three layers, so no two masks share one: the room (`viewport`) clips
/// and fades the edges, the light (`shine`) masks the band, and the line
/// (`track`) moves.
@MainActor
final class QuickCuaPill {
    static let height: CGFloat = 42
    /// The widest it grows for a Task's title: a longer one scrolls.
    static let titleWidth: CGFloat = 184
    /// Between a scrolling title's end and its next start, and how fast it goes, in points a second.
    static let marqueeGap: CGFloat = 28
    static let marqueeSpeed: CGFloat = 32
    var controlsWidth: CGFloat = 0
    private static let button: CGFloat = 28
    private static let font = NSFont.systemFont(ofSize: 13, weight: .medium)
    /// The words' room: after this much glass, and this much before the button.
    private static let leading: CGFloat = 16
    private static let trailing: CGFloat = 10
    /// The words' room is this tall, so no glyph of another script is cut at the top or bottom.
    private static let roomHeight: CGFloat = 26
    /// It unfurls on a spring that settles in about a quarter second, just past its width once.
    private static func spring(_ path: String) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: path)
        spring.mass = 1
        spring.stiffness = 420
        spring.damping = 30
        spring.duration = spring.settlingDuration
        return spring
    }

    /// How long `collapse` takes.
    static let collapsing: CFTimeInterval = 0.36

    let layer = CALayer()
    private let shadow = CALayer()
    private let shadowCut = CAShapeLayer()
    private let frost = CoreAnimationPrivate.backdropLayer()
    private let frostMask = CALayer()
    private let tint = CALayer()
    /// The words' room: it clips them, and fades both edges while they scroll.
    private let viewport = CALayer()
    private let edges = CAGradientLayer()
    /// The band of light's layer, as large as the room: the band (`shimmer`) is its mask.
    private let shine = CALayer()
    /// A band of light across the words while it listens.
    private let shimmer = CAGradientLayer()
    /// The line of words, and its copy right after it while it scrolls.
    private let track = CALayer()
    private let label = CATextLayer()
    private let echo = CATextLayer()
    /// The words before, fading out where they were while the new ones wait to fade in; faded, it stays unseen
    /// until the next change of words or `collapse` removes it, so there is never more than one.
    private var ghost: CALayer?
    private let halo = CALayer()
    private let face = CALayer()
    private let glyph = CALayer()
    private var size = CGSize(width: height, height: height)

    /// What `show` drew last: drawing the same again changes nothing, so a scroll or a band under way goes on.
    private struct Shown: Equatable {
        var controlsWidth: CGFloat
        var text: String
        var width: CGFloat
        var origin: CGPoint
        var palette: QuickCuaPalette
        var scale: CGFloat
        var reduced: Bool
    }

    private var shown: Shown?

    init() {
        frost.setValue(0.5, forKey: "scale")
        frost.mask = frostMask
        frostMask.backgroundColor = NSColor.black.cgColor
        frostMask.cornerCurve = .continuous
        shadow.mask = shadowCut
        shadowCut.fillRule = .evenOdd
        tint.cornerCurve = .continuous
        tint.borderWidth = 0.5
        viewport.masksToBounds = true
        // The edges fade over a tenth of the room each; locations stay within 0…1.
        let solid = NSColor.black.cgColor
        edges.colors = [NSColor.clear.cgColor, solid, solid, NSColor.clear.cgColor]
        edges.locations = [0, 0.09, 0.91, 1]
        edges.startPoint = CGPoint(x: 0, y: 0.5)
        edges.endPoint = CGPoint(x: 1, y: 0.5)
        for line in [label, echo] {
            line.truncationMode = .end
            line.anchorPoint = .zero
            // New words are drawn at once: the change of words is the fade out and in, not Core Animation's own.
            line.actions = ["contents": NSNull()]
        }
        track.anchorPoint = .zero
        // The words rest a little dimmed, and the band brings them to full strength as it passes.
        let rest = NSColor(white: 0, alpha: 0.62).cgColor
        // Three times the room's width, the band at its middle: it moves across the room whole.
        shimmer.colors = [rest, rest, NSColor.black.cgColor, rest, rest]
        shimmer.locations = [0, 0.43, 0.5, 0.57, 1]
        shimmer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmer.endPoint = CGPoint(x: 1, y: 0.5)
        track.addSublayer(label)
        track.addSublayer(echo)
        shine.addSublayer(track)
        viewport.addSublayer(shine)
        face.addSublayer(glyph)
        glyph.cornerRadius = 2.5
        glyph.cornerCurve = .continuous
        for child in [shadow, frost, tint, viewport, halo, face] { layer.addSublayer(child) }
    }

    /// Its width for `text` on one line: the words, then the button, inside the curve.
    static func width(for text: String) -> CGFloat {
        let words = NSAttributedString(string: text, attributes: [.font: font]).size().width.rounded(.up)
        return max(leading + words + trailing + button + 7, 120)
    }

    /// `width` wide at `origin`, with `text`. From what it showed before, it changes `animated` (on the spring, the
    /// words cross-fading), or at once; showing the same again changes nothing.
    func show(
        _ text: String, width: CGFloat, at origin: CGPoint, palette: QuickCuaPalette, scale: CGFloat,
        reduced: Bool, animated: Bool = false
    ) {
        let next = Shown(controlsWidth: controlsWidth, text: text, width: width, origin: origin, palette: palette, scale: scale, reduced: reduced)
        guard next != shown else { return }
        let last = shown
        shown = next
        let moves = animated && last != nil && !reduced ? geometry() : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lay(width, at: origin)
        shadow.shadowColor = NSColor.black.cgColor
        shadow.shadowOpacity = palette.shadowOpacity
        shadow.shadowRadius = 14
        shadow.shadowOffset = CGSize(width: 0, height: -4)
        frost.filters = [
            CoreAnimationPrivate.filter("gaussianBlur", ["inputRadius": 18, "inputNormalizeEdges": true]),
            CoreAnimationPrivate.filter("colorSaturate", ["inputAmount": 1.6]),
        ]
        tint.backgroundColor = palette.glass.cgColor
        tint.borderColor = palette.border.cgColor
        face.backgroundColor = palette.button.cgColor
        halo.backgroundColor = palette.button.withAlphaComponent(0.16).cgColor
        glyph.backgroundColor = palette.buttonGlyph.cgColor
        // Only the colors changed (light or dark): the line keeps its place and goes on scrolling.
        let recolor = last.map { $0.text == text && $0.width == width && $0.controlsWidth == controlsWidth && $0.scale == scale && $0.reduced == reduced }
        let fades = animated && last != nil && last?.text != text
        if fades { fadeOut() }
        if recolor == true { color(palette) } else { write(text, palette: palette, scale: scale, reduced: reduced) }
        CATransaction.commit()
        if let moves { morph(from: moves) }
        // The new words come once the old ones are gone, never over them.
        if fades {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.2
            fade.beginTime = track.convertTime(CACurrentMediaTime(), from: nil) + 0.1
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            fade.fillMode = .backwards
            track.add(fade, forKey: "morph.words")
        }
    }

    /// Every place and size, `width` wide at `origin`: each follows the width alone, so any width between two shows
    /// the capsule as it is midway.
    private func lay(_ width: CGFloat, at origin: CGPoint) {
        size = CGSize(width: width, height: Self.height)
        let radius = size.height / 2
        layer.frame = CGRect(origin: origin, size: size)
        shadow.frame = CGRect(origin: .zero, size: size)
        shadowCut.frame = shadow.bounds
        frostMask.cornerRadius = radius
        tint.cornerRadius = radius
        shape(size.width)
        viewport.frame = CGRect(
            x: Self.leading, y: ((size.height - Self.roomHeight) / 2).rounded(),
            width: size.width - Self.leading - Self.trailing - Self.button - 7 - controlsWidth, height: Self.roomHeight
        )
        for room in [shine, edges] { room.frame = viewport.bounds }
        let side = Self.button
        let button = CGRect(x: size.width - side - 7, y: (size.height - side) / 2, width: side, height: side)
        for round in [face, halo] {
            round.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            round.position = CGPoint(x: button.midX, y: button.midY)
            round.cornerRadius = side / 2
        }
        glyph.frame = CGRect(x: (side - 9) / 2, y: (side - 9) / 2, width: 9, height: 9)
    }

    /// The words, in the room: still, and cut short with "…" should they not fit with less motion; otherwise one line
    /// that, wider than the room, scrolls round and round with its copy after it. A band under way starts over across
    /// the new room.
    private func write(_ text: String, palette: QuickCuaPalette, scale: CGFloat, reduced: Bool) {
        let string = NSAttributedString(string: text, attributes: [.font: Self.font, .foregroundColor: palette.text])
        let words = string.size().width.rounded(.up)
        let room = viewport.bounds.width
        let scrolls = words > room && !reduced
        let textHeight = (Self.font.ascender - Self.font.descender).rounded(.up)
        let line = CGRect(x: 0, y: ((Self.roomHeight - textHeight) / 2).rounded(),
                          width: scrolls ? words : room, height: textHeight)
        for copy in [label, echo] {
            copy.string = string
            copy.contentsScale = scale
            copy.frame = line
        }
        echo.frame.origin.x = words + Self.marqueeGap
        echo.isHidden = !scrolls
        track.removeAnimation(forKey: "marquee")
        track.frame = CGRect(x: 0, y: 0, width: scrolls ? echo.frame.maxX : room, height: Self.roomHeight)
        viewport.mask = scrolls ? edges : nil
        if scrolls {
            // The title rests at its start a moment, to be read from there, then scrolls a whole copy along each round:
            // the copy then stands where the line began, so no round shows a seam.
            let distance = words + Self.marqueeGap
            let scroll = CABasicAnimation(keyPath: "transform.translation.x")
            scroll.fromValue = 0
            scroll.toValue = -distance
            scroll.duration = CFTimeInterval(distance / Self.marqueeSpeed)
            scroll.repeatCount = .infinity
            scroll.timingFunction = CAMediaTimingFunction(name: .linear)
            scroll.beginTime = track.convertTime(CACurrentMediaTime(), from: nil) + 0.8
            scroll.fillMode = .backwards
            track.add(scroll, forKey: "marquee")
        }
        if shine.mask === shimmer {
            shine.mask = nil
            sweep()
        }
    }

    /// A copy of the line as it shows now, scrolled as far as it is, fading out in a tenth of a second.
    private func fadeOut() {
        ghost?.removeFromSuperlayer()
        let copy = CALayer()
        copy.anchorPoint = .zero
        copy.frame = track.frame
        copy.transform = (track.presentation() ?? track).transform
        copy.opacity = 0
        for line in [label, echo] where !line.isHidden {
            let words = CATextLayer()
            words.anchorPoint = .zero
            words.frame = line.frame
            words.string = line.string
            words.contentsScale = line.contentsScale
            words.truncationMode = line.truncationMode
            copy.addSublayer(words)
        }
        shine.insertSublayer(copy, below: track)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.1
        fade.beginTime = copy.convertTime(CACurrentMediaTime(), from: nil)
        fade.fillMode = .backwards
        copy.add(fade, forKey: "fade")
        ghost = copy
    }

    /// The same words in the palette's colors.
    private func color(_ palette: QuickCuaPalette) {
        guard let words = label.string as? NSAttributedString else { return }
        let string = NSMutableAttributedString(attributedString: words)
        string.addAttribute(.foregroundColor, value: palette.text, range: NSRange(location: 0, length: string.length))
        for copy in [label, echo] { copy.string = string }
    }

    /// The layers whose place and size follow the capsule's width, as they show now (mid-change included).
    private func geometry() -> [(CALayer, String, Any?)] {
        var parts: [(CALayer, String)] = [(layer, "bounds"), (layer, "position")]
        for part in [shadow, shadowCut, frost, frostMask, tint, viewport, shine, edges] as [CALayer] {
            parts += [(part, "bounds"), (part, "position")]
        }
        parts += [(shadow, "shadowPath"), (shadowCut, "path"), (face, "position"), (halo, "position")]
        return parts.map { part, key in (part, key, (part.presentation() ?? part).value(forKey: key)) }
    }

    /// From the place and size each layer showed (`before`) to its own, on the spring: all of them follow one width,
    /// so the glass grows about its middle, the button rides its right end and the words its left.
    private func morph(from before: [(CALayer, String, Any?)]) {
        let begin = layer.convertTime(CACurrentMediaTime(), from: nil)
        for (part, key, value) in before {
            let now = part.value(forKey: key)
            guard !Self.same(value, now) else { continue }
            let change = Self.spring(key)
            change.fromValue = value
            change.beginTime = begin
            part.add(change, forKey: "morph.\(key)")
        }
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return (a as AnyObject).isEqual(b as AnyObject)
    }

    /// The glass, its tint and its shadow `width` wide, against the right end, where the button is.
    private func shape(_ width: CGFloat) {
        let rect = CGRect(x: size.width - width, y: 0, width: width, height: size.height)
        let radius = size.height / 2
        let capsule = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        shadow.shadowPath = capsule
        // The shadow only outside: the glass shows what is behind it, not its own shadow.
        let outside = CGMutablePath()
        outside.addRect(CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60))
        outside.addPath(capsule)
        shadowCut.path = outside
        frost.frame = rect
        frostMask.frame = CGRect(origin: .zero, size: rect.size)
        tint.frame = rect
    }

    /// Animates the glass from `from` to `to` wide, beginning `delay` from now.
    private func reshape(from: CGFloat, to: CGFloat, delay: CFTimeInterval, animation: (String) -> CABasicAnimation) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape(from)
        let before: [(CALayer, String, Any?)] = [
            (frost, "bounds", frost.value(forKey: "bounds")), (frost, "position", frost.value(forKey: "position")),
            (frostMask, "bounds", frostMask.value(forKey: "bounds")),
            (frostMask, "position", frostMask.value(forKey: "position")),
            (tint, "bounds", tint.value(forKey: "bounds")), (tint, "position", tint.value(forKey: "position")),
            (shadow, "shadowPath", shadow.shadowPath), (shadowCut, "path", shadowCut.path),
        ]
        shape(to)
        CATransaction.commit()
        let begin = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        for (target, key, value) in before {
            let change = animation(key)
            change.fromValue = value
            change.beginTime = begin
            change.fillMode = .backwards
            target.add(change, forKey: "shape.\(key)")
        }
    }

    /// Comes as a bead that rises, then unfurls into the capsule; with less motion, it fades in.
    func unfurl(reduced: Bool) {
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        clearMotion()
        guard !reduced else { return fade(layer, from: 0, to: 1, at: now, duration: 0.16) }
        // The bead: the button's circle with the glass around it.
        let rise = Self.spring("transform.translation.y")
        rise.fromValue = -10
        rise.toValue = 0
        rise.beginTime = now
        rise.fillMode = .backwards
        layer.add(rise, forKey: "motion.rise")
        fade(layer, from: 0, to: 1, at: now, duration: 0.12)
        reshape(from: Self.height, to: size.width, delay: 0.1) { Self.spring($0) }
        // The words follow the glass out.
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = 10
        slide.toValue = 0
        slide.duration = 0.24
        slide.beginTime = now + 0.18
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        slide.fillMode = .backwards
        viewport.add(slide, forKey: "motion.slide")
        fade(viewport, from: 0, to: 1, at: now + 0.18, duration: 0.2)
    }

    /// Goes back the way it came: the words first, then the glass draws in to the bead, which sinks and fades. The
    /// words stop scrolling and the band stops; the next `show` draws everything anew.
    func collapse(reduced: Bool) {
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        // From the width it shows, should it be changing: everything is laid out as it is now, then draws in.
        let shown = layer.presentation() ?? layer
        clearMotion()
        if shown.bounds.width != size.width {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            lay(shown.bounds.width, at: CGPoint(x: shown.position.x - shown.bounds.width / 2, y: layer.frame.minY))
            CATransaction.commit()
        }
        still()
        guard !reduced else { return fade(layer, from: 1, to: 0, at: now, duration: 0.16) }
        fade(viewport, from: 1, to: 0, at: now, duration: 0.1)
        let ease = CAMediaTimingFunction(controlPoints: 0.55, 0, 0.75, 0.2)
        reshape(from: size.width, to: Self.height, delay: 0.06) { key in
            let change = CABasicAnimation(keyPath: key)
            change.duration = 0.2
            change.timingFunction = ease
            return change
        }
        let sink = CABasicAnimation(keyPath: "transform.translation.y")
        sink.fromValue = 0
        sink.toValue = -8
        sink.duration = 0.14
        sink.beginTime = now + 0.22
        sink.timingFunction = ease
        sink.fillMode = .both
        sink.isRemovedOnCompletion = false
        layer.add(sink, forKey: "motion.sink")
        fade(layer, from: 1, to: 0, at: now + 0.22, duration: 0.14)
    }

    /// Nothing moves on: no scroll, no band, and the next `show` draws everything anew.
    private func still() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.removeAnimation(forKey: "marquee")
        shimmer.removeAllAnimations()
        shine.mask = nil
        ghost?.removeFromSuperlayer()
        ghost = nil
        CATransaction.commit()
        shown = nil
    }

    private func fade(_ target: CALayer, from: Float, to: Float, at time: CFTimeInterval, duration: CFTimeInterval) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.beginTime = time
        fade.fillMode = .both
        fade.isRemovedOnCompletion = false
        target.add(fade, forKey: "motion.fade")
    }

    private func clearMotion() {
        for target in [layer, viewport, shine, edges, track, face, halo] {
            for key in target.animationKeys() ?? [] where key.hasPrefix("motion.") || key.hasPrefix("morph.") {
                target.removeAnimation(forKey: key)
            }
        }
        for target in [frost, frostMask, tint, shadow, shadowCut] { target.removeAllAnimations() }
    }

    /// While it listens, a soft band of light sweeps across the words, left to right, every two seconds, once the
    /// capsule has unfurled. Off, or with Reduce Motion, the words stand still at full strength.
    func shimmer(_ on: Bool, reduced: Bool) {
        guard on, !reduced else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shimmer.removeAllAnimations()
            shine.mask = nil
            CATransaction.commit()
            return
        }
        guard shine.mask !== shimmer else { return }
        sweep()
    }

    /// The band, across the room as it is now.
    private func sweep() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let room = shine.bounds.width
        shimmer.removeAllAnimations()
        shimmer.bounds = CGRect(x: 0, y: 0, width: 3 * room, height: shine.bounds.height)
        shimmer.position = CGPoint(x: -0.2 * room, y: shine.bounds.midY)
        shine.mask = shimmer
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -0.2 * room
        sweep.toValue = 1.2 * room
        sweep.duration = 2
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(controlPoints: 0.45, 0, 0.55, 1)
        sweep.beginTime = shimmer.convertTime(CACurrentMediaTime(), from: nil) + 0.45
        sweep.fillMode = .backwards
        shimmer.add(sweep, forKey: "sweep")
    }

    /// What it shows now, for tests: the words, whether they scroll and the band sweeps, and the scroll under way.
    var text: String? { shown?.text }
    var scrolls: Bool { track.animation(forKey: "marquee") != nil }
    var shimmers: Bool { shine.mask === shimmer && shimmer.animation(forKey: "sweep") != nil }
    var marquee: CAAnimation? { track.animation(forKey: "marquee") }
    var edgesFade: Bool { viewport.mask === edges }
    var words: NSAttributedString? { label.string as? NSAttributedString }

    /// The button, in the overlay's coordinates, a little larger than drawn.
    var buttonTarget: CGRect {
        // Where it shows now: the capsule may be changing width under the click.
        let pill = layer.presentation() ?? layer
        let round = face.presentation() ?? face
        let center = CGPoint(x: pill.frame.minX + round.position.x, y: pill.frame.minY + round.position.y)
        return CGRect(x: center.x - round.bounds.width / 2, y: center.y - round.bounds.height / 2,
                      width: round.bounds.width, height: round.bounds.height).insetBy(dx: -6, dy: -6)
    }

    /// The voice's loudness, 0…1: a soft ring grows out of the button.
    func setLevel(_ level: CGFloat) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        halo.setAffineTransform(CGAffineTransform(scaleX: 1 + level * 0.5, y: 1 + level * 0.5))
        halo.opacity = Float(min(level * 2, 1))
        CATransaction.commit()
    }
}

/// Comma's own pointer, as the computer-use overlay draws it: a brand-blue
/// arrow with a white edge and a soft shadow, its tip the hot spot. It flies
/// in along an arc from the nearest screen edge, leaning into its path and
/// straightening as it lands, where one faint ripple spreads; it leaves along
/// an arc back to that edge. With less motion it fades in and out in place.
@MainActor
final class QuickCuaPointer {
    /// The arrow's box, in points (`ActionOverlayCursorGeometry.renderSize`), 10% over the 28 it was drawn at.
    static let size: CGFloat = 30.8
    static let accent = NSColor(srgbRed: 0x10 / 255.0, green: 0x40 / 255.0, blue: 0xF2 / 255.0, alpha: 1)
    static let entering: CFTimeInterval = 0.56
    static let leaving: CFTimeInterval = 0.32
    /// With Reduce Motion.
    static let fading: CFTimeInterval = 0.16

    /// Sits on the tip: it moves and turns, the arrow hangs from it.
    let layer = CALayer()
    private let arrow = CAShapeLayer()
    private let ripple = CAShapeLayer()
    private var screen = CGRect.zero

    init() {
        // The overlay cursor's outline, on its 101-point canvas with the tip at (22, 16), y down.
        let unit = Self.size / 101
        let tip = CGPoint(x: 22, y: 16)
        let path = CGMutablePath()
        let corners = [CGPoint(x: 22, y: 16), CGPoint(x: 80, y: 39), CGPoint(x: 52, y: 49), CGPoint(x: 43, y: 78)]
        path.addLines(between: corners.map { CGPoint(x: ($0.x - tip.x) * unit, y: -($0.y - tip.y) * unit) })
        path.closeSubpath()
        arrow.path = path
        arrow.fillColor = Self.accent.cgColor
        arrow.strokeColor = NSColor.white.cgColor
        // The edge grows with the arrow, so the daemon's pointer takes over with no jump.
        arrow.lineWidth = 4.8 * (Self.size / 28)
        arrow.lineJoin = .round
        arrow.shadowColor = NSColor.black.cgColor
        arrow.shadowOpacity = 0.32
        arrow.shadowRadius = 1.6
        arrow.shadowOffset = CGSize(width: 0, height: -1.5)
        // The fill over its own edge: the white shows outside it only.
        let fill = CAShapeLayer()
        fill.path = path
        fill.fillColor = Self.accent.cgColor
        // Rounded corners, as the overlay cursor's.
        fill.strokeColor = Self.accent.cgColor
        fill.lineWidth = 1.6
        fill.lineJoin = .round
        arrow.addSublayer(fill)
        let ring = Self.size * 0.9
        ripple.path = CGPath(ellipseIn: CGRect(x: -ring / 2, y: -ring / 2, width: ring, height: ring), transform: nil)
        ripple.fillColor = Self.accent.withAlphaComponent(0.08).cgColor
        ripple.strokeColor = Self.accent.withAlphaComponent(0.45).cgColor
        ripple.lineWidth = 1.2
        ripple.opacity = 0
        layer.addSublayer(ripple)
        layer.addSublayer(arrow)
        layer.opacity = 0
    }

    var visible: Bool { layer.opacity > 0 }

    /// Flies to `target` (in `screen`'s coordinates, which the layer's window covers).
    func enter(at target: CGPoint, on screen: CGRect, reduced: Bool) {
        self.screen = screen
        layer.removeAllAnimations()
        ripple.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = target
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
        guard !reduced else { return fade(from: 0, to: 1, duration: Self.fading) }
        let from = edge(near: target)
        let arc = Self.arc(from: from, to: target)
        let fly = CAKeyframeAnimation(keyPath: "position")
        fly.path = arc.path
        fly.duration = Self.entering
        fly.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        fly.fillMode = .backwards
        layer.add(fly, forKey: "fly")
        // It leans into its path and straightens as it lands.
        let lean = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        lean.values = [arc.lean, arc.lean * 0.5, -arc.lean * 0.12, 0]
        lean.keyTimes = [0, 0.55, 0.85, 1]
        lean.duration = Self.entering
        lean.fillMode = .backwards
        lean.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
        layer.add(lean, forKey: "lean")
        fade(from: 0, to: 1, duration: 0.14)
        // Delay the ripple relative to the first committed frame.
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.3
        grow.toValue = 1.7
        grow.duration = 0.5
        grow.fillMode = .backwards
        let dim = CAKeyframeAnimation(keyPath: "opacity")
        dim.values = [0, 1, 0]
        dim.keyTimes = [0, 0.15, 1]
        dim.duration = 0.5
        dim.fillMode = .backwards
        let burst = CAAnimationGroup()
        burst.animations = [grow, dim]
        burst.beginTime = Self.entering * 0.82
        burst.duration = 0.5
        burst.fillMode = .backwards
        burst.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.3, 1)
        let land = CAAnimationGroup()
        land.animations = [burst]
        land.duration = burst.beginTime + burst.duration
        ripple.add(land, forKey: "ripple")
    }

    /// Gone at once.
    func remove() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        ripple.removeAllAnimations()
        layer.opacity = 0
        CATransaction.commit()
    }

    /// Leaves along an arc for the nearest screen edge, fading on the way; how long that takes.
    @discardableResult
    func leave(reduced: Bool) -> CFTimeInterval {
        guard visible else { return 0 }
        let at = (layer.presentation() ?? layer).position
        layer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = at
        layer.opacity = 0
        CATransaction.commit()
        guard !reduced else {
            fade(from: 1, to: 0, duration: Self.fading)
            return Self.fading
        }
        let arc = Self.arc(from: at, to: edge(near: at))
        let fly = CAKeyframeAnimation(keyPath: "position")
        fly.path = arc.path
        fly.duration = Self.leaving
        fly.timingFunction = CAMediaTimingFunction(controlPoints: 0.55, 0, 0.8, 0.3)
        fly.fillMode = .forwards
        fly.isRemovedOnCompletion = false
        layer.add(fly, forKey: "fly")
        let lean = CABasicAnimation(keyPath: "transform.rotation.z")
        lean.fromValue = 0
        lean.toValue = -arc.lean
        lean.duration = Self.leaving
        layer.add(lean, forKey: "lean")
        let dim = CAKeyframeAnimation(keyPath: "opacity")
        dim.values = [1, 1, 0]
        dim.keyTimes = [0, 0.35, 1]
        dim.duration = Self.leaving
        dim.fillMode = .backwards
        layer.add(dim, forKey: "fade")
        return Self.leaving
    }

    private func fade(from: Float, to: Float, duration: CFTimeInterval) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.fillMode = .backwards
        layer.add(fade, forKey: "fade")
    }

    /// Just past the screen edge nearest `point`, straight out from it.
    private func edge(near point: CGPoint) -> CGPoint {
        let out = Self.size * 1.5
        let gaps = [
            (point.x - screen.minX, CGPoint(x: screen.minX - out, y: point.y)),
            (screen.maxX - point.x, CGPoint(x: screen.maxX + out, y: point.y)),
            (point.y - screen.minY, CGPoint(x: point.x, y: screen.minY - out)),
            (screen.maxY - point.y, CGPoint(x: point.x, y: screen.maxY + out)),
        ]
        return gaps.min { $0.0 < $1.0 }!.1
    }

    /// A gentle arc from `from` to `to`, bowed a fifth of its length to one side, and how far the arrow leans into it.
    private static func arc(from: CGPoint, to: CGPoint) -> (path: CGPath, lean: CGFloat) {
        let dx = to.x - from.x, dy = to.y - from.y
        let bow: CGFloat = 0.22
        let control = CGPoint(x: (from.x + to.x) / 2 - dy * bow, y: (from.y + to.y) / 2 + dx * bow)
        let path = CGMutablePath()
        path.move(to: from)
        path.addQuadCurve(to: to, control: control)
        // Leaning a little the way the arc turns.
        return (path, dx >= 0 ? -0.32 : 0.32)
    }
}

private extension NSAttributedString {
    func wrappedSize(maxWidth: CGFloat) -> CGSize {
        let rect = boundingRect(
            with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return CGSize(width: min(maxWidth, ceil(rect.width) + 2), height: ceil(rect.height))
    }
}

@MainActor
private func quickCuaActionButton(_ action: QuickCuaAction, palette: QuickCuaPalette, scale: CGFloat) -> CALayer {
    let primary = action.primary == true
    let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    let text = NSAttributedString(string: action.label, attributes: [
        .font: font, .foregroundColor: primary ? palette.buttonGlyph : palette.text,
    ])
    let button = CALayer()
    button.bounds.size = CGSize(width: ceil(text.size().width) + 24, height: 26)
    button.cornerRadius = 13
    button.cornerCurve = .continuous
    button.backgroundColor = (primary ? palette.button : palette.surface).cgColor
    button.borderWidth = 0.5
    button.borderColor = (primary ? NSColor.clear : palette.border).cgColor
    let label = CATextLayer()
    label.string = text
    label.contentsScale = scale
    label.alignmentMode = .center
    let height = ceil(font.ascender - font.descender)
    label.frame = CGRect(x: 0, y: ((26 - height) / 2).rounded(), width: button.bounds.width, height: height)
    button.addSublayer(label)
    return button
}

/// A step opens its Task when clicked. The icon stays beside the first line.
@MainActor
final class QuickCuaBubble {
    static let minimumHeight: CGFloat = 32
    static let maximumWidth: CGFloat = 380

    let layer = CALayer()
    private let icon = SymbolLayer()
    private let spinner = CAShapeLayer()
    private let label = CATextLayer()
    private(set) var step: QuickCuaStep
    private var copied: String?
    private var cancelCopy: (() -> Void)?

    func showCopied(_ message: String, schedule: QuickCuaController.Schedule, redraw: @escaping @MainActor () -> Void) {
        cancelCopy?()
        copied = message
        redraw()
        cancelCopy = schedule(1.2) { [weak self] in
            guard let self else { return }
            self.copied = nil
            self.cancelCopy = nil
            redraw()
        }
    }

    private var buttons: [(QuickCuaAction.ID, CALayer)] = []

    func action(at point: CGPoint) -> QuickCuaAction.ID? {
        buttons.first { $0.1.frame.contains(point) }?.0
    }

    init(_ step: QuickCuaStep, actions: [QuickCuaAction] = [], palette: QuickCuaPalette, scale: CGFloat) {
        self.step = step
        layer.addSublayer(icon)
        layer.addSublayer(spinner)
        layer.addSublayer(label)
        spinner.fillColor = nil
        spinner.lineWidth = 1.6
        spinner.lineCap = .round
        spinner.strokeEnd = 0.7
        label.isWrapped = true
        label.truncationMode = .none
        label.contentsScale = scale
        show(step, actions: actions, palette: palette, scale: scale)
    }

    var height: CGFloat { layer.bounds.height }

    func show(_ step: QuickCuaStep, actions: [QuickCuaAction] = [], palette: QuickCuaPalette, scale: CGFloat) {
        self.step = step
        palette.dress(layer, height: Self.minimumHeight)
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let string = NSAttributedString(string: step.state == .failed ? (copied ?? step.text) : step.text, attributes: [
            .font: font,
            .foregroundColor: step.state == .past ? palette.secondary : palette.text,
        ])
        let size = string.wrappedSize(maxWidth: Self.maximumWidth - 46)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let height = Self.minimumHeight + max(0, size.height - lineHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (_, button) in buttons { button.removeFromSuperlayer() }
        buttons.removeAll()
        let width = actions.isEmpty ? 46 + size.width : Self.maximumWidth
        var x = width - 12
        var y: CGFloat = 10
        for action in actions {
            let button = quickCuaActionButton(action, palette: palette, scale: scale)
            if x - button.bounds.width < 12 {
                y += button.bounds.height + 8
                x = width - 12
            }
            x -= button.bounds.width
            button.frame.origin = CGPoint(x: x, y: y)
            layer.addSublayer(button)
            buttons.append((action.id, button))
            x -= 8
        }
        let extra = actions.isEmpty ? 0 : y + 26
        layer.bounds = CGRect(x: 0, y: 0, width: width, height: height + extra)
        label.frame = CGRect(x: 36, y: extra + (height - size.height) / 2, width: size.width, height: size.height)
        // The panel's unflipped layers count up from the bottom.
        let firstLine = label.frame.maxY - min(lineHeight, size.height) / 2
        let iconFrame = CGRect(x: 12, y: (firstLine - 8).rounded(), width: 16, height: 16)
        icon.frame = iconFrame
        spinner.frame = iconFrame.insetBy(dx: 1.5, dy: 1.5)
        spinner.path = CGPath(ellipseIn: spinner.bounds, transform: nil)
        spinner.strokeColor = palette.secondary.cgColor
        spinner.isHidden = step.state != .working
        icon.isHidden = step.state == .working
        switch step.state {
        case .working: Self.spin(spinner)
        case .past: icon.set("checkmark", size: 11, color: palette.secondary, scale: scale)
        case .done: icon.set("checkmark.circle.fill", size: 14, color: .systemGreen, scale: scale)
        case .failed: icon.set("exclamationmark.circle.fill", size: 14, color: .systemOrange, scale: scale)
        case .stopped: icon.set("stop.circle.fill", size: 14, color: palette.secondary, scale: scale)
        }
        label.string = string
        label.contentsScale = scale
        CATransaction.commit()
    }

    /// A spinner turns once a second, by Core Animation alone.
    static func spin(_ layer: CALayer) {
        guard layer.animation(forKey: "spin") == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        turn.duration = 1
        turn.repeatCount = .infinity
        layer.add(turn, forKey: "spin")
    }
}

/// Skydive's reply keeps its paragraphs as more words arrive.
@MainActor
final class QuickCuaSpeechView {
    static let maximumWidth: CGFloat = 440

    let layer = CALayer()
    private let label = CATextLayer()
    private var reply: String?
    private var palette: QuickCuaPalette?
    var height: CGFloat { layer.bounds.height }

    init() {
        label.isWrapped = true
        label.truncationMode = .none
        layer.addSublayer(label)
    }

    func show(_ speech: String, palette: QuickCuaPalette, scale: CGFloat) {
        // Microphone levels can change without a new reply.
        guard reply != speech || self.palette != palette || label.contentsScale != scale else { return }
        reply = speech
        self.palette = palette
        let words = NSAttributedString(string: speech, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: palette.text,
        ])
        let size = words.wrappedSize(maxWidth: Self.maximumWidth - 24)
        palette.dress(layer, height: 28)
        layer.bounds = CGRect(x: 0, y: 0, width: size.width + 24, height: size.height + 20)
        label.contentsScale = scale
        label.string = words
        label.frame = layer.bounds.insetBy(dx: 12, dy: 10)
    }
}

/// Skydive's confirmation card above the listening capsule: title, countdown, action summary, thin progress track,
/// and Cancel / Continue buttons. Reuses `QuickCuaPalette.dress` for matching surface, hairline border, and shadow.
@MainActor
final class QuickCuaConfirmView {
    static let width: CGFloat = 328
    static let height: CGFloat = 114

    let layer = CALayer()
    private let dot = CALayer()
    private let titleLabel = CATextLayer()
    private let timerLabel = CATextLayer()
    private let actionLabel = CATextLayer()
    private let actionPort = CALayer()
    private var offset: CGFloat = 0

    func scroll(at point: CGPoint, by delta: CGFloat) -> Bool {
        guard actionPort.frame.contains(point), actionLabel.bounds.height > actionPort.bounds.height else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        offset = min(max(0, offset - delta), actionLabel.bounds.height - actionPort.bounds.height)
        actionLabel.frame.origin.y = actionPort.bounds.height - actionLabel.bounds.height + offset
        CATransaction.commit()
        return true
    }
    private let track = CALayer()
    private let fill = CALayer()
    private let cancelBg = CALayer()
    private let cancelLabel = CATextLayer()
    private let continueBg = CALayer()
    private let continueLabel = CATextLayer()

    private(set) var confirm: QuickCuaConfirm
    private(set) var cancelFrame: CGRect = .zero
    private(set) var continueFrame: CGRect = .zero

    init(_ confirm: QuickCuaConfirm, strings: QuickCuaStrings, palette: QuickCuaPalette, scale: CGFloat) {
        self.confirm = confirm
        dot.cornerRadius = 3.5
        dot.backgroundColor = NSColor.systemOrange.cgColor
        titleLabel.truncationMode = .end
        timerLabel.alignmentMode = .right
        actionLabel.isWrapped = true
        actionLabel.truncationMode = .none
        actionPort.masksToBounds = true
        actionPort.addSublayer(actionLabel)
        track.cornerRadius = 1.5
        fill.cornerRadius = 1.5
        for bg in [cancelBg, continueBg] {
            bg.cornerRadius = 13
            bg.cornerCurve = .continuous
            bg.borderWidth = 0.5
        }
        cancelLabel.alignmentMode = .center
        continueLabel.alignmentMode = .center
        for child: CALayer in [dot, titleLabel, timerLabel, actionPort, track, cancelBg, continueBg] {
            layer.addSublayer(child)
        }
        track.addSublayer(fill)
        cancelBg.addSublayer(cancelLabel)
        continueBg.addSublayer(continueLabel)
        show(confirm, strings: strings, palette: palette, scale: scale)
    }

    func show(_ confirm: QuickCuaConfirm, strings: QuickCuaStrings, palette: QuickCuaPalette, scale: CGFloat) {
        if self.confirm.id != confirm.id { offset = 0 }
        self.confirm = confirm
        palette.dress(layer, height: 32)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.bounds = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        layer.cornerRadius = 16

        let pad: CGFloat = 14
        let innerW = Self.width - pad * 2
        let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let timerFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let actionFont = NSFont.systemFont(ofSize: 13, weight: .regular)
        let btnFont = NSFont.systemFont(ofSize: 12, weight: .medium)

        // Header row (top, macOS bottom-up coordinates)
        dot.frame = CGRect(x: pad, y: Self.height - 23, width: 7, height: 7)
        titleLabel.contentsScale = scale
        titleLabel.string = NSAttributedString(string: strings.confirmTitle, attributes: [
            .font: titleFont,
            .foregroundColor: palette.text,
        ])
        titleLabel.frame = CGRect(x: pad + 13, y: Self.height - 27, width: innerW - 60, height: 16)

        timerLabel.contentsScale = scale
        timerLabel.string = NSAttributedString(string: "\(confirm.seconds)s", attributes: [
            .font: timerFont,
            .foregroundColor: palette.secondary,
        ])
        timerLabel.frame = CGRect(x: Self.width - pad - 44, y: Self.height - 27, width: 44, height: 16)

        // Action text
        actionLabel.contentsScale = scale
        actionLabel.string = NSAttributedString(string: confirm.action, attributes: [
            .font: actionFont,
            .foregroundColor: palette.text,
        ])
        actionPort.frame = CGRect(x: pad, y: 52, width: innerW, height: 32)
        let textHeight = max(32, (actionLabel.string as? NSAttributedString)?.wrappedSize(maxWidth: innerW).height ?? 0)
        offset = min(offset, textHeight - 32)
        actionLabel.frame = CGRect(x: 0, y: 32 - textHeight + offset, width: innerW, height: textHeight)

        // Thin progress track
        track.backgroundColor = palette.border.cgColor
        track.frame = CGRect(x: pad, y: 44, width: innerW, height: 3)
        let pct = CGFloat(min(max(confirm.fraction, 0), 1))
        fill.backgroundColor = palette.button.cgColor
        fill.frame = CGRect(x: 0, y: 0, width: (innerW * pct).rounded(), height: 3)

        // Buttons (bottom-right)
        let btnH: CGFloat = 26
        let contStr = NSAttributedString(string: strings.confirmContinue, attributes: [
            .font: btnFont,
            .foregroundColor: palette.buttonGlyph,
        ])
        let cancelStr = NSAttributedString(string: strings.confirmCancel, attributes: [
            .font: btnFont,
            .foregroundColor: palette.text,
        ])
        let contW = max(contStr.size().width.rounded(.up) + 24, 68)
        let cancelW = max(cancelStr.size().width.rounded(.up) + 24, 64)
        let btnY: CGFloat = 10
        continueFrame = CGRect(x: Self.width - pad - contW, y: btnY, width: contW, height: btnH)
        cancelFrame = CGRect(x: continueFrame.minX - 8 - cancelW, y: btnY, width: cancelW, height: btnH)

        continueBg.frame = continueFrame
        continueBg.backgroundColor = palette.button.cgColor
        continueBg.borderColor = NSColor.clear.cgColor
        let btnTextH = (btnFont.ascender - btnFont.descender).rounded(.up)
        continueLabel.contentsScale = scale
        continueLabel.string = contStr
        continueLabel.frame = CGRect(x: 0, y: ((btnH - btnTextH) / 2).rounded(), width: contW, height: btnTextH)

        cancelBg.frame = cancelFrame
        cancelBg.backgroundColor = palette.surface.cgColor
        cancelBg.borderColor = palette.border.cgColor
        cancelLabel.contentsScale = scale
        cancelLabel.string = cancelStr
        cancelLabel.frame = CGRect(x: 0, y: ((btnH - btnTextH) / 2).rounded(), width: cancelW, height: btnTextH)

        CATransaction.commit()
    }
}

/// The overlay's window: non-activating, and it never takes the keyboard,
/// so the app in front keeps both. Its layers may sample what is behind it
/// (the capsule's frost). It asks screen captures to leave it out
/// (`sharingType`); a capture of the whole display may still show it.
///
/// While it shows, Esc everywhere is its own (`watch`).
class QuickCuaPanel: NSPanel {
    var onClick: ((CGPoint) -> Void)?
    var onScroll: ((CGFloat) -> Void)?
    var onEscape: (() -> Void)?
    var onEmergencyStop: (() -> Void)?
    private var skydiveHotKey = false
    private lazy var escape = EscapeKey { [weak self] in
        guard let self else { return }
        if skydiveHotKey { onEmergencyStop?() } else { onEscape?() }
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        sharingType = .none
        let view = ClickView()
        view.wantsLayer = true
        view.panel = self
        contentView = view
        CoreAnimationPrivate.hostLayersInWindowServer(self)
    }

    var wantsKeys = false
    var localKey: ((UInt16) -> Bool)?
    override var canBecomeKey: Bool { wantsKeys }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, isKeyWindow, wantsKeys,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           (firstResponder as? NSTextView)?.hasMarkedText() != true,
           localKey?(event.keyCode) == true { return }
        super.sendEvent(event)
    }
    override var canBecomeMain: Bool { false }

    /// Comma's pointer's own window, over a whole screen: it takes no clicks. Made the first time it shows.
    private(set) var pointerWindow: NSPanel?

    private static func makePointerWindow() -> NSPanel {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.animationBehavior = .none
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        let view = NSView()
        view.wantsLayer = true
        window.contentView = view
        CoreAnimationPrivate.hostLayersInWindowServer(window)
        return window
    }

    /// Where the person's pointer is, and the frame of its screen.
    @MainActor
    var pointerPlace: (point: CGPoint, screen: CGRect) {
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        return (point, screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900))
    }

    /// Shows Comma's pointer `layer` in its window over `screen`, whose coordinates the layer's position takes.
    @MainActor
    func showPointer(_ layer: CALayer, over screen: CGRect) {
        let window = pointerWindow ?? Self.makePointerWindow()
        pointerWindow = window
        window.setFrame(screen, display: false)
        if let content = window.contentView?.layer, layer.superlayer !== content {
            content.addSublayer(layer)
        }
        window.orderFrontRegardless()
    }

    /// Takes Comma's pointer's window off the screen, if there is one.
    @MainActor
    func hidePointer() {
        pointerWindow?.orderOut(nil)
    }

    /// Emergency stop hot key (bare Esc normally, Ctrl+Option+End in Skydive mode), which needs no permission.
    @MainActor
    func watch(skydive: Bool = false) {
        skydiveHotKey = skydive
        _ = escape.register(skydive: skydive)
    }

    @MainActor
    func unwatch() {
        unwatchEscape()
    }

    /// Esc is the app in front's again.
    @MainActor
    func unwatchEscape() {
        escape.unregister()
    }

    /// Clicks on the overlay, in the content view's coordinates.
    private final class ClickView: NSView {
        weak var panel: QuickCuaPanel?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func scrollWheel(with event: NSEvent) {
            panel?.onScroll?(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 16))
        }
        override func mouseDown(with event: NSEvent) {
            panel?.onClick?(convert(event.locationInWindow, from: nil))
        }
    }
}
