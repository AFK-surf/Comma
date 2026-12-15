import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CUShared

/// What each agent mouse action looks like around the cursor, read from offscreen renders of
/// the same marks the live Core Animation layers play. No window or display is created.
@MainActor
struct CursorActionEffectTests {
    private static let scale: CGFloat = 2
    private static let cell: CGFloat = 120
    private static let light = CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1)
    private static let dark = CGColor(srgbRed: 0.102, green: 0.106, blue: 0.118, alpha: 1)

    @Test
    func aClickOfEachButtonAndCountDrawsItsOwnRings() {
        // Leftward from the hotspot the cursor sprite never covers the rings.
        #expect(Self.ringsLeftOfHotspot(.click(button: .left), at: 0.12) == 1)
        // Once the last press disc has faded, every pulse of a double or triple click is still its own ring.
        #expect(Self.ringsLeftOfHotspot(.click(button: .left, clicks: 3), at: 0.38) == 3)
        #expect(Self.ringsLeftOfHotspot(.click(button: .left, clicks: 2), at: 0.38) == 2)
        // A right click is a double line; a middle click keeps a small ring at the tip.
        #expect(Self.ringsLeftOfHotspot(.click(button: .right), at: 0.12) == 2)
        #expect(Self.ringsLeftOfHotspot(.click(button: .middle), at: 0.12) == 2)
        #expect(Self.ringsLeftOfHotspot(.accessibilityAction, at: 0.12) == 1)
        #expect(Self.ringsLeftOfHotspot(.secondaryAction, at: 0.12) == 2)
    }

    @Test
    func pressesFollowTheClickCount() {
        let interval = CursorActionEffect.clickInterval
        #expect(ActionOverlayKind.click(button: .left).effect.pressTimes == [0])
        #expect(ActionOverlayKind.click(button: .right, clicks: 2).effect.pressTimes == [0, interval])
        #expect(ActionOverlayKind.click(button: .left, clicks: 3).effect.pressTimes == [0, interval, 2 * interval])
        // Out-of-range counts are drawn as the nearest count the dispatcher accepts.
        #expect(ActionOverlayKind.click(button: .left, clicks: 9).effect.pressTimes.count == 3)
        #expect(ActionOverlayKind.click(button: .left, clicks: 0).effect.pressTimes == [0])
    }

    @Test
    func hoverScrollAndDragReleaseNeverPress() {
        for kind: ActionOverlayKind in [
            .hover, .focusElement, .drag(button: .left),
            .scroll(direction: "up"), .scroll(direction: "down"), .scroll(direction: "left"), .scroll(direction: "right"),
        ] {
            let effect = kind.effect
            #expect(effect.pressTimes.isEmpty, "\(kind)")
            #expect(!effect.marks.contains { $0.style == .disc }, "\(kind)")
            #expect(!effect.marks.isEmpty, "\(kind)")
        }
        // A hover ring settles inward and fades in instead of popping like a press.
        let hover = ActionOverlayKind.hover.effect.marks[0]
        #expect(hover.state(at: 0)?.opacity == 0)
        #expect(hover.toRadius < hover.fromRadius)
        #expect(Self.ringsLeftOfHotspot(.hover, at: 0.18) == 1)
        #expect(ActionOverlayKind.scroll(direction: "diagonal").effect.marks.isEmpty)
    }

    @Test
    func scrollChevronsTravelTheWayTheContentScrolls() {
        let expected: [String: CGVector] = [
            "up": CGVector(dx: 0, dy: 1), "down": CGVector(dx: 0, dy: -1),
            "left": CGVector(dx: -1, dy: 0), "right": CGVector(dx: 1, dy: 0),
        ]
        for (direction, unit) in expected {
            let ink = Self.inkCentroid(of: .scroll(direction: direction), at: 0.2)
            #expect(ink.dx * unit.dx + ink.dy * unit.dy > 8, "\(direction): \(ink)")
            #expect(abs(ink.dx * unit.dy - ink.dy * unit.dx) < 3, "\(direction): \(ink)")
        }
    }

    @Test
    func marksAreHiddenBeforeTheirPulseAndGoneAfter() {
        let third = ActionOverlayKind.click(button: .left, clicks: 3).effect.marks.last!
        #expect(third.delay == 2 * CursorActionEffect.clickInterval)
        #expect(third.state(at: third.delay - 0.01) == nil)
        #expect(third.state(at: third.delay)?.opacity == 1)
        #expect(third.state(at: third.delay + third.duration)!.opacity < 0.01)
        #expect(third.state(at: third.delay + third.duration + 0.01) == nil)
        #expect(CursorEffectMark.Curve.snappy.value(at: 0) == 0)
        #expect(CursorEffectMark.Curve.snappy.value(at: 1) == 1)
    }

    @Test
    func aDragTrailStaysOnTheVirtualDisplay() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let frame = VirtualDesktopClickRipple.dragTrailFrame(
            from: CGPoint(x: 10, y: 300),
            to: CGPoint(x: 400, y: 590),
            in: bounds
        )
        #expect(frame == CGRect(x: 0, y: 252, width: 448, height: 348))
        #expect(VirtualDesktopClickRipple.dragTrailFrame(
            from: CGPoint(x: 900, y: 900),
            to: CGPoint(x: 1000, y: 950),
            in: bounds
        ) == nil)
    }

    /// Set `CURSOR_EFFECTS_PREVIEW` to a PNG path to write the contact sheet of every effect.
    @Test
    func contactSheetDrawsEveryAction() throws {
        let sheet = try #require(Self.contactSheet())
        if let path = ProcessInfo.processInfo.environment["CURSOR_EFFECTS_PREVIEW"] {
            let url = URL(fileURLWithPath: path)
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, sheet, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
        #expect(sheet.width > 0)
    }

    // MARK: - Motion

    /// Steps `glide` at 120 Hz until it rests, returning each frame's position.
    private static func run(_ glide: inout CursorGlide, for seconds: TimeInterval = 1) -> [CGPoint] {
        var points: [CGPoint] = []
        for _ in 0 ..< Int(seconds * 120) {
            glide.advance(by: 1.0 / 120)
            points.append(glide.position)
            if glide.isAtRest { break }
        }
        return points
    }

    @Test
    func aGlideClosesInWithoutEverTurningBackOrOvershootingAt120Hz() {
        for distance: CGFloat in [60, 100, 400, 900, 1600] {
            var glide = CursorGlide(at: .zero)
            glide.retarget(CGPoint(x: distance, y: 0))
            let points = Self.run(&glide)
            #expect(glide.isAtRest, "\(distance)")
            #expect(glide.position == CGPoint(x: distance, y: 0))
            for (a, b) in zip(points, points.dropFirst()) {
                #expect(b.x >= a.x, "\(distance): turned back")
                #expect(b.x <= distance, "\(distance): overshot")
            }
        }
    }

    @Test
    func shortHopsAreQuickAndLongGlidesUnfold() {
        func arrival(_ distance: CGFloat) -> TimeInterval {
            var glide = CursorGlide(at: .zero)
            glide.retarget(CGPoint(x: distance, y: 0))
            var t = 0.0
            while !glide.hasArrived {
                glide.advance(by: 1.0 / 120)
                t += 1.0 / 120
            }
            return t
        }
        #expect((0.11 ... 0.15).contains(arrival(100)), "\(arrival(100))")
        #expect((0.28 ... 0.34).contains(arrival(1200)), "\(arrival(1200))")
        #expect(arrival(100) < arrival(400))
        #expect(arrival(400) < arrival(1200))
    }

    @Test
    func aNewTargetMidGlideKeepsTheCursorsSpeedAndPlace() {
        var glide = CursorGlide(at: .zero)
        glide.retarget(CGPoint(x: 600, y: 0))
        for _ in 0 ..< 6 { glide.advance(by: 1.0 / 120) }
        let (position, velocity) = (glide.position, glide.velocity)
        #expect(velocity.dx > 500)
        // Off to the side: nothing of the speed is taken away.
        glide.retarget(CGPoint(x: position.x, y: 400))
        #expect(glide.position == position)
        #expect(glide.velocity == velocity)
        // It carries on the way it was going while it turns, then settles on the new target: no stop, no jump.
        let points = [position] + Self.run(&glide)
        #expect(points[1].x > position.x, "kept going forward")
        #expect(points[1].y > position.y, "began to turn")
        let steps = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        #expect(steps[0] <= steps.max()!, "the first frame is no bigger than the glide's own")
        #expect(steps[0] > 0, "no stop")
        #expect(glide.position == CGPoint(x: position.x, y: 400))
    }

    @Test
    func aNewTargetJustAheadIsNotOvershot() {
        var glide = CursorGlide(at: .zero)
        glide.retarget(CGPoint(x: 1000, y: 0))
        for _ in 0 ..< 10 { glide.advance(by: 1.0 / 120) }
        let stop = CGPoint(x: glide.position.x + 20, y: 0)
        glide.retarget(stop)
        let points = Self.run(&glide)
        #expect(points.allSatisfy { $0.x <= stop.x + 0.001 })
        #expect(glide.position == stop)
    }

    @Test
    func aDragPictureGlidesToItsStartPressesStrokesAndLetsGo() {
        var motion = CursorMotion(at: .zero, strokeDuration: 0.3)
        let start = CGPoint(x: 200, y: 0)
        let end = CGPoint(x: 400, y: 100)
        motion.drag(from: start, to: end)
        var events: [CursorMotion.Event] = []
        var t = 0.0
        while motion.isMoving, t < 2 {
            t += 1.0 / 120
            events += motion.step(to: t, by: 1.0 / 120)
        }
        guard case let .pressed(pressedStart, pressedEnd)? = events.first else {
            Issue.record("expected the press first, got \(events.prefix(1))")
            return
        }
        #expect(pressedStart == start && pressedEnd == end)
        #expect(events.last == .released(end))
        let progress = events.compactMap { if case let .dragged(_, p) = $0 { p } else { nil } }
        #expect(progress.last == 1)
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(motion.glide.position == end)
    }

    @Test
    func theTipPressDipsOncePerClickAndComesBack() {
        let single = ActionOverlayKind.click(button: .left).effect.pressTimes
        #expect(CursorActionEffect.pressScale(at: 0.06, times: single) == CursorActionEffect.pressScale)
        #expect(CursorActionEffect.pressScale(at: 0.15, times: single) > 1)
        #expect(CursorActionEffect.pressScale(at: 0.2, times: single) == 1)
        let double = ActionOverlayKind.click(button: .left, clicks: 2).effect.pressTimes
        let second = CursorActionEffect.clickInterval + 0.06
        #expect(CursorActionEffect.pressScale(at: second, times: double) == CursorActionEffect.pressScale)
        #expect(CursorActionEffect.pressScale(at: 0.5, times: double) == 1)
        #expect(ActionOverlayKind.hover.effect.pressTimes.isEmpty)
    }

    @Test
    func theArrowIsPressedInAboutItsTipAndComesBackWhole() throws {
        let view = ActionOverlayCursorView(frame: CGRect(x: 0, y: 0, width: 160, height: 160))
        let root = try #require(view.layer)
        let sprite = view.spriteLayer
        let tip = CGPoint(x: sprite.anchorPoint.x * sprite.bounds.width, y: sprite.anchorPoint.y * sprite.bounds.height)
        let middle = CGPoint(x: sprite.bounds.midX, y: sprite.bounds.midY)
        let center = CGPoint(x: 80, y: 80)
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

        let restingMiddle = root.convert(middle, from: sprite)
        #expect(distance(root.convert(tip, from: sprite), center) < 0.001)
        view.pressScale = CursorActionEffect.pressScale
        #expect(distance(root.convert(tip, from: sprite), center) < 0.001, "the tip stays put")
        let pressedMiddle = root.convert(middle, from: sprite)
        let ratio = distance(pressedMiddle, center) / distance(restingMiddle, center)
        #expect(abs(ratio - CursorActionEffect.pressScale) < 0.001, "the body is pushed in toward the tip")
        view.pressScale = 1
        #expect(CATransform3DIsIdentity(sprite.transform))

        view.press(at: [0, CursorActionEffect.clickInterval])
        let press = try #require(sprite.animation(forKey: "press") as? CAKeyframeAnimation)
        #expect(press.keyPath == "transform.scale")
        let values = (press.values ?? []).compactMap { $0 as? CGFloat }
        #expect(values.min() == CursorActionEffect.pressScale)
        #expect(values.last == 1)
        let times = (press.keyTimes ?? []).map(\.doubleValue)
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test
    func aLongDragCutShortByTheNextActionIsStillShownWhole() {
        var motion = CursorMotion(at: .zero, strokeDuration: 0.3)
        var events = motion.drag(from: CGPoint(x: 1200, y: 0), to: CGPoint(x: 1400, y: 0))
        var pressedAt: TimeInterval?
        var t = 0.0
        while t < 0.3 {
            t += 1.0 / 120
            let step = motion.step(to: t, by: 1.0 / 120)
            if pressedAt == nil, step.contains(where: { if case .pressed = $0 { true } else { false } }) { pressedAt = t }
            events += step
        }
        // The glide to a far start takes at most its share of the drag's time, and the stroke ends with the drag.
        #expect((pressedAt ?? 1) <= 0.3 * CursorMotion.dragApproachShare + 2.0 / 120)
        events += motion.glide(to: CGPoint(x: 0, y: 300))
        #expect(events.contains { if case .pressed = $0 { true } else { false } })
        #expect(events.contains(.dragged(CGPoint(x: 1400, y: 0), progress: 1)))
        #expect(events.filter { $0 == .released(CGPoint(x: 1400, y: 0)) }.count == 1)

        // Cut short before the press: the press and release are still given, once.
        var early = CursorMotion(at: .zero, strokeDuration: 0.3)
        early.drag(from: CGPoint(x: 1200, y: 0), to: CGPoint(x: 1400, y: 0))
        _ = early.step(to: 0.05, by: 0.05)
        let flushed = early.glide(to: .zero)
        #expect(flushed.first == .pressed(start: CGPoint(x: 1200, y: 0), end: CGPoint(x: 1400, y: 0)))
        #expect(flushed.last == .released(CGPoint(x: 1400, y: 0)))
        #expect(!early.isDragging)
    }

    @Test
    func theTimerTakesOverAt120HzWhileTheDisplayLinkIsSilentAndStandsByWhenItReturns() {
        let frame = 1.0 / 120
        var clocks = CursorFrameArbiter(hasLink: true, now: 0)
        #expect(!clocks.timerAtFullRate)
        let ticked1 = clocks.linkFired(at: frame)
        #expect(ticked1)
        let ticked2 = clocks.timerFired(at: 0.025)
        #expect(!ticked2, "the link is live: the timer stands by")
        #expect(!clocks.timerAtFullRate)
        // The link stops calling: the timer ticks and steps up to 120 Hz.
        let ticked3 = clocks.timerFired(at: 0.05)
        #expect(ticked3)
        #expect(clocks.timerAtFullRate)
        let ticked4 = clocks.timerFired(at: 0.05 + frame)
        #expect(ticked4)
        // The link calls again: no second tick in the same frame, and the timer goes back to standing by.
        let ticked5 = clocks.linkFired(at: 0.05 + frame + 0.001)
        #expect(!ticked5)
        #expect(!clocks.timerAtFullRate)
        let ticked6 = clocks.linkFired(at: 0.05 + 2 * frame)
        #expect(ticked6)
        let ticked7 = clocks.timerFired(at: 0.05 + 2 * frame + 0.005)
        #expect(!ticked7)

        // No link at all: the timer drives every frame.
        var alone = CursorFrameArbiter(hasLink: false, now: 0)
        #expect(alone.timerAtFullRate)
        let ticked8 = alone.timerFired(at: frame)
        #expect(ticked8)
        let ticked9 = alone.timerFired(at: 2 * frame)
        #expect(ticked9)
    }

    @Test
    func theFrameDriverIsLockedTo120Hz() {
        #expect(CursorFrameDriver.frameRate == 120)
        #expect(CursorFrameDriver.timerInterval == .nanoseconds(8_333_333))
        let driver = CursorFrameDriver {}
        #expect(!driver.isRunning)
        driver.start(on: nil)
        #expect(driver.isRunning)
        driver.stop()
        #expect(!driver.isRunning)
    }

    /// Set `CURSOR_MOTION_DEMO_DIR` to write a real-time 120 fps frame sequence of the cursor at work, stepped by the
    /// same motion and effects the daemon uses: an entrance from past the right edge, a click, a glide turned toward
    /// a new target part way, a double click, a right click, a drag, a scroll down.
    @Test
    func motionDemoFrames() throws {
        guard let dir = ProcessInfo.processInfo.environment["CURSOR_MOTION_DEMO_DIR"] else { return }
        // A close-up (640 x 360 pt at 3x, 1920 x 1080) so the cursor and its press read on a phone.
        let width: CGFloat = 640
        let height: CGFloat = 360
        let fps = 120.0
        let screen = CGRect(x: 0, y: 0, width: width, height: height)
        let a = CGPoint(x: 470, y: 240)
        var motion = CursorMotion(at: DaemonCursor.offscreenEntryPoint(for: a, in: screen), strokeDuration: 0.3)
        motion.glide(to: a)
        // (time, what happens): glides start at their time; arrivals play the next effect in `arrivals`.
        let script: [(TimeInterval, (inout CursorMotion) -> Void)] = [
            (0.62, { $0.glide(to: CGPoint(x: 150, y: 295)) }),
            (0.76, { $0.glide(to: CGPoint(x: 220, y: 125)) }),
            (1.55, { $0.glide(to: CGPoint(x: 375, y: 100)) }),
            (2.3, { $0.drag(from: CGPoint(x: 375, y: 100), to: CGPoint(x: 280, y: 220)) }),
            (3.45, { $0.glide(to: CGPoint(x: 125, y: 175)) }),
        ]
        var arrivals: [CursorActionEffect] = [
            ActionOverlayKind.click(button: .left).effect,
            ActionOverlayKind.click(button: .left, clicks: 2).effect,
            ActionOverlayKind.click(button: .right).effect,
            ActionOverlayKind.scroll(direction: "down").effect,
        ]
        var playing: [(effect: CursorActionEffect, start: TimeInterval, at: CGPoint)] = []
        var drag: (start: CGPoint, point: CGPoint, progress: CGFloat, releasedAt: TimeInterval?)?
        var next = 0
        let frames = Int(4.4 * fps)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        for frame in 0 ..< frames {
            let t = Double(frame) / fps
            while next < script.count, script[next].0 <= t {
                script[next].1(&motion)
                next += 1
            }
            for event in motion.step(to: t, by: frame == 0 ? 0 : 1 / fps) {
                switch event {
                case let .arrived(point):
                    if !arrivals.isEmpty { playing.append((arrivals.removeFirst(), t, point)) }
                case let .pressed(start, _):
                    drag = (start, start, 0, nil)
                case let .dragged(point, progress):
                    drag?.point = point
                    drag?.progress = progress
                case let .released(end):
                    drag?.releasedAt = t
                    playing.append((.release, t, end))
                }
            }

            guard let ctx = Self.makeContext(width: width, height: height, background: Self.light, scale: 3) else { return }
            ctx.setFillColor(Self.dark)
            ctx.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
            for item in playing {
                for mark in item.effect.marks {
                    if let state = mark.state(at: t - item.start) { Self.drawMark(mark, state: state, hotspot: item.at, in: ctx) }
                }
            }
            var held = false
            if let current = drag {
                let fade: CGFloat = current.releasedAt.map {
                    1 - CGFloat(CursorEffectMark.Curve.snappy.value(at: (t - $0) / CursorDragTrailStyle.fadeOut))
                } ?? 1
                held = current.releasedAt == nil
                Self.drawTrail(from: current.start, to: current.point, fade: fade, in: ctx)
            }
            let pressed = playing.last(where: { !$0.effect.pressTimes.isEmpty }).map {
                CursorActionEffect.pressScale(at: t - $0.start, times: $0.effect.pressTimes)
            } ?? 1
            Self.drawCursor(
                at: motion.glide.position,
                pressScale: held ? CursorDragTrailStyle.pressScale : pressed,
                heading: CursorGlide.heading(for: motion.glide.velocity),
                in: ctx
            )
            let image = try #require(ctx.makeImage())
            let url = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "frame_%04d.png", frame))
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
        #expect(arrivals.isEmpty, "every action landed")
    }

    private static func drawTrail(from start: CGPoint, to point: CGPoint, fade: CGFloat, in ctx: CGContext) {
        let tint = VirtualDesktopClickRipple.cursorAccent
        let halo = VirtualDesktopClickRipple.haloColor
        ctx.saveGState()
        ctx.setLineCap(.round)
        for (color, alpha, width) in [
            (halo, CursorDragTrailStyle.lineAlpha * CursorEffectMark.haloAlpha, CursorDragTrailStyle.lineWidth + CursorEffectMark.haloWidth),
            (tint, CursorDragTrailStyle.lineAlpha, CursorDragTrailStyle.lineWidth),
        ] {
            ctx.setStrokeColor(color.withAlphaComponent(alpha * fade).cgColor)
            ctx.setLineWidth(width)
            ctx.move(to: start)
            ctx.addLine(to: point)
            ctx.strokePath()
        }
        ctx.restoreGState()
        let r = CursorDragTrailStyle.anchorRadius
        let anchor = CursorEffectMark(style: .ring(lineWidth: 1.5), fromRadius: r, toRadius: r, alpha: CursorDragTrailStyle.anchorAlpha * fade, duration: 1)
        drawMark(anchor, state: anchor.state(at: 0)!, hotspot: start, in: ctx)
        let d = CursorDragTrailStyle.discRadius
        ctx.setFillColor(tint.withAlphaComponent(CursorDragTrailStyle.discAlpha * fade).cgColor)
        ctx.fillEllipse(in: CGRect(x: point.x - d, y: point.y - d, width: 2 * d, height: 2 * d))
    }

    // MARK: - Rendering

    private static let times: [TimeInterval] = [0.04, 0.12, 0.22, 0.34, 0.48]

    private static let rows: [(String, ActionOverlayKind)] = [
        ("Click", .click(button: .left)),
        ("Double click", .click(button: .left, clicks: 2)),
        ("Triple click", .click(button: .left, clicks: 3)),
        ("Right click", .click(button: .right)),
        ("Middle click", .click(button: .middle)),
        ("Hover / focus", .hover),
        ("Scroll up", .scroll(direction: "up")),
        ("Scroll down", .scroll(direction: "down")),
        ("Scroll left", .scroll(direction: "left")),
        ("Scroll right", .scroll(direction: "right")),
        ("Drag", .drag(button: .left)),
    ]

    /// Draws `effect` `t` seconds after the cursor lands, with the cursor on top as the live panels order it.
    private static func draw(_ effect: CursorActionEffect, at t: TimeInterval, hotspot: CGPoint, in ctx: CGContext) {
        for mark in effect.marks {
            guard let state = mark.state(at: t) else { continue }
            drawMark(mark, state: state, hotspot: hotspot, in: ctx)
        }
        drawCursor(at: hotspot, pressScale: CursorActionEffect.pressScale(at: t, times: effect.pressTimes), in: ctx)
    }

    private static func drawMark(_ mark: CursorEffectMark, state: CursorEffectMark.State, hotspot: CGPoint, in ctx: CGContext) {
        let center = CGPoint(x: hotspot.x + state.offset.dx, y: hotspot.y + state.offset.dy)
        for paint in mark.paints {
            let base = paint.halo ? VirtualDesktopClickRipple.haloColor : VirtualDesktopClickRipple.cursorAccent
            let color = base.withAlphaComponent(paint.alpha * state.opacity).cgColor
            ctx.saveGState()
            ctx.addPath(mark.path(radius: state.radius, center: center))
            if let lineWidth = paint.lineWidth {
                ctx.setStrokeColor(color)
                ctx.setLineWidth(lineWidth)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            } else {
                ctx.setFillColor(color)
                ctx.fillPath()
            }
            ctx.restoreGState()
        }
    }

    private static func drawCursor(
        at hotspot: CGPoint,
        pressScale: CGFloat,
        heading: CGFloat = ActionOverlayApproachConstants.cursorDockHeading,
        in ctx: CGContext
    ) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ActionOverlayCursorView.drawCursor(
            in: ctx,
            hotspotAt: hotspot,
            canvasTheta: heading,
            pressScale: pressScale
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A drag from the lower left to the upper right of the cell: held (`progress` < 1) or `released` seconds after letting go.
    private static func drawDrag(progress: CGFloat, released: TimeInterval?, origin: CGPoint, in ctx: CGContext) {
        let start = CGPoint(x: origin.x + 30, y: origin.y + 34)
        let end = CGPoint(x: origin.x + 82, y: origin.y + 80)
        let point = CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
        let fade: CGFloat = released.map { 1 - CGFloat(CursorEffectMark.Curve.snappy.value(at: $0 / CursorDragTrailStyle.fadeOut)) } ?? 1
        let tint = VirtualDesktopClickRipple.cursorAccent
        let halo = VirtualDesktopClickRipple.haloColor
        ctx.saveGState()
        ctx.setLineCap(.round)
        for (color, alpha, width) in [
            (halo, CursorDragTrailStyle.lineAlpha * CursorEffectMark.haloAlpha, CursorDragTrailStyle.lineWidth + CursorEffectMark.haloWidth),
            (tint, CursorDragTrailStyle.lineAlpha, CursorDragTrailStyle.lineWidth),
        ] {
            ctx.setStrokeColor(color.withAlphaComponent(alpha * fade).cgColor)
            ctx.setLineWidth(width)
            ctx.move(to: start)
            ctx.addLine(to: point)
            ctx.strokePath()
        }
        ctx.restoreGState()
        let r = CursorDragTrailStyle.anchorRadius
        let anchor = CursorEffectMark(style: .ring(lineWidth: 1.5), fromRadius: r, toRadius: r, alpha: CursorDragTrailStyle.anchorAlpha * fade, duration: 1)
        drawMark(anchor, state: anchor.state(at: 0)!, hotspot: start, in: ctx)
        ctx.saveGState()
        let d = CursorDragTrailStyle.discRadius
        ctx.setFillColor(tint.withAlphaComponent(CursorDragTrailStyle.discAlpha * fade).cgColor)
        ctx.fillEllipse(in: CGRect(x: point.x - d, y: point.y - d, width: 2 * d, height: 2 * d))
        ctx.restoreGState()
        if let released {
            for mark in CursorActionEffect.release.marks {
                if let state = mark.state(at: released) { drawMark(mark, state: state, hotspot: point, in: ctx) }
            }
        }
        drawCursor(at: point, pressScale: released == nil ? CursorDragTrailStyle.pressScale : 1, in: ctx)
    }

    private static func makeContext(width: CGFloat, height: CGFloat, background: CGColor, scale: CGFloat = scale) -> CGContext? {
        guard let ctx = CGContext(
            data: nil,
            width: Int(width * scale),
            height: Int(height * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(background)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx
    }

    private static func contactSheet() -> CGImage? {
        let labelWidth: CGFloat = 116
        let header: CGFloat = 28
        let columns = times.count + 2
        let width = labelWidth + cell * CGFloat(columns)
        let height = header + cell * CGFloat(rows.count)
        guard let ctx = makeContext(width: width, height: height, background: CGColor(gray: 1, alpha: 1)) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ color: NSColor) {
            (s as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: color])
        }
        let dragStates: [(CGFloat, TimeInterval?, String)] = [
            (0, nil, "down"), (0.5, nil, "held"), (1, nil, "held"), (1, 0.06, "up +0.06 s"), (1, 0.2, "up +0.2 s"),
            (0.5, nil, "held"), (1, 0.06, "up"),
        ]
        for column in 0 ..< columns {
            let x = labelWidth + cell * CGFloat(column)
            let isDark = column >= times.count
            let t = isDark ? times[column - times.count + 1] : times[column]
            text(String(format: "%@%.2f s", isDark ? "dark " : "", t), x + 30, height - header + 7, .secondaryLabelColor)
            for (row, entry) in rows.enumerated() {
                let origin = CGPoint(x: x, y: height - header - cell * CGFloat(row + 1))
                let rect = CGRect(origin: origin, size: CGSize(width: cell, height: cell)).insetBy(dx: 2, dy: 2)
                ctx.setFillColor(isDark ? dark : light)
                ctx.fill(rect)
                ctx.saveGState()
                ctx.clip(to: rect)
                if case .drag = entry.1 {
                    let state = dragStates[column]
                    drawDrag(progress: state.0, released: state.1, origin: origin, in: ctx)
                    text(state.2, origin.x + 8, origin.y + 6, isDark ? .white.withAlphaComponent(0.6) : .secondaryLabelColor)
                } else {
                    draw(entry.1.effect, at: t, hotspot: CGPoint(x: origin.x + cell / 2, y: origin.y + cell / 2), in: ctx)
                }
                ctx.restoreGState()
                if column == 0 {
                    text(entry.0, 12, origin.y + cell / 2 - 8, .labelColor)
                }
            }
        }
        return ctx.makeImage()
    }

    /// Renders `kind` alone on the light background and returns its pixels (premultiplied RGBA, y-down rows).
    private static func render(_ kind: ActionOverlayKind, at t: TimeInterval) -> (pixels: [UInt8], side: Int, hotspot: Int)? {
        guard let ctx = makeContext(width: cell, height: cell, background: light) else { return nil }
        let hotspot = CGPoint(x: cell / 2, y: cell / 2)
        for mark in kind.effect.marks {
            if let state = mark.state(at: t) { drawMark(mark, state: state, hotspot: hotspot, in: ctx) }
        }
        guard let image = ctx.makeImage(), let data = image.dataProvider?.data as Data? else { return nil }
        let side = image.width
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for row in 0 ..< side {
            let src = row * image.bytesPerRow
            pixels.replaceSubrange(row * side * 4 ..< (row + 1) * side * 4, with: data[src ..< src + side * 4])
        }
        return (pixels, side, side / 2)
    }

    /// Distinct tinted strokes crossed walking left from the hotspot along its row.
    private static func ringsLeftOfHotspot(_ kind: ActionOverlayKind, at t: TimeInterval) -> Int {
        guard let (pixels, side, hotspot) = render(kind, at: t) else { return -1 }
        var runs = 0
        var inside = false
        for x in stride(from: hotspot, through: 0, by: -1) {
            let i = (hotspot * side + x) * 4
            // Background red is 245; the accent pulls red down.
            let tinted = Int(pixels[i]) < 236
            if tinted && !inside { runs += 1 }
            inside = tinted
        }
        return runs
    }

    /// Mean offset (points, y-up) of tinted pixels from the hotspot.
    private static func inkCentroid(of kind: ActionOverlayKind, at t: TimeInterval) -> CGVector {
        guard let (pixels, side, hotspot) = render(kind, at: t) else { return .zero }
        var sum = CGVector.zero
        var count: CGFloat = 0
        for y in 0 ..< side {
            for x in 0 ..< side where Int(pixels[(y * side + x) * 4]) < 236 {
                sum.dx += CGFloat(x - hotspot)
                sum.dy += CGFloat(hotspot - y)
                count += 1
            }
        }
        guard count > 0 else { return .zero }
        return CGVector(dx: sum.dx / count / scale, dy: sum.dy / count / scale)
    }
}
