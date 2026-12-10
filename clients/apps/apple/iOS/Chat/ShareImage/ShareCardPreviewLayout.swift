import CoreGraphics
import Foundation

/// Where the system `UIActivityViewController` sits relative to the floating share card across iPhone, iPhone Duo,
/// and iPad postures.
enum ShareCardPopoverPlacement: Equatable, Sendable {
    /// Compact bottom sheet (candybar iPhone, iPhone Duo cover screen): card floats above the native `.pageSheet`.
    case compactSheet
    /// Regular-width split (iPhone Duo unfolded landscape / half-fold, iPad, Pro Max landscape): card sits cleanly in
    /// the leading panel (left of any hinge) and the system share popover anchors right of the hinge with zero overlap.
    case sideBySide(anchor: CGPoint)
    /// Regular-width portrait/narrow (iPhone Duo unfolded portrait / laptop 669×951, iPad Split View): card sits
    /// cleanly in the upper half above the horizontal hinge and the share popover anchors strictly below it.
    case stackedBelow(anchor: CGPoint)
    /// Regular-width compact-height fallback (e.g. tiny iPad Stage Manager window where no card preview fits): keeps a
    /// valid popover anchor so UIKit never throws a missing `sourceView` exception.
    case fallbackPopover(anchor: CGPoint)
}

/// The screen edge a share card comes out of.
enum ShareCardGenieEdge: Equatable, Sendable {
    case top
    case left
    case right
    case bottom
}

/// A share card's emergence geometry for the genie shader: the slit point on screen, how far the card is turned while
/// its top edge is in the slit, and which corner/point of the card acts as its rotation pivot (`(0, 0)` top-left on a
/// right-edge housing, `(1, 0)` top-right on a left-edge housing so the card swings downward without clipping the top).
struct ShareCardGeniePose: Equatable, Sendable {
    /// How far the card is turned in the slit, in radians clockwise on the screen (0 under a slit on the top edge).
    var angle: CGFloat
    /// The slit's middle in overlay coordinates.
    var slitPoint: CGPoint
    /// Normalized rotation pivot inside the card's bounds (`(0, 0)` = top-left, `(1, 0)` = top-right, `(0.5, 0.5)` = center).
    var pivotAnchor: CGPoint
}

/// Where the share card comes out of the screen and goes back into it: the Dynamic Island, the sensor housing an
/// iPhone Duo reports on one of its edges, or the top edge where the screen has neither.
struct ShareCardGenieSlit: Equatable, Sendable {
    /// The edge the card travels away from.
    var edge: ShareCardGenieEdge
    /// How far in from that edge the card starts to show, in points (the middle of the island or housing).
    var depth: CGFloat
    /// The middle of the slit along that edge, in overlay points (x for top and bottom, y for left and right).
    var center: CGFloat

    /// The card's emergence geometry for the genie shader: top-edge slits run straight down; side/bottom housings
    /// use curved diagonal suction directly between the housing and the card's resting frame.
    func pose(card: CGRect, in container: CGSize) -> ShareCardGeniePose {
        switch edge {
        case .top:
            return ShareCardGeniePose(
                angle: 0,
                slitPoint: CGPoint(x: center, y: depth),
                pivotAnchor: CGPoint(x: 0.5, y: 0)
            )
        case .right:
            return ShareCardGeniePose(
                angle: .pi / 2,
                slitPoint: CGPoint(x: container.width - depth, y: center),
                pivotAnchor: CGPoint(x: 0.5, y: 0)
            )
        case .left:
            return ShareCardGeniePose(
                angle: -.pi / 2,
                slitPoint: CGPoint(x: depth, y: center),
                pivotAnchor: CGPoint(x: 0.5, y: 0)
            )
        case .bottom:
            return ShareCardGeniePose(
                angle: .pi,
                slitPoint: CGPoint(x: center, y: container.height - depth),
                pivotAnchor: CGPoint(x: 0.5, y: 1)
            )
        }
    }

    /// The slit for a sensor housing at `occlusion` and a card that rests at `card`: the card travels straight away
    /// from the housing, across the screen where the housing is more to its side than above or below it, so the slit
    /// is on the edge behind the housing, at the housing's middle.
    static func housing(_ occlusion: CGRect, card: CGRect, in container: CGSize) -> ShareCardGenieSlit {
        let dx = card.midX - occlusion.midX
        let dy = card.midY - occlusion.midY
        if abs(dx) > abs(dy) {
            return dx > 0
                ? ShareCardGenieSlit(edge: .left, depth: max(0, occlusion.midX), center: occlusion.midY)
                : ShareCardGenieSlit(edge: .right, depth: max(0, container.width - occlusion.midX), center: occlusion.midY)
        }
        return dy >= 0
            ? ShareCardGenieSlit(edge: .top, depth: max(0, occlusion.midY), center: occlusion.midX)
            : ShareCardGenieSlit(edge: .bottom, depth: max(0, container.height - occlusion.midY), center: occlusion.midX)
    }
}

