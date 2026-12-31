import AppKit
import Darwin
import ProactiveFileCardCore
import Testing
@testable import ProactiveFileCardUI

@MainActor
final class EventSink {
    var events: [CardEvent] = []
}

/// Work the controller schedules, run when the test says.
@MainActor
final class Later {
    final class Item: CardTimer {
        let delay: TimeInterval
        var work: (@MainActor () -> Void)?
        init(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
            self.delay = delay
            self.work = work
        }
        func cancel() { work = nil }
    }

    private(set) var items: [Item] = []
    var pending: [Item] { items.filter { $0.work != nil } }

    func schedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> CardTimer {
        let item = Item(delay, work)
        items.append(item)
        return item
    }

    func runAll() {
        let due = pending
        items.removeAll()
        for item in due { item.work?() }
    }
}

/// Display frames, stepped by the test.
@MainActor
final class Frames {
    final class Stop: CardTimer {
        weak var frames: Frames?
        func cancel() { frames?.tick = nil }
    }

    var tick: (@MainActor (TimeInterval) -> Bool)?

    func start(_ tick: @escaping @MainActor (TimeInterval) -> Bool) -> CardTimer {
        self.tick = tick
        let stop = Stop()
        stop.frames = self
        return stop
    }

    /// Runs frames at 120 a second until the ticking stops or `seconds` pass.
    func run(_ seconds: Double) {
        var time = 0.0
        while let tick, time < seconds {
            time += 1.0 / 120
            if !tick(time) { self.tick = nil }
        }
    }
}

@MainActor
struct Harness {
    let controller: CardController
    let sink = EventSink()
    let later = Later()
    let frames = Frames()

    init(
        reduceTransparency: Bool = false, increaseContrast: Bool = false, reduceMotion: Bool = false,
        keepProductionRepost: Bool = false
    ) {
        let sink = self.sink, later = self.later, frames = self.frames
        controller = CardController(emit: { sink.events.append($0) })
        controller.screens = {
            [(CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 0, y: 0, width: 1512, height: 949))]
        }
        controller.primaryScreenHeight = { 982 }
        controller.reduceMotion = { reduceMotion }
        controller.reduceTransparency = { reduceTransparency }
        controller.increaseContrast = { increaseContrast }
        controller.pointerLocation = { NSPoint(x: -500, y: -500) }
        controller.after = { delay, work in later.schedule(delay, work) }
        controller.frames = { tick in frames.start(tick) }
        controller.terminate = {}
        controller.afterFirstFrame = { work in work() }
        controller.isPanelPresented = { panel, _ in panel.isVisible }
        controller.canPostEvents = { true }
        if !keepProductionRepost {
            controller.repostScroll = { _ in }
        }
        controller.pressedMouseButtons = { 0 }
    }

    func card(
        _ id: String = "c1", y: Double = 800, autoDismissMs: Int = 0, preview: Bool = false,
        path: String = "/Users/lin/Downloads/Q4 Review.pdf"
    ) -> CardContent {
        CardContent(
            cardId: id, fileName: "Q4 Review.pdf", fileExtension: "PDF", fileKind: .file,
            filePath: path, reason: "Downloaded just now", actionMode: .attach, primaryActionLabel: "Attach",
            anchorRect: AnchorRect(x: 200, y: y, width: 600, height: 40),
            preview: preview, autoDismissMs: autoDismissMs, dismissLabel: "Dismiss"
        )
    }

    /// The controls where the content lays them out (content space), so tests need no layout pass.
    func layOut() {
        let width = controller.model.contentWidth
        controller.model.regions = [
            .visual: CGRect(x: 0, y: 4, width: 28, height: 36),
            .title: CGRect(x: 38, y: 6.5, width: 90, height: 16),
            .subtitle: CGRect(x: 38, y: 23.5, width: 112, height: 14),
            .primary: CGRect(x: width - 18 - 6 - 57, y: 10, width: 57, height: 24),
            .dismiss: CGRect(x: width - 18, y: 13, width: 18, height: 18),
        ]
    }

    /// A point of a part in the host view (top-left origin).
    func point(_ part: CardPart, dx: CGFloat = 0) -> CGPoint {
        let region = controller.model.regions[part]!
        let insets = controller.model.insets
        return CGPoint(x: region.midX + insets.left + dx, y: region.midY + insets.top)
    }

    func screenPoint(_ viewPoint: CGPoint) -> NSPoint {
        let window = controller.hostingView.convert(viewPoint, to: nil)
        return controller.panel.convertPoint(toScreen: window)
    }

    func press(_ part: CardPart, at now: TimeInterval = 100) {
        controller.pressBegan(at: point(part))
        controller.pressEnded(at: point(part), now: now)
    }
}

