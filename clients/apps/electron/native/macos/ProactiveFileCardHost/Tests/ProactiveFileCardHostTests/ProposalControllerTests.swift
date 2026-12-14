import AppKit
import ProactiveFileCardCore
import Testing
@testable import ProactiveFileCardUI

// The proposal rows' panel: where it stands for the focused window, how it follows that
// window, the action lines each control sends, and what it does on its own (an undo that
// runs out, a row closed here). Main's handling of the actions is tested in Main.

@MainActor
private struct Rows {
    let controller: ProposalController
    let later = Later()
    let clock = Clock()
    var lines: [String] { sink.lines }
    private let sink = LineSink()
    static let now = Date(timeIntervalSince1970: 1_796_907_000)

    init() {
        let sink = self.sink, later = self.later, clock = self.clock
        controller = ProposalController(emit: { if let line = $0.line { sink.lines.append(line) } })
        controller.now = { clock.seconds }
        controller.screens = {
            [(CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 0, y: 0, width: 1512, height: 949))]
        }
        controller.primaryScreenHeight = { 982 }
        controller.reduceMotion = { false }
        controller.reduceTransparency = { false }
        controller.increaseContrast = { false }
        controller.pointerLocation = { NSPoint(x: -500, y: -500) }
        controller.pressedMouseButtons = { 0 }
        controller.wallClock = { Rows.now }
        controller.after = { delay, work in later.schedule(delay, work) }
        controller.canPostEvents = { true }
        controller.repostScroll = { _ in }
    }

    static func result(_ id: String = "r1") -> ProposalItem {
        ProposalItem(
            id: id, mailKey: "mail:\(id)", lane: .result, title: "Q4 Review PRD draft", subtitle: "Ready",
            primaryActionLabel: "Preview", dismissLabel: "Dismiss", draftId: "draft_\(id)", draftRev: 2
        )
    }

    static func task(_ id: String = "t1") -> ProposalItem {
        ProposalItem(
            id: id, mailKey: "mail:\(id)", lane: .task, title: "Track Q4 margin gap", subtitle: "From #finance",
            primaryActionLabel: "Create Task", dismissLabel: "Dismiss"
        )
    }

    /// The focused window, in Accessibility terms (top-left origin, y down).
    static let window = AnchorRect(x: 200, y: 100, width: 900, height: 600)

    func show(_ items: [ProposalItem], undo: ProposalUndo? = nil, window: AnchorRect = Rows.window) {
        controller.handle(.show(ProposalsContent(items: items, undo: undo, anchorRect: window, appearance: .light)))
    }

    /// The window's bottom-right corner in AppKit terms.
    static func corner(_ window: AnchorRect) -> CGPoint {
        CGPoint(x: window.x + window.width, y: 982 - (window.y + window.height))
    }
}

@MainActor
private final class LineSink {
    var lines: [String] = []
}

@MainActor
private final class Clock {
    var seconds: TimeInterval = 1_000
}

extension Rows {
    static func timed(_ item: ProposalItem, ms: Int) -> ProposalItem {
        var timed = item
        timed.autoDismissMs = ms
        return timed
    }

    /// Lays a row's controls out as SwiftUI would (the rows' own space, top-left origin).
    func layOutControls(of row: String, width: CGFloat, top: CGFloat = 0, undo: Bool = false) {
        var parts = controller.model.parts
        parts[row] = undo
            ? [.primary: CGRect(x: width - 18 - 6 - 50, y: top + 10, width: 50, height: 24)]
            : [
                .primary: CGRect(x: width - 18 - 6 - 65, y: top + 10, width: 65, height: 24),
                .dismiss: CGRect(x: width - 18, y: top + 13, width: 18, height: 18),
            ]
        controller.model.parts = parts
    }

    /// A point of the rows' own space, on screen.
    func screenPoint(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        let layout = controller.model.layout
        let bounds = controller.hostingView.bounds
        let view = CGPoint(
            x: bounds.width - ProposalField.insets.right - layout.width + x,
            y: bounds.height - ProposalField.insets.bottom - layout.height + y
        )
        return controller.panel.convertPoint(toScreen: controller.hostingView.convert(view, to: nil))
    }

