import AppKit
import ProactiveFileCardCore
import SwiftUI

/// Shows the proposal rows (lanes R and T, and a discarded draft's undo) for Main on one
/// solid plate, 8pt below the person's selection or 16pt inside the focused window's
/// bottom-right corner, grows a ready draft's row in place into its preview, and reports
/// what the person does with them.
///
/// The file suggestion's rules hold here too: the panel never takes the keyboard or
/// focus, takes the pointer only over a control (or the open preview's and menu's own surface), lets a scroll reach
/// the window below, never taps the trackpad, and leaves without a sound. While no row
/// is shown, nothing runs: no timer and no monitor.
///
/// Nothing moves under a pointer that is on a control: a row's time (`autoDismissMs`)
/// stops while the pointer is on any control or a press is held, and a change from Main
/// that would move the rows waits until it lets go. A control that leaves without the
/// person asking (its time, its undo's end, Main) keeps its place for a moment, so a
/// click aimed at it lands on nothing rather than on the window below.
@MainActor
package final class ProposalController {
    let model = ProposalModel()
    let panel: CardPanel
    let hostingView: ProposalHostingView
    private let container: ProposalContainerView
    /// The refine field's editor, over the drawn field while it has the keyboard.
    private(set) var inputEditor: ProposalInputField?
    private let emit: (ProposalEvent) -> Void
    /// Each show and leave; work scheduled before a newer one does nothing.
    private var generation = 0
    private(set) var isExiting = false
    /// The rows' frame on screen (AppKit coordinates), without the field around them.
    private(set) var contentFrame: CGRect?
    /// The size the panel and the field are laid out for: the rows' size, or a larger
    /// one while a row that left is still fading.
    private(set) var laidOutSize: CGSize?
    private var shrinkTimer: CardTimer?
    private var undoTimer: CardTimer?
    private var monitors: [Any] = []
    private var scrollPassThrough = false
    private var scrollTimer: CardTimer?
    private var lastPress: [ProposalTarget: TimeInterval] = [:]
    private var collapseTimer: CardTimer?
    /// While the refine field has the keyboard: clicks anywhere else, and the panel losing key.
    private var focusMonitors: [Any] = []
    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?
    /// Each timed row's clock: what is left of its time, and since when it runs, if it does.
    private struct RowClock {
        /// The state and time it was given; a new one starts the clock over.
        var key: String
        var remaining: TimeInterval
        var startedAt: TimeInterval?
        var timer: CardTimer?
    }
    private var rowClocks: [String: RowClock] = [:]
    /// Main's latest change that would move the rows, kept while the pointer holds them.
    private var heldCommand: ProposalCommand?
    /// Where controls just left without the person asking (screen points), and until when.
    private var shields: [(rect: CGRect, until: TimeInterval)] = []
    private var shieldTimer: CardTimer?
    /// Copy says Copied for a moment.
    private var copiedTimer: CardTimer?
    /// The rows faded out while a shield still stood: the panel goes when it falls.
    private var leftUnderShield = false
    /// The rows are on their way to another window: Main's latest list for it, shown there
    /// once they have left this one.
    private var switching: ProposalsContent?
    private var switchTimer: CardTimer?
    private var renewTimer: CardTimer?

    /// Screens, for placing the rows. Tests replace it.
    var screens: () -> [(frame: CGRect, visibleFrame: CGRect)] = {
        NSScreen.screens.map { ($0.frame, $0.visibleFrame) }
    }
    var primaryScreenHeight: () -> CGFloat = { NSScreen.screens.first?.frame.height ?? 0 }
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var increaseContrast: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var pressedMouseButtons: () -> Int = { NSEvent.pressedMouseButtons }
    /// The wall clock, for the undo's time left. Tests replace it.
    var wallClock: () -> Date = { Date() }
    /// Seconds that only go forward, for the rows' time and the shields. Tests replace it.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Runs `work` after `delay` seconds on the main queue, unless cancelled. Tests replace it.
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> CardTimer = { delay, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated(work) }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
    var canPostEvents: () -> Bool = { CGPreflightPostEventAccess() }
    /// Hands a scroll the panel caught on to the window below it, once. Tests replace it.
    var repostScroll: (NSEvent) -> Void = { event in
        guard CGPreflightPostEventAccess(), let copy = event.cgEvent?.copy() else { return }
        copy.setIntegerValueField(.eventSourceUserData, value: CardController.repostMark)
        nonisolated(unsafe) let tick = copy
        DispatchQueue.main.async { tick.post(tap: .cgSessionEventTap) }
    }
    /// A row that leaves fades for this long before the rows' room closes.
    static let rowExit: TimeInterval = 0.32
    /// One press is one action, however quickly it is repeated.
    static let repeatWindow: TimeInterval = 0.6
    /// How long a control that left without the person asking keeps swallowing clicks.
    static let shieldDuration: TimeInterval = 0.4
    /// The rows going over to another window: out where they were, then in at its corner.
    static let switchExit: TimeInterval = 0.15
    static let switchEnter: TimeInterval = 0.22
    /// While the pointer holds the rows, Main hears this often that they are still up: half
    /// its own end's grace for a host that stopped answering (10 s), so one late line never
    /// lets it take a row the person is on.
    static let holdRenewal: TimeInterval = 5
    /// The row grows into its preview on this spring; it goes back faster, on a plain ease out.
    static let expandResponse: Double = 0.28
    static let expandDamping: Double = 0.92
    static let collapseDuration: TimeInterval = 0.18
    /// With Reduce Motion: a plain cross-fade.
    static let reducedMorph: TimeInterval = 0.14

    package init(emit: @escaping (ProposalEvent) -> Void) {
        self.emit = emit
        panel = CardPanel()
        hostingView = ProposalHostingView(rootView: ProposalRoot(model: model))
        container = ProposalContainerView(hostingView: hostingView)
        container.frame = NSRect(origin: .zero, size: panel.frame.size)
        container.autoresizingMask = [.width, .height]
        panel.contentView = container
        hostingView.controller = self
        model.activate = { [weak self] target in self?.activate(target) }
        // The field laid out again (Refine's trigger became the field, a narrow bar widened): the editor follows.
        model.partsChanged = { [weak self] in
            guard let self else { return }
            // The draft's room or height changed under a still pointer: whether it keeps the scroll is decided again
            // (kept once the draft grew past its room, let go once it fits); with no draft shown, let go.
            if self.isShowing, self.switching == nil, self.model.expanded {
                self.syncPointerPassThrough(at: self.pointerLocation())
            } else if self.panel.capturesScroll {
                self.panel.releaseScrollCapture()
            }
            guard self.model.editorShown else { return }
            self.positionInputEditor()
        }
        // Key lost any way at all (another app, another window): the field lets go.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.unfocusInput() }
        }
    }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    var isShowing: Bool { model.content != nil && !isExiting }

    /// The pointer is on a control, or a press on one is held.
    var isHeld: Bool { model.hovered != nil || model.pressed != nil }

    package func handle(_ command: ProposalCommand) {
        switch command {
        case let .show(content):
            // Rows that would come, go or move under the pointer wait for it to let go.
            if isShowing, isHeld, movesRows(content) {
                heldCommand = command
                return
            }
            show(content)
        case let .reposition(anchorRect, targetWindowNumber):
            reposition(anchorRect, targetWindowNumber: targetWindowNumber)
        case let .hide(immediate):
            if immediate {
                heldCommand = nil
                closeNow()
            } else if isShowing, isHeld {
                heldCommand = command
            } else {
                beginLeaving()
            }
        case let .showPreview(preview):
            expand(preview)
        case let .updatePreview(patch):
            guard isShowing else { return }
            model.updatePreview(patch)
            // A refinement on its way takes no more words.
            if model.preview?.steerBusy == true { unfocusInput() }
            // A draft no longer whole and checked is no draft that was copied.
            if model.preview?.actionsUnlocked != true { forgetPreviewPresses() }
            if model.expanded { rowsChanged() }
        case .collapsePreview:
            collapse()
        case let .copied(itemId):
            // Main's word that the clipboard has the draft: Copied, for a moment, on this preview alone.
            guard isShowing, model.expanded, let preview = model.preview, preview.itemId == itemId,
                  preview.actionsUnlocked
            else { return }
            model.copied = true
            copiedTimer?.cancel()
            copiedTimer = after(1.5) { [weak self] in
                self?.copiedTimer = nil
                self?.model.copied = false
            }
        }
    }

    // MARK: The preview

    /// The row grows in place into its draft's preview: the panel takes the preview's room at
    /// once, and the plate grows into it on a spring (a cross-fade with Reduce Motion).
    func expand(_ preview: ProposalExpandedPreview) {
        guard isShowing, switching == nil, model.item(preview.itemId) != nil || model.preview?.itemId == preview.itemId
        else { return }
        collapseTimer?.cancel()
        collapseTimer = nil
        // Another draft: nothing of the last one's Copied or presses carries over.
        if model.preview?.itemId != preview.itemId { forgetPreviewPresses() }
        model.reduceMotion = reduceMotion()
        let animation: Animation = model.reduceMotion
            ? .easeInOut(duration: Self.reducedMorph)
            : .spring(response: Self.expandResponse, dampingFraction: Self.expandDamping)
        // The side of the selection the row stands on is the preview's too, for as long as it is open.
        if model.lockedSide == nil {
            model.lockedSide = switch model.pin {
            case .belowSelection: .below
            case .aboveSelection: .above
            case .corner: nil
            }
        }
        model.expand(preview)
        withAnimation(animation) { model.morph = 1 }
        model.hovered = nil
        model.pressed = nil
        rowsChanged()
        updateRowClocks()
    }

    /// The preview goes back into its row, faster than it came: from its first frame it takes no
    /// click, and the keyboard goes back where it was.
    func collapse() {
        guard model.preview != nil, model.expanded else { return }
        unfocusInput()
        forgetPreviewPresses()
        model.collapse()
        panel.releaseScrollCapture()
        panel.ignoresMouseEvents = true
        let duration = model.reduceMotion ? Self.reducedMorph : Self.collapseDuration
        withAnimation(.easeOut(duration: duration)) { model.morph = 0 }
        let collapsing = generation
        collapseTimer?.cancel()
        collapseTimer = after(duration) { [weak self] in
            guard let self, self.generation == collapsing else { return }
            self.collapseTimer = nil
            self.model.dropPreview()
            self.rowsChanged()
        }
        rowsChanged()
        updateRowClocks()
    }

    /// Whether Main's list would change which rows show, their order, or their window.
    private func movesRows(_ content: ProposalsContent) -> Bool {
        if changesWindow(content) { return true }
        var next = content.items.filter { !model.expired.contains($0.id) }.map { ProposalRow.itemID($0.id) }
        if let undo = content.undo, !(content.undo == model.content?.undo && model.undoExpired) {
            next.append(ProposalRow.undo(undo).id)
        }
        return next != model.rows.map(\.id)
    }

    // MARK: Showing

    /// Main's list is for another window than the one the rows are on.
    private func changesWindow(_ content: ProposalsContent) -> Bool {
        guard let current = model.content?.targetWindowNumber, current > 0, content.targetWindowNumber > 0 else {
            return false
        }
        return current != content.targetWindowNumber
    }

    func show(_ content: ProposalsContent) {
        guard !content.isEmpty else {
            beginLeaving()
            return
        }
        // On the way to another window: the latest list goes there.
        if switching != nil {
            switching = content
            return
        }
        // Another window: the rows leave this one quickly and come in at the other's corner,
        // never jumping across the screen.
        if isShowing, changesWindow(content) {
            switchWindow(to: content)
            return
        }
        let wasShowing = isShowing
        model.reduceMotion = reduceMotion()
        model.increasedContrast = increaseContrast()
        panel.appearance = CardController.appearance(content.appearance)
        let now = wallClock()
        if wasShowing {
            withAnimation(.spring(response: 0.32, dampingFraction: 1)) { model.load(content, now: now) }
        } else {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { model.load(content, now: now) }
        }
        // The draft whose preview is open left Main's list: the preview goes back with it.
        if let preview = model.preview, model.expanded, model.item(preview.itemId) == nil { collapse() }
        scheduleUndoExpiry()
        syncRowClocks()
        guard let placed = place(content) else {
            FileHandle.standardError.write(Data("ProactiveFileCardHost: no room for the proposal rows\n".utf8))
            closeNow()
            return
        }

        if wasShowing {
            relayout(to: placed)
            orderAbove(content.targetWindowNumber)
        } else {
            generation += 1
            isExiting = false
            leftUnderShield = false
            shrinkTimer?.cancel()
            shrinkTimer = nil
            lastPress = [:]
            layOut(size: model.contentSize, content: placed)
            setPresented(false)
            orderAbove(content.targetWindowNumber)
            guard panel.isVisible, canGuaranteeScrollPassThrough() else {
                closeNow()
                return
            }
            animatePresented(true, duration: CardMotion.enterDuration, curve: CardMotion.enterCurve)
        }
        announce(content, previous: wasShowing)
        startPointerWatch()
        syncPointerPassThrough(at: pointerLocation())
        updateRowClocks()
    }

    private func switchWindow(to content: ProposalsContent) {
        unfocusInput()
        switching = content
        generation += 1
        let moving = generation
        shieldControls(model.targets)
        // The rows keep their time across windows: their clocks wait while they move.
        shrinkTimer?.cancel()
        shrinkTimer = nil
        scrollTimer?.cancel()
        scrollTimer = nil
        scrollPassThrough = false
        model.hovered = nil
        model.pressed = nil
        updateRowClocks()
        // (the scroll kept over the draft on this window is not carried to the other)
        panel.releaseScrollCapture()
        panel.ignoresMouseEvents = true
        animatePresented(false, duration: Self.switchExit, curve: CardMotion.exitCurve)
        switchTimer = after(Self.switchExit) { [weak self] in
            guard let self, self.generation == moving, let next = self.switching else { return }
            self.switchTimer = nil
            self.switching = nil
            self.arrive(next)
        }
    }

    /// The rows come in at a window they were not on: laid out and placed there while
    /// unseen, then in.
    private func arrive(_ content: ProposalsContent) {
        unfocusInput()
        model.reduceMotion = reduceMotion()
        model.increasedContrast = increaseContrast()
        panel.appearance = CardController.appearance(content.appearance)
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { model.load(content, now: wallClock()) }
        // A preview whose row did not come along is let go at once: it never shows on the other window.
        if let preview = model.preview, model.item(preview.itemId) == nil {
            collapseTimer?.cancel()
            collapseTimer = nil
            withTransaction(instant) {
                model.collapse()
                model.morph = 0
                model.dropPreview()
            }
        }
        scheduleUndoExpiry()
        syncRowClocks()
        guard let placed = place(content) else {
            closeNow()
            return
        }
        generation += 1
        shrinkTimer?.cancel()
        shrinkTimer = nil
        layOut(size: model.contentSize, content: placed)
        setPresented(false)
        orderAbove(content.targetWindowNumber)
        animatePresented(true, duration: Self.switchEnter, curve: CardMotion.enterCurve)
        announce(content, previous: true)
        syncPointerPassThrough(at: pointerLocation())
        updateRowClocks()
    }

    /// The surface's frame for the window (and the selection in it), or nil when it has no
    /// screen or no room.
    private func place(_ content: ProposalsContent) -> CGRect? {
        place(content.anchorRect, selection: content.selectionRect)
    }

    private func place(_ anchor: AnchorRect, selection: AnchorRect?) -> CGRect? {
        let height = primaryScreenHeight()
        let window = CardPlacementSolver.appKitRect(fromAccessibility: anchor, primaryScreenHeight: height)
        let selected = selection.map { CardPlacementSolver.appKitRect(fromAccessibility: $0, primaryScreenHeight: height) }
        let previewing = model.expanded && model.preview != nil
        // A preview stays on the side of the selection its row was on, as tall as that side has room for.
        if previewing, let selected, let side = model.lockedSide,
           let screen = CardPlacementSolver.screen(for: window, among: screens())?.visibleFrame {
            let inset = ProposalPlacementSolver.screenInset, gap = ProposalPlacementSolver.selectionGap
            let room = side == .below
                ? selected.minY - gap - (screen.minY + inset)
                : (screen.maxY - inset) - (selected.maxY + gap)
            model.previewHeightCap = max(SurfaceMetrics.previewMinHeight, min(SurfaceMetrics.previewMaxHeight, room))
        } else {
            model.previewHeightCap = nil
        }
        // Rows that may grow into a preview stand on a side where the preview fits too.
        let required = !previewing && model.canGrowIntoPreview ? SurfaceMetrics.previewMinHeight : 0
        guard case let .success(frame) = ProposalPlacementSolver.place(
            stackSize: model.contentSize, window: window, selection: selected,
            stayNearSelection: previewing, lockedSide: previewing ? model.lockedSide : nil,
            requiredHeight: required, screens: screens()
        ) else { return nil }
        // The corner the surface keeps as it grows: the one nearest what it stands by.
        let pin: SurfacePin = if selected != nil, previewing, let side = model.lockedSide {
                side == .below ? .belowSelection : .aboveSelection
            } else if let selected, frame.maxY <= selected.minY { .belowSelection }
            else if let selected, frame.minY >= selected.maxY { .aboveSelection }
            else if selected != nil, previewing { .belowSelection }
            else { .corner }
        if model.pin != pin { model.pin = pin }
        return frame
    }

    /// A surface `size` big standing where `placed` (another size's frame) stands, by the corner it keeps.
    private func pinned(_ size: CGSize, at placed: CGRect) -> CGRect {
        let x = model.pin.leading ? placed.minX : placed.maxX - size.width
        // AppKit y up: a surface hanging below a selection keeps its top.
        let y = model.pin.top ? placed.maxY - size.height : placed.minY
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// The panel's room around the surface: the shadows', and the open menu's above.
    var insets: NSEdgeInsets { model.insets }

    /// The window moved or was resized: the rows go with its corner in this frame, the
    /// field with them (they are one window). No spring, no new entrance.
    func reposition(_ anchor: AnchorRect, targetWindowNumber: Int?) {
        if var next = switching {
            // The window the rows are going to moved: they arrive at its new corner.
            if targetWindowNumber == nil || targetWindowNumber == next.targetWindowNumber {
                next.anchorRect = anchor
                switching = next
            }
            return
        }
        guard isShowing else { return }
        model.reanchor(anchor, targetWindowNumber: targetWindowNumber)
        // A moved window moves the text in it: the selection no longer says where it is.
        guard let placed = place(anchor, selection: nil) else {
            beginLeaving()
            return
        }
        // The window grew or shrank past the rows' room: they fit it again, at once (after a
        // leaving row's fade, when one is fading: its room closes then). Moved where the menu's way
        // is another (the screen's left edge, its foot), the panel is laid out again too.
        let sizeChanged = shrinkTimer == nil && laidOutSize != nil && laidOutSize != model.contentSize
        let targetSize = sizeChanged ? model.contentSize : (laidOutSize ?? model.contentSize)
        let targetFrame = sizeChanged ? placed : pinned(targetSize, at: placed)
        let menuDirectionChanged = menuCanOpenLeft(for: targetFrame) != model.menuCanOpenLeft
            || (model.menuOwner != nil && !menuFitsBelow(for: targetFrame) != model.menuOpensUp)
        if sizeChanged || menuDirectionChanged {
            layOut(size: targetSize, content: targetFrame)
            if let targetWindowNumber { orderAbove(targetWindowNumber) }
            syncPointerPassThrough(at: pointerLocation())
            return
        }
        let frame = targetFrame
        contentFrame = frame
        let insets = self.insets
        panel.setFrameOrigin(CGPoint(x: frame.minX - insets.left, y: frame.minY - insets.bottom))
        if let targetWindowNumber { orderAbove(targetWindowNumber) }
        syncPointerPassThrough(at: pointerLocation())
    }

    /// A point of the host view over the draft's room, and not over the open menu.
    func overBody(_ viewPoint: CGPoint) -> Bool {
        guard model.expanded, let region = model.region(.preview(.body)) else { return false }
        if inMenu(viewPoint) { return false }
        let origin = rowsOrigin
        return region.offsetBy(dx: origin.x, dy: origin.y).contains(viewPoint)
    }

    /// The rows changed or moved: a larger room is made at once; a smaller one only
    /// once the rows that left have faded, so nothing is cut by the panel's edge.
    /// Moving alone is following the window: the frame is set at once.
    private func relayout(to placed: CGRect) {
        let size = model.contentSize
        let current = laidOutSize ?? size
        shrinkTimer?.cancel()
        shrinkTimer = nil
        if size.width >= current.width, size.height >= current.height {
            layOut(size: size, content: placed)
            return
        }
        // Keep the larger room, at the window's corner, while the leaving rows fade.
        let held = pinned(
            CGSize(width: max(current.width, size.width), height: max(current.height, size.height)), at: placed
        )
        layOut(size: held.size, content: held)
        let shrinking = generation
        shrinkTimer = after(Self.rowExit) { [weak self] in
            guard let self, self.generation == shrinking, self.isShowing, let content = self.model.content,
                  let placed = self.place(content)
            else { return }
            self.shrinkTimer = nil
            self.layOut(size: self.model.contentSize, content: placed)
            self.syncPointerPassThrough(at: self.pointerLocation())
        }
    }

    /// Sizes the panel for a surface `size` big, its frame on screen `content`.
    private func layOut(size: CGSize, content: CGRect) {
        // Whether a corner deck's menu has room on the screen at its left, and an open menu below its `···`, decided
        // with the panel's frame (never as the menu opens: the panel keeps its frame either way).
        model.menuCanOpenLeft = menuCanOpenLeft(for: content)
        if model.menuOwner != nil { model.menuOpensUp = !menuFitsBelow(for: content) }
        let insets = self.insets
        laidOutSize = size
        contentFrame = content
        panel.setFrame(
            CGRect(
                x: content.minX - insets.left, y: content.minY - insets.bottom,
                width: content.width + insets.left + insets.right, height: content.height + insets.top + insets.bottom
            ),
            display: true
        )
    }

    /// The undo leaves by itself when its window ends.
    private func scheduleUndoExpiry() {
        undoTimer?.cancel()
        undoTimer = nil
        guard let expiry = model.undoExpiresAt, !model.undoExpired else { return }
        let waiting = generation
        undoTimer = after(max(0, expiry.timeIntervalSince(wallClock()))) { [weak self] in
            guard let self, self.generation == waiting || self.isShowing else { return }
            self.undoTimer = nil
            // Its window ends even under the pointer; the click aimed at it lands on nothing.
            self.shieldControls([.undo])
            self.model.undoExpired = true
            self.rowsChanged()
        }
    }

    // MARK: The rows' time

    /// A row's state and time: its clock starts over when either changes.
    private static func clockKey(_ item: ProposalItem, ms: Int) -> String {
        "\(item.state?.rawValue ?? "")|\(ms)"
    }

    /// A clock for each row Main gave a time, kept across Main's lists while its state
    /// and time stay the same.
    private func syncRowClocks() {
        var next: [String: RowClock] = [:]
        for item in model.content?.items ?? [] {
            guard let ms = item.autoDismissMs, !model.expired.contains(item.id) else { continue }
            let key = Self.clockKey(item, ms: ms)
            if let clock = rowClocks[item.id], clock.key == key {
                next[item.id] = clock
            } else {
                rowClocks[item.id]?.timer?.cancel()
                next[item.id] = RowClock(key: key, remaining: TimeInterval(ms) / 1000)
            }
        }
        for (id, clock) in rowClocks where next[id] == nil { clock.timer?.cancel() }
        rowClocks = next
    }

    /// The clocks run only while nothing holds the rows, and a row whose Task is on its way
    /// keeps its time. Once the pointer lets go, Main's change it held back follows.
    private func updateRowClocks() {
        let time = now()
        for id in Array(rowClocks.keys) {
            guard var clock = rowClocks[id] else { continue }
            // An open preview holds every row: none leaves while the person reads its draft.
            let waits = isHeld || isExiting || switching != nil || (model.expanded && model.preview != nil)
                || (model.item(id).map { $0.state == .applying } ?? true)
            if waits {
                if let started = clock.startedAt {
                    clock.remaining = max(0, clock.remaining - (time - started))
                    clock.startedAt = nil
                    clock.timer?.cancel()
                    clock.timer = nil
                }
            } else if clock.startedAt == nil {
                clock.startedAt = time
                let waiting = generation
                clock.timer = after(clock.remaining) { [weak self] in
                    guard let self, self.generation == waiting, self.rowClocks[id]?.startedAt != nil else { return }
                    self.rowTimedOut(id)
                }
            }
            rowClocks[id] = clock
        }
        if isShowing, switching == nil, !isHeld, let command = heldCommand {
            heldCommand = nil
            handle(command)
        }
        syncHoldRenewal()
    }

    /// Tells Main, while the pointer holds the rows, that they are still up.
    private func syncHoldRenewal() {
        guard isShowing, isHeld else {
            renewTimer?.cancel()
            renewTimer = nil
            return
        }
        guard renewTimer == nil else { return }
        let times = heldTimes()
        if !times.isEmpty { emit(.held(times)) }
        renewTimer = after(Self.holdRenewal) { [weak self] in
            guard let self else { return }
            self.renewTimer = nil
            self.syncHoldRenewal()
        }
    }

    /// Each timed row's time when the pointer lets go: what its clock has left, or all of it for
    /// a row whose clock starts then (one Main sent, or gave another time, while it held them).
    private func heldTimes() -> [ProposalHeldTime] {
        let time = now()
        var times: [ProposalHeldTime] = []
        var listed: Set<String> = []
        func add(_ item: ProposalItem, seconds: TimeInterval) {
            guard listed.insert(item.id).inserted else { return }
            times.append(ProposalHeldTime(
                itemId: item.id, mailKey: item.mailKey, remainingMs: Int((max(0, seconds) * 1000).rounded())
            ))
        }
        var waiting: [ProposalItem] = []
        if case let .show(next)? = heldCommand { waiting = next.items }
        for item in waiting {
            guard let ms = item.autoDismissMs, !model.expired.contains(item.id) else { continue }
            if rowClocks[item.id]?.key != Self.clockKey(item, ms: ms) {
                add(item, seconds: TimeInterval(ms) / 1000)
            }
        }
        for item in model.content?.items ?? [] {
            guard let clock = rowClocks[item.id] else { continue }
            let left = clock.startedAt.map { clock.remaining - (time - $0) } ?? clock.remaining
            add(item, seconds: left)
        }
        return times
    }

    /// A row's time ran out: it leaves, its controls swallow a click for a moment, and Main hears.
    private func rowTimedOut(_ id: String) {
        rowClocks[id] = nil
        guard isShowing, !isHeld, let item = model.item(id) else { return }
        shieldControls([.primary(id), .dismiss(id)])
        withAnimation(model.reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 1)) {
            model.expire(id)
        }
        emit(.closed(itemId: item.id, mailKey: item.mailKey, reason: .timeout))
        rowsChanged()
    }

    // MARK: Shields

    /// Controls leaving without the person asking keep their place for `shieldDuration`.
    private func shieldControls(_ targets: [ProposalTarget]) {
        let until = now() + Self.shieldDuration
        let rects = targets.compactMap(screenRect)
        guard !rects.isEmpty else { return }
        shields.append(contentsOf: rects.map { ($0, until) })
        scheduleShieldEnd()
    }

    /// A control's frame on screen, with the reach a press has.
    private func screenRect(of target: ProposalTarget) -> CGRect? {
        guard let region = model.region(target) else { return nil }
        let origin = rowsOrigin
        let inView = region.offsetBy(dx: origin.x, dy: origin.y)
        return panel.convertToScreen(hostingView.convert(inView, to: nil))
    }

    private func shielded(_ screenPoint: NSPoint) -> Bool {
        let time = now()
        shields.removeAll { $0.until <= time }
        return shields.contains { $0.rect.contains(screenPoint) }
    }

    private func scheduleShieldEnd() {
        shieldTimer?.cancel()
        shieldTimer = nil
        guard let next = shields.map(\.until).min() else { return }
        shieldTimer = after(max(0, next - now())) { [weak self] in
            guard let self else { return }
            self.shieldTimer = nil
            let time = self.now()
            self.shields.removeAll { $0.until <= time }
            if !self.shields.isEmpty {
                self.scheduleShieldEnd()
            } else if self.leftUnderShield {
                self.leftUnderShield = false
                self.finishLeaving()
                return
            }
            self.syncPointerPassThrough(at: self.pointerLocation())
        }
    }

    /// A row left here (closed, its time or its undo ran out): the rest close up, or the
    /// panel goes (its controls swallowing a click for a moment unless the person closed it).
    private func rowsChanged(closedByPerson: Bool = false) {
        guard isShowing, let content = model.content else { return }
        if model.isEmpty {
            beginLeaving(shielding: !closedByPerson)
            return
        }
        guard let placed = place(content) else { return }
        relayout(to: placed)
        positionInputEditor()
        syncPointerPassThrough(at: pointerLocation())
    }

    /// Just above the focused window, so a window brought over it covers the rows too.
    private func orderAbove(_ windowNumber: Int) {
        if windowNumber > 0 { panel.order(.above, relativeTo: windowNumber) }
        if !panel.isVisible { panel.orderFrontRegardless() }
        panel.ensureScrollMaskedIfInteractive()
    }

    /// VoiceOver says what is newly offered, politely, without taking focus.
    private func announce(_ content: ProposalsContent, previous: Bool) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        let words = content.items.map(\.title).joined(separator: ", ")
        guard !words.isEmpty else { return }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: words,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    // MARK: Leaving

    /// The rows go the way they came, faster; from the first frame they take no clicks,
    /// but where a control was a click is swallowed for a moment (`shielding`: not when the
    /// person closed the last row).
    func beginLeaving(shielding: Bool = true) {
        switching = nil
        guard model.content != nil, !isExiting else { return }
        // The first frame of the exit takes no click: what is under the surface gets it.
        panel.ignoresMouseEvents = true
        unfocusInput()
        if shielding { shieldControls(model.targets) }
        isExiting = true
        generation += 1
        let finishing = generation
        cancelTimers()
        heldCommand = nil
        model.hovered = nil
        model.pressed = nil
        if shields.isEmpty { stopPointerWatch() }
        syncPointerPassThrough(at: pointerLocation())
        animatePresented(false, duration: CardMotion.exitDuration, curve: CardMotion.exitCurve) { [weak self] in
            guard let self, self.generation == finishing else { return }
            if self.shields.isEmpty { self.finishLeaving() } else { self.leftUnderShield = true }
        }
    }

    /// Gone in this frame, with no exit and nothing left behind.
    package func closeNow() {
        guard model.content != nil || panel.isVisible else { return }
        generation += 1
        shields = []
        setPresented(false)
        finishLeaving()
    }

    func finishLeaving() {
        cancelTimers()
        unfocusInput()
        switching = nil
        shields = []
        shieldTimer?.cancel()
        shieldTimer = nil
        leftUnderShield = false
        heldCommand = nil
        stopPointerWatch()
        panel.ignoresMouseEvents = true
        panel.releaseScrollCapture()
        panel.orderOut(nil)
        copiedTimer?.cancel()
        copiedTimer = nil
        model.clear()
        contentFrame = nil
        laidOutSize = nil
        isExiting = false
        lastPress = [:]
    }

    private func cancelTimers() {
        shrinkTimer?.cancel()
        shrinkTimer = nil
        collapseTimer?.cancel()
        collapseTimer = nil
        switchTimer?.cancel()
        switchTimer = nil
        renewTimer?.cancel()
        renewTimer = nil
        undoTimer?.cancel()
        undoTimer = nil
        for clock in rowClocks.values { clock.timer?.cancel() }
        rowClocks = [:]
        scrollTimer?.cancel()
        scrollTimer = nil
        scrollPassThrough = false
    }

    // MARK: Entering and leaving

    private func setPresented(_ presented: Bool) {
        guard let layer = hostingView.layer else {
            hostingView.alphaValue = presented ? 1 : 0
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "opacity")
        layer.opacity = presented ? 1 : 0
        CATransaction.commit()
        hostingView.alphaValue = presented ? 1 : 0
    }

    /// The surface fades as one group (plate, words and shadow together), from wherever it is.
    private func animatePresented(
        _ presented: Bool, duration: Double, curve: (Double, Double, Double, Double),
        completion: (@MainActor () -> Void)? = nil
    ) {
        guard let layer = hostingView.layer else {
            hostingView.alphaValue = presented ? 1 : 0
            completion?()
            return
        }
        let target: Float = presented ? 1 : 0
        let from = (layer.animation(forKey: "opacity") != nil ? layer.presentation()?.opacity : nil) ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let completion { CATransaction.setCompletionBlock { MainActor.assumeIsolated(completion) } }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = target
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(
            controlPoints: Float(curve.0), Float(curve.1), Float(curve.2), Float(curve.3)
        )
        animation.fillMode = .backwards
        layer.opacity = target
        layer.add(animation, forKey: "opacity")
        CATransaction.commit()
        hostingView.alphaValue = 1
    }

    // MARK: Pointer

    /// The surface's top-left corner in the host view (top-left origin): pinned to the panel's corner it keeps,
    /// as the surface is (ProposalRoot).
    private var rowsOrigin: CGPoint {
        let insets = self.insets
        let size = model.expanded && model.preview != nil ? model.previewSize : model.pillSize
        let bounds = hostingView.bounds
        return CGPoint(
            x: model.pin.leading ? insets.left : bounds.width - insets.right - size.width,
            y: model.pin.top ? insets.top : bounds.height - insets.bottom - size.height
        )
    }

    /// Which control is at a point of the host view: the topmost whose frame holds it. A card's `···` and × are
    /// controls only while the pointer is on that card (ProposalModel.targets), so at rest the card takes the click.
    func regionTarget(at viewPoint: CGPoint) -> ProposalTarget? {
        let origin = rowsOrigin
        let point = CGPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
        // Over the open menu, only its choices: its edge takes the click, nothing under it does.
        if model.menuOwner != nil, let plate = model.parts[ProposalPartsKey.menuRow]?[.menuPlate], plate.contains(point) {
            for choice in model.menuChoices {
                if let region = model.region(.menuChoice(choice)), region.contains(point) { return .menuChoice(choice) }
            }
            return .surface
        }
        for target in model.targets {
            if let region = model.region(target), region.contains(point) { return target }
        }
        // No control here: the preview's or the open menu's own surface still takes the click.
        if model.expanded, model.preview != nil,
           CGRect(origin: .zero, size: model.previewSize).insetBy(dx: -1, dy: -1).contains(point) {
            return .surface
        }
        if model.menuOwner != nil, let plate = model.parts[ProposalPartsKey.menuRow]?[.menuPlate], plate.contains(point) {
            return .surface
        }
        // Between spread cards: still the deck, so it stays spread under the pointer.
        if model.deckSpread, CGRect(origin: .zero, size: model.pillSize).contains(point) { return .surface }
        return nil
    }

    private func inMenu(_ viewPoint: CGPoint) -> Bool {
        let origin = rowsOrigin
        let point = CGPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
        return model.parts[ProposalPartsKey.menuRow]?[.menuPlate]?.contains(point) ?? false
    }

    func target(at viewPoint: CGPoint) -> ProposalTarget? {
        guard isShowing, switching == nil, collapseTimer == nil || model.expanded else { return nil }
        // What took a control's place a moment ago takes no click yet.
        if !shields.isEmpty, shielded(panel.convertPoint(toScreen: hostingView.convert(viewPoint, to: nil))) {
            return nil
        }
        return regionTarget(at: viewPoint)
    }

    @discardableResult
    func pointerMoved(to viewPoint: CGPoint) -> ProposalTarget? {
        let target = target(at: viewPoint)
        if model.hovered != target { model.hovered = target }
        updateRowClocks()
        return target
    }

    func pointerLeft() {
        if model.hovered != nil { model.hovered = nil }
        updateRowClocks()
    }

    /// The press shows the moment the button goes down, not on release.
    @discardableResult
    func pressBegan(at viewPoint: CGPoint) -> ProposalTarget? {
        guard !isExiting else { return nil }
        let hit = target(at: viewPoint)
        // A press on the surface outside the open menu closes it, as Comma's menus do.
        if hit == .surface, model.menuOwner != nil, !inMenu(viewPoint) { setMenu(nil) }
        let target = hit.flatMap { model.isEnabled($0) ? $0 : nil }
        model.pressed = target
        model.hovered = target
        updateRowClocks()
        return target
    }

    func pressMoved(to viewPoint: CGPoint) {
        let target = target(at: viewPoint)
        model.hovered = target == model.pressed ? target : nil
    }

    func pressEnded(at viewPoint: CGPoint, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        defer {
            model.pressed = nil
            updateRowClocks()
        }
        guard let pressed = model.pressed, target(at: viewPoint) == pressed else { return }
        activate(pressed, now: now)
    }

    /// A finished press on a control, by the pointer or by assistive tech.
    func activate(_ target: ProposalTarget, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isShowing, model.isEnabled(target) else { return }
        if let last = lastPress[target], now - last <= Self.repeatWindow { return }
        lastPress[target] = now
        // Anything but the menu's own `···` and choices closes an open menu.
        switch target {
        case .menu, .menuChoice, .preview(.menu), .surface: break
        default: if model.menuOwner != nil { setMenu(nil) }
        }
        switch target {
        case .surface:
            break
        case let .menu(id):
            setMenu(model.menuOwner == id ? nil : id)
        case let .menuChoice(choice):
            chooseFromMenu(choice)
        case let .preview(control):
            activatePreview(control)
        case let .primary(id):
            guard let item = model.item(id) else { return }
            emit(.action(.primary(item)))
            // A Task is on its way: its action turns until Main's next list says how it went.
            if item.lane == .task, item.state != .created { model.markPending(id) }
        case let .dismiss(id):
            guard let item = model.item(id) else { return }
            emit(.action(.dismiss(item)))
            withAnimation(model.reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 1)) {
                model.dismiss(id)
            }
            rowClocks[id]?.timer?.cancel()
            rowClocks[id] = nil
            rowsChanged(closedByPerson: true)
        case .undo:
            guard let undo = model.content?.undo else { return }
            emit(.action(.undo(undo)))
        }
    }

    /// The sheet's Copied and its controls' last presses belong to the draft that was open.
    private func forgetPreviewPresses() {
        copiedTimer?.cancel()
        copiedTimer = nil
        model.copied = false
        lastPress = lastPress.filter { key, _ in if case .preview = key { false } else { true } }
    }

    // MARK: The menu

    /// Whether the open menu has room below its `···` on the screen (as Comma's menus, it opens down when it can).
    private func menuFitsBelow() -> Bool {
        guard let frame = contentFrame else { return true }
        return menuFitsBelow(for: frame)
    }

    /// Whether the open menu has room below its `···` on the screen, the surface standing at `frame`.
    private func menuFitsBelow(for frame: CGRect) -> Bool {
        guard let anchor = model.menuAnchor else { return true }
        let screen = CardPlacementSolver.screen(for: frame, among: screens())?.visibleFrame ?? frame
        // AppKit y up: the menu's foot, from the surface's top.
        let foot = frame.maxY - (anchor.maxY + SurfaceMetrics.menuGap + model.menuHeight)
        return foot >= screen.minY + ProposalPlacementSolver.screenInset
    }

    /// Whether a corner deck's menu has room on the screen left of the surface standing at `frame`.
    private func menuCanOpenLeft(for frame: CGRect) -> Bool {
        let screen = CardPlacementSolver.screen(for: frame, among: screens())?.visibleFrame ?? frame
        return frame.minX - (SurfaceMetrics.menuWidth(room: model.surfaceRoom) + SurfaceMetrics.menuGap)
            >= screen.minX + ProposalPlacementSolver.screenInset
    }

    /// Opens a `···` menu (or closes it), below its button when the screen has room, else above: the panel makes
    /// room for whatever of it lies past the surface.
    private func setMenu(_ owner: String?) {
        guard model.menuOwner != owner else { return }
        model.openMenu(owner)
        model.menuOpensUp = owner != nil && !menuFitsBelow()
        if case .menuChoice? = model.hovered { model.hovered = nil }
        rowsChanged()
        syncPointerPassThrough(at: pointerLocation())
    }

    private func chooseFromMenu(_ choice: ProposalMenuChoice) {
        guard let owner = model.menuOwner else { return }
        let previewOwned = owner == ProposalModel.previewMenuOwner
        let kind: ProposalActionKind = switch choice {
        case .popOut: .popOut
        case .pause: .pause30m
        case .mute: .muteSite
        }
        setMenu(nil)
        if previewOwned, let preview = model.preview {
            emit(.action(.of(kind, preview)))
            return
        }
        guard choice != .popOut, let item = model.item(owner) else { return }
        emit(.action(.of(kind, item)))
    }

    private func activatePreview(_ control: PreviewControl) {
        guard let preview = model.preview else { return }
        switch control {
        case .menu:
            setMenu(model.menuOwner == ProposalModel.previewMenuOwner ? nil : ProposalModel.previewMenuOwner)
        case .close:
            emit(.action(.of(.collapse, preview)))
            collapse()
        case .input:
            // Refine turns the bar into the field; a click on the field keeps it.
            model.refining = true
            focusInput()
        case .send:
            steer(model.inputText, preview)
        case .copy:
            // Copied waits for Main's `proposalCopied`: a copy Main refuses never says it was copied.
            emit(.action(.of(.copyDraft, preview)))
        case .insert:
            emit(.action(.of(.insertBack, preview)))
        case .createTask:
            emit(.action(.of(.createTask, preview)))
        case .body:
            break
        }
    }

    /// A refinement: Main hears it, and the field waits until Main says how it went.
    private func steer(_ words: String, _ preview: ProposalExpandedPreview) {
        // Too long for the server: nothing is sent, the words stay in the field, and the field says why (in the
        // refinement's own error line).
        guard ProposalAction.instructionFits(words) else {
            model.updatePreview(ProposalPreviewPatch(itemId: preview.itemId, steerError: model.strings.instructionTooLong))
            return
        }
        let action = ProposalAction.of(.steer, preview, instruction: words)
        guard action.instruction != nil else { return }
        emit(.action(action))
        model.inputText = ""
        inputEditor?.stringValue = ""
        unfocusInput()
        // Sent: the bar goes back to its actions, however the field let go, and the draft being refined is no draft
        // that was copied: Copied goes now, not when Main answers.
        model.refining = false
        forgetPreviewPresses()
        model.updatePreview(ProposalPreviewPatch(itemId: preview.itemId, steerBusy: true, steerError: ""))
    }

    // MARK: The refine field

    /// The person clicked the refine field: only now may the panel take the keyboard, and only
    /// the field in it.
    func focusInput() {
        guard isShowing, model.expanded, model.isEnabled(.preview(.input)) else { return }
        let editor = inputEditor ?? {
            let editor = ProposalInputField(controller: self)
            container.addSubview(editor)
            inputEditor = editor
            return editor
        }()
        editor.stringValue = model.inputText
        // The same size and colors as the drawn words, so a click changes nothing but the caret.
        let dark = (panel.appearance ?? NSApp.effectiveAppearance).isDark
        let palette = SurfacePalette.of(dark ? .dark : .light, increasedContrast: model.increasedContrast)
        let composer = ComposerPalette.of(dark: palette.dark)
        let font = NSFont.systemFont(ofSize: SurfaceMetrics.bodySize)
        editor.font = font
        editor.textColor = NSColor(composer.text)
        editor.caret = NSColor(composer.caret)
        editor.placeholderAttributedString = NSAttributedString(
            string: model.strings.placeholder,
            attributes: [.font: font, .foregroundColor: NSColor(composer.placeholder)]
        )
        editor.isHidden = false
        model.inputFocused = true
        model.editorShown = true
        positionInputEditor()
        panel.acceptsKey = true
        panel.makeKey()
        panel.makeFirstResponder(editor)
        watchClicksAway()
    }

    /// The field gives the keyboard back: collapsing, leaving, sending, a click elsewhere, or the panel
    /// losing key. Nothing in the panel keeps the first responder, and the panel stops being key by being
    /// ordered again without it (never by calling `resignKey`, which is AppKit's to call).
    func unfocusInput() {
        guard model.inputFocused || panel.acceptsKey else { return }
        stopWatchingClicksAway()
        if let editor = inputEditor {
            model.inputText = editor.stringValue
            editor.isHidden = true
        }
        model.inputFocused = false
        model.editorShown = false
        // Left with nothing typed, the bar goes back to its actions.
        if model.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.refining = false }
        panel.makeFirstResponder(nil)
        panel.acceptsKey = false
        if panel.isKeyWindow {
            let target = model.content?.targetWindowNumber ?? 0
            panel.orderOut(nil)
            if isShowing || isExiting { orderAbove(target) }
        }
    }

    /// While the field has the keyboard: a click outside it, in this panel or any other app, lets it go.
    private func watchClicksAway() {
        guard focusMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.unfocusInput() }
        }) {
            focusMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.clickedWhileTyping(event) }
            return event
        }) {
            focusMonitors.append(local)
        }
    }

    private func stopWatchingClicksAway() {
        focusMonitors.forEach(NSEvent.removeMonitor)
        focusMonitors.removeAll()
    }

    /// A click in this app while the field has the keyboard: on the field it stays, anywhere else it lets go.
    func clickedWhileTyping(_ event: NSEvent) {
        guard model.inputFocused, let editor = inputEditor else { return }
        if event.window === panel {
            if editor.frame.contains(container.convert(event.locationInWindow, from: nil)) { return }
            // On the send the press goes on to send what was typed (on its release): the field keeps it till then.
            if target(at: hostingView.convert(event.locationInWindow, from: nil)) == .preview(.send) { return }
        }
        unfocusInput()
    }

    /// The editor sits exactly over the drawn field.
    private func positionInputEditor() {
        guard let editor = inputEditor, model.inputFocused, let region = model.region(.preview(.input)) else { return }
        let origin = rowsOrigin
        // The field's words start where it starts and sit on its middle line.
        let field = region.offsetBy(dx: origin.x, dy: origin.y)
        let inView = CGRect(x: field.minX - 2, y: field.midY - 9, width: max(field.width, 20), height: 18)
        editor.frame = container.convert(inView, from: hostingView)
    }

    func inputChanged(_ text: String) {
        model.inputText = text
    }

    func inputSubmitted() {
        guard let preview = model.preview else { return }
        model.inputText = inputEditor?.stringValue ?? model.inputText
        steer(model.inputText, preview)
    }

    // MARK: Scrolling the draft

    /// A scroll over the draft's body moves the draft; anywhere else it is the window's below.
    func scroll(_ event: NSEvent, at viewPoint: CGPoint) -> Bool {
        guard isShowing, model.expanded, overBody(viewPoint) else { return false }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
        return model.scrollBody(by: delta)
    }

    // MARK: Letting the pointer through

    /// A scroll reached the panel: future events go through, and this one goes to
    /// the window below (directly in this process, posted only with permission).
    func letScrollThrough(_ event: NSEvent) {
        let postedHere = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == CardController.repostMark
        scrollPassThrough = true
        model.hovered = nil
        panel.ignoresMouseEvents = true
        settleScrollLater()
        guard !postedHere else { return }
        if canPostEvents() { repostScroll(event) }
    }

    private func settleScrollLater() {
        scrollTimer?.cancel()
        scrollTimer = after(CardController.scrollSettle) { [weak self] in
            guard let self, self.scrollPassThrough else { return }
            self.scrollTimer = nil
            self.scrollPassThrough = false
            self.syncPointerPassThrough(at: self.pointerLocation())
        }
    }

    private func canGuaranteeScrollPassThrough() -> Bool {
        // A capture left from before is not this arrival's.
        panel.releaseScrollCapture()
        if canPostEvents() { return true }
        return panel.verifyInteractiveScrollMask()
    }

    /// The pointer reaches the panel only over a control; everywhere else (the words,
    /// the marks, the room between, the field) it reaches the window below.
    func syncPointerPassThrough(at screenPoint: NSPoint) {
        // Where a control just left, the panel still takes the click, and does nothing with it.
        if !shields.isEmpty, panel.isVisible, shielded(screenPoint) {
            // (a shield takes the click, never the scroll: one kept from before goes)
            panel.releaseScrollCapture()
            if panel.ignoresMouseEvents { panel.ignoresMouseEvents = false }
            if model.hovered != nil { model.hovered = nil }
            return
        }
        guard isShowing, switching == nil else {
            panel.releaseScrollCapture()
            panel.ignoresMouseEvents = true
            return
        }
        // Another app's press or drag passing over a control is not ours to catch.
        if pressedMouseButtons() != 0, model.pressed == nil {
            panel.releaseScrollCapture()
            panel.ignoresMouseEvents = true
            return
        }
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        let viewPoint = hostingView.convert(windowPoint, from: nil)
        let target = target(at: viewPoint)
        let ignore = target == nil || scrollPassThrough
        // Over the draft's body the panel keeps the scroll for itself.
        // Over the draft's room (its words or its shown actions alike) the panel keeps the scroll, to move the draft.
        // Only a draft longer than its room has anything to scroll: a short one's scroll is the window's below.
        panel.capturesScroll = target != nil && overBody(viewPoint) && model.bodyScrollable
        if !ignore {
            if panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = false
            } else {
                panel.ensureScrollMaskedIfInteractive()
            }
            // Fail closed: never accept the pointer if a scroll could be swallowed.
            if !panel.scrollMaskedAtWindowServer && !panel.capturesScroll && !canPostEvents() {
                panel.ignoresMouseEvents = true
                model.hovered = nil
                return
            }
        } else if !panel.ignoresMouseEvents {
            panel.ignoresMouseEvents = true
        }
        if model.pressed == nil {
            let hovered = ignore ? nil : target
            if model.hovered != hovered { model.hovered = hovered }
        }
        updateRowClocks()
    }

    private func pointerEvent(_ event: NSEvent) {
        if event.type == .scrollWheel {
            if scrollPassThrough { settleScrollLater() }
            return
        }
        syncPointerPassThrough(at: pointerLocation())
    }

    private func startPointerWatch() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .scrollWheel]
        // Mouse events only: watching them needs no permission, and the keyboard is never watched.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.pointerEvent(event) }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.pointerEvent(event) }
            return event
        }) {
            monitors.append(local)
        }
    }

    private func stopPointerWatch() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    /// For tests: whether anything is left running.
    var isIdle: Bool {
        monitors.isEmpty && focusMonitors.isEmpty && shrinkTimer == nil && undoTimer == nil && scrollTimer == nil && shieldTimer == nil
            && switchTimer == nil && renewTimer == nil && rowClocks.isEmpty && collapseTimer == nil
    }
}

