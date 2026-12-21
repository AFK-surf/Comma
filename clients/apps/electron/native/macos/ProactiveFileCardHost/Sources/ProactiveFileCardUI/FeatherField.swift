import AppKit
import Darwin
import ProactiveFileCardCore
import QuartzCore

/// The private Core Animation pieces the field is made of, as QuickChatHost's
/// NameDrop uses them: a backdrop layer that samples what is behind the
/// window, and its filters. Every access is by name, and each can be missing.
enum BackdropPrivate {
    /// Lets layers in `window` sample what other apps' windows show behind it.
    static func hostLayersInWindowServer(_ window: NSWindow) {
        set(window, "canHostLayersInWindowServer", true)
    }

    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias GetWindowEventMaskFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias SetWindowEventMaskFn = @convention(c) (Int32, UInt32, UInt32) -> Int32

    private nonisolated(unsafe) static let skyLight: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY
    )

    static let scrollWheelEventBit: UInt32 = 1 << UInt32(CGEventType.scrollWheel.rawValue)

    /// Reads the WindowServer event mask for `window` (`SLSGetWindowEventMask`).
    @MainActor
    static func windowEventMask(_ window: NSWindow) -> UInt32? {
        guard window.windowNumber > 0, let skyLight,
              let mainConnSym = dlsym(skyLight, "SLSMainConnectionID"),
              let getMaskSym = dlsym(skyLight, "SLSGetWindowEventMask")
        else { return nil }
        let mainConn = unsafeBitCast(mainConnSym, to: MainConnectionFn.self)
        let getMask = unsafeBitCast(getMaskSym, to: GetWindowEventMaskFn.self)
        var mask: UInt32 = 0
        guard getMask(mainConn(), UInt32(window.windowNumber), &mask) == 0 else { return nil }
        return mask
    }

    /// Clears `CGEventType.scrollWheel` from `window`'s WindowServer event mask so scroll-wheel
    /// events traverse natively to the window beneath without capture or Accessibility permission,
    /// while clicks and drags over interactive controls remain enabled.
    @MainActor
    @discardableResult
    static func maskOutScrollWheel(_ window: NSWindow) -> Bool {
        setScrollWheel(window, masked: true)
    }

    /// Puts `scrollWheel` back into the window's event mask (or takes it out), and says
    /// whether the window server now has it so.
    @MainActor
    static func setScrollWheel(_ window: NSWindow, masked: Bool) -> Bool {
        guard window.windowNumber > 0, let skyLight,
              let mainConnSym = dlsym(skyLight, "SLSMainConnectionID"),
              let getMaskSym = dlsym(skyLight, "SLSGetWindowEventMask"),
              let setMaskSym = dlsym(skyLight, "SLSSetWindowEventMask")
        else { return false }
        let mainConn = unsafeBitCast(mainConnSym, to: MainConnectionFn.self)
        let getMask = unsafeBitCast(getMaskSym, to: GetWindowEventMaskFn.self)
        let setMask = unsafeBitCast(setMaskSym, to: SetWindowEventMaskFn.self)
        let cid = mainConn()
        let wid = UInt32(window.windowNumber)
        var mask: UInt32 = 0
        guard getMask(cid, wid, &mask) == 0 else { return false }
        let next = masked ? mask & ~scrollWheelEventBit : mask | scrollWheelEventBit
        guard setMask(cid, wid, next) == 0 else { return false }
        var verified: UInt32 = 0
        guard getMask(cid, wid, &verified) == 0 else { return false }
        return masked ? (verified & scrollWheelEventBit) == 0 : (verified & scrollWheelEventBit) != 0
    }

    /// A layer showing the window server's content behind it, through its filters.
    static func backdropLayer() -> CALayer? {
        guard let type = NSClassFromString("CABackdropLayer") as? CALayer.Type else { return nil }
        let layer = type.init()
        set(layer, "groupName", UUID().uuidString)
        set(layer, "windowServerAware", true)
        set(layer, "allowsGroupBlending", true)
        return layer
    }

    static func filter(_ type: String, _ values: [String: Any] = [:]) -> NSObject? {
        guard let filterClass = NSClassFromString("CAFilter"),
              let filter = (filterClass as AnyObject)
                .perform(NSSelectorFromString("filterWithType:"), with: type)?
                .takeUnretainedValue() as? NSObject
        else { return nil }
        for (key, value) in values { filter.setValue(value, forKey: key) }
        return filter
    }

    /// `colorMatrix` with a 4×5 matrix: rows R, G, B, A; columns R, G, B, A and bias.
    static func colorMatrix(_ matrix: [Float]) -> NSObject? {
        guard matrix.count == 20, let filter = filter("colorMatrix") else { return nil }
        let value = matrix.withUnsafeBytes { raw in
            raw.baseAddress.map { NSValue(bytes: $0, objCType: "{CAColorMatrix=ffffffffffffffffffff}") }
        }
        guard let value else { return nil }
        filter.setValue(value, forKey: "inputColorMatrix")
        return filter
    }

    private static func set(_ object: NSObject, _ key: String, _ value: Any) {
        let setter = NSSelectorFromString("set\(key.prefix(1).uppercased())\(key.dropFirst()):")
        guard object.responds(to: setter) else { return }
        object.setValue(value, forKey: key)
    }
}