    /// Runs, once each, the scheduled work that waits `delay` seconds.
    func run(after delay: TimeInterval) {
        for item in later.pending where abs(item.delay - delay) < 0.001 {
            let work = item.work
            item.cancel()
            work?()
        }
    }
}

@Test @MainActor func standsSixteenPointsInsideTheFocusedWindowsCorner() throws {
    let rows = Rows()
    rows.show([Rows.result(), Rows.task()])
    let content = try #require(rows.controller.contentFrame)
    let corner = Rows.corner(Rows.window)
    #expect(content.maxX == corner.x - 16)
    #expect(content.minY == corner.y + 16)
    // The field reaches 36pt left and above, and stops 2pt short of the window's edges.
    let panel = rows.controller.panel.frame
    #expect(panel.minX == content.minX - 36)
    #expect(panel.maxY == content.maxY + 36)
    #expect(panel.maxX == corner.x - 2)
    #expect(panel.minY == corner.y + 2)
    #expect(rows.controller.panel.isVisible)
    #expect(rows.lines.isEmpty)
    rows.controller.closeNow()
}

@Test @MainActor func followsItsWindowInTheSameCallWithNothingScheduled() throws {
    let rows = Rows()
    rows.show([Rows.result()])
    let size = try #require(rows.controller.contentFrame).size
    for step in 1...5 {
        // A drag: each frame of the window's, the rows are on its corner before the call returns.
        let moved = AnchorRect(x: 200 + Double(step * 37), y: 100 + Double(step * 11), width: 900, height: 600)
        rows.controller.handle(.reposition(anchorRect: moved, targetWindowNumber: nil))
        let content = try #require(rows.controller.contentFrame)
        #expect(content.size == size)
        #expect(content.maxX == Rows.corner(moved).x - 16)
        #expect(content.minY == Rows.corner(moved).y + 16)
        #expect(rows.controller.panel.frame.maxX == Rows.corner(moved).x - 2)
    }
    // No spring, no fade, no entrance: nothing waits to run.
    #expect(rows.later.pending.isEmpty)
    #expect(rows.controller.isShowing)
    rows.controller.closeNow()
}

@Test @MainActor func sendsEachRowsActionOnceAndTurnsATaskOnItsWay() throws {
    let rows = Rows()
    rows.show([Rows.result(), Rows.task()])
    rows.controller.activate(.primary("r1"), now: 100)
    rows.controller.activate(.primary("t1"), now: 100)
    // Pressed again at once: one press is one action.
    rows.controller.activate(.primary("t1"), now: 100.2)
    #expect(rows.lines == [
        #"{"action":"preview","draftId":"draft_r1","draftRev":2,"itemId":"r1","mailKey":"mail:r1","type":"proposalAction"}"#,
        #"{"action":"apply","itemId":"t1","mailKey":"mail:t1","type":"proposalAction"}"#,
    ])
    // The Task's action turns and takes no press until Main says how it went.
    #expect(rows.controller.model.item("t1")?.state == .applying)
    #expect(!rows.controller.model.isEnabled(.primary("t1")))
    rows.show([Rows.result(), { var failed = Rows.task(); failed.state = .failed; failed.statusText = "Source closed"; return failed }()])
    #expect(rows.controller.model.item("t1")?.shownSubtitle == "Source closed")
    #expect(rows.controller.model.isEnabled(.primary("t1")))
    rows.controller.closeNow()
}

