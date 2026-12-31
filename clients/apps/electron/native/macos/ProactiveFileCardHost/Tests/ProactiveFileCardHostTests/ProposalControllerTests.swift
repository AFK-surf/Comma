import SwiftUI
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
            primaryActionLabel: "Create task", dismissLabel: "Dismiss"
        )
    }

    /// The focused window, in Accessibility terms (top-left origin, y down).
    static let window = AnchorRect(x: 200, y: 100, width: 900, height: 600)

    /// As Pion sends them: it acts on pause (`canPause`).
    func show(_ items: [ProposalItem], undo: ProposalUndo? = nil, window: AnchorRect = Rows.window, canPause: Bool = true) {
        controller.handle(.show(ProposalsContent(
            items: items, undo: undo, anchorRect: window, appearance: .light, canPause: canPause
        )))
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

    /// The `···` and × columns at a row's end.
    static let controls = ProposalMetrics.controls

    /// Lays a row's controls out as SwiftUI would: given in the rows' own space (top-left origin),
    /// kept in the surface's (the plate's padding further in).
    /// Cards and their `···` / × are laid out by ProposalLayout itself: nothing to report.
    func layOutControls(of row: String, width: CGFloat, top: CGFloat = 0, undo: Bool = false) {}

    /// A point of the rows' own space, on screen.
    func screenPoint(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        let surface = controller.model.pillSize
        let bounds = controller.hostingView.bounds
        let view = CGPoint(
            x: bounds.width - ProposalField.insets.right - surface.width + SurfaceMetrics.paddingX + x,
            y: bounds.height - ProposalField.insets.bottom - surface.height + SurfaceMetrics.paddingY + y
        )
        return controller.panel.convertPoint(toScreen: controller.hostingView.convert(view, to: nil))
    }

    /// On the front card's words, on screen (the front card stands at the rows' foot).
    func onFront() -> NSPoint { screenPoint(60, controller.model.pillSize.height - 22) }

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
    // The panel keeps the floating shadow's room around it (ProposalField): nothing of it is cut; a deck of two keeps
    // its cards' menu's room on its left too.
    let panel = rows.controller.panel.frame
    let menuRoom = SurfaceMetrics.menuWidth(room: rows.controller.model.surfaceRoom) + SurfaceMetrics.menuGap
    #expect(panel.minX == content.minX - (menuRoom + ProposalField.shadowTop))
    #expect(panel.maxY == content.maxY + ProposalField.shadowTop)
    #expect(panel.maxX == content.maxX + ProposalField.shadowSide)
    #expect(panel.minY == content.minY - ProposalField.shadowBottom)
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
        #expect(rows.controller.panel.frame.maxX == Rows.corner(moved).x - 16 + ProposalField.shadowSide)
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
    rows.show([Rows.result(), { var failed = Rows.task(); failed.state = .failed; failed.statusText = "Source closed. Reopen it to try again."; return failed }()])
    #expect(rows.controller.model.item("t1")?.shownSubtitle == "Source closed. Reopen it to try again.")
    #expect(rows.controller.model.isEnabled(.primary("t1")))
    rows.controller.closeNow()
}

@Test @MainActor func failedRowDisablesPrimaryActionWhenLabelEmptyAndAllowsRetryWhenLabelPresent() throws {
    let rows = Rows()
    let offered = Rows.task()
    // Terminal failure (Main clears primaryActionLabel): primary button disabled, omitted from targets/width, × still dismisses.
    var terminalFailed = offered
    terminalFailed.state = .failed
    terminalFailed.statusText = "Access revoked. Reconnect in Plugins."
    terminalFailed.primaryActionLabel = ""
    rows.show([terminalFailed])
    #expect(!rows.controller.model.isEnabled(.primary("t1")))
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
    #expect(after.height == ProposalMetrics.rowHeight + 2 * SurfaceMetrics.paddingY)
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

@Test @MainActor func aCardIsOneControlAndItsMenuAndCloseTakeNoClickUntilThePointerIsOnIt() throws {
    let rows = Rows()
    rows.show([Rows.result()])
    let model = rows.controller.model
    let card = model.layout.cardRect(0, spread: false)
    let controls = model.layout.controlRects(card)
    let bounds = rows.controller.hostingView.bounds
    let surface = model.pillSize
    let origin = CGPoint(
        x: bounds.width - ProposalField.insets.right - surface.width,
        y: bounds.height - ProposalField.insets.bottom - surface.height
    )
    func at(_ point: CGPoint) -> ProposalTarget? {
        rows.controller.target(at: CGPoint(x: origin.x + point.x, y: origin.y + point.y))
    }
    let onMenu = CGPoint(x: controls.menu.midX, y: controls.menu.midY)
    let onClose = CGPoint(x: controls.dismiss.midX, y: controls.dismiss.midY)
    // At rest the `···` and × are not there: where they would be, the card itself takes the click, never a
    // hidden close.
    #expect(model.hovered == nil)
    #expect(!model.targets.contains(.menu("r1")) && !model.targets.contains(.dismiss("r1")))
    #expect(at(onMenu) == .primary("r1"))
    #expect(at(onClose) == .primary("r1"))
    rows.controller.activate(try #require(at(onClose)), now: 100)
    #expect(!rows.lines.contains { $0.contains(#""action":"dismiss""#) })
    // The whole face is the card's own control: its words, its glyph.
    #expect(at(CGPoint(x: 20, y: card.midY)) == .primary("r1"))
    #expect(at(CGPoint(x: 120, y: card.minY + 8)) == .primary("r1"))
    // The pointer on the card: now they are there and take the click.
    model.hovered = .primary("r1")
    #expect(at(onMenu) == .menu("r1"))
    #expect(at(onClose) == .dismiss("r1"))
    // Past the card: the window below gets the pointer.
    #expect(at(CGPoint(x: card.maxX + 20, y: card.midY)) == nil)
    rows.controller.closeNow()
}

@Test @MainActor func aTuckedDeckTakesOnlyItsFrontCardAndSpreadsUnderThePointer() throws {
    let rows = Rows()
    rows.show([Rows.result("r1"), Rows.result("r2"), Rows.task()])
    let model = rows.controller.model
    #expect(!model.deckSpread)
    #expect(model.targets == [.primary("r1")])
    // Tucked: the first card whole at the foot, the others 5pt behind it each.
    let front = model.layout.cardRect(0, spread: false)
    #expect(front.maxY == model.pillSize.height)
    #expect(model.layout.cardRect(2, spread: false).minY == front.minY - 10)
    rows.controller.syncPointerPassThrough(at: rows.onFront())
    #expect(model.hovered == .primary("r1"))
    #expect(model.deckSpread)
    #expect(model.targets.contains(.primary("r2")) && model.targets.contains(.primary("t1")))
    // Spread, 6pt apart: the gap between two cards keeps the deck, taking no action.
    let second = model.layout.cardRect(1, spread: true)
    #expect(front.minY - second.maxY == ProposalMetrics.rowGap)
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(100, front.minY - 3))
    #expect(model.hovered == .surface && model.deckSpread)
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(-200, -200))
    #expect(!model.deckSpread)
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
    rows.controller.syncPointerPassThrough(at: rows.onFront())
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
    rows.controller.syncPointerPassThrough(at: rows.onFront())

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

@Test @MainActor func theCornersCardsKeepOneWidthAndThePillIsAsWideAsItsTitle() throws {
    let rows = Rows()
    var task = Rows.task()
    rows.show([task])
    #expect(rows.controller.model.layout.width == ProposalMetrics.cardWidth)
    task.state = .created
    task.subtitle = "Task created"
    task.primaryActionLabel = "Open task"
    rows.show([task])
    #expect(rows.controller.model.layout.width == ProposalMetrics.cardWidth)
    // By a selection: the first proposal alone, as wide as its title, 148 to 288pt.
    var short = Rows.task("t2")
    short.title = "Q4"
    rows.controller.handle(.show(ProposalsContent(
        items: [short, Rows.result()], anchorRect: Rows.window, appearance: .light,
        selectionRect: AnchorRect(x: 400, y: 300, width: 200, height: 30)
    )))
    #expect(rows.controller.model.shownRows.map(\.id) == ["item:t2"])
    #expect(rows.controller.model.layout.size == CGSize(width: ProposalMetrics.pillMinWidth, height: ProposalMetrics.pillHeight))
    short.title = "Migrate the billing webhooks to the new event bus and backfill the last ninety days"
    rows.controller.handle(.show(ProposalsContent(
        items: [short], anchorRect: Rows.window, appearance: .light,
        selectionRect: AnchorRect(x: 400, y: 300, width: 200, height: 30)
    )))
    #expect(rows.controller.model.layout.width == ProposalMetrics.pillMaxWidth)
    // Under the pointer the pill opens to its right for its `···` and ×, which never cover its title.
    let model = rows.controller.model
    let rest = model.layout.width
    model.hovered = .primary("t2")
    let opened = model.layout
    #expect(opened.width == rest + ProposalMetrics.pillControlsRoom)
    let controls = opened.controlRects(opened.cardRect(0, spread: false))
    #expect(controls.menu.minX >= rest - ProposalMetrics.cardInset)
    // The panel is placed with the opened pill's room.
    #expect(model.pillSize.width == opened.width)
    rows.controller.closeNow()
}

@Test @MainActor func keepsSixteenPointsInsideANarrowWindowsEdgesAndFitsItAsItIsResized() throws {
    let rows = Rows()
    var long = Rows.task()
    long.title = "Migrate the billing webhooks to the new event bus and backfill the last ninety days"
    let narrow = AnchorRect(x: 300, y: 100, width: 360, height: 600)
    rows.show([long], window: narrow)
    // 360pt wide at x 300: the cards end 16pt in, at 644.
    let content = try #require(rows.controller.contentFrame)
    #expect(content.width == ProposalMetrics.cardWidth)
    #expect(content.maxX == 644)

    // Resized down past the rows' least width: they keep it, still from the window's corner.
    let tight = AnchorRect(x: 300, y: 100, width: 220, height: 600)
    rows.controller.handle(.reposition(anchorRect: tight, targetWindowNumber: nil))
    let fitted = try #require(rows.controller.contentFrame)
    #expect(fitted.width == ProposalMetrics.cardWidth)
    #expect(fitted.maxX == Rows.corner(tight).x - 16)

    // Wide again: the same cards.
    rows.controller.handle(.reposition(anchorRect: Rows.window, targetWindowNumber: nil))
    #expect(try #require(rows.controller.contentFrame).width == ProposalMetrics.cardWidth)
    rows.controller.closeNow()
}

@Test @MainActor func mainsChangesWaitWhileThePointerHoldsTheRowsAndHidingAtOnceDoesNot() throws {
    let rows = Rows()
    rows.show([Rows.result(), Rows.task()])
    let width = rows.controller.model.layout.width
    rows.layOutControls(of: "item:r1", width: width)
    rows.controller.syncPointerPassThrough(at: rows.onFront())
    #expect(rows.controller.isHeld)

    // A list without r1, then a hide: nothing moves under the pointer.
    rows.show([Rows.task()])
    #expect(rows.controller.model.rows.map(\.id) == ["item:r1", "item:t1"])
    rows.controller.handle(.hide(immediate: false))
    #expect(rows.controller.isShowing)
    // A Task's state changing in place is no move: it shows at once.
    var failed = Rows.task()
    failed.state = .failed
    failed.statusText = "Source closed. Reopen it to try again."
    rows.show([Rows.result(), failed])
    #expect(rows.controller.model.item("t1")?.shownSubtitle == "Source closed. Reopen it to try again.")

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
        at: vetoed.onFront()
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
    let onUndo = rows.screenPoint(width - Rows.controls - 6 - 25, 22)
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
    created.primaryActionLabel = "Open task"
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
    rows.controller.syncPointerPassThrough(at: rows.onFront())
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

// MARK: - Wave 2a: selection, menu, the preview's morph and its lock

@Test @MainActor func standsBelowTheSelectionAndBackAtTheCornerWhenTheWindowMoves() throws {
    let rows = Rows()
    // Accessibility terms (y down): the selection spans y 300…330 in a window at y 100.
    let selection = AnchorRect(x: 400, y: 300, width: 200, height: 30)
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: Rows.window, appearance: .light, selectionRect: selection
    )))
    let content = try #require(rows.controller.contentFrame)
    // AppKit: the selection's bottom edge is at 982 − 330 = 652; the surface's top 8pt under it.
    #expect(abs(content.maxY - (652 - 8)) < 0.001)
    #expect(content.minX == 400)
    // The window moved: the selection no longer says where the text is: the corner again.
    rows.controller.handle(.reposition(anchorRect: Rows.window, targetWindowNumber: nil))
    let moved = try #require(rows.controller.contentFrame)
    #expect(moved.maxX == Rows.corner(Rows.window).x - 16)
    rows.controller.closeNow()
}