/// What carries the content: the screen behind it, blurred, misted and pulled
/// toward the appearance's side (`backdrop`), or, where blur is unavailable or
/// the person asked for less transparency or more contrast, an opaque plate
/// with a clear edge (`plate`). Never anything in between.
package enum FieldStyle: Equatable {
    case backdrop
    case plate
}

/// How the field treats what is behind it, for one appearance.
package struct FieldTone: Equatable {
    /// Light: the luminance under the words never falls below this (dark:
    /// never rises above it). Applied as a luminosity only, so the colors
    /// behind keep their hue and saturation; a page of the appearance's own
    /// side (lighter than the floor, or darker than the ceiling) is left as it is.
    package let limit: Double
    package let dark: Bool
    /// The plate's color (sRGB), where the field cannot blur.
    let plate: (red: Double, green: Double, blue: Double)
    /// The mist over the blur: a neutral grey (sRGB) at this opacity at its
    /// fullest. Light: a white page under it reads #EFEFF0, 16/255 darker;
    /// dark: a #1C1C1E page reads 15/255 lighter.
    let tint: (red: Double, green: Double, blue: Double)
    let tintOpacity: Float
    /// Light multiplies, so a sky or a photo only darkens a little and keeps
    /// its hue and saturation, where an ordinary blend would grey it; dark
    /// lays the grey over as it is.
    var tintBlend: String? { dark ? nil : "multiplyBlendMode" }

    package static func == (lhs: FieldTone, rhs: FieldTone) -> Bool { lhs.limit == rhs.limit && lhs.dark == rhs.dark }

    static let light = FieldTone(
        limit: 0.6, dark: false, plate: (1, 1, 1), tint: (0.82, 0.82, 0.83), tintOpacity: 0.34
    )
    static let dark = FieldTone(
        limit: 0.35, dark: true, plate: (0.11, 0.11, 0.118), tint: (0.3, 0.3, 0.32), tintOpacity: 0.32
    )

    package static func of(dark: Bool) -> FieldTone { dark ? .dark : .light }

    /// What the field makes of luminance `x` (0…1) under the words.
    func map(_ x: Double) -> Double { dark ? min(x, limit) : max(x, limit) }

    /// `luminanceMap`'s gradient: luminance in, luminance out, 256 steps.
    var luminanceRamp: CGImage? {
        var bytes = [UInt8](repeating: 255, count: 256 * 4)
        for index in 0..<256 {
            let value = UInt8((map(Double(index) / 255) * 255).rounded())
            bytes[index * 4] = value
            bytes[index * 4 + 1] = value
            bytes[index * 4 + 2] = value
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: 256, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 256 * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    var plateColor: CGColor {
        CGColor(srgbRed: plate.red, green: plate.green, blue: plate.blue, alpha: 1)
    }

    var tintColor: CGColor {
        CGColor(srgbRed: tint.red, green: tint.green, blue: tint.blue, alpha: 1)
    }

    /// The plate's edge: a clear line against what is behind.
    var plateEdge: CGColor {
        dark ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28) : CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24)
    }
}