@Test @MainActor func failedRowDisablesPrimaryActionWhenLabelEmptyAndAllowsRetryWhenLabelPresent() throws {
    let rows = Rows()
    let offered = Rows.task()
    // Terminal failure (Main clears primaryActionLabel): primary button disabled, omitted from targets/width, × still dismisses.
    var terminalFailed = offered
    terminalFailed.state = .failed
    terminalFailed.statusText = "Access revoked"
    terminalFailed.primaryActionLabel = ""
    rows.show([terminalFailed])
    #expect(!rows.controller.model.isEnabled(.primary("t1")))
    #expect(!rows.controller.model.targets.contains(.primary("t1")))
    #expect(ProposalLayout.natural([.item(terminalFailed)]) < ProposalLayout.natural([.item(offered)]))
    rows.controller.activate(.primary("t1"), now: 100)
    #expect(rows.lines.isEmpty)
    #expect(rows.controller.model.isEnabled(.dismiss("t1")))
    rows.controller.activate(.dismiss("t1"), now: 100)
    #expect(rows.lines == [#"{"action":"dismiss","itemId":"t1","mailKey":"mail:t1","type":"proposalAction"}"#])
    #expect(!rows.controller.isShowing)
    rows.controller.closeNow()

    // Transient failure (Main keeps primaryActionLabel): primary button stays enabled and retries apply.
    let retryRows = Rows()
    var transientFailed = offered
    transientFailed.state = .failed
    transientFailed.statusText = "Network error"
    retryRows.show([transientFailed])
    #expect(retryRows.controller.model.isEnabled(.primary("t1")))
    #expect(retryRows.controller.model.targets.contains(.primary("t1")))
    retryRows.controller.activate(.primary("t1"), now: 100)
    #expect(retryRows.lines == [#"{"action":"apply","itemId":"t1","mailKey":"mail:t1","type":"proposalAction"}"#])
    retryRows.controller.closeNow()
}

@Test @MainActor func closesARowAtOnceAndItsRoomOnceItHasFaded() throws {
    let rows = Rows()
    rows.show([Rows.result(), Rows.task()])
    let before = try #require(rows.controller.contentFrame)
    rows.controller.activate(.dismiss("t1"), now: 100)
    #expect(rows.lines == [#"{"action":"dismiss","itemId":"t1","mailKey":"mail:t1","type":"proposalAction"}"#])
    #expect(rows.controller.model.rows.map(\.id) == ["item:r1"])
    // The room stays while the row fades, at the same corner, then closes up.
    #expect(rows.controller.contentFrame == before)
    rows.later.runAll()
    let after = try #require(rows.controller.contentFrame)
    #expect(after.height == ProposalMetrics.rowHeight)
    #expect(after.maxX == before.maxX)
    #expect(after.minY == before.minY)
    // The last row closed: the panel goes.
    rows.controller.activate(.dismiss("r1"), now: 101)
    #expect(!rows.controller.isShowing)
    rows.controller.closeNow()
}

@Test @MainActor func anUndoLeavesWhenItsWindowEndsAndTheUndoLineCarriesItsGeneration() throws {
    let rows = Rows()
    let undo = ProposalUndo(
        draftId: "draft_0", draftRev: 1, rowGeneration: 3, label: "Draft discarded", undoLabel: "Undo", remainingMs: 7_000
    )
    rows.show([], undo: undo)
    #expect(rows.controller.model.rows.map(\.id) == ["undo:draft_0:3"])
    rows.controller.activate(.undo, now: 100)
    #expect(rows.lines == [
        #"{"action":"undo_discard","draftId":"draft_0","draftRev":1,"rowGeneration":3,"type":"proposalAction"}"#,
    ])
    // Its 7 seconds run out here: the undo leaves, and with it the panel.
    #expect(rows.later.pending.map(\.delay) == [7])
    rows.later.runAll()
    #expect(rows.controller.model.undoExpired)
    #expect(!rows.controller.isShowing)
    rows.controller.closeNow()
}

@Test @MainActor func mainsNextListReplacesWhatWasDecidedHereAndAnEmptyOneTakesThePanelDown() {
    let rows = Rows()
    rows.show([Rows.result(), Rows.task()])
    rows.controller.activate(.dismiss("r1"), now: 100)
    rows.controller.activate(.primary("t1"), now: 100)
    rows.show([Rows.result(), Rows.task()])
    #expect(rows.controller.model.rows.map(\.id) == ["item:r1", "item:t1"])
    #expect(rows.controller.model.item("t1")?.state == nil)
    rows.show([])
    #expect(!rows.controller.isShowing)
    rows.controller.handle(.hide(immediate: true))
    #expect(!rows.controller.panel.isVisible)
    #expect(rows.controller.model.content == nil)
    #expect(rows.controller.isIdle)
}