@Test @MainActor func theMenuPausesOrMutesTheRowsSiteNeverDismissesAndMakesItsRoomBelow() throws {
    let rows = Rows()
    var item = Rows.result()
    item.siteHost = "docs.example.com"
    rows.show([item])
    let panel = rows.controller.panel.frame
    rows.controller.activate(.menu("r1"), now: 100)
    #expect(rows.controller.model.menuOwner == "r1")
    // The row's menu: pause and mute only; the × beside the `···` dismisses, never the menu.
    #expect(rows.controller.model.menuChoices == [.pause, .mute])
    #expect(rows.controller.model.targets.prefix(2) == [.menuChoice(.pause), .menuChoice(.mute)])
    // As Comma's menus, it opens 6pt below its `···` (there is room below), the panel making room for it
    // there; the surface stays where it was.
    let model = rows.controller.model
    let anchor = try #require(model.menuAnchor)
    #expect(!model.menuOpensUp)
    #expect(model.menuTop == anchor.maxY + SurfaceMetrics.menuGap)
    let open = rows.controller.panel.frame
    #expect(open.maxY == panel.maxY)
    #expect(abs(open.minY - (panel.minY - (model.insets.bottom - ProposalField.shadowBottom))) < 0.001)
    rows.controller.activate(.menuChoice(.mute), now: 101)
    #expect(rows.lines.last == #"{"action":"mute_site","draftId":"draft_r1","draftRev":2,"itemId":"r1","mailKey":"mail:r1","siteHost":"docs.example.com","type":"proposalAction"}"#)
    #expect(rows.controller.model.menuOwner == nil)
    rows.controller.activate(.menu("r1"), now: 102)
    rows.controller.activate(.menuChoice(.pause), now: 103)
    #expect(rows.lines.last == #"{"action":"pause_30m","draftId":"draft_r1","draftRev":2,"itemId":"r1","mailKey":"mail:r1","type":"proposalAction"}"#)
    // A row without a site offers no mute.
    rows.show([Rows.task()])
    rows.controller.activate(.menu("t1"), now: 104)
    #expect(rows.controller.model.menuChoices == [.pause])
    rows.controller.closeNow()
}

@Test @MainActor func theSheetsMenuOpensInAWindowFirstAndNeverDismisses() throws {
    let rows = Rows()
    var item = Rows.result()
    item.siteHost = "docs.example.com"
    rows.controller.handle(.show(ProposalsContent(items: [item], anchorRect: Rows.window, appearance: .light, canPause: true)))
    rows.controller.handle(.showPreview(ProposalExpandedPreview(
        itemId: "r1", mailKey: "mail:r1", draftId: "draft_r1", draftRev: 2, title: "Draft", siteHost: "docs.example.com",
        bodyMarkdown: "# A", verified: true
    )))
    rows.controller.activate(.preview(.menu), now: 100)
    #expect(rows.controller.model.menuChoices == [.popOut, .pause, .mute])
    #expect(!rows.controller.model.targets.contains(.dismiss("r1")))
    rows.controller.activate(.menuChoice(.popOut), now: 101)
    #expect(rows.lines.last?.contains(#""action":"pop_out""#) == true)
    #expect(rows.controller.model.menuOwner == nil)
    #expect(rows.controller.isShowing)
    rows.controller.closeNow()
}

@Test @MainActor func aDraftsRowGrowsIntoItsPreviewAndItsActionsWaitUntilItIsWholeAndChecked() throws {
    let rows = Rows()
    rows.show([Rows.result(), Rows.task()])
    let pill = try #require(rows.controller.contentFrame)
    let preview = ProposalExpandedPreview(
        itemId: "r1", mailKey: "mail:r1", draftId: "draft_r1", draftRev: 2, title: "Vendors",
        deliverableFormat: "comparison", bodyMarkdown: "| A | B |", streaming: true
    )
    rows.controller.handle(.showPreview(preview))
    let grown = try #require(rows.controller.contentFrame)
    // In place: from the same corner, 384pt wide, 260 to 480 tall.
    #expect(grown.maxX == pill.maxX && grown.minY == pill.minY)
    #expect(grown.width == SurfaceMetrics.previewWidth)
    #expect(grown.height <= SurfaceMetrics.previewMaxHeight && grown.height >= SurfaceMetrics.previewMinHeight)
    #expect(rows.controller.model.morph == 1)
    // The rows' controls are gone; the preview's are there, its draft's actions locked.
    #expect(!rows.controller.model.targets.contains(.primary("t1")))
    for locked in [PreviewControl.copy, .insert, .createTask] {
        #expect(!rows.controller.model.isEnabled(.preview(locked)))
        rows.controller.activate(.preview(locked), now: 100)
    }
    #expect(rows.lines.isEmpty)
    // Whole, still unchecked: still locked. Checked: open.
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", streaming: false)))
    #expect(!rows.controller.model.isEnabled(.preview(.copy)))
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", verified: true)))
    rows.controller.activate(.preview(.copy), now: 101)
    rows.controller.activate(.preview(.createTask), now: 101)
    #expect(rows.lines == [
        #"{"action":"copy_draft","draftId":"draft_r1","draftRev":2,"itemId":"r1","mailKey":"mail:r1","type":"proposalAction"}"#,
        #"{"action":"create_task","draftId":"draft_r1","draftRev":2,"itemId":"r1","mailKey":"mail:r1","type":"proposalAction"}"#,
    ])
    // The composer refines: with no words it sends nothing; with words Main hears them, and the composer
    // waits until Main says how it went.
    #expect(!rows.controller.model.isEnabled(.preview(.send)))
    rows.controller.model.inputText = "Keep only PDF & CSV"
    #expect(rows.controller.model.isEnabled(.preview(.send)))
    rows.controller.activate(.preview(.send), now: 102)
    #expect(rows.lines.last?.contains(#""action":"steer""#) == true)
    #expect(rows.lines.last?.contains(#""instruction":"Keep only PDF & CSV""#) == true)
    #expect(rows.controller.model.preview?.steerBusy == true)
    #expect(rows.controller.model.inputText.isEmpty)
    #expect(!rows.controller.model.isEnabled(.preview(.input)))
    // Another item's update does not touch this preview.
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "t1", bodyMarkdown: "nope")))
    #expect(rows.controller.model.preview?.bodyMarkdown == "| A | B |")

    // Back into the row, faster than it came: from its first frame it takes no click.
    rows.controller.handle(.collapsePreview)
    #expect(rows.controller.panel.ignoresMouseEvents)
    #expect(rows.controller.model.morph == 0)
    #expect(rows.later.pending.map(\.delay).contains(ProposalController.collapseDuration))
    rows.run(after: ProposalController.collapseDuration)
    #expect(rows.controller.model.preview == nil)
    rows.later.runAll()
    #expect(try #require(rows.controller.contentFrame).size == pill.size)
    rows.controller.closeNow()
    #expect(rows.controller.isIdle)
}