@Suite(.serialized)
@MainActor
struct CardControllerTests {
    @Test func thePanelNeverTakesTheKeyboardOrFocusAndDrawsNoCard() {
        let harness = Harness()
        let panel = harness.controller.panel
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.ignoresMouseEvents)
        #expect(!panel.isMovable)
        #expect(panel.level == .normal)
        #expect(!panel.hasShadow)
        #expect(!panel.isOpaque)
    }

    /// The content's right edge on the box's, 10pt above it; the field around
    /// it stops 2pt short of the box, so the words being typed are never blurred.
    @Test func itSitsJustAboveTheMessageBoxAndItsBlurNeverReachesIt() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        // The box is 600pt wide at x 200, 40pt tall at AX y 800: AppKit y 142…182.
        let width = controller.model.contentWidth
        #expect(controller.placement?.cardFrame == CGRect(x: 800 - width, y: 192, width: width, height: 44))
        let apron = FieldMetrics.apron
        #expect(controller.panel.frame == CGRect(
            x: 800 - width - apron, y: 184, width: width + apron * 2, height: 44 + apron + 8
        ))
        #expect(controller.panel.frame.minY - 182 == 2)
        #expect(controller.panel.isVisible)
        #expect(!controller.panel.isKeyWindow)
    }

    /// `shown` waits for the first frame; a card replaced before it never gets one.
    @Test func shownWaitsForTheFirstFrameAndIsNeverStale() {
        let harness = Harness()
        let controller = harness.controller
        var pending: [@MainActor () -> Void] = []
        controller.afterFirstFrame = { work in pending.append(work) }
        controller.show(harness.card("c1"))
        #expect(harness.sink.events.isEmpty)
        controller.show(harness.card("c2", y: 600))
        pending.forEach { $0() }
        #expect(harness.sink.events == [.shown(cardId: "c2")])
        controller.handle(.hide(cardId: "c2", immediate: true))
        #expect(harness.sink.events.last == .closed(cardId: "c2", reason: .hidden))
    }

    @Test func aShownSuggestionIsReportedOnceItIsOnScreen() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        #expect(harness.sink.events == [.shown(cardId: "c1")])
        // Shown again where it is, or followed to a moved box: no second `shown`.
        controller.show(harness.card())
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 220, y: 780, width: 600, height: 40)))
        #expect(harness.sink.events == [.shown(cardId: "c1")])
    }

    @Test func aSuggestionWithNoRoomIsSkippedAndTheOneOnScreenMakesWay() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card("c1"))
        defer { controller.finishLeaving() }
        var tall = harness.card("c2")
        tall.placementSpec = .anchored(anchorRect: AnchorRect(x: 100, y: 60, width: 600, height: 880), placement: .outside)
        controller.show(tall)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"), .skipped(cardId: "c2", reason: .noRoom), .closed(cardId: "c1", reason: .replaced),
        ])
        #expect(!controller.isShowing)
        var nowhere = harness.card("c3")
        nowhere.placementSpec = .anchored(anchorRect: AnchorRect(x: 0, y: 0, width: 0, height: 0), placement: .outside)
        controller.show(nowhere)
        #expect(harness.sink.events.last == .skipped(cardId: "c3", reason: .noScreen))
    }

    @Test func anotherSuggestionReplacesTheOneOnScreen() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card("c1"))
        defer { controller.finishLeaving() }
        controller.show(harness.card("c2", y: 600))
        #expect(harness.sink.events == [
            .shown(cardId: "c1"), .closed(cardId: "c1", reason: .replaced), .shown(cardId: "c2"),
        ])
        #expect(controller.model.content?.cardId == "c2")
    }

    @Test func aHideLeavesQuietlyAndAnImmediateHideInTheSameFrame() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card("c1"))
        controller.handle(.hide(cardId: "c1", immediate: false))
        #expect(controller.isExiting)
        #expect(controller.panel.ignoresMouseEvents)
        #expect(harness.sink.events.last == .closed(cardId: "c1", reason: .hidden))
        controller.finishLeaving()

        controller.show(harness.card("c2"))
        controller.handle(.hide(cardId: "c2", immediate: true))
        #expect(!controller.panel.isVisible)
        #expect(controller.model.content == nil)
        #expect(harness.sink.events.last == .closed(cardId: "c2", reason: .hidden))
        #expect(controller.isIdle)
    }

    @Test func aHideForAnotherCardChangesNothing() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card("c1"))
        defer { controller.finishLeaving() }
        controller.handle(.hide(cardId: "c0", immediate: true))
        #expect(controller.isShowing)
        controller.handle(.updateMode(cardId: "c0", actionMode: .copyOrDrag, primaryActionLabel: "Copy file", notice: nil))
        #expect(controller.model.primaryActionLabel == "Attach")
    }

    @Test func quittingClosesTheSuggestionFirst() {
        let harness = Harness()
        let controller = harness.controller
        var quit = false
        controller.terminate = { quit = true }
        controller.show(harness.card("c1"))
        controller.handle(.quit)
        #expect(harness.sink.events.last == .closed(cardId: "c1", reason: .quit))
        #expect(!controller.panel.isVisible)
        #expect(quit)
    }

    @Test func attachSendsOneActionPerPress() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        harness.press(.primary, at: 100)
        harness.press(.primary, at: 100.3)
        #expect(harness.sink.events == [.shown(cardId: "c1"), .action(cardId: "c1", action: .attach)])
        harness.press(.primary, at: 101)
        #expect(harness.sink.events.count == 3)
        // Main decides what comes next; the suggestion stays until it says.
        #expect(controller.isShowing)
    }

    /// The press shows the moment the button goes down; it acts on release,
    /// and not at all if the pointer has left the button.
    @Test func aPressShowsOnTheWayDownAndActsOnlyOnARelease() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        controller.pressBegan(at: harness.point(.primary))
        #expect(controller.model.pressed == .primary)
        #expect(harness.sink.events == [.shown(cardId: "c1")])
        controller.pressMoved(to: harness.point(.title))
        #expect(controller.model.hovered == nil)
        controller.pressEnded(at: harness.point(.title))
        #expect(harness.sink.events == [.shown(cardId: "c1")])
        #expect(controller.model.pressed == nil)
    }

    /// P1-1: the capsule's right end attaches; the × starts half-way across the 6pt between them.
    @Test func theCapsulesRightEndAttachesAndTheXNeverCoversIt() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        let primary = controller.model.regions[.primary]!
        let insets = controller.model.insets
        func at(_ x: CGFloat) -> CardTarget? {
            controller.target(at: CGPoint(x: x + insets.left, y: primary.midY + insets.top))
        }
        #expect(at(primary.maxX - 0.5) == .primary)
        #expect(at(primary.maxX + 2.5) == .primary)
        #expect(at(primary.maxX + 3.5) == .dismiss)
        controller.pressBegan(at: CGPoint(x: primary.maxX - 1 + insets.left, y: primary.midY + insets.top))
        controller.pressEnded(at: CGPoint(x: primary.maxX - 1 + insets.left, y: primary.midY + insets.top), now: 100)
        #expect(harness.sink.events.last == .action(cardId: "c1", action: .attach))
    }

    /// Only the controls (and the draggable icon + filename) take the pointer: the subtitle,
    /// the room below and around them, and the blur let every click, scroll and hover through.
    @Test func thePointerReachesOnlyTheControls() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        let hosting = controller.hostingView
        #expect(controller.target(at: harness.point(.title)) == .visual)
        #expect(controller.target(at: harness.point(.subtitle)) == nil)
        #expect(controller.target(at: CGPoint(x: 4, y: 4)) == nil)
        #expect(hosting.hitTest(hosting.convert(harness.point(.subtitle), to: hosting.superview)) == nil)
        #expect(hosting.hitTest(hosting.convert(CGPoint(x: 4, y: 4), to: hosting.superview)) == nil)
        #expect(controller.target(at: harness.point(.visual)) == .visual)
        #expect(controller.target(at: harness.point(.dismiss)) == .dismiss)

        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.subtitle)))
        #expect(controller.panel.ignoresMouseEvents)
        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.title)))
        #expect(!controller.panel.ignoresMouseEvents)
        #expect(controller.model.hovered == .visual)
        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.primary)))
        #expect(!controller.panel.ignoresMouseEvents)
        #expect(controller.model.hovered == .primary)
    }

    @Test func draggingFromTitleCoversVisualGapStopsAboveSubtitleAndStartsDrag() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        let visual = controller.model.regions[.visual]!
        let title = controller.model.regions[.title]!
        let subtitle = controller.model.regions[.subtitle]!
        let insets = controller.model.insets
        func at(_ x: CGFloat, _ y: CGFloat) -> CardTarget? {
            controller.target(at: CGPoint(x: x + insets.left, y: y + insets.top))
        }
        // Gap between icon and filename stays continuously draggable with no dead zone.
        #expect(at(visual.maxX + 2, title.midY) == .visual)
        #expect(at(title.minX - 2, title.midY) == .visual)
        #expect(at((visual.maxX + title.minX) / 2, title.midY) == .visual)
        // Bottom edge stops strictly at title.maxY: inside title.maxY hits, 1pt below title and subtitle top pass through.
        #expect(at(title.midX, title.maxY - 0.5) == .visual)
        #expect(at(title.midX, title.maxY) == nil)
        #expect(at(title.midX, title.maxY + 1) == nil)
        #expect(at(subtitle.midX, subtitle.minY) == nil)
        // Pressing on title arms `.visual` drag, moving past the drag threshold keeps `.visual` pressed, and entering drag emits `drag_started`.
        let start = harness.point(.title)
        #expect(controller.pressBegan(at: start) == .visual)
        #expect(controller.isPressing(.visual))
        let dragged = CGPoint(x: start.x + 8, y: start.y)
        controller.pressMoved(to: dragged)
        #expect(controller.isPressing(.visual))
        controller.dragBegan()
        #expect(controller.isDragging)
        #expect(harness.sink.events.last == .action(cardId: "c1", action: .dragStarted))
    }

    @Test func aPreviewOrAPathlessFileIsNeverDragged() {
        for content in [Harness().card(preview: true), Harness().card(path: "")] {
            let harness = Harness()
            let controller = harness.controller
            controller.show(content)
            harness.layOut()
            // The file is no control then: the pointer goes through both icon and filename.
            #expect(controller.target(at: harness.point(.visual)) == nil)
            #expect(controller.target(at: harness.point(.title)) == nil)
            controller.dragBegan()
            #expect(!controller.isDragging)
            #expect(harness.sink.events == [.shown(cardId: "c1")])
            controller.finishLeaving()
        }
    }

    @Test func aScrollOverTheSuggestionGoesToTheConversation() throws {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        let over = harness.screenPoint(harness.point(.primary))
        controller.pointerLocation = { over }
        controller.syncPointerPassThrough(at: over)
        #expect(!controller.panel.ignoresMouseEvents)
        let scroll = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0
        ).flatMap(NSEvent.init(cgEvent:)))
        controller.letScrollThrough(scroll)
        #expect(controller.panel.ignoresMouseEvents)
        controller.syncPointerPassThrough(at: over)
        #expect(controller.panel.ignoresMouseEvents)
        // The scrolling stops; the pointer has not moved: a click reaches the button again.
        #expect(harness.later.pending.count == 1)
        harness.later.runAll()
        #expect(!controller.panel.ignoresMouseEvents)
    }

    /// Another app's drag passing over a control is not caught.
    @Test func anotherAppsDragPassesOverTheControls() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        controller.pressedMouseButtons = { 1 }
        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.primary)))
        #expect(controller.panel.ignoresMouseEvents)
        #expect(controller.model.hovered == nil)
        controller.pressedMouseButtons = { 0 }
        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.primary)))
        #expect(!controller.panel.ignoresMouseEvents)
    }

    /// The tick that found the panel goes on to the window below, once; a
    /// tick this host posted is never posted again.
    @Test func theFirstScrollTickIsHandedOnOnce() throws {
        let harness = Harness()
        let controller = harness.controller
        controller.canPostEvents = { true }
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        // Over a control, the panel takes the pointer.
        controller.panel.ignoresMouseEvents = false
        var reposted: [(event: NSEvent, passesThrough: Bool)] = []
        controller.repostScroll = { reposted.append(($0, controller.panel.ignoresMouseEvents)) }
        let tick = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0
        ))
        controller.hostingView.scrollWheel(with: try #require(NSEvent(cgEvent: tick)))
        #expect(reposted.count == 1)
        #expect(reposted.first?.event.cgEvent?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -4)
        // Handed on only once the panel lets the pointer through.
        #expect(reposted.first?.passesThrough == true)
        let back = try #require(tick.copy())
        back.setIntegerValueField(.eventSourceUserData, value: CardController.repostMark)
        controller.hostingView.scrollWheel(with: try #require(NSEvent(cgEvent: back)))
        #expect(reposted.count == 1)
    }

    /// Before capture, WindowServer masks out `scrollWheel` on the panel even while
    /// controls accept clicks, so native scrolling reaches the window below without
    /// requiring PostEvent permission.
    @Test func scrollWheelIsMaskedOutAtWindowServerWhileControlsStayClickable() throws {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        controller.panel.ignoresMouseEvents = false
        #expect(controller.panel.scrollMaskedAtWindowServer)
        let mask = try #require(BackdropPrivate.windowEventMask(controller.panel))
        #expect((mask & BackdropPrivate.scrollWheelEventBit) == 0)
        #expect((mask & (UInt32(1) << UInt32(CGEventType.leftMouseDown.rawValue))) != 0)
    }

    /// Even with PostEvent permission denied (`canPostEvents == false`), a single
    /// scroll tick dispatched over a control reaches an independent receiving window
    /// below exactly once, with zero synthetic event reposts.
    @Test func theFirstScrollTickReachesAnIndependentWindowBelowWithoutPostPermission() throws {
        final class ScrollSinkView: NSView {
            var deltas: [Int64] = []
            override func scrollWheel(with event: NSEvent) {
                deltas.append(event.cgEvent?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) ?? 0)
            }
        }
        let harness = Harness()
        let controller = harness.controller
        let realScreen = try #require(NSScreen.screens.first)
        controller.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        controller.primaryScreenHeight = { realScreen.frame.height }
        controller.canPostEvents = { false }
        var repostCalls = 0
        controller.repostScroll = { _ in repostCalls += 1 }

        controller.show(harness.card(y: Double(realScreen.frame.height - 260)))
        defer { controller.finishLeaving() }

        let below = NSWindow(
            contentRect: controller.panel.frame.insetBy(dx: -20, dy: -20),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let belowView = ScrollSinkView(frame: NSRect(origin: .zero, size: below.frame.size))
        below.contentView = belowView
        below.isOpaque = true
        below.backgroundColor = .white
        below.level = .normal
        below.display()
        below.orderFrontRegardless()
        defer { below.orderOut(nil) }

        controller.panel.order(.above, relativeTo: below.windowNumber)
        controller.panel.ignoresMouseEvents = false
        controller.pointerLocation = {
            NSPoint(x: controller.panel.frame.midX, y: controller.panel.frame.midY)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let tick = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0
        ))
        controller.hostingView.scrollWheel(with: try #require(NSEvent(cgEvent: tick)))
        #expect(belowView.deltas == [-4])
        #expect(repostCalls == 0)
        #expect(controller.panel.ignoresMouseEvents)

        let back = try #require(tick.copy())
        back.setIntegerValueField(.eventSourceUserData, value: CardController.repostMark)
        controller.hostingView.scrollWheel(with: try #require(NSEvent(cgEvent: back)))
        #expect(belowView.deltas == [-4])
    }

    /// Fail closed: when WindowServer scroll masking cannot be confirmed AND the host lacks
    /// PostEvent permission, neither `show` nor hovering a control ever leaves the panel
    /// intercepting external apps' scroll events.
    @Test func failsClosedWhenScrollMaskUnavailableAndNoPostPermission() throws {
        // 1. Unavailable at show time -> skipped, panel stays click/scroll-through and ordered out.
        let harness1 = Harness()
        let c1 = harness1.controller
        c1.canPostEvents = { false }
        c1.panel.maskScrollWheel = { _ in false }
        c1.show(harness1.card())
        defer { c1.finishLeaving() }

        #expect(harness1.sink.events == [.skipped(cardId: "c1", reason: .scrollPassThroughUnavailable)])
        #expect(c1.panel.ignoresMouseEvents)
        #expect(!c1.panel.isVisible)

        // 2. Mask succeeds at show time, then fails when pointer hovers a control -> reverts to
        // ignoresMouseEvents = true and withdraws with closed(.scrollPassThroughUnavailable).
        let harness2 = Harness()
        let c2 = harness2.controller
        c2.canPostEvents = { false }
        c2.panel.maskScrollWheel = { _ in true }
        c2.show(harness2.card())
        defer { c2.finishLeaving() }

        #expect(harness2.sink.events.contains(.shown(cardId: "c1")))
        c2.panel.maskScrollWheel = { _ in false }
        c2.syncPointerPassThrough(at: harness2.screenPoint(harness2.point(.primary)))
        #expect(c2.panel.ignoresMouseEvents)
        #expect(!c2.panel.isVisible)
        #expect(harness2.sink.events.contains(.closed(cardId: "c1", reason: .scrollPassThroughUnavailable)))
    }

    /// Real cross-process external window verification: spawns a separate OS process owning its
    /// own `NSWindow`, stacks the panel directly above it, and verifies:
    /// (1) success path (zero PostEvent permission): WindowServer scrollWheel bit is cleared while
    ///     clicks stay armed and the external process's window sits directly beneath the control;
    ///     on an unlocked session a real 1-tick CGEvent scroll reaches the external process once;
    /// (2) degraded path (scroll mask fails, zero PostEvent permission): card fails closed via
    ///     `skipped(.scrollPassThroughUnavailable)` with `ignoresMouseEvents == true`;
    /// (3) degraded mask WITH PostEvent permission: cross-process repost hands the tick on once
    ///     (delivered to the external process once, never twice).
    @Test func crossProcessExternalWindowScrollPassThroughSuccessAndDegradedPaths() throws {
        let realScreen = try #require(NSScreen.screens.first)
        let cardY = Double(realScreen.frame.height - 260)

        let helperURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proactive-scroll-sink-\(UUID().uuidString).swift")
        let helperSource = """
        import AppKit
        let x = Double(CommandLine.arguments[1])!
        let y = Double(CommandLine.arguments[2])!
        let w = Double(CommandLine.arguments[3])!
        let h = Double(CommandLine.arguments[4])!
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        final class Sink: NSView {
            override func scrollWheel(with event: NSEvent) {
                let d = event.cgEvent?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) ?? Int64(event.scrollingDeltaY)
                print("SCROLL \\(d)")
                fflush(stdout)
            }
        }
        let win = NSWindow(
            contentRect: NSRect(x: x, y: y, width: w, height: h),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        win.contentView = Sink(frame: NSRect(x: 0, y: 0, width: w, height: h))
        win.isOpaque = true
        win.backgroundColor = .white
        win.level = .normal
        win.display()
        win.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        print("READY \\(ProcessInfo.processInfo.processIdentifier) \\(win.windowNumber)")
        fflush(stdout)
        let deadline = Date().addingTimeInterval(15)
        while let ev = app.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
            if ev.type == .scrollWheel, ev.windowNumber == 0 {
                // `CGEvent.postToPid` on a locked screen has windowNumber == 0 so AppKit does not route it
                // to a view; report it distinctly from a real WindowServer view hit (`SCROLL`).
                let d = ev.cgEvent?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) ?? Int64(ev.scrollingDeltaY)
                print("PID_QUEUE \\(d)")
                fflush(stdout)
            }
            app.sendEvent(ev)
        }
        """
        try helperSource.write(to: helperURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: helperURL) }

        // Determine panel rect via a real show, then place the external child window directly behind it.
        let probe = Harness()
        probe.controller.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        probe.controller.primaryScreenHeight = { realScreen.frame.height }
        probe.controller.canPostEvents = { false }
        probe.controller.show(probe.card(y: cardY))
        let targetRect = probe.controller.panel.frame.insetBy(dx: -24, dy: -24)
        probe.controller.finishLeaving()

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        child.arguments = [
            helperURL.path,
            "\(targetRect.minX)", "\(targetRect.minY)", "\(targetRect.width)", "\(targetRect.height)",
        ]
        let outPipe = Pipe()
        child.standardOutput = outPipe
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }

        var readBuffer = Data()
        func readLine(timeout: TimeInterval) -> String? {
            let limit = Date().addingTimeInterval(timeout)
            let fd = outPipe.fileHandleForReading.fileDescriptor
            while Date() < limit {
                if let nl = readBuffer.firstIndex(of: 0x0A) {
                    let lineData = readBuffer.prefix(upTo: nl)
                    readBuffer.removeSubrange(...nl)
                    return String(data: lineData, encoding: .utf8)
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 25) > 0 {
                    var chunk = [UInt8](repeating: 0, count: 512)
                    let n = Darwin.read(fd, &chunk, chunk.count)
                    if n > 0 { readBuffer.append(contentsOf: chunk[0 ..< n]) }
                    else { break }
                }
            }
            return nil
        }

        let readyLine = try #require(readLine(timeout: 10))
        let parts = readyLine.split(separator: " ")
        #expect(parts.count == 3 && parts[0] == "READY")
        let childPid = try #require(pid_t(parts[1]))
        let childWin = try #require(Int(parts[2]))
        #expect(childPid != ProcessInfo.processInfo.processIdentifier)
        #expect(NSApp.window(withWindowNumber: childWin) == nil)

        let sessionInfo = CGSessionCopyCurrentDictionary() as? [String: Any]
        let screenLocked = (sessionInfo?["CGSSessionScreenIsLocked"] as? Int ?? 0) != 0

        // (1) Success path: real SkyLight scroll mask, zero PostEvent permission.
        let hSuccess = Harness()
        let cSuccess = hSuccess.controller
        cSuccess.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        cSuccess.primaryScreenHeight = { realScreen.frame.height }
        cSuccess.canPostEvents = { false }
        cSuccess.show(hSuccess.card(y: cardY))
        defer { cSuccess.finishLeaving() }
        cSuccess.panel.order(.above, relativeTo: childWin)
        let primaryScreenPt = hSuccess.screenPoint(hSuccess.point(.primary))
        cSuccess.syncPointerPassThrough(at: primaryScreenPt)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        #expect(!cSuccess.panel.ignoresMouseEvents)
        #expect(cSuccess.panel.scrollMaskedAtWindowServer)
        let liveMask = try #require(BackdropPrivate.windowEventMask(cSuccess.panel))
        #expect((liveMask & BackdropPrivate.scrollWheelEventBit) == 0)
        #expect((liveMask & (UInt32(1) << UInt32(CGEventType.leftMouseDown.rawValue))) != 0)
        #expect(NSWindow.windowNumber(at: primaryScreenPt, belowWindowWithWindowNumber: cSuccess.panel.windowNumber) == childWin)
        if !screenLocked, CGPreflightPostEventAccess() {
            let ev = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0))
            ev.location = CGPoint(x: primaryScreenPt.x, y: realScreen.frame.height - primaryScreenPt.y)
            ev.post(tap: .cgSessionEventTap)
            // Must land on the external window's Sink view exactly once (never dropped, never doubled).
            let got = readLine(timeout: 1.5)
            #expect(got == "SCROLL -4")
            #expect(readLine(timeout: 0.25) == nil)
        }
        cSuccess.finishLeaving()

        // (2) Degraded path: scroll mask unavailable, zero PostEvent permission -> fails closed.
        let hDegraded = Harness()
        let cDegraded = hDegraded.controller
        cDegraded.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        cDegraded.primaryScreenHeight = { realScreen.frame.height }
        cDegraded.canPostEvents = { false }
        cDegraded.panel.maskScrollWheel = { _ in false }
        cDegraded.show(hDegraded.card(y: cardY))
        defer { cDegraded.finishLeaving() }
        #expect(hDegraded.sink.events == [.skipped(cardId: "c1", reason: .scrollPassThroughUnavailable)])
        #expect(cDegraded.panel.ignoresMouseEvents)
        #expect(!cDegraded.panel.isVisible)

        // (3) Degraded mask WITH PostEvent permission -> cross-process repost fires once and delivers once.
        let hRepost = Harness(keepProductionRepost: true)
        let cRepost = hRepost.controller
        cRepost.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        cRepost.primaryScreenHeight = { realScreen.frame.height }
        cRepost.canPostEvents = { true }
        cRepost.panel.maskScrollWheel = { _ in false }
        var repostedCount = 0
        if screenLocked {
            // On a locked session `.cgSessionEventTap` is shielded by loginwindow; verify the repost
            // branch runs once with `ignoresMouseEvents == true` and reaches `childPid` once.
            cRepost.repostScroll = { event in
                #expect(cRepost.panel.ignoresMouseEvents)
                repostedCount += 1
                if let copy = event.cgEvent?.copy() {
                    copy.setIntegerValueField(.eventSourceUserData, value: CardController.repostMark)
                    copy.postToPid(childPid)
                }
            }
        } else {
            let productionRepost = cRepost.repostScroll
            cRepost.repostScroll = { event in
                #expect(cRepost.panel.ignoresMouseEvents)
                repostedCount += 1
                productionRepost(event)
            }
        }
        cRepost.show(hRepost.card(y: cardY))
        defer { cRepost.finishLeaving() }
        cRepost.panel.order(.above, relativeTo: childWin)
        let repostPt = hRepost.screenPoint(hRepost.point(.primary))
        cRepost.syncPointerPassThrough(at: repostPt)
        #expect(!cRepost.panel.ignoresMouseEvents)
        let tick = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0))
        tick.location = CGPoint(x: repostPt.x, y: realScreen.frame.height - repostPt.y)
        cRepost.hostingView.scrollWheel(with: try #require(NSEvent(cgEvent: tick)))
        #expect(repostedCount == 1)
        #expect(cRepost.panel.ignoresMouseEvents)
        if screenLocked {
            let delivered = try #require(readLine(timeout: 2.0))
            #expect(delivered == "PID_QUEUE -4")
            #expect(readLine(timeout: 0.25) == nil)
        } else if CGPreflightPostEventAccess() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let delivered = try #require(readLine(timeout: 2.0))
            #expect(delivered == "SCROLL -4")
            #expect(readLine(timeout: 0.25) == nil)
        }
        // Loop-back marked scroll must not repost again.
        let back = try #require(tick.copy())
        back.setIntegerValueField(.eventSourceUserData, value: CardController.repostMark)
        cRepost.hostingView.scrollWheel(with: try #require(NSEvent(cgEvent: back)))
        #expect(repostedCount == 1)
    }

    /// If another opaque window completely covers the panel before its first display
    /// refresh fires, the host emits `skipped(.occluded)` instead of `shown`, so Main
    /// never charges exposure budget or records a first-frame latency sample.
    @Test func anOccludedPanelIsSkippedAndNeverReportsShown() throws {
        let harness = Harness()
        let controller = harness.controller
        let realScreen = try #require(NSScreen.screens.first)
        controller.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        controller.primaryScreenHeight = { realScreen.frame.height }
        controller.isPanelPresented = { panel, rect in
            panel.isVisible && !CardController.isCoveredByWindowAbove(panelNumber: panel.windowNumber, rectInCG: rect)
        }
        var pendingFrame: (@MainActor () -> Void)?
        controller.afterFirstFrame = { pendingFrame = $0 }

        controller.show(harness.card(y: Double(realScreen.frame.height - 260)))
        defer { controller.finishLeaving() }

        let cover = NSWindow(
            contentRect: controller.panel.frame.insetBy(dx: -20, dy: -20),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        cover.isOpaque = true
        cover.backgroundColor = .white
        cover.alphaValue = 1
        cover.level = .normal
        cover.display()
        cover.order(.above, relativeTo: controller.panel.windowNumber)
        defer { cover.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        #expect(CardController.isCoveredByWindowAbove(
            panelNumber: controller.panel.windowNumber, rectInCG: controller.contentRectInCG()
        ))
        // Default production check also refuses an unpresented/occluded panel.
        if !controller.panel.occlusionState.contains(.visible) {
            #expect(!CardController.defaultIsPanelPresented(controller.panel, contentRectInCG: controller.contentRectInCG()))
        }

        let fire = try #require(pendingFrame)
        fire()
        #expect(harness.sink.events == [.skipped(cardId: "c1", reason: .occluded)])
        #expect(!controller.panel.isVisible)
    }

    /// The Dock and Notification Center keep whole-screen windows above every app window (layers 20 and 21) that
    /// report alpha 1 but draw almost nothing. They are not another app covering the card: the card is still shown.
    @Test func aWholeScreenSystemOverlayAboveDoesNotOccludeTheCard() throws {
        let harness = Harness()
        let controller = harness.controller
        let realScreen = try #require(NSScreen.screens.first)
        controller.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        controller.primaryScreenHeight = { realScreen.frame.height }
        controller.show(harness.card(y: Double(realScreen.frame.height - 260)))
        defer { controller.finishLeaving() }

        let overlay = NSWindow(contentRect: realScreen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.alphaValue = 1
        overlay.level = .dock
        overlay.ignoresMouseEvents = true
        overlay.orderFrontRegardless()
        defer { overlay.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        #expect(!CardController.isCoveredByWindowAbove(
            panelNumber: controller.panel.windowNumber, rectInCG: controller.contentRectInCG()
        ))
    }

    /// AppKit marks a newly ordered panel visible only tens of milliseconds after its first frame. A card that is not
    /// presented yet on its first frames is checked again, and shown once it is, instead of being skipped at once.
    @Test func aCardNotYetPresentedOnItsFirstFrameIsShownOnceItIs() throws {
        let harness = Harness()
        let controller = harness.controller
        let realScreen = try #require(NSScreen.screens.first)
        controller.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        controller.primaryScreenHeight = { realScreen.frame.height }
        controller.afterFirstFrame = nil
        var checks = 0
        controller.isPanelPresented = { panel, _ in
            checks += 1
            return panel.isVisible && checks >= 3
        }
        controller.show(harness.card(y: Double(realScreen.frame.height - 260)))
        defer { controller.finishLeaving() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        #expect(checks >= 3)
        #expect(harness.sink.events.contains(.shown(cardId: "c1")))
        #expect(!harness.sink.events.contains(.skipped(cardId: "c1", reason: .occluded)))
    }

    /// Another app's floating panel above the card's level still covers it: the card is skipped, never reported shown.
    @Test func anOpaqueFloatingPanelAboveStillOccludesTheCard() throws {
        let harness = Harness()
        let controller = harness.controller
        let realScreen = try #require(NSScreen.screens.first)
        controller.screens = { [(realScreen.frame, realScreen.visibleFrame)] }
        controller.primaryScreenHeight = { realScreen.frame.height }
        controller.show(harness.card(y: Double(realScreen.frame.height - 260)))
        defer { controller.finishLeaving() }

        let cover = NSWindow(
            contentRect: controller.panel.frame.insetBy(dx: -20, dy: -20),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        cover.isOpaque = true
        cover.backgroundColor = .white
        cover.alphaValue = 1
        cover.level = .floating
        cover.orderFrontRegardless()
        defer { cover.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        #expect(CardController.isCoveredByWindowAbove(
            panelNumber: controller.panel.windowNumber, rectInCG: controller.contentRectInCG()
        ))
    }

    @Test func aDragOfTheFileIsReportedAndAHideWaitsForIt() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        controller.dragBegan()
        #expect(harness.sink.events.last == .action(cardId: "c1", action: .dragStarted))
        #expect(controller.model.dragging)
        controller.handle(.hide(cardId: "c1", immediate: false))
        #expect(!controller.isExiting)
        #expect(controller.panel.ignoresMouseEvents)
        controller.dragEnded(completed: false)
        #expect(controller.isExiting)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"),
            .action(cardId: "c1", action: .dragStarted),
            .action(cardId: "c1", action: .dragCancelled),
            .closed(cardId: "c1", reason: .hidden),
        ])
    }

    @Test func completedDragDuringDeferredHideEmitsDragCompletedBeforeClosed() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        controller.dragBegan()
        // AX/assistive activate must be blocked while dragging or pending deferred hide.
        controller.model.activate?(.primary)
        controller.model.activate?(.dismiss)
        controller.handle(.hide(cardId: "c1", immediate: false))
        #expect(!controller.isExiting)
        controller.model.activate?(.primary)
        controller.model.activate?(.dismiss)
        controller.dragEnded(completed: true)
        #expect(controller.isExiting)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"),
            .action(cardId: "c1", action: .dragStarted),
            .action(cardId: "c1", action: .dragCompleted),
            .closed(cardId: "c1", reason: .hidden),
        ])
        controller.dragEnded(completed: true)
        #expect(harness.sink.events.count == 4)
    }

    @Test func cancelledDragKeepsCardAliveAndResumesAutoDismiss() {
        let harness = Harness()
        let controller = harness.controller
        var clock = 100.0
        controller.now = { clock }
        controller.show(harness.card(autoDismissMs: 10_000))
        defer { controller.finishLeaving() }
        harness.layOut()
        clock += 3
        controller.dragBegan()
        #expect(harness.later.pending.isEmpty)
        clock += 20
        controller.dragEnded(completed: false)
        #expect(!controller.isExiting)
        #expect(controller.isShowing)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"),
            .action(cardId: "c1", action: .dragStarted),
            .action(cardId: "c1", action: .dragCancelled),
        ])
        #expect(harness.later.pending.map(\.delay) == [7])
        controller.dragEnded(completed: true)
        #expect(harness.sink.events.count == 3)
    }

    @Test func completedDragWithoutHideEmitsDragCompleted() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        controller.dragBegan()
        controller.dragEnded(completed: true)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"),
            .action(cardId: "c1", action: .dragStarted),
            .action(cardId: "c1", action: .dragCompleted),
        ])
    }

    @Test func dragHandleFrameUnionsVisualAndTitleAndFallsBackToVisual() throws {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()

        let visual = try #require(controller.model.regions[.visual])
        let title = try #require(controller.model.regions[.title])
        let insets = controller.model.insets
        let expectedUnion = visual.union(title).offsetBy(dx: insets.left, dy: insets.top)
        let handle = try #require(controller.dragHandleFrameInView())
        #expect(handle == expectedUnion)
        // Covers grab points from the icon's left edge all the way to the filename's tail.
        #expect(handle.contains(CGPoint(x: visual.minX + insets.left + 1, y: visual.midY + insets.top)))
        #expect(handle.contains(CGPoint(x: title.maxX + insets.left - 1, y: title.midY + insets.top)))

        // Safely falls back to `.visual` when `.title` is absent.
        controller.model.regions.removeValue(forKey: .title)
        let fallback = try #require(controller.dragHandleFrameInView())
        #expect(fallback == visual.offsetBy(dx: insets.left, dy: insets.top))
    }

    @Test func preRenderedDualDragComponentsUpdateOnShowThumbnailWidenAndStayHotPathFree() throws {
        let harness = Harness()
        let controller = harness.controller
        var img = harness.card("c1")
        img.fileName = "Screenshot 2026-12-10 at 14.32.png"
        img.fileExtension = "PNG"
        img.fileKind = .image
        img.appearance = .dark
        controller.show(img)
        defer { controller.finishLeaving() }
        harness.layOut()

        let first = try #require(controller.preparedDragImages)
        #expect(first.isDark)
        #expect(first.icon.size.width > 0 && first.icon.size.height > 0)
        #expect(first.label.size.width > 0 && first.label.size.height > 0)
        let rendersAfterShow = controller.dragImageRenderCount
        #expect(rendersAfterShow == 1)

        // Dual components use cached images with zero ImageRenderer calls on the drag hot path.
        let components = controller.dragImageComponents()
        #expect(controller.dragImageRenderCount == rendersAfterShow)
        #expect(components.count == 2)
        let iconComp = try #require(components.first { $0.key == .icon })
        let labelComp = try #require(components.first { $0.key == .label })
        let iconImg = try #require(iconComp.contents as? NSImage)
        let labelImg = try #require(labelComp.contents as? NSImage)
        #expect(iconImg.size.width > 0 && labelImg.size.width > 0)
        #expect(labelComp.frame.minX > iconComp.frame.minX)
        // In unflipped item-local coordinates, title sits near the top of the 36pt icon.
        let handle = try #require(controller.dragHandleFrameInView())
        let title = try #require(controller.model.regions[.title])
        let expectedTitleLocalMidY = handle.maxY - (title.midY + controller.model.insets.top)
        #expect(abs(labelComp.frame.midY - expectedTitleLocalMidY) < 0.5)

        // Updating thumbnail refreshes the cached icon component in place.
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        controller.handle(.updateThumbnail(cardId: "c1", thumbnailPNG: png))
        #expect(controller.dragImageRenderCount == rendersAfterShow + 1)
        let afterThumb = try #require(controller.preparedDragImages)
        #expect(afterThumb.icon.size.width > first.icon.size.width)

        // Closing or hiding immediately releases offscreen drag bitmaps with zero idle timers left.
        controller.handle(.hide(cardId: "c1", immediate: false))
        #expect(controller.preparedDragImages == nil)
        controller.finishLeaving()
        #expect(controller.preparedDragImages == nil)
        #expect(controller.isIdle)
    }

    @Test func mouseDraggedRespects4ptThresholdUsesDualComponentsAndSkipsNonDraggableCards() throws {
        func mouse(_ type: NSEvent.EventType, at viewPoint: CGPoint, in hosting: CardHostingView) throws -> NSEvent {
            let winPt = hosting.convert(viewPoint, to: nil)
            return try #require(NSEvent.mouseEvent(
                with: type, location: winPt, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: hosting.window?.windowNumber ?? 0,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }

        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()

        var capturedItems: [NSDraggingItem] = []
        controller.hostingView.onBeginFileDrag = { items, _ in
            capturedItems = items
            return true
        }

        let start = harness.point(.title)
        let rendersBeforeDrag = controller.dragImageRenderCount
        controller.hostingView.mouseDown(with: try mouse(.leftMouseDown, at: start, in: controller.hostingView))
        #expect(controller.model.pressed == .visual)
        #expect(!controller.model.dragging)

        // 3pt travel stays below the 4pt drag threshold.
        controller.hostingView.mouseDragged(
            with: try mouse(.leftMouseDragged, at: CGPoint(x: start.x + 3, y: start.y), in: controller.hostingView)
        )
        #expect(capturedItems.isEmpty)
        #expect(!controller.model.dragging)
        #expect(controller.model.pressed == .visual)

        // >= 4pt travel starts the drag with union draggingFrame, dual components, and zero hot-path renders.
        // Without AppKit's `willBeginAt` callback, `model.dragging` stays false and `mouseUp` recovers cleanly.
        controller.hostingView.mouseDragged(
            with: try mouse(.leftMouseDragged, at: CGPoint(x: start.x + 4, y: start.y), in: controller.hostingView)
        )
        #expect(capturedItems.count == 1)
        #expect(controller.dragImageRenderCount == rendersBeforeDrag)
        #expect(!controller.model.dragging)
        let item = try #require(capturedItems.first)
        #expect(item.draggingFrame == controller.dragHandleFrameInView())
        let comps = try #require(item.imageComponentsProvider?())
        #expect(comps.map(\.key) == [.icon, .label])
        controller.hostingView.mouseUp(
            with: try mouse(.leftMouseUp, at: CGPoint(x: start.x + 4, y: start.y), in: controller.hostingView)
        )
        #expect(controller.model.pressed == nil)
        #expect(!controller.model.dragging)

        // When AppKit fires `willBeginAt` -> `dragBegan()`, dragging dims and `dragEnded(completed: false)` restores.
        controller.dragBegan()
        #expect(controller.model.dragging)
        #expect(controller.model.pressed == nil)
        controller.dragEnded(completed: false)
        #expect(!controller.model.dragging)

        // Non-draggable cards (preview / empty path) never pre-render or start a drag.
        for content in [Harness().card(preview: true), Harness().card(path: "")] {
            let h2 = Harness()
            h2.controller.show(content)
            h2.layOut()
            #expect(h2.controller.preparedDragImages == nil)
            #expect(h2.controller.dragImageComponents().isEmpty)
            var started = false
            h2.controller.hostingView.onBeginFileDrag = { _, _ in started = true; return true }
            let p = h2.point(.visual)
            h2.controller.hostingView.mouseDown(with: try mouse(.leftMouseDown, at: p, in: h2.controller.hostingView))
            h2.controller.hostingView.mouseDragged(
                with: try mouse(.leftMouseDragged, at: CGPoint(x: p.x + 8, y: p.y), in: h2.controller.hostingView)
            )
            #expect(!started)
            h2.controller.finishLeaving()
        }
    }

    @Test func dragCacheSyncsOnThumbnailTruncationUpdateModeDeferredHideBackingAndAccessibility() throws {
        // 1. Long-name image: show without thumbnail -> updateThumbnail shrinks title room, recomputes shownName & label.
        let h1 = Harness()
        let c1 = h1.controller
        var scale: CGFloat = 1
        var highContrast = false
        c1.backingScale = { scale }
        c1.increaseContrast = { highContrast }
        var img = h1.card("img1")
        img.fileName = "Screenshot20261215QuarterlyArchitecture.png"
        img.fileExtension = "PNG"
        img.fileKind = .image
        img.reason = "Downloaded just now from your browser"
        img.primaryActionLabel = "Attach"
        c1.show(img)
        defer { c1.finishLeaving() }
        let nameBeforeThumb = c1.model.shownName
        let renders1 = c1.dragImageRenderCount
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        c1.handle(.updateThumbnail(cardId: "img1", thumbnailPNG: png))
        #expect(c1.model.shownName != nameBeforeThumb)
        #expect(c1.dragImageRenderCount == renders1 + 1)

        // 2. updateMode with longer button ("Attach" -> "Copy file") at maxWidth does not widen card, still refreshes label.
        let widthBeforeMode = c1.model.contentWidth
        let nameBeforeMode = c1.model.shownName
        let renders2 = c1.dragImageRenderCount
        c1.handle(.updateMode(cardId: "img1", actionMode: .copyOrDrag, primaryActionLabel: "Copy file", notice: "Changed"))
        #expect(c1.model.contentWidth == widthBeforeMode)
        #expect(c1.model.shownName != nameBeforeMode)
        #expect(c1.dragImageRenderCount == renders2 + 1)

        // 3. Backing scale & accessibility display option changes re-render cached images.
        scale = 2
        c1.hostingView.viewDidChangeBackingProperties()
        #expect(c1.preparedDragImages?.scale == 2)
        let renders3 = c1.dragImageRenderCount
        highContrast = true
        c1.accessibilityDisplayOptionsDidChange()
        #expect(c1.preparedDragImages?.increasedContrast == true)
        #expect(c1.dragImageRenderCount == renders3 + 1)

        // 4. Deferred hide during drag clears cache immediately and blocks rebuild while leaving/exiting.
        c1.dragBegan()
        c1.handle(.hide(cardId: "img1", immediate: false))
        #expect(c1.preparedDragImages == nil)
        c1.refreshDragImagesIfNeeded()
        #expect(c1.preparedDragImages == nil)
        c1.dragEnded(completed: false)
        #expect(c1.isExiting)
        c1.refreshDragImagesIfNeeded()
        #expect(c1.preparedDragImages == nil)
        c1.finishLeaving()
        #expect(c1.isIdle)
    }

    @Test func dismissLeavesAndLetsClicksThroughAtOnce() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        harness.press(.dismiss)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"), .action(cardId: "c1", action: .dismiss), .closed(cardId: "c1", reason: .dismissed),
        ])
        #expect(controller.isExiting)
        #expect(controller.panel.ignoresMouseEvents)
        #expect(controller.target(at: harness.point(.primary)) == nil)
        // Main's own hide for it changes nothing more.
        controller.handle(.hide(cardId: "c1", immediate: false))
        #expect(harness.sink.events.count == 3)
    }

    @Test func theSuggestionFollowsTheAppearanceMainAsksFor() {
        let harness = Harness()
        let controller = harness.controller
        var dark = harness.card()
        dark.appearance = .dark
        controller.show(dark)
        defer { controller.finishLeaving() }
        #expect(controller.panel.appearance?.name == .darkAqua)
        var system = harness.card("c2")
        system.appearance = .system
        controller.show(system)
        #expect(controller.panel.appearance == nil)
    }

    @Test func updateModeSwitchesTheSameSuggestionInPlace() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        let frame = controller.panel.frame
        controller.handle(.updateMode(
            cardId: "c1", actionMode: .copyOrDrag, primaryActionLabel: "Copy file", notice: "Changed — copy or drag in"
        ))
        #expect(controller.model.primaryActionLabel == "Copy file")
        #expect(controller.model.subtitle == "Changed — copy or drag in")
        // In place: the same corner by the box's end, the same height, never narrower.
        #expect(controller.panel.frame.maxX == frame.maxX)
        #expect(controller.panel.frame.minY == frame.minY)
        #expect(controller.panel.frame.height == frame.height)
        #expect(controller.panel.frame.width >= frame.width)
        harness.layOut()
        harness.press(.primary)
        #expect(harness.sink.events.last == .action(cardId: "c1", action: .copy))
    }

    @Test func theLaidOutContentReportsWhereItsPartsAre() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        controller.panel.contentView?.layoutSubtreeIfNeeded()
        controller.panel.displayIfNeeded()
        // SwiftUI hands the frames over on its next update.
        for _ in 0..<50 where controller.model.regions.count < 5 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        let regions = controller.model.regions
        let visual = regions[.visual] ?? .null
        let primary = regions[.primary] ?? .null
        let dismiss = regions[.dismiss] ?? .null
        let width = controller.model.contentWidth
        // Flush with the box's left edge, 4pt from the content's top and bottom.
        #expect(visual == CGRect(x: 0, y: 4, width: 28, height: 36))
        // The beats: capsule, 6pt, ×, flush with the content's right edge; one middle line.
        #expect(abs(dismiss.minX - primary.maxX - CardMetrics.dismissGap) < 0.01)
        #expect(abs(dismiss.maxX - width) < 0.01)
        #expect(primary.width == primary.width.rounded())
        for region in [visual, primary, dismiss] {
            #expect(abs(region.midY - CardMetrics.height / 2) < 0.01)
        }
    }
}