@Test @MainActor func onlyItsControlsTakeThePointer() throws {
    let rows = Rows()
    rows.show([Rows.result()])
    let layout = rows.controller.model.layout
    // As SwiftUI lays the row out (the rows' own space, top-left origin).
    let width = layout.width
    rows.controller.model.parts = [
        "item:r1": [
            .primary: CGRect(x: width - 18 - 6 - 65, y: 10, width: 65, height: 24),
            .dismiss: CGRect(x: width - 18, y: 13, width: 18, height: 18),
            .title: CGRect(x: 46, y: 6, width: 120, height: 16),
        ],
    ]
    let bounds = rows.controller.hostingView.bounds
    let origin = CGPoint(
        x: bounds.width - ProposalField.insets.right - width,
        y: bounds.height - ProposalField.insets.bottom - layout.height
    )
    func at(_ x: CGFloat, _ y: CGFloat) -> ProposalTarget? {
        rows.controller.target(at: CGPoint(x: origin.x + x, y: origin.y + y))
    }
    #expect(at(width - 18 - 6 - 30, 22) == .primary("r1"))
    #expect(at(width - 9, 22) == .dismiss("r1"))
    // The words and the room between: the window below gets the pointer.
    #expect(at(80, 14) == nil)
    #expect(at(width + 20, 22) == nil)
    rows.controller.closeNow()
}

@Test @MainActor func aRowsTimeStopsWhileThePointerIsOnAControlAndItsEndIsToldOnce() throws {
    let rows = Rows()
    rows.show([Rows.timed(Rows.result(), ms: 30_000), Rows.task()])
    #expect(rows.later.pending.map(\.delay) == [30])
    let width = rows.controller.model.layout.width
    rows.layOutControls(of: "item:r1", width: width)
    rows.layOutControls(of: "item:t1", width: width, top: ProposalMetrics.rowTop(1))

    // The pointer comes over r1's action: its time stops where it is (only Main's word that the
    // rows are held waits to be said again).
    rows.clock.seconds += 10
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(width - 18 - 6 - 30, 22))
    #expect(rows.controller.model.hovered == .primary("r1"))
    #expect(rows.later.pending.map(\.delay) == [ProposalController.holdRenewal])
    rows.clock.seconds += 60
    #expect(rows.controller.model.rows.map(\.id) == ["item:r1", "item:t1"])

    // It leaves: the rest of the time runs, then the row goes and Main hears it, once.
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(-200, -200))
    #expect(rows.later.pending.map(\.delay) == [20])
    rows.run(after: 20)
    #expect(rows.controller.model.rows.map(\.id) == ["item:t1"])
    #expect(rows.lines.filter { $0.contains("proposalClosed") } == [
        #"{"itemId":"r1","mailKey":"mail:r1","reason":"timeout","type":"proposalClosed"}"#,
    ])
    // Main's next list still has it until it has heard: it stays gone.
    rows.show([Rows.timed(Rows.result(), ms: 30_000), Rows.task()])
    #expect(rows.controller.model.rows.map(\.id) == ["item:t1"])
    rows.controller.closeNow()
}

@Test @MainActor func tellsMainWhileThePointerHoldsTheRowsSoItsOwnEndWaitsForThem() throws {
    let rows = Rows()
    rows.show([Rows.timed(Rows.result(), ms: 30_000)])
    let width = rows.controller.model.layout.width
    rows.layOutControls(of: "item:r1", width: width)
    rows.clock.seconds += 10
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(width - 18 - 6 - 30, 22))

    // At once, then every 5 s while it holds them: the time r1 will have when the pointer lets go.
    let held = #"{"items":[{"itemId":"r1","mailKey":"mail:r1","remainingMs":20000}],"type":"proposalsHeld"}"#
    #expect(rows.lines == [held])
    rows.clock.seconds += 5
    rows.run(after: ProposalController.holdRenewal)
    #expect(rows.lines == [held, held])
    // A row Main sends meanwhile waits for the pointer, and its clock starts then, with all of its time.
    rows.show([Rows.timed(Rows.result(), ms: 30_000), Rows.timed(Rows.task(), ms: 30_000)])
    rows.clock.seconds += 5
    rows.run(after: ProposalController.holdRenewal)
    #expect(rows.lines.last == #"{"items":[{"itemId":"t1","mailKey":"mail:t1","remainingMs":30000},{"itemId":"r1","mailKey":"mail:r1","remainingMs":20000}],"type":"proposalsHeld"}"#)

    // Let go: nothing more is said, and the rows' time runs again.
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(-200, -200))
    #expect(!rows.later.pending.map(\.delay).contains(ProposalController.holdRenewal))
    #expect(rows.lines.count == 3)
    rows.controller.closeNow()
    #expect(rows.controller.isIdle)
}