@Test @MainActor func aPreviewForARowNoLongerShownIsIgnoredAndItsRowLeavingTakesItBack() throws {
    let rows = Rows()
    rows.show([Rows.result()])
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "gone", title: "x")))
    #expect(rows.controller.model.preview == nil)
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "x")))
    #expect(rows.controller.model.expanded)
    rows.show([Rows.task()])
    #expect(!rows.controller.model.expanded)
    rows.controller.closeNow()
}

@Test @MainActor func theFirstFrameOfAnExitTakesNoClick() throws {
    let rows = Rows()
    rows.show([Rows.result()])
    let width = rows.controller.model.layout.width
    rows.layOutControls(of: "item:r1", width: width)
    rows.controller.syncPointerPassThrough(at: rows.onFront())
    #expect(!rows.controller.panel.ignoresMouseEvents)
    rows.controller.activate(.dismiss("r1"), now: 100)
    // The person closed the last row: the panel lets every click through at once.
    #expect(rows.controller.panel.ignoresMouseEvents)
    rows.controller.closeNow()
}

@Test @MainActor func anOpenPreviewHoldsTheRowsTime() throws {
    let rows = Rows()
    rows.show([Rows.timed(Rows.result(), ms: 30_000)])
    #expect(rows.later.pending.map(\.delay) == [30])
    rows.clock.seconds += 10
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "Draft")))
    // Its clock stops where it was: nothing will take the row while its draft is open.
    #expect(!rows.later.pending.map(\.delay).contains(30))
    #expect(!rows.later.pending.map(\.delay).contains(20))
    rows.controller.handle(.collapsePreview)
    rows.run(after: ProposalController.collapseDuration)
    #expect(rows.later.pending.map(\.delay).contains(20))
    rows.controller.closeNow()
}

// MARK: - Wave 2a review: the refine field's keyboard, the lock while refining, and Insert back

@MainActor
private func openPreview(_ rows: Rows, window: Int = 0) {
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: Rows.window, targetWindowNumber: window, appearance: .light
    )))
    rows.controller.handle(.showPreview(ProposalExpandedPreview(
        itemId: "r1", mailKey: "mail:r1", draftId: "draft_r1", draftRev: 2, title: "Draft", bodyMarkdown: "# A",
        verified: true
    )))
}

@Test @MainActor func theRefineFieldGivesTheKeyboardBackWhenTheKeyGoesOrAClickLandsElsewhere() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.focusInput()
    #expect(rows.controller.model.inputFocused)
    #expect(rows.controller.panel.acceptsKey)
    #expect(!rows.controller.isIdle)
    // The panel stops being key, however it happens: the field lets go and takes no keys.
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: rows.controller.panel)
    #expect(!rows.controller.model.inputFocused)
    #expect(!rows.controller.panel.acceptsKey)
    #expect(rows.controller.panel.firstResponder !== rows.controller.inputEditor)

    // A click anywhere but the field (here, in no window of this panel) lets it go too.
    rows.controller.focusInput()
    let click = try #require(NSEvent.mouseEvent(
        with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1
    ))
    rows.controller.clickedWhileTyping(click)
    #expect(!rows.controller.model.inputFocused)
    #expect(!rows.controller.panel.acceptsKey)
    rows.controller.closeNow()
    #expect(rows.controller.isIdle)
}

@Test @MainActor func goingToAnotherWindowLetsTheFieldGoAndLeavesAPreviewWhoseRowDidNotCome() throws {
    let rows = Rows()
    openPreview(rows, window: 7)
    rows.controller.focusInput()
    // Main's list for another window, without the draft's row.
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.task()], anchorRect: Rows.window, targetWindowNumber: 8, appearance: .light
    )))
    #expect(!rows.controller.model.inputFocused)
    #expect(!rows.controller.panel.acceptsKey)
    rows.run(after: ProposalController.switchExit)
    #expect(rows.controller.model.preview == nil)
    #expect(!rows.controller.model.expanded)
    #expect(rows.controller.model.morph == 0)
    rows.controller.closeNow()
}

@Test @MainActor func aRefinementOnItsWayLocksTheDraftsActionsAndTheField() throws {
    let rows = Rows()
    openPreview(rows)
    #expect(rows.controller.model.isEnabled(.preview(.copy)))
    rows.controller.focusInput()
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", steerBusy: true)))
    #expect(rows.controller.model.preview?.actionsUnlocked == false)
    #expect(!rows.controller.model.isEnabled(.preview(.copy)))
    #expect(!rows.controller.model.isEnabled(.preview(.createTask)))
    #expect(!rows.controller.model.inputFocused)
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", steerBusy: false)))
    #expect(rows.controller.model.isEnabled(.preview(.copy)))
    rows.controller.closeNow()
}

@Test @MainActor func insertBackShowsOnlyWhereMainCanPutTheDraftBack() throws {
    let rows = Rows()
    openPreview(rows)
    #expect(!rows.controller.model.targets.contains(.preview(.insert)))
    #expect(!rows.controller.model.isEnabled(.preview(.insert)))
    rows.controller.activate(.preview(.insert), now: 100)
    #expect(rows.lines.isEmpty)
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", canInsertBack: true)))
    #expect(rows.controller.model.targets.contains(.preview(.insert)))
    rows.controller.activate(.preview(.insert), now: 101)
    #expect(rows.lines.last?.contains(#""action":"insert_back""#) == true)
    rows.controller.closeNow()
}

// MARK: - Wave 2a final review: the surface takes its own clicks, the side is kept, nothing turns forever

@Test @MainActor func theOpenPreviewTakesClicksOnItsOwnSurfaceAndDoesNothingWithThem() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    let size = model.previewSize
    let insets = model.insets
    let bounds = rows.controller.hostingView.bounds
    // The middle of the bar's title: no control there.
    let view = CGPoint(
        x: bounds.width - insets.right - size.width + SurfaceMetrics.previewInset + 20,
        y: bounds.height - insets.bottom - size.height + SurfaceMetrics.barHeight / 2
    )
    #expect(rows.controller.target(at: view) == .surface)
    let screen = rows.controller.panel.convertPoint(toScreen: rows.controller.hostingView.convert(view, to: nil))
    rows.controller.syncPointerPassThrough(at: screen)
    #expect(!rows.controller.panel.ignoresMouseEvents)
    // A press there acts on nothing.
    #expect(rows.controller.pressBegan(at: view) == nil)
    rows.controller.pressEnded(at: view, now: 100)
    #expect(rows.lines.isEmpty)
    rows.controller.closeNow()
}

@Test @MainActor func aRowStandsOnTheSideOfTheSelectionWhereItsPreviewFitsAndThePreviewKeepsIt() throws {
    let rows = Rows()
    // AppKit: the selection spans y 150…180 (Accessibility 802…832): only 130pt below it, plenty above.
    let selection = AnchorRect(x: 400, y: 802, width: 200, height: 30)
    let selected = CGRect(x: 400, y: 150, width: 200, height: 30)
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: Rows.window, appearance: .light, selectionRect: selection
    )))
    // The rows alone would fit below, but their preview would not: they stand above.
    #expect(rows.controller.model.pin == .aboveSelection)
    let pill = try #require(rows.controller.contentFrame)
    #expect(abs(pill.minY - (180 + 8)) < 0.001)
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "Draft", bodyMarkdown: "# A", verified: true)))
    #expect(rows.controller.model.pin == .aboveSelection)
    let grown = try #require(rows.controller.contentFrame)
    #expect(abs(grown.minY - pill.minY) < 0.001 && grown.minX == 400)
    #expect(!grown.intersects(selected))
    // More of the draft comes: still above, from the same foot, never over the selection.
    let long = (1...40).map { "- Point \($0) of the draft, long enough to wrap." }.joined(separator: "\n")
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", bodyMarkdown: long)))
    #expect(rows.controller.model.pin == .aboveSelection)
    let longer = try #require(rows.controller.contentFrame)
    #expect(abs(longer.minY - pill.minY) < 0.001 && !longer.intersects(selected))
    rows.controller.closeNow()
}

@Test @MainActor func aClosedPanelForgetsTheSideItsLastPreviewKept() throws {
    let rows = Rows()
    // First by a selection high on the screen: the rows and their preview below it.
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: Rows.window, appearance: .light,
        selectionRect: AnchorRect(x: 400, y: 150, width: 200, height: 30)
    )))
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "Draft", verified: true)))
    #expect(rows.controller.model.pin == .belowSelection)
    rows.controller.closeNow()
    #expect(rows.controller.model.lockedSide == nil && rows.controller.model.previewHeightCap == nil)
    // Then by one low on the screen: above it, nothing kept from before.
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: Rows.window, appearance: .light,
        selectionRect: AnchorRect(x: 400, y: 802, width: 200, height: 30)
    )))
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "Draft", verified: true)))
    #expect(rows.controller.model.pin == .aboveSelection)
    rows.controller.closeNow()
}