/// Pure layout calculation for the floating share-card preview above or beside the system share sheet across iPhone,
/// iPhone Duo (cover & unfolded postures, leading/trailing vertical bars, center hinge), and iPad.
/// Normal cards fit whole at a crisp width; tall cards keep a readable width and scroll vertically in place
/// inside a bounded rounded viewport so long images neither shrink into narrow ribbons nor get clipped off.
struct ShareCardPreviewLayout: Equatable, Sendable {
    /// Settled frame of the floating card viewport inside the full-screen overlay.
    let cardFrame: CGRect
    /// Full height of the card image rendered at `cardFrame.width`. Equals `cardFrame.height` when not scrollable.
    let contentHeight: CGFloat
    /// True when the card is taller than the preview stage at the minimum readable width and scrolls in place.
    let isScrollable: Bool
    /// Where the card comes out of the screen.
    let slit: ShareCardGenieSlit
    /// Width of the genie funnel neck at the slit.
    let neckWidth: CGFloat
    /// Corner radius of the floating card viewport.
    let cornerRadius: CGFloat
    /// Resting hardware Dynamic Island capsule rect in overlay points, or `nil` on iPhone Duo, iPad, and non-island layouts.
    let islandBaseRect: CGRect?
    /// Resting hardware camera housing rect on iPhone Duo in overlay points for circular pulse feedback, or `nil`.
    let housingBaseRect: CGRect?
    /// Where `UIActivityViewController` anchors relative to `cardFrame`.
    let popoverPlacement: ShareCardPopoverPlacement
    /// False in ultra-compact heights (such as small candybar landscape) where no clean preview fits above the sheet.
    let showsPreview: Bool

    /// Default estimate of the system `.medium` share sheet's top edge before UIKit lays it out.
    static func defaultSheetTop(containerHeight: CGFloat, safeAreaBottom: CGFloat) -> CGFloat {
        // Measured on iOS 27 portrait iPhones: UIActivityViewController inside `.pageSheet` at `.medium` rests at
        // ~47.8% down the screen (~418 pt on a 402×874 pt display).
        max(0, containerHeight * 0.478)
    }