@Test @MainActor func aRowOnScreenNeverNarrowsWhenItsWordsChange() throws {
    let rows = Rows()
    var task = Rows.task()
    rows.show([task])
    let width = rows.controller.model.layout.width
    // Made: its action says less, and the row keeps its width, its mark and title where they were.
    task.state = .created
    task.subtitle = "Task created"
    task.primaryActionLabel = "Open"
    rows.show([task])
    #expect(rows.controller.model.layout.width == width)
    // Rows that are all new are as wide as they need.
    var next = Rows.task("t2")
    next.title = "Q4"
    next.subtitle = "Task"
    next.primaryActionLabel = "Open"
    rows.show([next])
    #expect(rows.controller.model.layout.width == ProposalMetrics.minWidth)
    rows.controller.closeNow()
}

@Test @MainActor func keepsSixteenPointsInsideANarrowWindowsEdgesAndFitsItAsItIsResized() throws {
    let rows = Rows()
    var long = Rows.task()
    long.title = "Migrate the billing webhooks to the new event bus and backfill the last ninety days"
    let narrow = AnchorRect(x: 300, y: 100, width: 360, height: 600)
    rows.show([long], window: narrow)
    // 360pt wide at x 300: the rows span 316…644.
    let content = try #require(rows.controller.contentFrame)
    #expect(content.width == 328)
    #expect(content.minX == 316)
    #expect(content.maxX == 644)

    // Resized down past the rows' least width: they keep it, still from the window's corner.
    let tight = AnchorRect(x: 300, y: 100, width: 220, height: 600)
    rows.controller.handle(.reposition(anchorRect: tight, targetWindowNumber: nil))
    let fitted = try #require(rows.controller.contentFrame)
    #expect(fitted.width == ProposalMetrics.minWidth)
    #expect(fitted.maxX == Rows.corner(tight).x - 16)

    // Wide again: as wide as the words need, up to the widest.
    rows.controller.handle(.reposition(anchorRect: Rows.window, targetWindowNumber: nil))
    #expect(try #require(rows.controller.contentFrame).width == ProposalMetrics.maxWidth)
    rows.controller.closeNow()
}

@Test @MainActor func mainsChangesWaitWhileThePointerHoldsTheRowsAndHidingAtOnceDoesNot() throws {
    let rows = Rows()
    rows.show([Rows.result(), Rows.task()])
    let width = rows.controller.model.layout.width
    rows.layOutControls(of: "item:r1", width: width)
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(width - 18 - 6 - 30, 22))
    #expect(rows.controller.isHeld)

    // A list without r1, then a hide: nothing moves under the pointer.
    rows.show([Rows.task()])
    #expect(rows.controller.model.rows.map(\.id) == ["item:r1", "item:t1"])
    rows.controller.handle(.hide(immediate: false))
    #expect(rows.controller.isShowing)
    // A Task's state changing in place is no move: it shows at once.
    var failed = Rows.task()
    failed.state = .failed
    failed.statusText = "Source closed"
    rows.show([Rows.result(), failed])
    #expect(rows.controller.model.item("t1")?.shownSubtitle == "Source closed")

    // Let go: the latest change Main held back follows.
    rows.controller.handle(.hide(immediate: false))
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(-200, -200))
    #expect(!rows.controller.isShowing)
    rows.controller.closeNow()

    // A privacy veto hides at once, held or not.
    let vetoed = Rows()
    vetoed.show([Rows.result()])
    vetoed.layOutControls(of: "item:r1", width: vetoed.controller.model.layout.width)
    vetoed.controller.syncPointerPassThrough(
        at: vetoed.screenPoint(vetoed.controller.model.layout.width - 18 - 6 - 30, 22)
    )
    vetoed.controller.handle(.hide(immediate: true))
    #expect(!vetoed.controller.panel.isVisible)
    #expect(vetoed.controller.isIdle)
}