@Test @MainActor func theOpenMenusEdgeTakesTheClickNotTheCardUnderIt() throws {
    let rows = Rows()
    rows.show([Rows.result("r1"), Rows.result("r2"), Rows.result("r3")])
    let model = rows.controller.model
    // The pointer on the front card spreads the deck and shows its `···`.
    model.hovered = .primary("r1")
    rows.controller.activate(.menu("r1"), now: 100)
    #expect(model.deckSpread)
    let menuWidth = SurfaceMetrics.menuWidth(room: model.surfaceRoom)
    let anchor = try #require(model.menuAnchor)
    let plate = CGRect(x: max(0, anchor.maxX - menuWidth), y: model.menuTop, width: menuWidth, height: model.menuHeight)
    var parts = model.parts
    parts[ProposalPartsKey.menuRow] = [
        .menuPlate: plate,
        .menuPause: CGRect(x: plate.minX + 4, y: plate.minY + 4, width: plate.width - 8, height: 28),
        .menuMute: CGRect(x: plate.minX + 4, y: plate.minY + 32, width: plate.width - 8, height: 28),
    ]
    model.parts = parts
    // A point inside the plate's edge, over whatever card lies under it.
    let point = CGPoint(x: plate.maxX - 2, y: plate.maxY - 2)
    let bounds = rows.controller.hostingView.bounds
    let insets = model.insets
    let surface = model.contentSize
    let view = CGPoint(
        x: bounds.width - insets.right - surface.width + point.x,
        y: bounds.height - insets.bottom - surface.height + point.y
    )
    #expect(rows.controller.target(at: view) == .surface)
    rows.controller.closeNow()
}

@Test @MainActor func aDraftHereButNotCheckedSaysSoQuietlyAndStaysLocked() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", streaming: false, verified: false)))
    let preview = try #require(rows.controller.model.preview)
    #expect(!preview.streaming && !preview.verified)
    #expect(!rows.controller.model.isEnabled(.preview(.copy)))
    #expect(!rows.controller.model.isEnabled(.preview(.createTask)))
    #expect(ProposalStrings(locale: "en").unverified == "Not verified — open in window")
    #expect(ProposalStrings(locale: "zh-CN").unverified == "暂未核验，可在窗口中打开")
    rows.controller.closeNow()
}

@Test @MainActor func theComposersEditorDrawsTheWordsAsTheyWereDrawn() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.focusInput()
    let editor = try #require(rows.controller.inputEditor)
    #expect(editor.font?.pointSize == SurfaceMetrics.bodySize)
    let placeholder = try #require(editor.placeholderAttributedString)
    let color = try #require(placeholder.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
    // Comma's composer: `text_placeholder`, `text_primary` words and the brand caret (`fg_brand_primary`).
    func same(_ a: NSColor?, _ b: Color) -> Bool {
        guard let a = a?.usingColorSpace(.sRGB), let b = NSColor(b).usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) < 0.01 && abs(a.greenComponent - b.greenComponent) < 0.01
            && abs(a.blueComponent - b.blueComponent) < 0.01
    }
    #expect(same(color, ComposerPalette.light.placeholder))
    #expect(same(editor.textColor, ComposerPalette.light.text))
    #expect(same(editor.caret, ComposerPalette.light.caret))
    rows.controller.closeNow()
}

@Test @MainActor func refineSwapsTheBarForCommasComposerAtTheSameHeight() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    let reading = model.previewSize
    // The composer pill and its 8pt above and below are the bar's own 54pt: the sheet does not move.
    #expect(SurfaceMetrics.footerHeight == SurfaceMetrics.composerHeight + 16)
    #expect(SurfaceMetrics.composerSend == 30 && SurfaceMetrics.composerRadius == SurfaceMetrics.composerHeight / 2)
    // Concentric: the 30pt send sits 4pt in from the pill's end, its radius the pill's less 4.
    #expect(SurfaceMetrics.composerSend / 2 == SurfaceMetrics.composerRadius - SurfaceMetrics.composerTrailing)
    rows.controller.activate(.preview(.input), now: 100)
    #expect(model.refining)
    #expect(model.previewSize == reading)
    rows.controller.unfocusInput()
    #expect(!model.refining && model.previewSize == reading)
    rows.controller.closeNow()
}

@Test @MainActor func aPressOnTheSurfaceOutsideTheOpenMenuClosesIt() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.activate(.preview(.menu), now: 100)
    #expect(rows.controller.model.menuOwner == ProposalModel.previewMenuOwner)
    let model = rows.controller.model
    let size = model.previewSize
    let insets = model.insets
    let bounds = rows.controller.hostingView.bounds
    // The bar's title, far from the menu.
    let view = CGPoint(
        x: bounds.width - insets.right - size.width + SurfaceMetrics.previewInset + 20,
        y: bounds.height - insets.bottom - size.height + SurfaceMetrics.barHeight / 2
    )
    #expect(rows.controller.pressBegan(at: view) == nil)
    #expect(model.menuOwner == nil)
    rows.controller.closeNow()
}

@Test @MainActor func theComposerIsAlwaysThereAndAClickOnItIsTheField() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    // Comma's composer is always at the card's foot, beside the checked draft's actions: no bar to swap.
    #expect(model.targets.contains(.preview(.input)) && model.targets.contains(.preview(.send)))
    #expect(model.targets.contains(.preview(.copy)) && model.targets.contains(.preview(.createTask)))
    let reading = model.previewSize
    rows.controller.activate(.preview(.input), now: 100)
    #expect(model.refining && model.inputFocused)
    #expect(model.targets.contains(.preview(.copy)))
    #expect(model.previewSize == reading)
    // Left with nothing typed (Esc, a click away): focus goes, the card is as it was.
    rows.controller.unfocusInput()
    #expect(!model.refining && !model.inputFocused)
    // Left with words typed: the words stay in the field.
    rows.controller.activate(.preview(.input), now: 101)
    rows.controller.inputEditor?.stringValue = "Keep only PDF & CSV"
    rows.controller.unfocusInput()
    #expect(model.inputText == "Keep only PDF & CSV")
    // Sent: Main hears it.
    rows.controller.activate(.preview(.input), now: 102)
    rows.controller.inputSubmitted()
    #expect(rows.lines.last?.contains(#""action":"steer""#) == true)
    #expect(!model.refining)
    // While it is refined the actions are not there at all (the bubble says Refining…).
    #expect(!model.targets.contains(.preview(.copy)) && !model.targets.contains(.preview(.createTask)))
    rows.controller.closeNow()
}

@Test @MainActor func copySaysCopiedForAMoment() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.activate(.preview(.copy), now: 100)
    #expect(rows.lines.last?.contains(#""action":"copy_draft""#) == true)
    // Not before Main says the clipboard has it: a copy Main refused never says Copied.
    #expect(!rows.controller.model.copied)
    // Another preview's receipt is not this one's.
    rows.controller.handle(.copied(itemId: "r9"))
    #expect(!rows.controller.model.copied)
    rows.controller.handle(.copied(itemId: "r1"))
    #expect(rows.controller.model.copied)
    rows.run(after: 1.5)
    #expect(!rows.controller.model.copied)
    // The line Main sends.
    let line = try JSONDecoder().decode(HostCommand.self, from: Data(#"{"type":"proposalCopied","itemId":"r1"}"#.utf8))
    #expect(line == .proposals(.copied(itemId: "r1")))
    rows.controller.closeNow()
}

@Test @MainActor func aDraftThatLapsesOrMovesOnSaysNoMoreThatItWasCopied() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.handle(.copied(itemId: "r1"))
    #expect(rows.controller.model.copied)
    // Main locks it (its check ran out): Copied goes at once; a late receipt for a locked draft says nothing.
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", verified: false)))
    #expect(!rows.controller.model.copied)
    rows.controller.handle(.copied(itemId: "r1"))
    #expect(!rows.controller.model.copied)
    rows.controller.closeNow()
}

@Test @MainActor func theMenuKeepsItsWidthUnderANarrowPillAndShowsTheSiteWhole() throws {
    let rows = Rows()
    var item = Rows.task("t2")
    item.title = "Q4"
    item.siteHost = "docs.example.com"
    rows.controller.handle(.show(ProposalsContent(
        items: [item], anchorRect: Rows.window, appearance: .light,
        selectionRect: AnchorRect(x: 400, y: 300, width: 200, height: 30)
    )))
    let model = rows.controller.model
    #expect(model.layout.width == ProposalMetrics.pillMinWidth)
    model.hovered = .primary("t2")
    rows.controller.activate(.menu("t2"), now: 100)
    // The menu is as wide as menus are, not as the pill: "Mute docs.example.com" fits whole.
    let width = SurfaceMetrics.menuWidth(room: model.surfaceRoom)
    #expect(width == SurfaceMetrics.menuWidth)
    #expect(width > model.layout.width)
    let words = CardMetrics.textWidth(model.strings.mute("docs.example.com"), size: SurfaceMetrics.titleSize, weight: .regular)
    #expect(words <= width - SurfaceMetrics.menuItemChrome)
    // Past the pill's end it stays inside the panel's room on that side.
    #expect(width - model.layout.width <= ProposalField.shadowSide)
    rows.controller.closeNow()
}