/// The field's geometry, in points of the panel (top-left origin).
///
/// The blur spreads from a capsule along the content's middle (a stadium:
/// its ends are half circles of the content's half height), so every line of
/// equal strength is rounded, never a rectangle, and fades on one smooth (C²)
/// curve over 36pt to the sides and away from the message box. Toward the box
/// it fades over 20pt and ends 2pt short of it (CardPlacementSolver.gap is
/// 10): the words being typed are never blurred.
///
/// The blur layer's own alpha and a neutral mist fade on the same capsule and
/// curve, unsquared, so the mist holds the blur's outer band, both are gone at
/// the same edge, and the blur's first step is never a visible line. The luminance
/// pull is a narrow halo that hugs only the words, the action and the ×
/// (the file needs none: it is opaque).
package enum FieldMetrics {
    /// `variableBlur`'s radius at full strength, in points.
    static let blurRadius: CGFloat = 12
    /// How far the field reaches past the content, to the sides and away
    /// from the message box.
    static let apron: CGFloat = 36
    /// Toward the message box.
    static let nearApron: CGFloat = 8
    /// On the box's side the blur starts to fade this far inside the content,
    /// so its fade there is 20pt long; the halo, which must stay whole under
    /// the words, from their baseline (8pt), over 16pt.
    static let coreInset: CGFloat = 12
    static let haloInset: CGFloat = 8
    /// The blur is gone by this share of the apron.
    static let blurReach: CGFloat = 1
    /// The halo around the words: how far it reaches (a σ of about 9pt),
    /// within the field.
    static let haloReach: CGFloat = 28
    /// The plate (Reduce Transparency, Increase Contrast): opaque, with an edge.
    static let plateOpacity: Float = 1
    static let platePadding = CGSize(width: 10, height: 4)
    static let plateRadius: CGFloat = 14

    package enum Mask {
        /// Where and how much `variableBlur` blurs (its `inputMaskImage`).
        case blur
        /// The blur layer's own alpha: in from nothing over the whole apron.
        case edge
        /// Where the luminance pull shows.
        case halo
        /// How much of the mist shows.
        case tint
    }

    /// Room around the content, in the panel's top-left terms.
    package static func insets(opensUpward: Bool) -> NSEdgeInsets {
        NSEdgeInsets(
            top: opensUpward ? apron : nearApron,
            left: apron,
            bottom: opensUpward ? nearApron : apron,
            right: apron
        )
    }

    package static func size(content: CGSize, insets: NSEdgeInsets) -> CGSize {
        CGSize(width: content.width + insets.left + insets.right, height: content.height + insets.top + insets.bottom)
    }

    /// Where the words, the action and the × are, in content points: the
    /// halo's core. `textX` is where the words start.
    package struct Words: Equatable {
        package var textX: CGFloat
        package var width: CGFloat
        package init(textX: CGFloat, width: CGFloat) {
            self.textX = textX
            self.width = width
        }
    }

    /// A mask's strength at a point of the field (points, top-left origin).
    static func strength(
        _ mask: Mask, atX x: CGFloat, y: CGFloat, content: CGSize, words: Words, opensUpward: Bool
    ) -> Double {
        let insets = insets(opensUpward: opensUpward)
        let origin = CGPoint(x: insets.left, y: insets.top)
        // Toward the box: a fade from inside the content to the field's edge.
        let inset = mask == .halo ? haloInset : coreInset
        let towardBox = opensUpward
            ? y - (origin.y + content.height - inset)
            : (origin.y + inset) - y
        let boxSide = 1 - ramp(Double(towardBox / (inset + nearApron)))
        switch mask {
        case .blur, .edge, .tint:
            // Distance from the content's capsule: its spine runs along the
            // middle, a half height in from each end.
            let radius = content.height / 2
            let midY = origin.y + radius
            let spineX = min(max(x, origin.x + radius), origin.x + content.width - radius)
            let d = max(hypot(x - spineX, y - midY) - radius, 0)
            if mask == .edge {
                // The blur layer fades in over the whole apron, on the mist's curve.
                // `variableBlur` does not start from nothing where its mask is faint: it
                // steps to a first, visible radius, which showed as a line where this
                // alpha used to jump to 1 in the last fifth. Faded in this way, that
                // step is never seen: what is under the edge goes soft by degrees.
                return (1 - ramp(Double(d / apron))) * (towardBox > 0 ? boxSide : 1)
            }
            if mask == .tint {
                return (1 - ramp(Double(d / apron))) * (towardBox > 0 ? boxSide : 1)
            }
            // Squared: the blur sets in slowly at its outer edge, so a word
            // there is never half sharp and half blurred.
            let fade = 1 - ramp(Double(d / (apron * blurReach)))
            return fade * fade * (towardBox > 0 ? boxSide : 1)
        case .halo:
            // A rounded box around the words, the action and the ×.
            let core = CGRect(
                x: origin.x + words.textX - 2, y: origin.y + 5,
                width: words.width - words.textX + 4, height: content.height - 10
            )
            let corner: CGFloat = 10
            let dx = max(core.minX + corner - x, x - (core.maxX - corner), 0)
            let dy = max(core.minY + corner - y, y - (core.maxY - corner), 0)
            let d = max(hypot(dx, dy) - corner, 0)
            return (1 - ramp(Double(d / haloReach))) * (towardBox > 0 ? boxSide : 1)
        }
    }

    /// 0 → 1 on a C² curve with a straight middle: its slope eases in and
    /// out smoothly (zero at both ends) and never exceeds 4/3.
    static func ramp(_ t: Double) -> Double {
        let a = 0.25
        let peak = 1 / (1 - a)
        // The slope rises as a smoothstep over the first `a`, holds, and falls
        // the same way; the integral of smoothstep is x³ - x⁴/2.
        func rise(_ x: Double) -> Double { x * x * x - x * x * x * x / 2 }
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        if t < a { return peak * a * rise(t / a) }
        if t > 1 - a { return 1 - peak * a * rise((1 - t) / a) }
        return peak * (a / 2 + (t - a))
    }

    /// A mask as an image, `scale` pixels a point: white with that alpha,
    /// premultiplied, as NameDrop's masks.
    package static func mask(
        _ mask: Mask, content: CGSize, words: Words, opensUpward: Bool, scale: CGFloat
    ) -> CGImage? {
        let size = size(content: content, insets: insets(opensUpward: opensUpward))
        let width = Int((size.width * scale).rounded(.up))
        let height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            let y = (CGFloat(row) + 0.5) / scale
            for column in 0..<width {
                let x = (CGFloat(column) + 0.5) / scale
                let strength = strength(mask, atX: x, y: y, content: content, words: words, opensUpward: opensUpward)
                let value = UInt8((strength * 255).rounded())
                let offset = (row * width + column) * 4
                bytes[offset] = value
                bytes[offset + 1] = value
                bytes[offset + 2] = value
                bytes[offset + 3] = value
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// The masks for one content size, layout of its words, and side.
    package struct Masks {
        let blur: CGImage?
        let edge: CGImage?
        let halo: CGImage?
        let tint: CGImage?

        /// Masks drawn elsewhere, for another shape of content (ProposalField).
        package init(blur: CGImage?, edge: CGImage?, halo: CGImage?, tint: CGImage?) {
            self.blur = blur
            self.edge = edge
            self.halo = halo
            self.tint = tint
        }

        package init(content: CGSize, words: Words, opensUpward: Bool, scale: CGFloat) {
            blur = FieldMetrics.mask(.blur, content: content, words: words, opensUpward: opensUpward, scale: scale)
            edge = FieldMetrics.mask(.edge, content: content, words: words, opensUpward: opensUpward, scale: scale)
            halo = FieldMetrics.mask(.halo, content: content, words: words, opensUpward: opensUpward, scale: scale)
            tint = FieldMetrics.mask(.tint, content: content, words: words, opensUpward: opensUpward, scale: scale)
        }
    }
}

/// The field as Core Animation layers. The panel shows them over the screen;
/// the snapshots render the very same layers over a drawn scene (CARenderer).
///
/// Two backdrop layers in a transform layer (which does not flatten them, so
/// the second can blend with the first, as NameDrop's lights do): the first
/// blurs what is behind through the blur mask, keeping its colors; the
/// second samples the first, limits its luminance (the blend's own, through
/// `colorMatrix`) with `luminanceMap` and lays only that luminance over it
/// (`luminosityBlendMode`), through the halo mask. Between them, a plain
/// layer of neutral grey shows through the mist mask, so the pull holds the
/// words' contrast over the mist too. Entering and leaving are one Core
/// Animation timeline: the blur's radius, the pull, the three layers' alpha
/// (or the plate's) and the content's opacity move together, from wherever
/// they are on screen.
@MainActor
package final class FieldLayers {
    /// Every channel the luminance as `luminosityBlendMode` weighs it
    /// (0.3 R + 0.59 G + 0.11 B). `luminanceMap` reads Rec. 709 luma instead,
    /// so fed the screen itself, even an identity map would shift colors by
    /// their hue (green +16/255, red −14/255); fed this grey, the pull leaves
    /// every color exactly as it is wherever no lift is needed.
    static let blendLuminance: [Float] = [
        0.3, 0.59, 0.11, 0, 0,
        0.3, 0.59, 0.11, 0, 0,
        0.3, 0.59, 0.11, 0, 0,
        0, 0, 0, 1, 0,
    ]
    package let root: CALayer = CATransformLayer()
    package let style: FieldStyle
    private let blur: CALayer?
    private let blurAlpha = CALayer()
    private let pull: CALayer?
    private let pullAlpha = CALayer()
    private let tint: CALayer?
    private let tintAlpha = CALayer()
    private let plate = CALayer()
    private var tone = FieldTone.light
    private var masks: FieldMetrics.Masks?
    private var plateFrame = CGRect.zero
    private(set) var presented = false
    /// Snapshots keep their animations after they end, to draw any frame.
    package var keepsFinishedAnimations = false

    /// - Parameter style: `.plate` when the person asked for less transparency
    ///   or more contrast; `.backdrop` falls back to it when the window server's
    ///   backdrop or its filters are missing.
    package init(style requested: FieldStyle) {
        root.anchorPoint = .zero
        let blur = requested == .backdrop ? BackdropPrivate.backdropLayer() : nil
        let pull = requested == .backdrop ? BackdropPrivate.backdropLayer() : nil
        let filtersExist = BackdropPrivate.filter("variableBlur") != nil
            && BackdropPrivate.filter("luminanceMap") != nil
        if let blur, let pull, filtersExist {
            self.blur = blur
            self.pull = pull
            style = .backdrop
            // A pixel per pixel: where the blur has faded out, the field shows
            // the screen exactly as it is, so its outer band cannot be seen.
            for layer in [blur, pull] {
                layer.setValue(1.0, forKey: "scale")
            }
            blur.mask = blurAlpha
            pull.mask = pullAlpha
            // Only the luminance: the hue and saturation stay the blurred screen's.
            pull.compositingFilter = "luminosityBlendMode"
            let tint = CALayer()
            tint.mask = tintAlpha
            self.tint = tint
            root.addSublayer(blur)
            root.addSublayer(tint)
            root.addSublayer(pull)
        } else {
            self.blur = nil
            self.pull = nil
            self.tint = nil
            style = .plate
            plate.borderWidth = 1
            plate.cornerCurve = .continuous
            root.addSublayer(plate)
        }
        apply(presented: false)
    }

    /// Sizes the field and gives it its masks and tone, keeping whether it is
    /// shown. `content` is the content's frame in the field.
    package func configure(size: CGSize, content: CGRect, masks: FieldMetrics.Masks, tone: FieldTone) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.bounds = CGRect(origin: .zero, size: size)
        for layer in [blur, blurAlpha, pull, pullAlpha, tint, tintAlpha].compactMap({ $0 }) {
            layer.frame = root.bounds
        }
        // The plate sits behind the content alone, a little larger than it.
        // Layer frames count y up, the field's from the top.
        let padded = content.insetBy(dx: -FieldMetrics.platePadding.width, dy: -FieldMetrics.platePadding.height)
        plate.frame = CGRect(x: padded.minX, y: size.height - padded.maxY, width: padded.width, height: padded.height)
        plate.cornerRadius = FieldMetrics.plateRadius
        let changed = masks.blur !== self.masks?.blur || masks.halo !== self.masks?.halo
            || masks.edge !== self.masks?.edge || masks.tint !== self.masks?.tint || tone != self.tone
        if changed {
            self.masks = masks
            self.tone = tone
            blurAlpha.contents = masks.edge
            pullAlpha.contents = masks.halo
            tintAlpha.contents = masks.tint
            tint?.backgroundColor = tone.tintColor
            tint?.compositingFilter = tone.tintBlend
            // A new appearance while shown: its mist at once.
            if presented, tint?.animation(forKey: "opacity") == nil { tint?.opacity = tone.tintOpacity }
            plate.backgroundColor = tone.plateColor
            plate.borderColor = tone.plateEdge
            blur?.filters = [
                BackdropPrivate.filter("variableBlur", [
                    "inputRadius": presented ? FieldMetrics.blurRadius : 0,
                    "inputMaskImage": masks.blur as Any,
                    "inputNormalizeEdges": true,
                ]),
            ].compactMap { $0 }
            pull?.filters = [
                BackdropPrivate.colorMatrix(Self.blendLuminance),
                BackdropPrivate.filter("luminanceMap", [
                    "inputColorMap": tone.luminanceRamp as Any,
                    "inputAmount": presented ? 1.0 : 0.0,
                ]),
            ].compactMap { $0 }
        }
        CATransaction.commit()
    }

    /// The values the field takes when shown or gone, by key path.
    private func targets(presented: Bool) -> [(CALayer, String, Any)] {
        if let blur, let pull, let tint {
            return [
                (blur, "opacity", Float(presented ? 1 : 0)),
                (blur, "filters.variableBlur.inputRadius", presented ? FieldMetrics.blurRadius : 0),
                (pull, "opacity", Float(presented ? 1 : 0)),
                (pull, "filters.luminanceMap.inputAmount", presented ? 1.0 : 0.0),
                (tint, "opacity", presented ? tone.tintOpacity : Float(0)),
            ]
        }
        return [(plate, "opacity", presented ? FieldMetrics.plateOpacity : Float(0))]
    }

    /// Shown or gone at once, the content with it.
    package func apply(presented: Bool, content: CALayer? = nil) {
        self.presented = presented
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var changes = targets(presented: presented)
        if let content { changes.append((content, "opacity", Float(presented ? 1 : 0))) }
        for (layer, keyPath, value) in changes {
            layer.removeAnimation(forKey: keyPath)
            layer.setValue(value, forKeyPath: keyPath)
        }
        CATransaction.commit()
    }

    /// Shown or gone along one curve, the content's opacity with it. Each value
    /// starts from where it is on screen, so an exit that interrupts an
    /// entrance (or the other way round) carries on without a jump.
    package func animate(
        presented: Bool, content: CALayer?, duration: Double,
        curve: (Double, Double, Double, Double), beginTime: CFTimeInterval? = nil,
        completion: (@MainActor () -> Void)? = nil
    ) {
        self.presented = presented
        var changes = targets(presented: presented)
        if let content { changes.append((content, "opacity", Float(presented ? 1 : 0))) }
        let timing = CAMediaTimingFunction(
            controlPoints: Float(curve.0), Float(curve.1), Float(curve.2), Float(curve.3)
        )
        let begin = beginTime ?? CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let completion {
            CATransaction.setCompletionBlock { MainActor.assumeIsolated(completion) }
        }
        for (layer, keyPath, value) in changes {
            // Mid-flight, from what is on screen; otherwise from the value it
            // was last set to (which may not be on screen yet).
            let inFlight = layer.animation(forKey: keyPath) != nil
            let from = (inFlight ? layer.presentation()?.value(forKeyPath: keyPath) : nil)
                ?? layer.value(forKeyPath: keyPath)
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = value
            animation.duration = duration
            animation.timingFunction = timing
            animation.beginTime = begin
            animation.fillMode = keepsFinishedAnimations ? .both : .backwards
            animation.isRemovedOnCompletion = !keepsFinishedAnimations
            layer.setValue(value, forKeyPath: keyPath)
            layer.add(animation, forKey: keyPath)
        }
        CATransaction.commit()
    }
}