/// Leaving by itself after `autoDismissMs`, and nothing running once gone.
@MainActor
struct CardTimeoutTests {
    @Test func itLeavesAfterTheWaitAndSaysTimeoutOnceGone() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card(autoDismissMs: 10_000))
        #expect(harness.later.pending.map(\.delay) == [10])
        harness.later.runAll()
        #expect(controller.isExiting)
        #expect(controller.exitReason == .timeout)
        // Its exit can still be taken back, so `closed` waits for the exit to end.
        #expect(harness.sink.events == [.shown(cardId: "c1")])
        controller.finishLeaving()
        #expect(harness.sink.events == [.shown(cardId: "c1"), .closed(cardId: "c1", reason: .timeout)])
        #expect(controller.isIdle)
    }

    @Test func thePointerOnAControlHoldsTheWaitAndItResumesWhereItStopped() {
        let harness = Harness()
        let controller = harness.controller
        var clock = 1000.0
        controller.now = { clock }
        controller.show(harness.card(autoDismissMs: 10_000))
        defer { controller.finishLeaving() }
        harness.layOut()
        clock += 4
        controller.pointerMoved(to: harness.point(.primary))
        #expect(harness.later.pending.isEmpty)
        clock += 30
        controller.pointerLeft()
        #expect(harness.later.pending.map(\.delay) == [6])
    }

    @Test func thePointerComingBackDuringTheFadeKeepsIt() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card(autoDismissMs: 10_000))
        defer { controller.finishLeaving() }
        harness.layOut()
        harness.later.runAll()
        #expect(controller.isExiting)
        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.primary)))
        #expect(controller.isShowing)
        #expect(controller.model.hovered == .primary)
        #expect(harness.sink.events == [.shown(cardId: "c1")])
    }

    @Test func aHideDuringTheFadeSaysHiddenAtOnce() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card(autoDismissMs: 10_000))
        defer { controller.finishLeaving() }
        harness.later.runAll()
        controller.handle(.hide(cardId: "c1", immediate: false))
        #expect(harness.sink.events.last == .closed(cardId: "c1", reason: .hidden))
        controller.finishLeaving()
        #expect(harness.sink.events.filter { if case .closed = $0 { true } else { false } }.count == 1)
    }

    @Test func nothingRunsOnceTheSuggestionIsGone() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card(autoDismissMs: 10_000))
        harness.layOut()
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 260, y: 760, width: 600, height: 40)))
        #expect(!controller.isIdle)
        controller.handle(.hide(cardId: "c1", immediate: true))
        #expect(controller.isIdle)
        #expect(harness.later.pending.isEmpty)
        #expect(harness.frames.tick == nil)
    }
}