@Test @MainActor func aShorterRefinedDraftFitsTheSheetToItAgain() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    let long = (1...12).map { "- Point \($0) of the draft, long enough to wrap onto a second line here." }.joined(separator: "\n")
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", bodyMarkdown: long)))
    let tall = model.previewSize.height
    #expect(tall > SurfaceMetrics.previewMinHeight)
    // While the refinement runs, the sheet holds its height.
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", steerBusy: true)))
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", draftRev: 3, bodyMarkdown: "- One point.", streaming: true)))
    #expect(model.previewSize.height == tall)
    // The shorter draft settles: the sheet fits it, no empty foot.
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", streaming: false, steerBusy: false)))
    #expect(model.previewSize.height < tall)
    #expect(model.previewSize.height == ProposalModel.naturalPreviewHeight(try #require(model.preview), width: model.previewWidth))
    // The panel keeps the larger room while the sheet springs down to it, then fits it.
    rows.run(after: ProposalController.rowExit)
    let frame = try #require(rows.controller.contentFrame)
    #expect(abs(frame.height - model.previewSize.height) < 0.001)
    rows.controller.closeNow()
}


@Test @MainActor func pauseIsOfferedOnlyWhereMainActsOnItAndAMenuWithNothingHasNoButton() throws {
    // Electron's bridge says nothing of pause: no Pause 30m, and a row with no site has no `···` at all.
    let rows = Rows()
    rows.show([Rows.task()], canPause: false)
    let model = rows.controller.model
    model.hovered = .primary("t1")
    #expect(model.choices(for: "t1").isEmpty)
    #expect(!model.targets.contains(.menu("t1")) && model.targets.contains(.dismiss("t1")))
    #expect(!model.isEnabled(.menu("t1")))
    // With a site: Mute only.
    model.hovered = nil
    rows.controller.syncPointerPassThrough(at: rows.screenPoint(-200, -200))
    var item = Rows.result()
    item.siteHost = "docs.example.com"
    rows.show([item], canPause: false)
    #expect(model.choices(for: "r1") == [.mute])
    // The wire: `canPause` absent is false; Pion's `true` is read.
    let absent = try JSONDecoder().decode(ProposalCommand.self, from: Data(#"{"type":"showProposals","items":[],"anchorRect":{"x":0,"y":0,"width":800,"height":600}}"#.utf8))
    let given = try JSONDecoder().decode(ProposalCommand.self, from: Data(#"{"type":"showProposals","items":[],"anchorRect":{"x":0,"y":0,"width":800,"height":600},"canPause":true}"#.utf8))
    if case let .show(content) = absent { #expect(!content.canPause) } else { Issue.record("show") }
    if case let .show(content) = given { #expect(content.canPause) } else { Issue.record("show") }
    rows.controller.closeNow()
}

@Test @MainActor func aClickOnSendSendsWhatWasTypedAndTheBarGoesBackToItsActions() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    rows.controller.activate(.preview(.input), now: 100)
    let editor = try #require(rows.controller.inputEditor)
    editor.stringValue = "Keep only PDF & CSV"
    rows.controller.inputChanged(editor.stringValue)
    // ↵ where the sheet laid it out.
    let send = CGRect(x: 340, y: 270, width: 26, height: 26)
    var parts = model.parts
    parts[ProposalPartsKey.previewRow, default: [:]][.send] = send
    model.parts = parts
    let bounds = rows.controller.hostingView.bounds
    let insets = model.insets
    let surface = model.contentSize
    let onSend = CGPoint(
        x: bounds.width - insets.right - surface.width + send.midX,
        y: bounds.height - insets.bottom - surface.height + send.midY
    )
    #expect(rows.controller.target(at: onSend) == .preview(.send))
    let windowPoint = rows.controller.hostingView.convert(onSend, to: nil)
    let down = try #require(NSEvent.mouseEvent(
        with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
        windowNumber: rows.controller.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
    ))
    // The press on ↵ does not take the field away before its release sends.
    rows.controller.clickedWhileTyping(down)
    #expect(model.inputFocused && model.refining)
    rows.controller.activate(.preview(.send), now: 101)
    #expect(rows.lines.last?.contains(#""instruction":"Keep only PDF & CSV""#) == true)
    #expect(!model.refining && !model.inputFocused)
    #expect(!rows.controller.panel.acceptsKey)
    rows.controller.closeNow()
}

@Test @MainActor func theEditorFollowsTheFieldWhenTheBarIsLaidOutAgain() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    // At first the field is where the narrow trigger was: 28pt.
    var parts = model.parts
    parts[ProposalPartsKey.previewRow, default: [:]][.input] = CGRect(x: 20, y: 270, width: 28, height: 28)
    model.parts = parts
    rows.controller.activate(.preview(.input), now: 100)
    let editor = try #require(rows.controller.inputEditor)
    let narrow = editor.frame.width
    // The bar lays out as the field: the editor takes its whole width at once.
    parts[ProposalPartsKey.previewRow, default: [:]][.input] = CGRect(x: 20, y: 270, width: 300, height: 28)
    model.parts = parts
    #expect(editor.frame.width > narrow + 200)
    rows.controller.closeNow()
}

@Test @MainActor func aPanelClosedWhileKeepingTheScrollShowsAgain() throws {
    let rows = Rows()
    // No posted events: the panel's own scroll mask is what lets it show.
    rows.controller.canPostEvents = { false }
    rows.controller.panel.maskScrollWheel = { _ in true }
    openPreview(rows)
    #expect(rows.controller.isShowing)
    // The pointer is on the draft: the panel keeps the scroll; then it is closed at once.
    rows.controller.panel.ignoresMouseEvents = false
    rows.controller.panel.capturesScroll = true
    rows.controller.handle(.hide(immediate: true))
    #expect(!rows.controller.panel.capturesScroll)
    // The next rows show.
    rows.show([Rows.task()])
    #expect(rows.controller.isShowing)
    #expect(rows.controller.panel.isVisible)
    rows.controller.closeNow()
}

@Test @MainActor func aPillByTheScreensRightEdgeKeepsItsOpenedCloseOnScreen() throws {
    let rows = Rows()
    var item = Rows.task()
    item.title = "Track the Q4 margin gap"
    rows.controller.handle(.show(ProposalsContent(
        items: [item], anchorRect: AnchorRect(x: 900, y: 100, width: 612, height: 600), appearance: .light,
        selectionRect: AnchorRect(x: 1440, y: 300, width: 60, height: 20)
    )))
    let frame = try #require(rows.controller.contentFrame)
    let model = rows.controller.model
    model.hovered = .primary("t1")
    let opened = model.layout
    let close = opened.controlRects(opened.cardRect(0, spread: false)).dismiss
    // The pill stands from the frame's left edge; its opened × stays on the 1512pt screen.
    #expect(frame.minX + close.maxX <= 1512)
    #expect(frame.minX + opened.width <= 1512)
    rows.controller.closeNow()
}

@Test @MainActor func anotherDraftOrACollapseForgetsCopied() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.activate(.preview(.copy), now: 100)
    rows.controller.handle(.copied(itemId: "r1"))
    #expect(rows.controller.model.copied)
    rows.controller.collapse()
    #expect(!rows.controller.model.copied)
    rows.controller.closeNow()
    // A different draft opened in its place.
    let other = Rows()
    other.show([Rows.result("r1"), Rows.result("r2")])
    other.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "A", bodyMarkdown: "# A", verified: true)))
    other.controller.activate(.preview(.copy), now: 100)
    other.controller.handle(.copied(itemId: "r1"))
    #expect(other.controller.model.copied)
    other.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r2", title: "B", bodyMarkdown: "# B", verified: true)))
    #expect(!other.controller.model.copied)
    other.controller.closeNow()
}