    /// Hardware machine identifier (`iPhone19,2`, `iPhone17,1`, etc.) on both device and Simulator.
    static func currentModelIdentifier() -> String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !sim.isEmpty {
            return sim
        }
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
    }

    /// Resting Dynamic Island capsule width in points for a given iPhone model identifier.
    /// iPhone 18 Pro (`iPhone19,*`) uses the narrower ~94.7 pt pill; iPhone 14 Pro–17 Pro use ~125 pt.
    static func restingDynamicIslandWidth(modelIdentifier: String) -> CGFloat {
        if modelIdentifier.hasPrefix("iPhone"),
           let majorStr = modelIdentifier.dropFirst("iPhone".count).split(separator: ",").first,
           let major = Int(majorStr),
           major >= 19
        {
            return 94.67
        }
        return 125.0
    }

    /// Computes the floating preview layout for a rendered card of logical `cardSize`.
    /// - Parameters:
    ///   - containerSize: Full overlay bounds in points.
    ///   - safeAreaTop: Top safe-area inset in points (e.g. ~59–62 pt on Dynamic Island iPhones).
    ///   - safeAreaBottom: Bottom safe-area inset in points.
    ///   - safeAreaLeft: Leading safe-area inset in points (e.g. iPhone Duo leading vertical status/tab rail or landscape island).
    ///   - safeAreaRight: Trailing safe-area inset in points (e.g. iPhone Duo trailing vertical status/tab rail).
    ///   - isRegularWidth: True on iPhone Duo unfolded, iPad, and regular horizontal size class.
    ///   - isRegularHeight: True when `verticalSizeClass != .compact` (false on compact-height landscape phones where
    ///     UIKit expands sheets to full height and no side-by-side popover exists).
    ///   - hasVerticalBar: True when iPhone Duo is showing its vertical system status/tab column on a side edge.
    ///   - divisionRect: Optional reserved hinge division frame in overlay coordinates (vertical in Book/Half-fold,
    ///     horizontal in Laptop/Inner Portrait) reported by iPhone Duo on iOS 27.1+.
    ///   - occlusionRect: The sensor housing's frame in overlay coordinates, as an iPhone Duo reports it on iOS 27.1+
    ///     (the smallest `ReservedRegion.Kind.occlusion`; the status column around it is one too), or `nil`. The card
    ///     comes out of it instead of the top edge.
    ///   - sheetTopY: Measured top edge of the `.medium` share sheet, or `nil` to use the default estimate.
    ///   - cardSize: Logical size of the rendered `ShareCardImage` (typically `440 × H`).
    ///   - modelIdentifier: Optional hardware identifier override for deterministic layout testing.
    static func compute(
        containerSize: CGSize,
        safeAreaTop: CGFloat,
        safeAreaBottom: CGFloat,
        safeAreaLeft: CGFloat = 0,
        safeAreaRight: CGFloat = 0,
        isRegularWidth: Bool,
        isRegularHeight: Bool = true,
        hasVerticalBar: Bool = false,
        divisionRect: CGRect? = nil,
        occlusionRect: CGRect? = nil,
        sheetTopY: CGFloat?,
        cardSize: CGSize,
        modelIdentifier: String = ShareCardPreviewLayout.currentModelIdentifier()
    ) -> ShareCardPreviewLayout {
        let safeW = max(1, cardSize.width)
        let safeH = max(1, cardSize.height)
        let aspect = safeH / safeW

        let safeLeft = max(0, safeAreaLeft)
        let safeRight = max(0, safeAreaRight)
        let effectiveVerticalBar = hasVerticalBar || max(safeLeft, safeRight) >= 44
        let usableLeft = safeLeft
        let usableRight = max(usableLeft, containerSize.width - safeRight)
        let usableWidth = max(0, usableRight - usableLeft)

        // Regular-width popovers only exist when BOTH horizontal and vertical size classes are regular (`height >= 500`,
        // matching `ShellColumnLayout.minimumHeight`): iPad and unfolded iPhone Duo (669×951 / 951×669). On compact-
        // height landscape phones (including Pro Max 956×440 whose horizontal class is `.regular` while vertical is
        // `.compact`), UIKit presents a full-height centered sheet that would cover any floating preview, so let the
        // system share sheet stand alone cleanly.
        let effectiveRegularHeight = isRegularHeight && containerSize.height >= 500
        let isRegularPopover = isRegularWidth && effectiveRegularHeight

        guard effectiveRegularHeight else {
            return ShareCardPreviewLayout(
                cardFrame: .zero,
                contentHeight: 0,
                isScrollable: false,
                slit: ShareCardGenieSlit(edge: .top, depth: 0, center: containerSize.width * 0.5),
                neckWidth: 84,
                cornerRadius: 18,
                islandBaseRect: nil,
                housingBaseRect: nil,
                popoverPlacement: .compactSheet,
                showsPreview: false
            )
        }

        // Detect Dynamic Island in tall candybar iPhone portrait (aspect >= 1.8, e.g. 2.17 on iPhone 14 Pro–18 Pro).
        // iPhone Duo cover portrait (466×678, aspect 1.45), Duo vertical-bar postures, and unfolded/iPad layouts have
        // no top Dynamic Island pill and never render a capsule pulse.
        let portraitAspect = containerSize.height / max(1, containerSize.width)
        let hasDynamicIsland = !isRegularPopover && !effectiveVerticalBar && safeAreaTop >= 54 && portraitAspect >= 1.8
        // A status bar's strip is an occlusion too: a housing is a spot on the screen, not a band across it.
        let housing = occlusionRect.flatMap { rect in
            rect.width > 1 && rect.height > 1 && CGRect(origin: .zero, size: containerSize).intersects(rect)
                && rect.width < containerSize.width * 0.5 && rect.height < containerSize.height * 0.5 ? rect : nil
        }
        let islandSlit = hasDynamicIsland
            ? ShareCardGenieSlit(edge: .top, depth: max(22, safeAreaTop - 28), center: containerSize.width * 0.5)
            : nil
        let islandBaseRect: CGRect?
        if hasDynamicIsland {
            let pillWidth = restingDynamicIslandWidth(modelIdentifier: modelIdentifier)
            let pillHeight: CGFloat = 36.67
            let pillTop = max(10, safeAreaTop - 48)
            islandBaseRect = CGRect(
                x: (containerSize.width - pillWidth) * 0.5,
                y: pillTop,
                width: pillWidth,
                height: pillHeight
            )
        } else {
            islandBaseRect = nil
        }

        // Determine the stage rectangle available for the floating share card:
        // - Regular×regular with >= 700 pt usable width (Duo unfolded landscape / half-fold, iPad):
        //   split left/right around the vertical hinge so the card stays in the leading panel and the popover sits right.
        // - Regular×regular narrower than 700 pt (Duo unfolded portrait / laptop 669×951, iPad Split View):
        //   split top/bottom around the horizontal hinge so the card sits cleanly in the upper half and the popover below.
        // - Compact width (candybar iPhone, Duo cover portrait, iPad compact Split View): card sits above `.pageSheet`.
        let useSideBySide = isRegularPopover && usableWidth >= 700
        let verticalDivision: CGRect? = divisionRect.flatMap { div in
            (div.height > div.width && div.midX > usableLeft + 180 && div.midX < usableRight - 280) ? div : nil
        }
        let horizontalDivision: CGRect? = divisionRect.flatMap { div in
            (div.width > div.height && div.midY > safeAreaTop + 180 && div.midY < containerSize.height - 200) ? div : nil
        }
        let verticalHingeX = verticalDivision?.midX ?? (containerSize.width * 0.5)
        let verticalHingeHalfGap = max(24, (verticalDivision?.width ?? 0) * 0.5 + 12)
        let horizontalHingeY = horizontalDivision?.midY ?? (containerSize.height * 0.50)
        let horizontalHingeHalfGap = max(16, (horizontalDivision?.height ?? 0) * 0.5 + 8)

        let stageMinX: CGFloat
        let stageMaxX: CGFloat
        let topMargin: CGFloat
        let bottomLimit: CGFloat

        if useSideBySide {
            stageMinX = usableLeft + 24
            stageMaxX = min(verticalHingeX - verticalHingeHalfGap, usableRight - 360)
            topMargin = max(safeAreaTop + 20, 28)
            bottomLimit = containerSize.height - max(safeAreaBottom + 24, 32)
        } else if isRegularPopover {
            let horizontalInset: CGFloat = 36
            stageMinX = usableLeft + horizontalInset
            stageMaxX = usableRight - horizontalInset
            topMargin = max(safeAreaTop + 20, 32)
            bottomLimit = horizontalHingeY - horizontalHingeHalfGap
        } else {
            let horizontalInset: CGFloat = usableWidth < 360 ? 20 : 24
            stageMinX = usableLeft + horizontalInset
            stageMaxX = usableRight - horizontalInset
            topMargin = hasDynamicIsland ? safeAreaTop + 14 : max(safeAreaTop + 16, 24)
            bottomLimit = (sheetTopY ?? defaultSheetTop(containerHeight: containerSize.height, safeAreaBottom: safeAreaBottom)) - 18
        }

        let availableHeight = bottomLimit - topMargin
        let availableWidth = max(0, stageMaxX - stageMinX)

        // Too little vertical room -> let the system sheet stand alone.
        guard availableHeight >= 150, availableWidth >= 160 else {
            let fallbackPlacement: ShareCardPopoverPlacement = isRegularPopover
                ? .fallbackPopover(anchor: CGPoint(
                    x: usableLeft + usableWidth * 0.5,
                    y: max(44, containerSize.height - max(safeAreaBottom + 44, 60))
                ))
                : .compactSheet
            return ShareCardPreviewLayout(
                cardFrame: .zero,
                contentHeight: 0,
                isScrollable: false,
                slit: islandSlit ?? ShareCardGenieSlit(edge: .top, depth: 0, center: containerSize.width * 0.5),
                neckWidth: 84,
                cornerRadius: 18,
                islandBaseRect: nil,
                housingBaseRect: nil,
                popoverPlacement: fallbackPlacement,
                showsPreview: false
            )
        }

        let maxCardWidth = min(availableWidth, isRegularPopover ? 360 : 272)
        // Minimum readable width (~56% of the 440 pt card grid on standard iPhones) so long cards stay crisp.
        let minReadableWidth = min(maxCardWidth, max(isRegularPopover ? 260 : 244, availableWidth * (isRegularPopover ? 0.62 : 0.70)))

        let fitWidth = availableHeight / aspect
        let displayWidth: CGFloat
        let displayHeight: CGFloat
        let contentHeight: CGFloat
        let isScrollable: Bool

        if fitWidth >= minReadableWidth {
            displayWidth = min(maxCardWidth, fitWidth)
            displayHeight = min(availableHeight, displayWidth * aspect)
            contentHeight = displayHeight
            isScrollable = false
        } else {
            displayWidth = minReadableWidth
            displayHeight = availableHeight
            contentHeight = displayWidth * aspect
            isScrollable = contentHeight > displayHeight + 2
        }

        let originX = floor(stageMinX + max(0, (availableWidth - displayWidth) * 0.5))
        let originY = floor(topMargin + max(0, (availableHeight - displayHeight) * 0.5))
        let frame = CGRect(x: originX, y: originY, width: floor(displayWidth), height: floor(displayHeight))
        // The island's own measure where there is one; else the housing the system reports; else the top edge over
        // the card.
        let slit = islandSlit
            ?? housing.map { ShareCardGenieSlit.housing($0, card: frame, in: containerSize) }
            ?? ShareCardGenieSlit(edge: .top, depth: 0, center: frame.midX)
        let sideways = slit.edge == .left || slit.edge == .right
        // The neck is the card's top edge in the slit, strictly inside the island's pill (~90 pt in the 95 pt one of
        // iPhone 18 Pro) or a housing's length along its edge.
        let housingLength = housing.map { sideways ? $0.height : $0.width } ?? .greatestFiniteMagnitude
        let neckWidth = min(hasDynamicIsland ? 90 : 98, frame.width * 0.38, max(28, housingLength))
        let cornerRadius: CGFloat = isRegularPopover ? 20 : 18

        let placement: ShareCardPopoverPlacement
        if useSideBySide {
            let anchorX = max(frame.maxX + 16, verticalHingeX + max(12, (verticalDivision?.width ?? 0) * 0.5 + 8))
            placement = .sideBySide(anchor: CGPoint(x: anchorX, y: frame.midY))
        } else if isRegularPopover {
            let anchorY = min(
                containerSize.height - 24,
                max(frame.maxY + 12, horizontalHingeY + max(8, (horizontalDivision?.height ?? 0) * 0.5 + 4))
            )
            placement = .stackedBelow(anchor: CGPoint(x: frame.midX, y: anchorY))
        } else {
            placement = .compactSheet
        }

        return ShareCardPreviewLayout(
            cardFrame: frame,
            // Match `frame.height` exactly for non-scrollable cards so the animated snapshot and settled view never
            // differ by 1 pt on handoff.
            contentHeight: isScrollable ? ceil(contentHeight) : frame.height,
            isScrollable: isScrollable,
            slit: slit,
            neckWidth: neckWidth,
            cornerRadius: cornerRadius,
            islandBaseRect: islandBaseRect,
            housingBaseRect: hasDynamicIsland ? nil : housing,
            popoverPlacement: placement,
            showsPreview: true
        )
    }
}