/// Following a box that grows or moves.
@MainActor
struct CardFollowTests {
    @Test func itFollowsTheBoxOnASpringFromWhereItIs() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        let start = controller.panel.frame.origin
        // The box grew a line taller (its top 20pt higher).
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 200, y: 780, width: 600, height: 60)))
        #expect(controller.panel.frame.origin == start)
        // A twentieth of a second in, it is on its way, not there.
        harness.frames.run(0.05)
        let early = controller.panel.frame.origin.y
        #expect(early > start.y && early < start.y + 20)
        harness.frames.run(2)
        #expect(controller.panel.frame.origin == CGPoint(x: start.x, y: start.y + 20))
        #expect(harness.frames.tick == nil)
        #expect(harness.sink.events == [.shown(cardId: "c1")])
    }

    @Test func withReduceMotionItJumps() {
        let harness = Harness(reduceMotion: true)
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        let start = controller.panel.frame.origin
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 200, y: 780, width: 600, height: 60)))
        #expect(controller.panel.frame.origin == CGPoint(x: start.x, y: start.y + 20))
        #expect(harness.frames.tick == nil)
    }

    /// A window being dragged is not chased: the suggestion fades out, and
    /// comes back where the box has been still for a moment, unannounced.
    @Test func aMovingWindowFadesItOutUntilTheBoxIsStill() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card(autoDismissMs: 10_000))
        defer { controller.finishLeaving() }
        harness.layOut()
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 260, y: 790, width: 600, height: 40)))
        #expect(controller.relocating)
        #expect(controller.panel.ignoresMouseEvents)
        #expect(controller.target(at: harness.point(.primary)) == nil)
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 320, y: 770, width: 600, height: 40)))
        #expect(harness.frames.tick == nil)
        // Only the settle check is new; the wait to leave by itself goes on.
        #expect(harness.later.pending.map(\.delay).sorted() == [CardController.relocationSettle, 10])
        harness.later.pending.first { $0.delay == CardController.relocationSettle }?.work?()
        #expect(!controller.relocating)
        let width = controller.model.contentWidth
        #expect(controller.placement?.cardFrame.minX == 920 - width)
        #expect(controller.panel.frame.minX == 920 - width - FieldMetrics.apron)
        #expect(harness.sink.events == [.shown(cardId: "c1")])
    }

    @Test func aBoxThatLeavesNoRoomTakesTheSuggestionAway() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 100, y: 60, width: 600, height: 880)))
        #expect(controller.isExiting)
        #expect(harness.sink.events.last == .closed(cardId: "c1", reason: .noRoom))
    }

    @Test func aFrameThatCannotBeABoxIsIgnored() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        let frame = controller.panel.frame
        controller.handle(.reposition(cardId: "c1", anchorRect: AnchorRect(x: 0, y: 0, width: 0, height: 0)))
        #expect(controller.isShowing)
        #expect(controller.panel.frame == frame)
    }
}