@Test @MainActor func theQuietWordsReadAtFourAndAHalfToOne() throws {
    func luminance(_ color: Color) -> Double {
        let c = NSColor(color).usingColorSpace(.sRGB)!
        func ch(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * ch(c.redComponent) + 0.7152 * ch(c.greenComponent) + 0.0722 * ch(c.blueComponent)
    }
    for palette in [SurfacePalette.light, SurfacePalette.dark] {
        let a = luminance(palette.faint), b = luminance(palette.plate)
        #expect((max(a, b) + 0.05) / (min(a, b) + 0.05) >= 4.5)
    }
}

@Test @MainActor func underThePointerACardsWordsEndBeforeItsMenuAndClose() throws {
    // The words keep `cardInset` at the card's end; under the pointer they leave `controlsReserve` more: they end at
    // least 8pt before the `···` (or the × alone), on a card and on the opened pill.
    for (pill, hasMenu) in [(false, true), (false, false), (true, true)] {
        let layout = ProposalLayout(
            rows: [.item(Rows.result())], mode: pill ? .pill : .deck, opened: pill
        )
        let card = layout.cardRect(0, spread: false)
        let controls = layout.controlRects(card)
        let firstControl = hasMenu ? controls.menu.minX : controls.dismiss.minX
        let wordsEnd = card.maxX - ProposalMetrics.cardInset - ProposalMetrics.controlsReserve(hasMenu: hasMenu, pill: pill)
        #expect(firstControl - wordsEnd >= 8 - 0.001, "pill \(pill), menu \(hasMenu): \(firstControl - wordsEnd)")
    }
}


@Test @MainActor func aRefinementSentRightAfterACopyTakesCopiedAwayAtOnce() throws {
    let rows = Rows()
    openPreview(rows)
    rows.controller.handle(.copied(itemId: "r1"))
    #expect(rows.controller.model.copied)
    // Within its moment, a refinement goes: Copy is locked while it runs, and says Copied no more, before Main answers.
    rows.controller.activate(.preview(.input), now: 100)
    rows.controller.inputEditor?.stringValue = "Shorter"
    rows.controller.inputSubmitted()
    #expect(rows.controller.model.preview?.steerBusy == true)
    #expect(!rows.controller.model.copied)
    #expect(!rows.controller.model.isEnabled(.preview(.copy)))
    // Its timer went with it: nothing turns Copied back on or off later.
    rows.run(after: 1.5)
    #expect(!rows.controller.model.copied)
    rows.controller.closeNow()
}

@Test func theSurfaceIsDrawnInCommasTokens() throws {
    func same(_ a: Color, _ hex: UInt32) -> Bool {
        guard let c = NSColor(a).usingColorSpace(.sRGB) else { return false }
        let r = Double((hex >> 16) & 0xFF) / 255, g = Double((hex >> 8) & 0xFF) / 255, b = Double(hex & 0xFF) / 255
        return abs(c.redComponent - r) < 0.005 && abs(c.greenComponent - g) < 0.005 && abs(c.blueComponent - b) < 0.005
    }
    let l = SurfacePalette.light, d = SurfacePalette.dark
    // (light, dark) per `tokens_made.pion`.
    let pairs: [(Color, UInt32, Color, UInt32, String)] = [
        (l.plate, 0xFDFDFD, d.plate, 0x18191B, "main_panel_bg"),
        (l.border, 0xDFE0E2, d.border, 0x393B3F, "border_primary"),
        (l.hairline, 0xF1F1F2, d.hairline, 0x26282B, "border_secondary"),
        (l.ink, 0x1A1B1D, d.ink, 0xF6F6F7, "text_primary"),
        (l.faint, 0x5B5E62, d.faint, 0xA3A5A9, "text_tertiary"),
        (l.hover, 0xF5F5F6, d.hover, 0x26282B, "bg_secondary_hover"),
        (l.iconHover, 0xDFE0E2, d.iconHover, 0x212326, "sidebar_bg_item"),
        (l.menuPlate, 0xFFFFFF, d.menuPlate, 0x2C2E31, "bg_popup_secondary"),
        (l.menuHover, 0xF1F1F2, d.menuHover, 0x393B3F, "bg_quaternary"),
        (l.success, 0x079455, d.success, 0x17B26A, "fg_success_primary"),
        (l.mdMessage, 0xF1F1F2, d.mdMessage, 0x333538, "markdown_bg_message"),
        (l.mdTable, 0xF5F5F6, d.mdTable, 0x333538, "markdown_bg_table"),
        (l.mdTableBorder, 0xDFE0E2, d.mdTableBorder, 0x494C50, "markdown_border_table"),
        (l.primaryFill, 0x205BFF, d.primaryFill, 0x205BFF, "button_primary_bg"),
        (l.primaryEdge, 0x1040F2, d.primaryEdge, 0x1040F2, "button_primary_border"),
        (l.secondaryFill, 0xFFFFFF, d.secondaryFill, 0x18191B, "button_secondary_bg"),
        (l.secondaryInk, 0x212326, d.secondaryInk, 0xD0D1D3, "button_secondary_fg"),
        (l.tertiaryInk, 0x5B5E62, d.tertiaryInk, 0xA3A5A9, "button_tertiary_fg"),
        (l.disabledFill, 0xF5F5F6, d.disabledFill, 0x26282B, "bg_disabled"),
        (l.disabledInk, 0xB6B8BB, d.disabledInk, 0x7E8185, "text_disabled"),
    ]
    for (light, lh, dark, dh, token) in pairs {
        #expect(same(light, lh), "\(token) light")
        #expect(same(dark, dh), "\(token) dark")
    }
    #expect(l.floating.count == 3 && l.raised.count == 2 && l.menuShadows.count == 2 && l.buttonShadows.count == 1)
    #expect(!l.dark && d.dark)
}

@Test @MainActor func theSheetHasCommasHeaderBarAndThinkingBubbleGeometry() throws {
    // Comma's header (`router_header_height`) and one bar for Comma's 32pt buttons and its 38pt composer alike.
    #expect(SurfaceMetrics.barHeight == 44 && SurfaceMetrics.previewInset == 16)
    // The composer at the card's foot: 4pt over the pill, 12pt under it.
    #expect(SurfaceMetrics.footerHeight == 4 + SurfaceMetrics.composerHeight + 12)
    #expect(SurfaceMetrics.previewWidth == 400 && SurfaceMetrics.actionHeight == 28)
    #expect(SurfaceMetrics.footerButton == 32 && SurfaceMetrics.buttonRadius == 8 && SurfaceMetrics.buttonPad == 12)
    #expect(SurfaceMetrics.outerRadius == 16 && SurfaceMetrics.cardRadius == 12 && SurfaceMetrics.menuRadius == 12)
    // Drafting: the header, 14pt, the 40pt bubble and its 7pt tail fit above the bar, with room under them.
    let rows = Rows()
    rows.show([Rows.result()])
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "Draft", streaming: true)))
    let drafting = rows.controller.model.previewSize.height
    #expect(drafting == SurfaceMetrics.draftingHeight)
    let used = SurfaceMetrics.barHeight + 14 + SurfaceMetrics.bubbleHeight + SurfaceMetrics.tailHang
    #expect(used + SurfaceMetrics.bodyBottom <= drafting - SurfaceMetrics.footerHeight)
    // The menu: 32pt rows, 6pt in, a 13pt rule.
    let menu = SurfaceMetrics.menuHeight(items: 3, divider: true)
    #expect(menu == 121, "menu \(menu)")
    rows.controller.closeNow()
}

@Test func theShineSweepsInTwoSecondsThenRestsAndHoldsStillWhenAsked() {
    let width: CGFloat = 80, spread: CGFloat = 40
    // From a band's width before the words to one after them, eased, in 2.0s; then 0.3s of nothing.
    #expect(abs((ShineText.middle(width: width, spread: spread, time: 0) ?? 0) + spread) < 0.01)
    #expect((ShineText.middle(width: width, spread: spread, time: 1.0) ?? -999) > 0)
    #expect(abs((ShineText.middle(width: width, spread: spread, time: 1.999) ?? 0) - (width + spread)) < 0.5)
    #expect(ShineText.middle(width: width, spread: spread, time: 2.1) == nil)
    #expect(abs((ShineText.middle(width: width, spread: spread, time: 2.3) ?? 0) + spread) < 0.01)
    // Its width: 5pt a character to 48, scaled to 13/14.
    #expect(abs(ShineText(text: "Drafting…", base: .gray, still: true).spread - 45 * 13 / 14) < 0.01)
    #expect(abs(ShineText(text: String(repeating: "x", count: 30), base: .gray, still: true).spread - 48 * 13 / 14) < 0.01)
}

@MainActor
private func tableHeight(_ table: DraftTable, width: CGFloat) -> CGFloat {
    let view = NSHostingView(rootView: table.frame(width: width).fixedSize(horizontal: false, vertical: true))
    view.frame = NSRect(x: 0, y: 0, width: width, height: 2000)
    view.layoutSubtreeIfNeeded()
    return view.fittingSize.height
}

@Test @MainActor func aLongFirstCellWrapsWholeInTheTableNeverCut() throws {
    let header = ["选项", "工作量", "风险", "就绪"]
    let short = DraftTable(header: header, rows: [["仅 PDF", "2 天", "低", "周五"]], palette: .light, width: 368)
    let text = "将本季度所有区域的销售明细导出为共享表格并发送给外部合作方，含成本列；同时附上各区域负责人签字确认的版本与历史对比，供财务和法务在三点会议前复核"
    let long = DraftTable(header: header, rows: [[text, "2 天", "低", "周五"]], palette: .light, width: 368)
    // Still a table at 400pt (its first column keeps its room), and its long first cell takes as many lines as it
    // needs: well past the two a limit would have cut it to.
    #expect(368 - long.fixedWidth >= DraftTable.minFirst)
    let extra = tableHeight(long, width: 368) - tableHeight(short, width: 368)
    #expect(extra >= 3 * 15, "extra \(extra)")
}

@Test @MainActor func aHeadWithoutRowsStillShowsWhenItStacks() throws {
    let head = DraftTable(header: ["Option", "Effort", "Risk", "Ready by", "Owner", "Cost"], rows: [], palette: .light, width: 228)
    // Six columns do not fit 228pt: each row as lines; with no rows, the head itself.
    #expect(228 - head.fixedWidth < DraftTable.minFirst)
    #expect(tableHeight(head, width: 228) >= 6 * 14)
}

@Test @MainActor func theTablesFixedWidthIsItsOtherColumnsAndGapsExactly() {
    let table = DraftTable(header: ["A", "B", "C", "D"], rows: [], palette: .light, width: 368)
    let head = NSFont.systemFont(ofSize: DraftTable.headSize, weight: .medium)
    let words = (1..<4).map { column -> CGFloat in
        (["A", "B", "C", "D"][column] as NSString).size(withAttributes: [.font: head]).width.rounded(.up) + 2
    }
    #expect(abs(table.fixedWidth - (DraftTable.columnGap * 3 + words.reduce(0, +))) < 0.001)
}