@Test @MainActor func anUndoThatEndsUnderThePointerTakesTheClickAimedAtItForAMoment() throws {
    let rows = Rows()
    let undo = ProposalUndo(
        draftId: "draft_0", draftRev: 1, rowGeneration: 3, label: "Draft discarded", undoLabel: "Undo", remainingMs: 7_000
    )
    rows.show([], undo: undo)
    let width = rows.controller.model.layout.width
    rows.layOutControls(of: "undo:draft_0:3", width: width, undo: true)
    let onUndo = rows.screenPoint(width - 18 - 6 - 25, 22)
    rows.controller.pointerLocation = { onUndo }
    rows.controller.syncPointerPassThrough(at: onUndo)
    #expect(rows.controller.model.hovered == .undo)

    // Its window ends under the pointer: it goes, and the panel still takes that click, doing nothing with it.
    rows.run(after: 7)
    #expect(!rows.controller.isShowing)
    #expect(!rows.controller.panel.ignoresMouseEvents)
    #expect(rows.controller.target(at: rows.controller.hostingView.convert(
        rows.controller.panel.convertPoint(fromScreen: onUndo), from: nil
    )) == nil)
    #expect(rows.lines.isEmpty)

    // A moment later the click reaches the window below again.
    rows.clock.seconds += ProposalController.shieldDuration
    rows.run(after: ProposalController.shieldDuration)
    #expect(rows.controller.panel.ignoresMouseEvents)
    rows.controller.closeNow()
}

@Test @MainActor func aCreatedTasksRowOpensItAndNeverTurns() throws {
    let rows = Rows()
    var created = Rows.task()
    created.state = .created
    created.subtitle = "Task created"
    created.primaryActionLabel = "Open"
    rows.show([Rows.timed(created, ms: 4_000)])
    rows.controller.activate(.primary("t1"), now: 100)
    #expect(rows.lines == [#"{"action":"open_task","itemId":"t1","mailKey":"mail:t1","type":"proposalAction"}"#])
    #expect(rows.controller.model.item("t1")?.state == .created)
    #expect(rows.controller.model.isEnabled(.primary("t1")))
    rows.controller.closeNow()
}


@Test @MainActor func goesToAnotherWindowByLeavingAndComingInAtItsCornerNeverJumping() throws {
    let rows = Rows()
    let first = AnchorRect(x: 200, y: 100, width: 900, height: 600)
    let second = AnchorRect(x: 40, y: 60, width: 700, height: 500)
    let third = AnchorRect(x: 300, y: 200, width: 800, height: 600)
    func on(_ window: AnchorRect, _ number: Int) -> ProposalCommand {
        .show(ProposalsContent(items: [Rows.result()], anchorRect: window, targetWindowNumber: number, appearance: .light))
    }
    rows.controller.handle(on(first, 42))
    let before = try #require(rows.controller.contentFrame)

    // Focus moved to another window: the rows leave where they are, taking no clicks meanwhile.
    rows.controller.handle(on(second, 77))
    #expect(rows.controller.contentFrame == before)
    #expect(rows.controller.panel.ignoresMouseEvents)
    #expect(rows.later.pending.map(\.delay).contains(ProposalController.switchExit))
    // And on again before they arrive: they go only to the last one.
    rows.controller.handle(on(third, 99))
    rows.run(after: ProposalController.switchExit)
    let after = try #require(rows.controller.contentFrame)
    #expect(after.maxX == Rows.corner(third).x - 16)
    #expect(after.minY == Rows.corner(third).y + 16)
    #expect(rows.controller.isShowing)
    rows.controller.closeNow()
}

@Test @MainActor func waitsForThePointerBeforeGoingToAnotherWindow() throws {
    let rows = Rows()
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: Rows.window, targetWindowNumber: 42, appearance: .light
    )))
    let width = rows.controller.model.layout.width
    rows.layOutControls(of: "item:r1", width: width)
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(width - 18 - 6 - 30, 22))
    #expect(rows.controller.isHeld)
    let before = try #require(rows.controller.contentFrame)
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: AnchorRect(x: 40, y: 60, width: 700, height: 500), targetWindowNumber: 77,
        appearance: .light
    )))
    // Under the pointer nothing moves yet.
    #expect(rows.controller.contentFrame == before)
    #expect(!rows.later.pending.map(\.delay).contains(ProposalController.switchExit))
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(-200, -200))
    #expect(rows.later.pending.map(\.delay).contains(ProposalController.switchExit))
    rows.controller.closeNow()
}