/// Reduce Transparency and Increase Contrast: an all but opaque plate, never
/// a see-through one without blur.
@MainActor
struct CardAccessibilityTests {
    @Test func assistiveTechPressesTheSameButtons() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        controller.model.activate?(.primary)
        controller.model.activate?(.dismiss)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"), .action(cardId: "c1", action: .attach), .action(cardId: "c1", action: .dismiss),
            .closed(cardId: "c1", reason: .dismissed),
        ])
        #expect(controller.model.dismissLabel == "Dismiss")
    }

    @Test func lessTransparencyOrMoreContrastGetsThePlate() {
        for harness in [Harness(reduceTransparency: true), Harness(increaseContrast: true)] {
            let controller = harness.controller
            controller.show(harness.card())
            #expect(controller.field.style == .plate)
            controller.finishLeaving()
        }
        let harness = Harness()
        harness.controller.show(harness.card())
        #expect(harness.controller.field.style == .backdrop)
        harness.controller.finishLeaving()
    }
}

@MainActor
struct CardSizeTests {
    private func content(_ name: String, reason: String = "Downloaded just now", label: String = "Attach") -> CardContent {
        CardContent(
            cardId: "c", fileName: name, fileExtension: "PDF", fileKind: .file, filePath: "/tmp/\(name)",
            reason: reason, actionMode: .attach, primaryActionLabel: label,
            anchorRect: AnchorRect(x: 0, y: 0, width: 600, height: 40)
        )
    }