@Test @MainActor func whileTheDraftIsWrittenThereIsNoActionToPress() throws {
    let rows = Rows()
    rows.show([Rows.result()])
    rows.controller.handle(.showPreview(ProposalExpandedPreview(itemId: "r1", title: "Draft", streaming: true)))
    let model = rows.controller.model
    // Only the header's controls and the composer: no Copy, no Make a Task, drawn or pressable.
    for control in [PreviewControl.copy, .createTask, .insert] {
        #expect(!model.targets.contains(.preview(control)))
    }
    #expect(model.targets.contains(.preview(.input)) && !model.isEnabled(.preview(.send)))
    // Not yet checked: still none.
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", bodyMarkdown: "# A", streaming: false, verified: false)))
    #expect(!model.targets.contains(.preview(.copy)))
    rows.controller.handle(.updatePreview(ProposalPreviewPatch(itemId: "r1", verified: true)))
    #expect(model.targets.contains(.preview(.copy)) && model.targets.contains(.preview(.createTask)))
    rows.controller.closeNow()
}

@Test @MainActor func aCornerDecksMenuOpensBesideTheDeckAndThePanelMakesRoomForIt() throws {
    let rows = Rows()
    var item = Rows.result()
    item.siteHost = "docs.example.com"
    rows.show([item, Rows.result("r2"), Rows.task()])
    let model = rows.controller.model
    let panel = rows.controller.panel.frame
    model.hovered = .primary("r1")
    rows.controller.activate(.menu("r1"), now: 100)
    #expect(model.menuLeftward)
    // Left of the deck, 6pt off it: over no card; its foot on its card's foot.
    let width = SurfaceMetrics.menuWidth(room: model.surfaceRoom)
    #expect(model.menuLeft == -width - SurfaceMetrics.menuGap)
    let card = try #require(model.cardRect(ProposalRow.itemID("r1")))
    #expect(abs(model.menuTop + model.menuHeight - card.maxY) < 0.001)
    // The panel's room reaches past it on the left (with its shadow's), so it is never cut; the deck keeps that room
    // open or not, so the panel does not move as the menu comes and goes.
    #expect(model.insets.left >= width + SurfaceMetrics.menuGap)
    #expect(rows.controller.panel.frame == panel)
    rows.controller.activate(.menu("r1"), now: 101)
    #expect(model.menuOwner == nil && rows.controller.panel.frame == panel)
    // A pill's menu still hangs under its `···`.
    rows.controller.closeNow()
    let pill = Rows()
    pill.controller.handle(.show(ProposalsContent(
        items: [item], anchorRect: Rows.window, appearance: .light,
        selectionRect: AnchorRect(x: 400, y: 300, width: 200, height: 30), canPause: true
    )))
    pill.controller.model.hovered = .primary("r1")
    pill.controller.activate(.menu("r1"), now: 100)
    #expect(!pill.controller.model.menuLeftward && pill.controller.model.menuLeft >= 0)
    pill.controller.closeNow()
}

@Test func commasMarksAreVectorsInTheirViewBoxes() {
    // The product mark fills its 20 × 20 box from 2 to 18; the tail its 24 × 14.
    let mark = CommaMarks.productMark.boundingRect
    #expect(abs(mark.minX - 2) < 0.2 && abs(mark.minY - 2) < 0.2 && abs(mark.maxX - 18) < 0.2 && abs(mark.maxY - 18) < 0.2)
    let tail = CommaMarks.messageTail.boundingRect
    #expect(tail.minX > -0.2 && tail.minY > -0.2 && tail.maxX < 24.3 && tail.maxY < 14.1 && tail.width > 23 && tail.height > 13)
}

/// A point of the opened card's own space, in the host view.
@MainActor
private func viewPoint(_ rows: Rows, _ x: CGFloat, _ y: CGFloat) -> CGPoint {
    let model = rows.controller.model
    let bounds = rows.controller.hostingView.bounds
    let insets = model.insets
    let size = model.contentSize
    return CGPoint(x: bounds.width - insets.right - size.width + x, y: bounds.height - insets.bottom - size.height + y)
}

@Test @MainActor func theDraftsActionsTakeAPressOnlyWhereTheyShowInItsRoom() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    // The draft's room from 56 to 200; its Make a Task as laid out, scrolled under it, half shown, then shown.
    let body = CGRect(x: 0, y: 56, width: 400, height: 144)
    func lay(_ task: CGRect) {
        var parts = model.parts
        parts[ProposalPartsKey.previewRow, default: [:]][.body] = body
        parts[ProposalPartsKey.previewRow, default: [:]][.createTask] = task
        model.parts = parts
    }
    lay(CGRect(x: 16, y: 220, width: 96, height: 28))
    #expect(model.region(.preview(.createTask)) == nil)
    #expect(rows.controller.target(at: viewPoint(rows, 40, 234)) != .preview(.createTask))
    lay(CGRect(x: 16, y: 186, width: 96, height: 28))
    #expect(model.region(.preview(.createTask)) == CGRect(x: 16, y: 186, width: 96, height: 14))
    #expect(rows.controller.target(at: viewPoint(rows, 40, 192)) == .preview(.createTask))
    #expect(rows.controller.target(at: viewPoint(rows, 40, 208)) != .preview(.createTask))
    lay(CGRect(x: 16, y: 150, width: 96, height: 28))
    #expect(rows.controller.target(at: viewPoint(rows, 40, 164)) == .preview(.createTask))
    rows.controller.activate(.preview(.createTask), now: 100)
    #expect(rows.lines.last?.contains(#""action":"create_task""#) == true)
    rows.controller.closeNow()
}

@Test @MainActor func aScrollOverAShownActionMovesTheDraft() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    var parts = model.parts
    parts[ProposalPartsKey.previewRow, default: [:]][.body] = CGRect(x: 0, y: 56, width: 400, height: 144)
    parts[ProposalPartsKey.previewRow, default: [:]][.createTask] = CGRect(x: 16, y: 150, width: 96, height: 28)
    model.parts = parts
    model.bodyContentHeight = 600
    let onTask = viewPoint(rows, 40, 164)
    #expect(rows.controller.target(at: onTask) == .preview(.createTask))
    #expect(rows.controller.overBody(onTask))
    // The pointer on it: the panel keeps the scroll (WindowServer gives it the wheel), never passes it below.
    let screen = rows.controller.panel.convertPoint(toScreen: rows.controller.hostingView.convert(onTask, to: nil))
    rows.controller.syncPointerPassThrough(at: screen)
    #expect(rows.controller.panel.capturesScroll)
    let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0))
    let event = try #require(NSEvent(cgEvent: cg))
    #expect(rows.controller.scroll(event, at: onTask))
    #expect(model.bodyOffset > 0)
    rows.controller.closeNow()
}

@Test @MainActor func aDeckByTheScreensLeftEdgeOpensItsMenuDownNotOffTheScreen() throws {
    let rows = Rows()
    var item = Rows.result()
    item.siteHost = "docs.example.com"
    rows.show([item, Rows.result("r2"), Rows.task()], window: AnchorRect(x: 0, y: 100, width: 400, height: 600))
    let model = rows.controller.model
    #expect(!model.menuCanOpenLeft && model.insets.left == ProposalField.shadowSide)
    model.hovered = .primary("r1")
    rows.controller.activate(.menu("r1"), now: 100)
    #expect(model.menuOwner == "r1" && !model.menuLeftward)
    // On the screen: its leading edge right of the screen's.
    let frame = try #require(rows.controller.contentFrame)
    #expect(frame.minX + model.menuLeft >= 0)
    rows.controller.closeNow()
}

@Test @MainActor func theTopCardsMenuBesideTheDeckStaysInThePanelAsItWas() throws {
    let rows = Rows()
    var top = Rows.task()
    top.siteHost = "docs.example.com"
    rows.show([Rows.result(), Rows.result("r2"), top])
    let model = rows.controller.model
    let panel = rows.controller.panel.frame
    model.hovered = .primary("t1")
    #expect(model.deckSpread)
    rows.controller.activate(.menu("t1"), now: 100)
    #expect(model.menuLeftward)
    #expect(model.menuTop >= 0 && model.menuRoomAbove == 0)
    #expect(rows.controller.panel.frame == panel)
    rows.controller.activate(.menu("t1"), now: 101)
    #expect(model.menuOwner == nil && rows.controller.panel.frame == panel)
    rows.controller.closeNow()
}

@Test @MainActor func aHeadOnlyTableOnANarrowCardIsCountedInItsHeight() {
    // (enough points that neither card sits at the least height, the head's lines under the most)
    let points = (1...6).map { "- Point \($0)." }.joined(separator: "\n")
    let head = "| Option | Effort | Risk | Ready by | Owner | Cost |\n|---|---|---|---|---|---|\n\n" + points
    let plain = points
    let with = ProposalModel.naturalPreviewHeight(ProposalExpandedPreview(itemId: "r1", title: "T", bodyMarkdown: head, verified: true), width: 260)
    let without = ProposalModel.naturalPreviewHeight(ProposalExpandedPreview(itemId: "r1", title: "T", bodyMarkdown: plain, verified: true), width: 260)
    #expect(without > SurfaceMetrics.previewMinHeight && with < SurfaceMetrics.previewMaxHeight)
    #expect(with - without >= 6 * 18 + 18)
}