/// Instantaneous state of the Dynamic Island genie transition, evaluated analytically from elapsed time.
struct ShareCardGenieState: Equatable, Sendable {
    var slide: CGFloat
    var pinch: CGFloat
    var stretch: CGFloat
    var backdrop: CGFloat
    var opacity: CGFloat
    /// Elastic Dynamic Island capsule width-pulse in `[0, 1]` (`0` = flush with hardware pill, `1` = peak expansion).
    var islandPulse: CGFloat = 0
    /// Slower, smooth circular camera-housing pulse on iPhone Duo in `[0, 1]`.
    var housingPulse: CGFloat = 0
    /// Progress of curved housing emergence/retraction on iPhone Duo (`0` = inside housing, `1` = settled at rest),
    /// eased over the full transition window so the curved suction and tilt stay legible.
    var turn: CGFloat = 0

    static let hidden = ShareCardGenieState(slide: 0, pinch: 1, stretch: 1, backdrop: 0, opacity: 0, islandPulse: 0, housingPulse: 0, turn: 0)
    static let settled = ShareCardGenieState(slide: 1, pinch: 0, stretch: 0, backdrop: 1, opacity: 1, islandPulse: 0, housingPulse: 0, turn: 1)
}

/// Analytic `f(elapsed)` motion curves calibrated to the Dynamic Island genie emergence & retraction.
/// Uses closed-form time functions (no frame-to-frame `dt` accumulation) so motion is deterministic across frame rates.
enum ShareCardGenieMotion {
    static let openDuration: TimeInterval = 0.56
    static let closeDuration: TimeInterval = 0.56
    static let reducedDuration: TimeInterval = 0.20