    @Test func theContentIsAsWideAsItsWordsWithinItsLimits() {
        let short = CardMetrics.width(for: content("a.pdf", reason: "Now"))
        let usual = CardMetrics.width(for: content("meeting-notes.m4a", reason: "Saved 2 minutes ago"))
        let long = CardMetrics.width(for: content("Screenshot 2026-12-10 at 14.32.17 for the review.png"))
        #expect(short == CardMetrics.minWidth)
        #expect(usual > CardMetrics.minWidth && usual < CardMetrics.maxWidth)
        // A long name is shortened, and the content is as wide as what it shows.
        #expect(long <= CardMetrics.maxWidth && long > usual)
        #expect(CardMetrics.width(for: content("meeting-notes.m4a", reason: "Saved 2 minutes ago", label: "附到输入框")) > usual)
    }

    @Test func aModeChangeThatNeedsRoomWidensItInPlace() {
        let harness = Harness()
        let controller = harness.controller
        var card = harness.card()
        card.fileName = "Q4 复盘.pdf"
        card.reason = "刚下载"
        card.primaryActionLabel = "附到输入框"
        controller.show(card)
        defer { controller.finishLeaving() }
        let before = controller.panel.frame
        controller.handle(.updateMode(
            cardId: "c1", actionMode: .copyOrDrag, primaryActionLabel: "复制文件", notice: "内容已变，请复制或拖入"
        ))
        // It grows to the left, from the box's end.
        #expect(controller.panel.frame.width >= before.width)
        #expect(controller.panel.frame.maxX == before.maxX)
        #expect(controller.panel.frame.minY == before.minY)
    }
}

