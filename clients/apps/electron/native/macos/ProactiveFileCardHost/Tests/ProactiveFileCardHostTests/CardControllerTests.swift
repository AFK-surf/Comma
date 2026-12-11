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
        tall.anchorRect = AnchorRect(x: 100, y: 60, width: 600, height: 880)
        controller.show(tall)
        #expect(harness.sink.events == [
            .shown(cardId: "c1"), .skipped(cardId: "c2", reason: .noRoom), .closed(cardId: "c1", reason: .replaced),
        ])
        #expect(!controller.isShowing)
        var nowhere = harness.card("c3")
        nowhere.anchorRect = AnchorRect(x: 0, y: 0, width: 0, height: 0)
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
        controller.handle(.updateMode(cardId: "c0", actionMode: .copyOrDrag, primaryActionLabel: "Copy", notice: nil))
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

    /// Only the controls take the pointer: the words, the room between them
    /// and the blur around them let every click, scroll and hover through.
    @Test func thePointerReachesOnlyTheControls() {
        let harness = Harness()
        let controller = harness.controller
        controller.show(harness.card())
        defer { controller.finishLeaving() }
        harness.layOut()
        let hosting = controller.hostingView
        #expect(controller.target(at: harness.point(.title)) == nil)
        #expect(controller.target(at: harness.point(.subtitle)) == nil)
        #expect(controller.target(at: CGPoint(x: 4, y: 4)) == nil)
        #expect(hosting.hitTest(hosting.convert(harness.point(.title), to: hosting.superview)) == nil)
        #expect(controller.target(at: harness.point(.visual)) == .visual)
        #expect(controller.target(at: harness.point(.dismiss)) == .dismiss)

        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.title)))
        #expect(controller.panel.ignoresMouseEvents)
        controller.syncPointerPassThrough(at: harness.screenPoint(harness.point(.primary)))
        #expect(!controller.panel.ignoresMouseEvents)
        #expect(controller.model.hovered == .primary)
    }

    @Test func aPreviewOrAPathlessFileIsNeverDragged() {
        for content in [Harness().card(preview: true), Harness().card(path: "")] {
            let harness = Harness()
            let controller = harness.controller
            controller.show(content)
            harness.layOut()
            // The file is no control then: the pointer goes through it.
            #expect(controller.target(at: harness.point(.visual)) == nil)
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
        controller.dragEnded()
        #expect(controller.isExiting)
        #expect(harness.sink.events.last == .closed(cardId: "c1", reason: .hidden))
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
            cardId: "c1", actionMode: .copyOrDrag, primaryActionLabel: "Copy", notice: "Changed — copy or drag in"
        ))
        #expect(controller.model.primaryActionLabel == "Copy")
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
}