/// The refine field's real editor: a borderless text field over the drawn one, so typing
/// (input methods included) works as anywhere else on the Mac. Return sends; Escape gives the
/// keyboard back.
final class ProposalInputField: NSTextField, NSTextFieldDelegate {
    weak var controller: ProposalController?
    /// Comma's caret (`fg_brand_primary`), given to the field editor whenever it takes the field.
    var caret: NSColor?

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took, let caret, let editor = currentEditor() as? NSTextView { editor.insertionPointColor = caret }
        return took
    }

    init(controller: ProposalController) {
        self.controller = controller
        super.init(frame: .zero)
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = true
        isHidden = true
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func controlTextDidChange(_ notification: Notification) {
        MainActor.assumeIsolated { controller?.inputChanged(stringValue) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        MainActor.assumeIsolated {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                controller?.inputSubmitted()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                controller?.unfocusInput()
                return true
            default:
                return false
            }
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        MainActor.assumeIsolated { controller?.unfocusInput() }
    }
}

/// The proposal panel's content: the surface, and the refine field's editor over it while
/// it has the keyboard. Nothing takes a click anywhere but on a control.
final class ProposalContainerView: NSView {
    let hostingView: ProposalHostingView

    init(hostingView: ProposalHostingView) {
        self.hostingView = hostingView
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// Owns the pointer over the rows: hover, press and the click that acts. SwiftUI
/// draws; it never sees the mouse, so the rows work the same in a window that is
/// never key.
final class ProposalHostingView: NSHostingView<ProposalRoot> {
    weak var controller: ProposalController?
    private var tracking: NSTrackingArea?

    required init(rootView: ProposalRoot) {
        super.init(rootView: rootView)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        sizingOptions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return controller?.target(at: local) != nil ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved(event) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(event) }
    override func cursorUpdate(with event: NSEvent) { pointerMoved(event) }

    override func mouseExited(with event: NSEvent) {
        controller?.pointerLeft()
        NSCursor.arrow.set()
    }

    private func pointerMoved(_ event: NSEvent) {
        controller?.pointerMoved(to: convert(event.locationInWindow, from: nil))
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        controller?.pressBegan(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        controller?.pressMoved(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        controller?.pressEnded(at: point)
        controller?.pointerMoved(to: point)
    }

    override func rightMouseDown(with event: NSEvent) {}

    /// A scroll over the draft's body scrolls it; anywhere else it belongs to the window under the surface.
    override func scrollWheel(with event: NSEvent) {
        if controller?.scroll(event, at: convert(event.locationInWindow, from: nil)) == true { return }
        controller?.letScrollThrough(event)
    }
}