@MainActor
struct FieldTests {
    /// The field is drawn by the window server from private Core Animation
    /// pieces; if a macOS release drops them, the plate stands in.
    @Test func theFieldsPiecesExistOnThisMacOS() {
        #expect(BackdropPrivate.backdropLayer() != nil)
        #expect(BackdropPrivate.filter("variableBlur") != nil)
        #expect(BackdropPrivate.filter("luminanceMap") != nil)
        #expect(BackdropPrivate.colorMatrix(FieldLayers.blendLuminance) != nil)
        #expect(FieldLayers(style: .backdrop).style == .backdrop)
    }

    /// The mist comes and goes with the blur, on its timeline, to its
    /// appearance's opacity; the plate has none.
    @Test func theMistComesAndGoesWithTheField() {
        let field = FieldLayers(style: .backdrop)
        let content = CGSize(width: 240, height: 44)
        let masks = FieldMetrics.Masks(
            content: content, words: FieldMetrics.Words(textX: 38, width: 240), opensUpward: true, scale: 1
        )
        let size = FieldMetrics.size(content: content, insets: FieldMetrics.insets(opensUpward: true))
        let frame = CGRect(origin: CGPoint(x: FieldMetrics.apron, y: FieldMetrics.apron), size: content)
        field.configure(size: size, content: frame, masks: masks, tone: .light)
        // Between the blur and the pull, so the pull holds the words over it.
        let mist = field.root.sublayers?.dropFirst().first
        #expect(field.root.sublayers?.count == 3)
        #expect(mist?.opacity == 0)
        field.apply(presented: true)
        #expect(mist?.opacity == FieldTone.light.tintOpacity)
        field.configure(size: size, content: frame, masks: masks, tone: .dark)
        #expect(mist?.opacity == FieldTone.dark.tintOpacity)
        field.apply(presented: false)
        #expect(mist?.opacity == 0)
        #expect(FieldLayers(style: .plate).root.sublayers?.count == 1)
    }

    @Test func thePanelLetsItsFieldSampleOtherWindows() {
        let panel = CardPanel()
        #expect(panel.value(forKey: "canHostLayersInWindowServer") as? Bool == true)
    }

