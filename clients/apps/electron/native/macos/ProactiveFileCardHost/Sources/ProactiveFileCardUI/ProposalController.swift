import AppKit
import ProactiveFileCardCore
import SwiftUI

/// Shows the proposal rows (lanes R and T, and a discarded draft's undo) for Main,
/// 16pt inside the focused window's bottom-right corner, and reports what the person
/// does with them.
///
/// The file suggestion's rules hold here too: the panel never takes the keyboard or
/// focus, takes the pointer only over a control (an action or a ×), lets a scroll reach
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
    private(set) var field: FieldLayers
    private var fieldStyle: FieldStyle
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
    private var masksKey: (size: CGSize, scale: CGFloat)?
    private var currentMasks: FieldMetrics.Masks?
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
    var reduceTransparency: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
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

    package init(emit: @escaping (ProposalEvent) -> Void) {
        self.emit = emit
        panel = CardPanel()
        hostingView = ProposalHostingView(rootView: ProposalRoot(model: model))
        fieldStyle = .backdrop
        field = FieldLayers(style: .backdrop)
        container = ProposalContainerView(field: field, hostingView: hostingView)
        container.frame = NSRect(origin: .zero, size: panel.frame.size)
        container.autoresizingMask = [.width, .height]
        panel.contentView = container
        hostingView.controller = self
        model.activate = { [weak self] target in self?.activate(target) }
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
        }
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
        let restyled = useFieldStyle(reduceTransparency() || model.increasedContrast ? .plate : .backdrop)
        let now = wallClock()
        if wasShowing {
            withAnimation(.spring(response: 0.32, dampingFraction: 1)) { model.load(content, now: now) }
        } else {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { model.load(content, now: now) }
        }
        scheduleUndoExpiry()
        syncRowClocks()
        guard let placed = place(content.anchorRect) else {
            FileHandle.standardError.write(Data("ProactiveFileCardHost: no room for the proposal rows\n".utf8))
            closeNow()
            return
        }

        if wasShowing {
            if restyled { setPresented(true) }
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
        model.reduceMotion = reduceMotion()
        model.increasedContrast = increaseContrast()
        panel.appearance = CardController.appearance(content.appearance)
        useFieldStyle(reduceTransparency() || model.increasedContrast ? .plate : .backdrop)
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { model.load(content, now: wallClock()) }
        scheduleUndoExpiry()
        syncRowClocks()
        guard let placed = place(content.anchorRect) else {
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

    /// The rows' frame for the window, or nil when it has no screen or no room.
    private func place(_ anchor: AnchorRect) -> CGRect? {
        let window = CardPlacementSolver.appKitRect(fromAccessibility: anchor, primaryScreenHeight: primaryScreenHeight())
        guard case let .success(frame) = ProposalPlacementSolver.place(
            stackSize: model.contentSize, window: window, screens: screens()
        ) else { return nil }
        return frame
    }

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
        guard let placed = place(anchor) else {
            beginLeaving()
            return
        }
        // The window grew or shrank past the rows' room: they fit it again, at once (after a
        // leaving row's fade, when one is fading: its room closes then).
        if shrinkTimer == nil, let laid = laidOutSize, laid != model.contentSize {
            layOut(size: model.contentSize, content: placed)
            if let targetWindowNumber { orderAbove(targetWindowNumber) }
            syncPointerPassThrough(at: pointerLocation())
            return
        }
        let size = laidOutSize ?? model.contentSize
        let frame = CGRect(x: placed.maxX - size.width, y: placed.minY, width: size.width, height: size.height)
        contentFrame = frame
        let insets = ProposalField.insets
        panel.setFrameOrigin(CGPoint(x: frame.minX - insets.left, y: frame.minY - insets.bottom))
        if let targetWindowNumber { orderAbove(targetWindowNumber) }
        syncPointerPassThrough(at: pointerLocation())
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
        let held = CGRect(
            x: placed.maxX - max(current.width, size.width), y: placed.minY,
            width: max(current.width, size.width), height: max(current.height, size.height)
        )
        layOut(size: held.size, content: held)
        let shrinking = generation
        shrinkTimer = after(Self.rowExit) { [weak self] in
            guard let self, self.generation == shrinking, self.isShowing, let content = self.model.content,
                  let placed = self.place(content.anchorRect)
            else { return }
            self.shrinkTimer = nil
            self.layOut(size: self.model.contentSize, content: placed)
            self.syncPointerPassThrough(at: self.pointerLocation())
        }
    }

    /// Sizes the panel and the field for rows `size` big, their frame on screen `content`.
    private func layOut(size: CGSize, content: CGRect) {
        let scale = max(panel.backingScaleFactor, 1)
        let masks: FieldMetrics.Masks
        if let key = masksKey, key.size == size, key.scale == scale, let current = currentMasks {
            masks = current
        } else {
            masks = ProposalField.masks(content: size, scale: scale)
            currentMasks = masks
            masksKey = (size, scale)
        }
        let insets = ProposalField.insets
        let dark = (panel.appearance ?? NSApp.effectiveAppearance).isDark
        field.configure(
            size: ProposalField.size(content: size),
            content: CGRect(origin: CGPoint(x: insets.left, y: insets.top), size: size),
            masks: masks, tone: FieldTone.of(dark: dark)
        )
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
            let waits = isHeld || isExiting || switching != nil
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
        let slop = CardMetrics.targetSlop
        let inView = region.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -slop, dy: -slop)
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
        guard let placed = place(content.anchorRect) else { return }
        relayout(to: placed)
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
        switching = nil
        shields = []
        shieldTimer?.cancel()
        shieldTimer = nil
        leftUnderShield = false
        heldCommand = nil
        stopPointerWatch()
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        model.clear()
        contentFrame = nil
        laidOutSize = nil
        isExiting = false
        lastPress = [:]
    }

    private func cancelTimers() {
        shrinkTimer?.cancel()
        shrinkTimer = nil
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

    // MARK: The field

    @discardableResult
    private func useFieldStyle(_ style: FieldStyle) -> Bool {
        guard style != fieldStyle else { return false }
        fieldStyle = style
        field = FieldLayers(style: style)
        container.fieldView.field = field
        masksKey = nil
        return true
    }

    private func setPresented(_ presented: Bool) {
        field.apply(presented: presented, content: hostingView.layer)
        hostingView.alphaValue = presented ? 1 : 0
    }

    private func animatePresented(
        _ presented: Bool, duration: Double, curve: (Double, Double, Double, Double),
        completion: (@MainActor () -> Void)? = nil
    ) {
        field.animate(
            presented: presented, content: hostingView.layer, duration: duration, curve: curve, completion: completion
        )
        hostingView.alphaValue = presented ? 1 : 0
    }

    // MARK: Pointer

    /// The rows' top-left corner in the host view (top-left origin): pinned to the
    /// panel's bottom-right corner, as the rows are (ProposalRoot).
    private var rowsOrigin: CGPoint {
        let insets = ProposalField.insets
        let layout = model.layout
        let bounds = hostingView.bounds
        return CGPoint(
            x: bounds.width - insets.right - layout.width,
            y: bounds.height - insets.bottom - layout.height
        )
    }

    /// Which control is at a point of the host view: each reaches at most 4pt past
    /// what it draws, and an action and its × each reach half the room between them.
    func regionTarget(at viewPoint: CGPoint) -> ProposalTarget? {
        let origin = rowsOrigin
        let point = CGPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
        let slop = CardMetrics.targetSlop
        let half = CardMetrics.dismissGap / 2
        func reach(_ rect: CGRect, left: CGFloat, right: CGFloat) -> CGRect {
            CGRect(x: rect.minX - left, y: rect.minY - slop, width: rect.width + left + right, height: rect.height + slop * 2)
        }
        for target in model.targets {
            guard let region = model.region(target) else { continue }
            let area: CGRect
            switch target {
            case .primary: area = reach(region, left: slop, right: half)
            case .dismiss: area = reach(region, left: half, right: slop)
            case .undo: area = reach(region, left: slop, right: slop)
            }
            if area.contains(point) { return target }
        }
        return nil
    }

    func target(at viewPoint: CGPoint) -> ProposalTarget? {
        guard isShowing, switching == nil else { return nil }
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
        let target = target(at: viewPoint).flatMap { model.isEnabled($0) ? $0 : nil }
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
        switch target {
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
        if canPostEvents() { return true }
        return panel.verifyInteractiveScrollMask()
    }

    /// The pointer reaches the panel only over a control; everywhere else (the words,
    /// the marks, the room between, the field) it reaches the window below.
    func syncPointerPassThrough(at screenPoint: NSPoint) {
        // Where a control just left, the panel still takes the click, and does nothing with it.
        if !shields.isEmpty, panel.isVisible, shielded(screenPoint) {
            if panel.ignoresMouseEvents { panel.ignoresMouseEvents = false }
            if model.hovered != nil { model.hovered = nil }
            return
        }
        guard isShowing, switching == nil else {
            panel.ignoresMouseEvents = true
            return
        }
        // Another app's press or drag passing over a control is not ours to catch.
        if pressedMouseButtons() != 0, model.pressed == nil {
            panel.ignoresMouseEvents = true
            return
        }
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        let viewPoint = hostingView.convert(windowPoint, from: nil)
        let target = target(at: viewPoint)
        let ignore = target == nil || scrollPassThrough
        if !ignore {
            if panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = false
            } else {
                panel.ensureScrollMaskedIfInteractive()
            }
            // Fail closed: never accept the pointer if a scroll could be swallowed.
            if !panel.scrollMaskedAtWindowServer && !canPostEvents() {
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
        monitors.isEmpty && shrinkTimer == nil && undoTimer == nil && scrollTimer == nil && shieldTimer == nil
            && switchTimer == nil && renewTimer == nil && rowClocks.isEmpty
    }
}

/// The proposal panel's content: the field's layers behind, the rows in front. Neither
/// takes a click anywhere but on a control.
final class ProposalContainerView: NSView {
    let fieldView: FieldView
    let hostingView: ProposalHostingView

    init(field: FieldLayers, hostingView: ProposalHostingView) {
        fieldView = FieldView(field: field)
        self.hostingView = hostingView
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        fieldView.autoresizingMask = [.width, .height]
        hostingView.autoresizingMask = [.width, .height]
        addSubview(fieldView)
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

    /// A scroll over the rows belongs to the window under them.
    override func scrollWheel(with event: NSEvent) {
        controller?.letScrollThrough(event)
    }
}