    /// Evaluates the open transition from `from` (default `.hidden`) to `.settled` at `elapsed` seconds.
    static func open(elapsed: TimeInterval, from: ShareCardGenieState = .hidden, reducedMotion: Bool) -> ShareCardGenieState {
        if reducedMotion {
            let p = clamp01(elapsed / reducedDuration)
            let eased = easeOutCubic(p)
            let b = lerp(from.backdrop, 1, eased)
            let o = lerp(from.opacity, 1, eased)
            return ShareCardGenieState(slide: 1, pinch: 0, stretch: 0, backdrop: b, opacity: o, turn: 1)
        }
        guard elapsed > 0 else { return from }
        if elapsed >= openDuration { return .settled }

        // Backdrop blur leads the card and softens rapidly before the narrow ribbon drops into view.
        let bProgress = easeOutCubic(clamp01(elapsed / 0.14))
        let backdrop = lerp(from.backdrop, 1, bProgress)

        // Nearly critically damped spring (zeta 0.93): top edge decelerates monotonically without rigid whole-card
        // bounce, while bottom-edge landing overshoot is driven smoothly by elastic vertical stretch relaxing to 0.
        let slideLead: TimeInterval = from.slide > 0.001 ? 0 : 0.020
        let u = max(0, elapsed - slideLead)
        let spring = dampedSpring(u, response: 0.23, dampingRatio: 0.93)
        let slide = lerp(from.slide, 1, spring)

        // Emerge as a straight pill-width ribbon through ~80% of the vertical drop, then bloom smoothly over ~130 ms.
        let pinchLead: TimeInterval = from.slide > 0.001 ? 0 : 0.095
        let pinchProgress = smoothstep(clamp01((elapsed - pinchLead) / 0.130))
        let pinch = lerp(from.pinch, 0, pinchProgress)

        // Keep elastic vertical stretch active through the ribbon emerge, then settle smoothly after width blooms.
        let stretchLead: TimeInterval = from.slide > 0.001 ? 0 : 0.085
        let stretchProgress = clamp01((elapsed - stretchLead) / 0.265)
        let stretchFactor = pow(1 - stretchProgress, 2.2)
        let stretch = lerp(0, from.stretch, stretchFactor)

        // Elastic Dynamic Island width-pulse: swells wide as the ribbon bursts out of the pill (peaking at ~110 ms),
        // then springs smoothly back to the hardware pill's resting silhouette by ~360 ms.
        let islandPulse = from.slide > 0.001
            ? 0
            : islandPulseWave(elapsed: elapsed, onset: 0.015, rise: 0.095, fall: 0.250)

        // Slower, gentler circular camera-housing pulse on iPhone Duo: swells smoothly as the card emerges and breathes
        // back over the full open window rather than snapping shut mid-flight.
        let housingPulse = from.turn > 0.001
            ? 0
            : housingPulseWave(elapsed: elapsed, onset: 0.010, rise: 0.170, fall: 0.370)

        // Curved housing emergence on iPhone Duo uses a softly underdamped spring (zeta 0.84, response 0.44s) so the
        // launch starts from zero velocity, glides smoothly out of the camera hole, and settles with an organic tail.
        let turnLead: TimeInterval = from.turn > 0.001 ? 0 : 0.015
        let turnSpring = dampedSpring(max(0, elapsed - turnLead), response: 0.44, dampingRatio: 0.84)
        let turn = lerp(from.turn, 1, turnSpring)

        return ShareCardGenieState(
            slide: slide,
            pinch: pinch,
            stretch: stretch,
            backdrop: backdrop,
            opacity: (slide > 0.001 || turn > 0.001) ? 1 : 0,
            islandPulse: islandPulse,
            housingPulse: housingPulse,
            turn: turn
        )
    }