@Test @MainActor func aDeckFollowedPastTheScreensLeftEdgeTurnsItsOpenMenuDownAndBack() throws {
    let rows = Rows()
    var item = Rows.result()
    item.siteHost = "docs.example.com"
    rows.show([item, Rows.result("r2"), Rows.task()], window: AnchorRect(x: 400, y: 100, width: 400, height: 600))
    let model = rows.controller.model
    model.hovered = .primary("r1")
    rows.controller.activate(.menu("r1"), now: 100)
    #expect(model.menuOwner == "r1" && model.menuLeftward)
    // The window moved to the screen's left edge, the menu still open: it turns down, on the screen.
    rows.controller.reposition(AnchorRect(x: 0, y: 100, width: 400, height: 600), targetWindowNumber: nil)
    #expect(model.menuOwner == "r1")
    #expect(!model.menuCanOpenLeft && !model.menuLeftward)
    #expect(model.insets.left == ProposalField.shadowSide)
    let frame = try #require(rows.controller.contentFrame)
    #expect(frame.minX + model.menuLeft >= 0)
    #expect(rows.controller.panel.frame.minX >= 0)
    // And back: beside the deck again.
    rows.controller.reposition(AnchorRect(x: 400, y: 100, width: 400, height: 600), targetWindowNumber: nil)
    #expect(model.menuCanOpenLeft && model.menuLeftward)
    rows.controller.closeNow()
}

@Test @MainActor func aCardFollowedToTheScreensFootTurnsItsOpenMenuUp() throws {
    let rows = Rows()
    var item = Rows.result()
    item.siteHost = "docs.example.com"
    rows.show([item])
    let model = rows.controller.model
    model.hovered = .primary("r1")
    rows.controller.activate(.menu("r1"), now: 100)
    #expect(model.menuOwner == "r1" && !model.menuOpensUp)
    let below = rows.controller.panel.frame
    #expect(model.menuRoomBelow > 0)
    // The window followed down to the screen's foot: no room below the `···` there.
    rows.controller.reposition(AnchorRect(x: 200, y: 330, width: 900, height: 619), targetWindowNumber: nil)
    #expect(model.menuOwner == "r1" && model.menuOpensUp)
    #expect(model.menuRoomBelow == 0)
    let frame = try #require(rows.controller.contentFrame)
    let panel = rows.controller.panel.frame
    #expect(panel.height != below.height)
    #expect(panel.minY == frame.minY - model.insets.bottom && panel.maxY == frame.maxY + model.insets.top)
    #expect(frame.maxY - (model.menuTop + model.menuHeight) >= 0)
    rows.controller.closeNow()
}

@Test @MainActor func theOpenMenuOverTheDraftIsNotTheDraftsRoom() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    var parts = model.parts
    // Before the draft's room is measured, none of its actions takes a press.
    parts[ProposalPartsKey.previewRow, default: [:]][.createTask] = CGRect(x: 16, y: 150, width: 96, height: 28)
    model.parts = parts
    #expect(model.region(.preview(.createTask)) == nil)
    parts[ProposalPartsKey.previewRow, default: [:]][.body] = CGRect(x: 0, y: 56, width: 400, height: 144)
    model.parts = parts
    let onBody = viewPoint(rows, 300, 100)
    #expect(rows.controller.overBody(onBody))
    rows.controller.activate(.preview(.menu), now: 100)
    #expect(model.menuOwner == ProposalModel.previewMenuOwner)
    parts = model.parts
    parts[ProposalPartsKey.menuRow, default: [:]][.menuPlate] = CGRect(x: 240, y: 60, width: 160, height: 90)
    model.parts = parts
    #expect(!rows.controller.overBody(onBody))
    #expect(rows.controller.overBody(viewPoint(rows, 100, 180)))
    rows.controller.closeNow()
}

@Test @MainActor func refinementWordsPastWhatTheServerTakesStayInTheFieldAndSayWhy() throws {
    let rows = Rows()
    openPreview(rows)
    let model = rows.controller.model
    rows.controller.activate(.preview(.input), now: 100)
    let long = String(repeating: "改", count: 167)
    rows.controller.inputEditor?.stringValue = long
    let sent = rows.lines.count
    rows.controller.inputSubmitted()
    // 501 UTF-8 bytes: nothing is sent, the words are kept, the field says why.
    #expect(rows.lines.count == sent)
    #expect(model.inputText == long)
    #expect(model.preview?.steerBusy == false)
    #expect(model.preview?.steerError == ProposalStrings(locale: "").instructionTooLong)
    // At 498 bytes it goes.
    rows.controller.activate(.preview(.input), now: 101)
    rows.controller.inputEditor?.stringValue = String(repeating: "改", count: 166)
    rows.controller.inputSubmitted()
    #expect(rows.lines.last?.contains(#""action":"steer""#) == true)
    #expect(model.inputText.isEmpty)
    rows.controller.closeNow()
}

/// The draft open with its room laid out (56…200) and its words `height` tall; the pointer on its words, on screen.
@MainActor
private func onDraftWords(_ rows: Rows, height: CGFloat) -> NSPoint {
    let model = rows.controller.model
    var parts = model.parts
    parts[ProposalPartsKey.previewRow, default: [:]][.body] = CGRect(x: 0, y: 56, width: 400, height: 144)
    model.parts = parts
    model.bodyContentHeight = height
    let point = viewPoint(rows, 300, 100)
    return rows.controller.panel.convertPoint(toScreen: rows.controller.hostingView.convert(point, to: nil))
}

@Test @MainActor func onlyADraftLongerThanItsRoomKeepsTheScrollAndItLetsGoWheneverThatEnds() throws {
    let rows = Rows()
    rows.controller.canPostEvents = { false }
    openPreview(rows)
    let panel = rows.controller.panel
    // Short words: nothing to scroll, the window below keeps its wheel.
    let short = onDraftWords(rows, height: 100)
    rows.controller.syncPointerPassThrough(at: short)
    #expect(!panel.capturesScroll)
    // Long words: kept; then the words get short: let go at once.
    let long = onDraftWords(rows, height: 600)
    rows.controller.syncPointerPassThrough(at: long)
    #expect(panel.capturesScroll)
    rows.controller.model.bodyContentHeight = 120
    #expect(!panel.capturesScroll)
    // Long again, then collapsed: let go.
    rows.controller.model.bodyContentHeight = 600
    rows.controller.syncPointerPassThrough(at: long)
    #expect(panel.capturesScroll)
    rows.controller.collapse()
    #expect(!panel.capturesScroll)
    rows.controller.closeNow()

    // Moving to another window (its controls shielded for a moment): let go, not carried along.
    let rows2 = Rows()
    rows2.controller.canPostEvents = { false }
    openPreview(rows2)
    let at = onDraftWords(rows2, height: 600)
    rows2.controller.syncPointerPassThrough(at: at)
    #expect(rows2.controller.panel.capturesScroll)
    rows2.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: AnchorRect(x: 300, y: 150, width: 900, height: 600), targetWindowNumber: 7, appearance: .light
    )))
    rows2.controller.syncPointerPassThrough(at: at)
    #expect(!rows2.controller.panel.capturesScroll)
    rows2.controller.closeNow()
}

@Test @MainActor func aScrollTheWindowServerWouldNotGiveBackIsNeverCountedAsKept() throws {
    let rows = Rows()
    rows.controller.canPostEvents = { false }
    openPreview(rows)
    let panel = rows.controller.panel
    panel.setScrollWheelMask = { _, _ in false }
    let at = onDraftWords(rows, height: 600)
    rows.controller.syncPointerPassThrough(at: at)
    // Asked to keep it, but WindowServer kept it masked out: the panel never counts the wheel as its own.
    #expect(panel.scrollMaskedAtWindowServer)
    rows.controller.closeNow()
}

@Test @MainActor func aScrollTheWindowServerRefusedOnceIsAskedAgainAndThenKept() throws {
    let rows = Rows()
    rows.controller.canPostEvents = { false }
    openPreview(rows)
    let panel = rows.controller.panel
    var answers = [false, true]
    panel.setScrollWheelMask = { _, masked in masked ? true : (answers.isEmpty ? true : answers.removeFirst()) }
    let at = onDraftWords(rows, height: 600)
    rows.controller.syncPointerPassThrough(at: at)
    #expect(panel.capturesScroll && panel.scrollMaskedAtWindowServer)
    // The next check asks again: given back now, kept.
    rows.controller.syncPointerPassThrough(at: at)
    #expect(panel.capturesScroll && !panel.scrollMaskedAtWindowServer)
    rows.controller.closeNow()
}

@Test @MainActor func aDraftGrowingUnderAStillPointerKeepsTheScrollAtOnce() throws {
    let rows = Rows()
    rows.controller.canPostEvents = { false }
    openPreview(rows)
    let at = onDraftWords(rows, height: 100)
    rows.controller.pointerLocation = { at }
    rows.controller.syncPointerPassThrough(at: at)
    #expect(!rows.controller.panel.capturesScroll)
    // The words come in longer than the room, the pointer has not moved: kept now.
    rows.controller.model.bodyContentHeight = 600
    #expect(rows.controller.panel.capturesScroll)
    rows.controller.closeNow()
}

@Test @MainActor func movingBetweenTwoRealWindowsLetsTheKeptScrollGo() throws {
    let rows = Rows()
    rows.controller.canPostEvents = { false }
    openPreview(rows, window: 7)
    let at = onDraftWords(rows, height: 600)
    rows.controller.syncPointerPassThrough(at: at)
    #expect(rows.controller.panel.capturesScroll)
    // (the pointer let go of the rows, so the list for window 8 is not held: it moves them there)
    rows.controller.model.hovered = nil
    rows.controller.handle(.show(ProposalsContent(
        items: [Rows.result()], anchorRect: AnchorRect(x: 300, y: 150, width: 900, height: 600), targetWindowNumber: 8, appearance: .light
    )))
    #expect(!rows.controller.panel.capturesScroll)
    // The pointer back on the words while the rows move: still not kept.
    rows.controller.syncPointerPassThrough(at: at)
    #expect(!rows.controller.panel.capturesScroll)
    rows.controller.closeNow()
}