    /// Full under the content, gone at the field's edge, rounded at the
    /// ends, and never more than 8pt toward the box.
    @Test func theFieldFadesFromTheContentToItsEdge() {
        let content = CGSize(width: 240, height: 44)
        let words = FieldMetrics.Words(textX: 38, width: 240)
        let insets = FieldMetrics.insets(opensUpward: true)
        func blur(_ x: CGFloat, _ y: CGFloat) -> Double {
            FieldMetrics.strength(.blur, atX: x, y: y, content: content, words: words, opensUpward: true)
        }
        #expect(insets.bottom == 8 && insets.top == 36 && insets.left == 36 && insets.right == 36)
        #expect(blur(insets.left + 120, insets.top + 22) == 1)
        #expect(blur(0, insets.top + 22) == 0)
        #expect(blur(insets.left + 120, insets.top + 44 + 8) == 0)
        // A capsule: past its end at the corner it has faded more than beside it.
        #expect(blur(insets.left + 240 + 10, insets.top) < blur(insets.left + 240 + 10, insets.top + 22))
        var previous = 1.0
        for step in 0...36 {
            let value = blur(insets.left + 240 + CGFloat(step), insets.top + 22)
            #expect(value <= previous)
            previous = value
        }
        // The mist: on the same capsule, holding the blur's outer band, gone
        // at the same edges.
        func tint(_ x: CGFloat, _ y: CGFloat) -> Double {
            FieldMetrics.strength(.tint, atX: x, y: y, content: content, words: words, opensUpward: true)
        }
        #expect(tint(insets.left + 120, insets.top + 22) == 1)
        #expect(tint(0, insets.top + 22) == 0)
        #expect(tint(insets.left + 120, insets.top + 44 + 8) == 0)
        for step in 1..<36 {
            let x = insets.left + 240 + CGFloat(step)
            #expect(tint(x, insets.top + 22) >= blur(x, insets.top + 22))
        }
        // The halo stays off the file.
        #expect(FieldMetrics.strength(.halo, atX: insets.left + 2, y: insets.top + 22, content: content,
                                      words: words, opensUpward: true) < 1)
    }

    @Test func updateThumbnailUpdatesInPlaceWithoutResettingInteractionOrTimer() {
        let harness = Harness()
        let controller = harness.controller
        var img = harness.card("c1", autoDismissMs: 5000)
        img.fileName = "shot.png"
        img.fileExtension = "PNG"
        img.fileKind = .image
        controller.show(img)
        defer { controller.finishLeaving() }
        let shownName = controller.model.shownName
        let timerCountBefore = harness.later.items.count
        controller.model.hovered = .primary
        controller.model.pressed = .primary
        controller.model.dragging = true
        controller.model.notice = "notice"
        // Minimal valid 1x1 PNG bytes.
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        // Stale cardId is ignored.
        controller.handle(.updateThumbnail(cardId: "stale", thumbnailPNG: png))
        #expect(controller.model.content?.thumbnailPNG == nil)
        #expect(controller.model.thumbnail == nil)
        // Matching cardId updates thumbnail without re-emitting shown, resetting timer, or touching interaction state.
        controller.handle(.updateThumbnail(cardId: "c1", thumbnailPNG: png))
        #expect(controller.model.content?.thumbnailPNG == png)
        #expect(controller.model.thumbnail != nil)
        #expect(controller.model.hovered == .primary)
        #expect(controller.model.pressed == .primary)
        #expect(controller.model.dragging)
        #expect(controller.model.notice == "notice")
        #expect(controller.model.shownName == shownName)
        #expect(harness.sink.events == [.shown(cardId: "c1")])
        #expect(harness.later.items.count == timerCountBefore)
        // Corrupt image bytes must not overwrite the existing thumbnail.
        controller.handle(.updateThumbnail(cardId: "c1", thumbnailPNG: Data("not-an-image".utf8)))
        #expect(controller.model.content?.thumbnailPNG == png)
        #expect(controller.model.thumbnail != nil)
        // Ignored while exiting.
        controller.handle(.hide(cardId: "c1", immediate: false))
        #expect(controller.isExiting)
        let png2 = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        controller.handle(.updateThumbnail(cardId: "c1", thumbnailPNG: png2))
        #expect(controller.model.content?.thumbnailPNG == png)
        controller.finishLeaving()
        // Ignored for non-image (.file) cards.
        var doc = harness.card("c2", autoDismissMs: 5000)
        doc.fileName = "report.pdf"
        doc.fileExtension = "PDF"
        doc.fileKind = .file
        controller.show(doc)
        controller.handle(.updateThumbnail(cardId: "c2", thumbnailPNG: png))
        #expect(controller.model.content?.thumbnailPNG == nil)
        #expect(controller.model.thumbnail == nil)
    }

    @Test func firstMatchingWindowBoundsFiltersZOrderWithoutReadingWindowName() {
        func rectDict(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSDictionary {
            CGRect(x: x, y: y, width: w, height: h).dictionaryRepresentation as NSDictionary
        }
        let entries: [[String: Any]] = [
            // Different PID
            [kCGWindowOwnerPID as String: 999, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(10, 20, 800, 600)],
            // Non-zero layer (floating status/menu)
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 25, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(10, 20, 800, 600)],
            // Invisible alpha
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 0.0, kCGWindowBounds as String: rectDict(10, 20, 800, 600)],
            // Too small helper window
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(10, 20, 100, 60)],
            // First valid window (intentionally omits kCGWindowName)
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(100, 82, 900, 700)],
            // Second valid window behind it
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(300, 100, 600, 500)],
        ]
        let bounds = CardController.firstMatchingWindowBounds(in: entries, ownerPID: 42, primaryScreenHeight: 982)
        // AppKit y = 982 - (82 + 700) = 200.
        #expect(bounds == CGRect(x: 100, y: 200, width: 900, height: 700))
        // No match for Finder desktop / minimized-only app returns nil.
        #expect(CardController.firstMatchingWindowBounds(in: entries, ownerPID: 777, primaryScreenHeight: 982) == nil)
    }

    @Test func windowCornerShowsReliablySupportsDualDragAndRelocatesOnEventsOnlyWhileVisible() {
        let harness = Harness()
        let controller = harness.controller
        let primary = (CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 0, y: 0, width: 1512, height: 949))
        let secondary = (CGRect(x: 1512, y: 0, width: 1920, height: 1080), CGRect(x: 1512, y: 0, width: 1920, height: 1055))
        var activeScreens = [primary, secondary]
        var activeWindow: CGRect? = CGRect(x: 100, y: 120, width: 900, height: 680)
        var orderFrontCount = 0
        controller.screens = { activeScreens }
        controller.frontmostWindowBounds = { activeWindow }
        controller.pointerLocation = { NSPoint(x: 2000, y: 400) }
        controller.orderFrontPanel = { panel in
            orderFrontCount += 1
            panel.orderFrontRegardless()
        }

        let cornerCard = CardContent(
            cardId: "wc1", fileName: "Q4 Review.pdf", fileExtension: "PDF", fileKind: .file,
            filePath: "/Users/lin/Downloads/Q4 Review.pdf", reason: "Delivered",
            actionMode: .copyOrDrag, primaryActionLabel: "Copy file", placementSpec: .windowCorner,
            dismissLabel: "Dismiss"
        )
        // SCB-3: occluded windowCorner card honestly reports .skipped(.occluded) and cleans up observers.
        controller.isPanelPresented = { _, _ in false }
        controller.show(cornerCard)
        #expect(harness.sink.events == [.skipped(cardId: "wc1", reason: .occluded)])
        #expect(controller.isIdle)
        harness.sink.events.removeAll()

        // BB-2: switching from an already-visible anchored card to a non-inPlace windowCorner card raises to front.
        controller.isPanelPresented = { panel, _ in panel.isVisible }
        controller.show(harness.card("a0"))
        let frontBeforeCorner = orderFrontCount
        controller.show(cornerCard)
        defer { controller.finishLeaving() }
        #expect(orderFrontCount > frontBeforeCorner)
        let width = controller.model.contentWidth
        let inset = CardPlacementSolver.cornerInset
        #expect(harness.sink.events.last == .shown(cardId: "wc1"))
        #expect(controller.placement?.cardFrame == CGRect(x: 1000 - inset - width, y: 120 + inset, width: width, height: 44))
        // Dual-component drag images are prepared and intact.
        harness.layOut()
        let dragComponents = controller.dragImageComponents()
        #expect(dragComponents.map(\.key) == [.icon, .label])
        #expect(!controller.isIdle)

        // BB-1: switching between two same-size windows (unchanged cardFrame) still raises panel to front.
        let frontBeforeSameFrame = orderFrontCount
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        #expect(orderFrontCount >= frontBeforeSameFrame + 2)

        // Switching app activates didActivateApplicationNotification -> relocates to new window bottom-right.
        activeWindow = CGRect(x: 1600, y: 200, width: 800, height: 600)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        harness.later.runAll()
        #expect(controller.placement?.cardFrame == CGRect(x: 2400 - inset - width, y: 200 + inset, width: width, height: 44))

        // While dragging, notifications must NOT move the card, but defer reposition until dragEnded(completed: false).
        let frameBeforeDrag = controller.placement?.cardFrame
        controller.dragBegan()
        activeWindow = nil
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        harness.later.runAll()
        #expect(controller.placement?.cardFrame == frameBeforeDrag)
        controller.dragEnded(completed: false)
        harness.later.runAll()
        #expect(controller.placement?.cardFrame == CGRect(
            x: 1512 + 1920 - inset - width, y: inset, width: width, height: 44
        ))

        // Screen parameter change with no focused window -> updates to new visibleFrame on pointer's screen.
        activeScreens = [
            primary,
            (CGRect(x: 1512, y: 0, width: 1920, height: 1080), CGRect(x: 1512, y: 60, width: 1920, height: 995)),
        ]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        harness.later.runAll()
        #expect(controller.placement?.cardFrame == CGRect(
            x: 1512 + 1920 - inset - width, y: 60 + inset, width: width, height: 44
        ))

        // Switching to an anchored card immediately tears down windowCorner observers.
        controller.show(harness.card("a1"))
        let anchoredFrame = controller.placement?.cardFrame
        activeWindow = CGRect(x: 50, y: 50, width: 500, height: 500)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        harness.later.runAll()
        #expect(controller.placement?.cardFrame == anchoredFrame)

        // finishLeaving tears down everything; controller.isIdle == true.
        controller.finishLeaving()
        #expect(controller.isIdle)

        // Also verify finishLeaving directly from a windowCorner card leaves isIdle == true.
        controller.show(cornerCard)
        #expect(!controller.isIdle)
        controller.finishLeaving()
        #expect(controller.isIdle)
    }

    @Test func windowCornerFloatsMovesToActiveSpaceAndRestoresNormalOnAnchored() {
        let harness = Harness()
        let controller = harness.controller
        let primary = (CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 0, y: 0, width: 1512, height: 949))
        controller.screens = { [primary] }
        controller.frontmostWindowBounds = { CGRect(x: 100, y: 120, width: 900, height: 680) }
        var logs: [String] = []
        controller.logWindowCornerDiagnostic = { logs.append($0) }

        let cornerCard = CardContent(
            cardId: "wc-style", fileName: "SecretPlan.pdf", fileExtension: "PDF", fileKind: .file,
            filePath: "/Users/lin/Private/SecretPlan.pdf", reason: "Delivered",
            actionMode: .copyOrDrag, primaryActionLabel: "Copy file", placementSpec: .windowCorner,
            dismissLabel: "Dismiss"
        )
        controller.show(cornerCard)
        defer { controller.finishLeaving() }
        #expect(controller.panel.level == .floating)
        #expect(controller.panel.sharingType == .none)
        #expect(controller.panel.collectionBehavior.contains(.moveToActiveSpace))
        #expect(!controller.panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(logs.count == 1)
        #expect(logs[0].hasPrefix("[windowCorner] trigger=show "))
        #expect(logs[0].contains("match=layer0 win=900x680@100,120 "))
        #expect(!logs[0].contains("SecretPlan") && !logs[0].contains("/Users/lin"))

        controller.show(harness.card("a-restore"))
        #expect(controller.panel.level == .normal)
        #expect(!controller.panel.collectionBehavior.contains(.moveToActiveSpace))
        #expect(!controller.panel.collectionBehavior.contains(.canJoinAllSpaces))
    }

    @Test func firstMatchingWindowBoundsUsesMinimumWindowSizeAuthorityToSkipAuxAndOffscreenWindows() {
        func rectDict(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSDictionary {
            CGRect(x: x, y: y, width: w, height: h).dictionaryRepresentation as NSDictionary
        }
        let primary = (CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 0, y: 0, width: 1512, height: 949))
        let cardSize = CGSize(width: 288, height: 44)
        let minSize = CardPlacementSolver.minimumWindowSize(for: cardSize)
        #expect(minSize == CGSize(width: 320, height: 76))

        // Small 200x120 auxiliary window and offscreen window in front of 1200x800 main window -> skips both.
        let entries: [[String: Any]] = [
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(20, 40, 200, 120)],
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(5000, 40, 800, 600)],
            [kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: rectDict(80, 100, 1200, 800)],
        ]
        let matched = CardController.firstMatchingWindowBounds(
            in: entries, ownerPID: 42, primaryScreenHeight: 982, minSize: minSize, screens: [primary]
        )
        // AppKit y = 982 - (100 + 800) = 82.
        #expect(matched == CGRect(x: 80, y: 82, width: 1200, height: 800))
        // Place with that matched window lands in main window bottom-right (not screen bottom-right).
        let placed = CardPlacementSolver.placeWindowCorner(
            cardSize: cardSize, windowFrame: matched,
            pointerLocation: NSPoint(x: 1400, y: 500), screens: [primary]
        )
        let inset = CardPlacementSolver.cornerInset
        #expect((try? placed.get())?.cardFrame == CGRect(x: 1280 - inset - 288, y: 82 + inset, width: 288, height: 44))
    }

    @Test func windowCornerActiveSpaceNotificationRepositionsAndCleansUp() {
        let harness = Harness()
        let controller = harness.controller
        let primary = (CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 0, y: 0, width: 1512, height: 949))
        var activeWindow: CGRect? = CGRect(x: 100, y: 120, width: 900, height: 680)
        controller.screens = { [primary] }
        controller.frontmostWindowBounds = { activeWindow }
        controller.logWindowCornerDiagnostic = { _ in }

        let cornerCard = CardContent(
            cardId: "wc-space", fileName: "deck.pdf", fileExtension: "PDF", fileKind: .file,
            filePath: "/Users/lin/Downloads/deck.pdf", reason: "Delivered",
            actionMode: .copyOrDrag, primaryActionLabel: "Copy file", placementSpec: .windowCorner,
            dismissLabel: "Dismiss"
        )
        controller.show(cornerCard)
        let width = controller.model.contentWidth
        let inset = CardPlacementSolver.cornerInset

        activeWindow = CGRect(x: 300, y: 150, width: 800, height: 600)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        harness.later.runAll()
        #expect(controller.placement?.cardFrame == CGRect(x: 1100 - inset - width, y: 150 + inset, width: width, height: 44))

        // Switching to anchored immediately removes activeSpaceDidChangeNotification observer; closing leaves isIdle == true.
        controller.show(harness.card("a-after-space"))
        let anchoredFrame = controller.placement?.cardFrame
        activeWindow = CGRect(x: 50, y: 50, width: 700, height: 500)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        harness.later.runAll()
        #expect(controller.placement?.cardFrame == anchoredFrame)

        controller.finishLeaving()
        #expect(controller.isIdle)
    }
}