    /// Evaluates the close transition from `from` (default `.settled`) to `.hidden` at `elapsed` seconds.
    static func close(elapsed: TimeInterval, from: ShareCardGenieState = .settled, reducedMotion: Bool) -> ShareCardGenieState {
        if reducedMotion {
            let p = clamp01(elapsed / reducedDuration)
            let eased = easeOutCubic(p)
            return ShareCardGenieState(
                slide: 1,
                pinch: 0,
                stretch: 0,
                backdrop: lerp(from.backdrop, 0, eased),
                opacity: lerp(from.opacity, 0, eased),
                turn: 1
            )
        }
        guard elapsed > 0 else { return from }
        if elapsed >= closeDuration { return .hidden }

        let slide: CGFloat
        let pinch: CGFloat
        let stretch: CGFloat
        let backdrop: CGFloat
        let islandPulse: CGFloat
        let housingPulse: CGFloat
        let turn: CGFloat

        if from.slide >= 0.85 {
            // Phase 1 (0–100 ms): as the share sheet begins dropping away, card keeps full width and stretches gently
            // (+4.5% height) so the bottom edge dips softly while the top anticipates upward.
            // Phase 2 (100–320 ms): cubic-bezier(0.3, 0, 0.4, 1) narrowing starts smoothly (never front-loaded) while
            // the slender ribbon accelerates sharply into the Dynamic Island.
            let holdDuration: TimeInterval = 0.10
            if elapsed < holdDuration {
                let p = smoothstep(clamp01(elapsed / holdDuration))
                pinch = from.pinch
                stretch = lerp(from.stretch, max(from.stretch, 0.25), p)
                slide = lerp(from.slide, from.slide * 0.99, p)
            } else {
                let active = elapsed - holdDuration
                let pinchT = cubicBezier(clamp01(active / 0.20), x1: 0.30, y1: 0.00, x2: 0.40, y2: 1.00)
                pinch = lerp(from.pinch, 1, pinchT)

                let stretchBase = max(from.stretch, 0.25)
                let stretchT = smoothstep(clamp01(active / 0.12))
                stretch = lerp(stretchBase, 1, stretchT)

                let liftT = clamp01(active / 0.22)
                slide = (from.slide * 0.99) * (1 - pow(liftT, 2.7))
            }

            // Hold rich frosted backdrop while the card zips into the island (~70% blur when the card disappears at
            // 320 ms), then melt smoothly back to the crisp chat over the trailing ~180 ms.
            let blurClear = pow(clamp01((elapsed - 0.14) / (closeDuration - 0.14)), 1.8)
            backdrop = lerp(from.backdrop, 0, blurClear)

            // Dynamic Island absorbs the card's momentum: swells wide as the ribbon enters the pill (175–295 ms), then
            // snaps elastically back to resting width (295–490 ms) as the trailing blur clears. Carry any residual
            // pulse from an interrupted late-open smoothly so the capsule never snaps inward on close start.
            let carry = from.islandPulse * pow(1 - clamp01(elapsed / 0.16), 2.0)
            let swallow = islandPulseWave(elapsed: elapsed, onset: 0.175, rise: 0.120, fall: 0.195)
            islandPulse = max(carry, swallow)

            let housingCarry = from.housingPulse * pow(1 - clamp01(elapsed / 0.22), 2.0)
            let housingSwallow = housingPulseWave(elapsed: elapsed, onset: 0.060, rise: 0.160, fall: 0.330)
            housingPulse = max(housingCarry, housingSwallow)

            // Spring-driven retraction into the iPhone Duo camera housing: starts from zero velocity and pulls cleanly
            // into the pulsing camera circle while the trailing backdrop melts away.
            let turnSpring = dampedSpring(max(0, elapsed - 0.03), response: 0.34, dampingRatio: 0.94)
            turn = lerp(from.turn, 0, turnSpring)
        } else {
            // Interrupted mid-open: retract smoothly without the initial hold and blend the Dynamic Island pulse
            // continuously from `from.islandPulse` up to full catch-swell before contracting cleanly back to 0.
            let liftT = clamp01(elapsed / 0.20)
            slide = from.slide * (1 - pow(liftT, 2.2))
            pinch = lerp(from.pinch, 1, smoothstep(liftT))
            stretch = lerp(from.stretch, 1, smoothstep(liftT))
            let blurClear = pow(clamp01(elapsed / 0.32), 1.6)
            backdrop = lerp(from.backdrop, 0, blurClear)
            let peakTime: TimeInterval = 0.12
            let fallTime: TimeInterval = 0.22
            if elapsed < peakTime {
                let p = clamp01(elapsed / peakTime)
                islandPulse = lerp(from.islandPulse, 1, 1 - pow(1 - p, 2.0))
            } else {
                let q = clamp01((elapsed - peakTime) / fallTime)
                let contracted = cubicBezier(q, x1: 0.22, y1: 0.90, x2: 0.36, y2: 1.00)
                islandPulse = max(0, 1 - contracted)
            }
            let housingPeakTime: TimeInterval = 0.16
            let housingFallTime: TimeInterval = 0.32
            if elapsed < housingPeakTime {
                let p = clamp01(elapsed / housingPeakTime)
                housingPulse = lerp(from.housingPulse, 1, CGFloat(sin(Double(p) * .pi * 0.5)))
            } else {
                let q = clamp01((elapsed - housingPeakTime) / housingFallTime)
                housingPulse = CGFloat(0.5 * (1 + cos(Double(q) * .pi)))
            }
            let turnSpring = dampedSpring(elapsed, response: 0.28, dampingRatio: 0.94)
            turn = lerp(from.turn, 0, turnSpring)
        }

        return ShareCardGenieState(
            slide: max(0, slide),
            pinch: pinch,
            stretch: stretch,
            backdrop: backdrop,
            opacity: (slide > 0.001 || turn > 0.001) ? 1 : 0,
            islandPulse: islandPulse,
            housingPulse: housingPulse,
            turn: max(0, turn)
        )
    }

    /// Asymmetric spring-like width-pulse envelope in `[0, 1]`: quick punchy expansion on impact/ejection (`rise`),
    /// followed by a crisp elastic contraction back to `0` (`fall`).
    private static func islandPulseWave(
        elapsed: TimeInterval,
        onset: TimeInterval,
        rise: TimeInterval,
        fall: TimeInterval
    ) -> CGFloat {
        let local = elapsed - onset
        guard local > 0, local < rise + fall else { return 0 }
        if local < rise {
            let p = clamp01(local / rise)
            return 1 - pow(1 - p, 2.5)
        }
        let q = clamp01((local - rise) / fall)
        let contracted = cubicBezier(q, x1: 0.22, y1: 0.90, x2: 0.36, y2: 1.00)
        return max(0, 1 - contracted)
    }

    /// Slower, smooth swell-and-breathe envelope in `[0, 1]` for the circular iPhone Duo camera housing: sine ease-out
    /// expansion (`rise`) followed by a gentle cosine ease-in-out contraction (`fall`) back to resting size.
    private static func housingPulseWave(
        elapsed: TimeInterval,
        onset: TimeInterval,
        rise: TimeInterval,
        fall: TimeInterval
    ) -> CGFloat {
        let local = elapsed - onset
        guard local > 0, local < rise + fall else { return 0 }
        if local < rise {
            let p = Double(clamp01(local / rise))
            return CGFloat(sin(p * .pi * 0.5))
        }
        let q = Double(clamp01((local - rise) / fall))
        return CGFloat(0.5 * (1 + cos(q * .pi)))
    }

    /// Evaluates a standard CSS `cubic-bezier(x1, y1, x2, y2)` easing curve at input progress `x` in `[0, 1]`.
    private static func cubicBezier(_ x: CGFloat, x1: Double, y1: Double, x2: Double, y2: Double) -> CGFloat {
        let target = Double(x)
        if target <= 0 { return 0 }
        if target >= 1 { return 1 }
        func sampleX(_ t: Double) -> Double {
            let mt = 1 - t
            return 3 * mt * mt * t * x1 + 3 * mt * t * t * x2 + t * t * t
        }
        func sampleY(_ t: Double) -> Double {
            let mt = 1 - t
            return 3 * mt * mt * t * y1 + 3 * mt * t * t * y2 + t * t * t
        }
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<10 {
            let mid = 0.5 * (lo + hi)
            if sampleX(mid) < target { lo = mid } else { hi = mid }
        }
        return CGFloat(sampleY(0.5 * (lo + hi)))
    }

    /// Closed-form unit step response of an underdamped spring starting from rest at 0 toward 1.
    private static func dampedSpring(_ t: TimeInterval, response: TimeInterval, dampingRatio zeta: Double) -> CGFloat {
        guard t > 0 else { return 0 }
        let omega0 = (2 * Double.pi) / max(0.05, response)
        let clampedZeta = min(max(zeta, 0.2), 0.999)
        let decay = exp(-clampedZeta * omega0 * t)
        let omegaD = omega0 * sqrt(1 - clampedZeta * clampedZeta)
        let ratio = clampedZeta / sqrt(1 - clampedZeta * clampedZeta)
        let value = 1 - decay * (cos(omegaD * t) + ratio * sin(omegaD * t))
        return CGFloat(value)
    }

    private static func clamp01(_ value: Double) -> CGFloat { CGFloat(min(max(value, 0), 1)) }
    private static func easeOutCubic(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }
    private static func smoothstep(_ t: CGFloat) -> CGFloat { t * t * (3 - 2 * t) }
    private static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
}
