import AppKit
import ProactiveFileCardCore
import SwiftUI

/// Something scheduled that can be called off.
@MainActor
protocol CardTimer: AnyObject {
    func cancel()
}

extension DispatchWorkItem: CardTimer {}

/// Calls `tick` once a display frame, with the frame's time, until it returns
/// false or is cancelled. Only runs while the suggestion follows its box.
final class FrameTicker: NSObject, CardTimer {
    private var link: CADisplayLink?
    private let tick: @MainActor (TimeInterval) -> Bool

    /// - Parameter screen: the display the frames are for (the panel's).
    init(screen: NSScreen?, tick: @escaping @MainActor (TimeInterval) -> Bool) {
        self.tick = tick
        super.init()
        // A host that is never active may have no main screen.
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) {
        let keepGoing = MainActor.assumeIsolated { tick(link.targetTimestamp) }
        if !keepGoing { cancel() }
    }

    func cancel() {
        link?.invalidate()
        link = nil
    }
}

/// Shows one suggestion at a time for Main and reports what happens to it.
///
/// Interrupting nothing is the rule: the panel never takes the keyboard or
/// focus, takes the pointer only while it is over a control, lets a scroll
/// reach the conversation, and leaves without a sound or a dialog. While no
/// suggestion is shown, nothing runs: no timer, no display link, no monitor.
@MainActor
package final class CardController {
    let model = CardModel()
    let panel: CardPanel
    let hostingView: CardHostingView
    private let container: CardContainerView
    private(set) var field: FieldLayers
    private var fieldStyle: FieldStyle
    private let emit: (CardEvent) -> Void
    /// Each show and leave; work scheduled before a newer one does nothing.
    private var generation = 0
    private(set) var isExiting = false
    /// Why the suggestion is leaving. A timeout's exit can still be taken back
    /// by the pointer, so its `closed` waits for the exit to finish.
    private(set) var exitReason: CardCloseReason?
    private(set) var isDragging = false
    private(set) var placement: CardPlacement?
    /// The card Main was told is on screen; `closed` goes only for it, once.
    private var shownCardId: String?
    private var monitors: [Any] = []
    /// While set, the pointer passes through so a scroll reaches the window
    /// below; it ends once the scrolling has been still for a moment.
    private var scrollPassThrough = false
    private var scrollTimer: CardTimer?
    private var lastPrimaryPress: TimeInterval = -.infinity
    /// Main hid the suggestion while its file was being dragged out: it leaves once the drag ends.
    private var leavesAfterDrag: CardCloseReason?
    private var pendingWindowCornerReposition = false
    private var dismissTimer: CardTimer?
    private var dismissRemaining: TimeInterval = 0
    private var dismissStartedAt: TimeInterval?
    private var spring: SpringMotion?
    private var ticker: CardTimer?
    private var lastTick: TimeInterval?
    private var maskKey: (width: CGFloat, textX: CGFloat, upward: Bool, scale: CGFloat)?
    /// Moving with a window: faded out until the box has been still a moment.
    private(set) var relocating = false
    private var relocationTarget: CGRect?
    private var settleTimer: CardTimer?
    private var currentMasks: FieldMetrics.Masks?
    /// Waits for the first frame of a new card before saying it is shown.
    private var shownTicker: CardTimer?
    package struct PreparedDragImages {
        package let icon: NSImage
        package let label: NSImage
        package let iconPadding: CGFloat
        package let labelInset: CGSize
        package let scale: CGFloat
        package let isDark: Bool
        package let increasedContrast: Bool
    }
    private struct DragImageCacheKey: Equatable {
        let cardId: String
        let fileName: String
        let fileExtension: String
        let fileKind: FileKind
        let shownName: String
        let thumbnailPNG: Data?
        let dark: Bool
        let increasedContrast: Bool
        let scale: CGFloat
    }
    private(set) var preparedDragImages: PreparedDragImages?
    private var dragImageCacheKey: DragImageCacheKey?
    private(set) var dragImageRenderCount = 0
    nonisolated(unsafe) private var accessibilityObserver: NSObjectProtocol?
    nonisolated(unsafe) private var appActivationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var activeSpaceObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenParametersObserver: NSObjectProtocol?

    /// Screens, for placing a suggestion. Tests replace it.
    var screens: () -> [(frame: CGRect, visibleFrame: CGRect)] = {
        NSScreen.screens.map { ($0.frame, $0.visibleFrame) }
    }
    var primaryScreenHeight: () -> CGFloat = {
        (NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first)?.frame.height ?? 0
    }
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var reduceTransparency: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    var increaseContrast: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    /// Backing scale override for drag image rendering; nil uses `panel.backingScaleFactor`.
    var backingScale: (() -> CGFloat)?
    /// Where the pointer is, in screen coordinates. Tests replace it.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    /// Optional test override for frontmost window bounds; nil uses `defaultFrontmostWindowBounds`.
    var frontmostWindowBounds: (() -> CGRect?)?
    /// Zero-PII diagnostic sink for `.windowCorner` placement. Tests may override.
    var logWindowCornerDiagnostic: (String) -> Void = { line in
        FileHandle.standardError.write(Data("\(line)\n".utf8))
    }
    /// The mouse buttons held down anywhere. Tests replace it.
    var pressedMouseButtons: () -> Int = { NSEvent.pressedMouseButtons }
    /// How long a moving box must be still before the suggestion shows again there.
    static let relocationSettle: TimeInterval = 0.15
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Runs `work` after `delay` seconds on the main queue, unless cancelled. Tests replace it.
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> CardTimer = { delay, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated(work) }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
    /// Calls a tick once a display frame until it returns false; nil uses the
    /// display link of the panel's screen. Tests set it.
    var frames: ((@escaping @MainActor (TimeInterval) -> Bool) -> CardTimer)?
    var terminate: () -> Void = { NSApplication.shared.terminate(nil) }
    /// Runs its work once the panel's first frame has been drawn: on the next
    /// display frame of the panel's screen when nil. Tests set it.
    var afterFirstFrame: ((@escaping @MainActor () -> Void) -> Void)?
    /// Whether the panel is ordered in and not wholly occluded by another window
    /// (`NSWindow.occlusionState.contains(.visible)` and no opaque window strictly above covers
    /// its content rect). Tests replace it for locked-screen unit runs, or exercise it with real windows.
    var isPanelPresented: (NSWindow, CGRect) -> Bool = { panel, contentRectInCG in
        CardController.defaultIsPanelPresented(panel, contentRectInCG: contentRectInCG)
    }
    /// Whether this host process has macOS PostEvent permission. Tests replace it.
    var canPostEvents: () -> Bool = { CGPreflightPostEventAccess() }
    /// Returns the window number directly below `windowNumber` at `screenPoint`. Tests may override.
    var windowNumberBelow: (NSPoint, Int) -> Int = { screenPoint, windowNumber in
        NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: windowNumber)
    }
    /// Looks up an in-process AppKit window by its window number. Tests may override.
    var windowForNumber: (Int) -> NSWindow? = { NSApp.window(withWindowNumber: $0) }
    /// Raises the panel without activating the host app. Tests may override to observe ordering calls.
    var orderFrontPanel: (NSWindow) -> Void = { $0.orderFrontRegardless() }
    /// Hands a scroll the panel caught on to the window below it, once.
    /// Tests replace it.
    var repostScroll: (NSEvent) -> Void = { event in
        // Posting needs the same grant as any synthetic event; only reached if WindowServer
        // could not mask scrollWheel before capture and the window below is in another process.
        guard CGPreflightPostEventAccess(), let copy = event.cgEvent?.copy() else { return }
        copy.setIntegerValueField(.eventSourceUserData, value: CardController.repostMark)
        // Posted on the next turn of the run loop, once the window server has
        // the panel letting the pointer through, so the tick goes below it.
        nonisolated(unsafe) let tick = copy
        DispatchQueue.main.async { tick.post(tap: .cgSessionEventTap) }
    }
    /// Marks a scroll this host posted, so one that comes back is never posted again.
    static let repostMark: Int64 = 0x5046_4331
    /// How long scrolling must be still before the controls take the pointer again.
    static let scrollSettle: TimeInterval = 0.35

    package init(emit: @escaping (CardEvent) -> Void) {
        self.emit = emit
        panel = CardPanel()
        hostingView = CardHostingView(rootView: CardRoot(model: model))
        fieldStyle = .backdrop
        field = FieldLayers(style: .backdrop)
        container = CardContainerView(field: field, hostingView: hostingView)
        container.frame = NSRect(origin: .zero, size: panel.frame.size)
        container.autoresizingMask = [.width, .height]
        panel.contentView = container
        hostingView.controller = self
        model.activate = { [weak self] target in self?.activate(target) }
    }

    deinit {
        if let observer = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var isShowing: Bool { model.content != nil && !isExiting }
    /// Showing and taking the pointer: not while it moves with a window.
    private var isInteractive: Bool { isShowing && !relocating }

    package func handle(_ command: CardCommand) {
        switch command {
        case let .show(content):
            show(content)
        case let .reposition(cardId, target):
            reposition(cardId: cardId, target: target)
        case let .updateMode(cardId, actionMode, primaryActionLabel, notice):
            guard model.content?.cardId == cardId, !isExiting else { return }
            model.actionMode = actionMode
            model.primaryActionLabel = primaryActionLabel
            model.notice = notice
            widenForNewWords()
            prepareDragImages()
        case let .updateThumbnail(cardId, png):
            guard model.content?.cardId == cardId, !isExiting else { return }
            model.updateThumbnail(png)
            prepareDragImages()
        case let .hide(cardId, immediate):
            guard model.content?.cardId == cardId else { return }
            if immediate { closeNow(.hidden) } else { beginLeaving(.hidden) }
        case .quit:
            quit()
        }
    }

    // MARK: Showing

    func show(_ content: CardContent) {
        let width = CardMetrics.width(for: content)
        let placed = place(cardSize: CardMetrics.contentSize(width: width), placementSpec: content.placementSpec)
        let targetWindowNumber: Int
        let isWindowCorner: Bool
        switch content.placementSpec {
        case let .anchored(_, _, winNo):
            targetWindowNumber = winNo
            isWindowCorner = false
        case .windowCorner:
            targetWindowNumber = 0
            isWindowCorner = true
        }
        let placement: CardPlacement
        switch placed {
        case let .success(found):
            placement = found
        case let .failure(reason):
            if model.content?.cardId == content.cardId {
                beginLeaving(CardCloseReason(reason))
            } else {
                emit(.skipped(cardId: content.cardId, reason: reason))
                if model.content != nil { beginLeaving(.replaced) }
            }
            return
        }

        let previous = model.content
        let sameCard = previous?.cardId == content.cardId
        let wasOnScreen = isShowing
        if let previous, !sameCard { announceClosed(previous.cardId, .replaced) }
        generation += 1
        stopRelocating()
        isExiting = false
        exitReason = nil
        isDragging = false
        leavesAfterDrag = nil
        pendingWindowCornerReposition = false
        scrollPassThrough = false
        scrollTimer?.cancel()
        scrollTimer = nil
        // A new card's first press is never taken for a repeat of the last card's.
        if !sameCard { lastPrimaryPress = -.infinity }
        panel.appearance = Self.appearance(content.appearance)
        panel.configureWindowStyle(floating: isWindowCorner)
        model.reduceMotion = reduceMotion()
        model.increasedContrast = increaseContrast()
        let restyled = useFieldStyle(reduceTransparency() || model.increasedContrast ? .plate : .backdrop)

        let inPlace = wasOnScreen && self.placement?.cardFrame.origin == placement.cardFrame.origin
            && self.placement?.opensUpward == placement.opensUpward
        self.placement = placement
        if inPlace {
            // The same box offers another file, or the same one again: the
            // suggestion stays and its contents change.
            withAnimation(.spring(response: 0.32, dampingFraction: 1)) { model.load(content) }
            model.contentWidth = width
            layoutField()
            // A field made anew for another style starts gone: it is there at once.
            if restyled { setPresented(true) }
            panel.setFrame(panelFrame(placement), display: true)
            orderAbove(targetWindowNumber, forceFront: isWindowCorner)
            guard canGuaranteeScrollPassThrough() else {
                panel.ignoresMouseEvents = true
                if shownCardId == content.cardId {
                    announceClosed(content.cardId, .scrollPassThroughUnavailable)
                } else {
                    emit(.skipped(cardId: content.cardId, reason: .scrollPassThroughUnavailable))
                }
                finishLeaving()
                return
            }
        } else {
            stopFollowing()
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                model.load(content)
                model.contentWidth = width
                model.opensUpward = placement.opensUpward
            }
            layoutField()
            setPresented(false)
            panel.setFrame(panelFrame(placement), display: false)
            orderAbove(targetWindowNumber, forceFront: isWindowCorner)
            guard panel.isVisible else {
                // Nothing reached the screen.
                emit(.skipped(cardId: content.cardId, reason: .noScreen))
                finishLeaving()
                return
            }
            guard canGuaranteeScrollPassThrough() else {
                panel.ignoresMouseEvents = true
                emit(.skipped(cardId: content.cardId, reason: .scrollPassThroughUnavailable))
                finishLeaving()
                return
            }
            animatePresented(true, duration: CardMotion.enterDuration, curve: CardMotion.enterCurve)
        }
        prepareDragImages()
        startPointerWatch()
        startAccessibilityWatch()
        if isWindowCorner { startWindowCornerWatch() } else { stopWindowCornerWatch() }
        syncPointerPassThrough(at: pointerLocation())
        if shownCardId != content.cardId {
            confirmShown(content)
        }
    }

    /// Says `shown` on the display's first refresh callback only if the card is
    /// still current, ordered in, and unoccluded (`isPanelPresented`); if another
    /// window fully covers the panel before that callback, emits `skipped(.occluded)`
    /// and withdraws without charging Main's exposure budget or first-frame latency.
    private func confirmShown(_ content: CardContent) {
        let cardId = content.cardId
        shownTicker?.cancel()
        let showing = generation
        let started = CACurrentMediaTime()
        // Answers whether the card is settled (shown, skipped or no longer current). AppKit reports a newly ordered
        // panel's `occlusionState` as visible only some tens of milliseconds after its first frame, so a card not
        // yet presented is checked again on each frame until `Self.presentationGrace` has passed, and only then
        // skipped as occluded.
        let confirm: @MainActor (_ last: Bool) -> Bool = { [weak self] last in
            guard let self else { return true }
            guard self.generation == showing, self.model.content?.cardId == cardId, !self.isExiting,
                  self.shownCardId != cardId
            else {
                self.shownTicker = nil
                return true
            }
            guard self.isPanelPresented(self.panel, self.contentRectInCG()) else {
                if !last, CACurrentMediaTime() - started < Self.presentationGrace { return false }
                self.shownTicker = nil
                self.emit(.skipped(cardId: cardId, reason: .occluded))
                self.finishLeaving()
                return true
            }
            self.shownTicker = nil
            self.shownCardId = cardId
            self.emit(.shown(cardId: cardId))
            self.announce(content)
            self.startAutoDismiss(content.autoDismissMs)
            return true
        }
        if let afterFirstFrame {
            afterFirstFrame { _ = confirm(true) }
        } else {
            shownTicker = FrameTicker(screen: panel.screen) { _ in !confirm(false) }
        }
    }

    /// How long a card that is not yet presented on its first frames may wait for AppKit's occlusion state.
    static let presentationGrace: CFTimeInterval = 0.25

    /// The card's content rectangle in top-left CoreGraphics screen coordinates.
    func contentRectInCG() -> CGRect {
        let frame = placement?.cardFrame ?? panel.frame
        let height = primaryScreenHeight()
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    static func defaultIsPanelPresented(_ panel: NSWindow, contentRectInCG: CGRect) -> Bool {
        guard panel.isVisible, panel.occlusionState.contains(.visible) else { return false }
        return !isCoveredByWindowAbove(panelNumber: panel.windowNumber, rectInCG: contentRectInCG)
    }

    /// True if any opaque on-screen window strictly above `panelNumber` completely covers `rectInCG`. System shell
    /// layers (the Dock's level, 20, and above: Notification Center, the menu bar, status items) do not count: the
    /// Dock and Notification Center keep whole-screen, mostly transparent windows on screen that report alpha 1 and
    /// would otherwise "cover" every card. A locked screen or screen saver is vetoed before any card (`screen_locked`).
    static func isCoveredByWindowAbove(panelNumber: Int, rectInCG: CGRect) -> Bool {
        guard panelNumber > 0, !rectInCG.isEmpty else { return false }
        let options: CGWindowListOption = [.optionOnScreenOnly, .optionOnScreenAboveWindow]
        guard let list = CGWindowListCopyWindowInfo(options, CGWindowID(panelNumber)) as? [[String: Any]] else {
            return false
        }
        let systemShellLayer = Int(CGWindowLevelForKey(.dockWindow))
        for entry in list {
            guard ((entry[kCGWindowLayer as String] as? Int) ?? 0) < systemShellLayer else { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha >= 0.99 else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  !bounds.isEmpty
            else { continue }
            if bounds.contains(rectInCG) { return true }
        }
        return false
    }

    /// The box moved or grew: the suggestion follows on a critically damped
    /// spring from wherever it is, however often the box moves. Nothing
    /// enters again and nothing is announced.
    func reposition(cardId: String, target: CardRepositionTarget) {
        guard let content = model.content, content.cardId == cardId, !isExiting else { return }
        switch target {
        case .windowCorner:
            repositionForWindowCornerEvent()
        case let .anchored(anchorRect, anchoring):
            repositionAnchored(content: content, anchorRect: anchorRect, anchoring: anchoring)
        }
    }

    private func repositionAnchored(content: CardContent, anchorRect: AnchorRect, anchoring: AnchorPlacement?) {
        guard case let .anchored(_, currentPlacement, winNo) = content.placementSpec else { return }
        let anchor = anchorFrame(anchorRect)
        // A frame that cannot be a box is a glitch in what was read: stay put.
        guard anchor.width > 0, anchor.height > 0, anchor.minX.isFinite, anchor.minY.isFinite else { return }
        let nextPlacement = anchoring ?? currentPlacement
        if nextPlacement != currentPlacement { model.updateAnchoring(nextPlacement) }
        let spec: CardPlacementSpec = .anchored(anchorRect: anchorRect, placement: nextPlacement, targetWindowNumber: winNo)
        switch place(cardSize: model.contentSize, placementSpec: spec) {
        case let .failure(reason):
            beginLeaving(CardCloseReason(reason))
        case let .success(placement):
            let target = panelFrame(placement)
            let previous = self.placement?.cardFrame ?? placement.cardFrame
            let dx = placement.cardFrame.minX - previous.minX
            let dy = placement.cardFrame.minY - previous.minY
            // The box grew a line or so: follow it on the spring. Anything
            // else (the window moving) is not chased: the suggestion fades out
            // and comes back where the box settles.
            let grew = abs(dx) <= 2 && abs(dy) <= 40 && !relocating
            if placement.opensUpward != model.opensUpward {
                // Now on the box's other side: the field turns over and the
                // suggestion is there at once.
                stopFollowing()
                model.opensUpward = placement.opensUpward
                layoutField()
                if relocating { relocationTarget = target } else { panel.setFrame(target, display: true) }
            } else if grew {
                if model.reduceMotion {
                    stopFollowing()
                    panel.setFrameOrigin(target.origin)
                } else {
                    follow(to: target.origin)
                }
            } else {
                relocate(to: target)
            }
            self.placement = placement
            syncPointerPassThrough(at: pointerLocation())
        }
    }

    /// Fades out at once and waits for the box to be still for a moment,
    /// then fades in at the box's last place. Nothing is announced again and
    /// the wait to leave by itself goes on.
    private func relocate(to frame: CGRect) {
        stopFollowing()
        relocationTarget = frame
        if !relocating {
            relocating = true
            panel.ignoresMouseEvents = true
            model.hovered = nil
            model.pressed = nil
            animatePresented(false, duration: CardMotion.exitDuration, curve: CardMotion.exitCurve)
        }
        settleTimer?.cancel()
        let moving = generation
        settleTimer = after(Self.relocationSettle) { [weak self] in
            guard let self, self.generation == moving else { return }
            self.finishRelocating()
        }
    }

    private func finishRelocating() {
        settleTimer = nil
        guard relocating, let target = relocationTarget else { return }
        relocating = false
        relocationTarget = nil
        panel.setFrame(target, display: true)
        if case .windowCorner = model.content?.placementSpec {
            orderFrontPanel(panel)
        }
        animatePresented(true, duration: CardMotion.enterDuration, curve: CardMotion.enterCurve)
        syncPointerPassThrough(at: pointerLocation())
    }

    private func stopRelocating() {
        settleTimer?.cancel()
        settleTimer = nil
        relocating = false
        relocationTarget = nil
    }

    private func follow(to origin: CGPoint) {
        if spring == nil {
            spring = SpringMotion(position: panel.frame.origin, response: CardMotion.followResponse)
        }
        spring?.target = origin
        guard ticker == nil else { return }
        lastTick = nil
        let tick: @MainActor (TimeInterval) -> Bool = { [weak self] time in self?.followTick(time) ?? false }
        ticker = frames?(tick) ?? FrameTicker(screen: panel.screen, tick: tick)
    }

    /// One frame of following; false once it has arrived.
    func followTick(_ time: TimeInterval) -> Bool {
        guard var spring else {
            ticker = nil
            return false
        }
        let step = lastTick.map { min(max(time - $0, 0), 1.0 / 30) } ?? 1.0 / 120
        lastTick = time
        spring.step(step)
        panel.setFrameOrigin(spring.position)
        if spring.isSettled {
            self.spring = nil
            ticker = nil
            lastTick = nil
            return false
        }
        self.spring = spring
        return true
    }

    private func stopFollowing() {
        ticker?.cancel()
        ticker = nil
        spring = nil
        lastTick = nil
    }

    /// The words of a mode change may need more room: the suggestion grows to
    /// the right, in place, never narrower, so nothing moves under the pointer.
    private func widenForNewWords() {
        guard var content = model.content, let placement else { return }
        content.reason = model.subtitle
        content.primaryActionLabel = model.primaryActionLabel
        let width = CardMetrics.width(for: content)
        guard width > model.contentWidth else { return }
        var frame = placement.cardFrame
        // It sits on the box's trailing end: it grows to the left, kept on screen.
        frame.origin.x = frame.maxX - width
        frame.size.width = width
        if let visible = screens().first(where: { $0.frame.intersects(frame) })?.visibleFrame {
            let low = visible.minX + CardPlacementSolver.screenInset
            if frame.minX < low { frame.origin.x = min(low, visible.maxX - CardPlacementSolver.screenInset - width) }
        }
        stopFollowing()
        self.placement?.cardFrame = frame
        model.contentWidth = width
        layoutField()
        if let placement = self.placement { panel.setFrame(panelFrame(placement), display: true) }
    }

    // MARK: Leaving

    /// The suggestion goes the way it came, faster; from the first frame it
    /// takes no clicks, so whatever is below can be clicked at once.
    func beginLeaving(_ reason: CardCloseReason) {
        guard let content = model.content else { return }
        if isExiting {
            // Leaving for a timeout, and now for a reason that cannot be taken back.
            if exitReason == .timeout, reason != .timeout {
                exitReason = reason
                announceClosed(content.cardId, reason)
                stopPointerWatch()
            }
            return
        }
        if isDragging {
            // The file is still on its way out; drop controller's cached bitmaps now
            // (the live NSDraggingSession already holds its components) and leave once the drag ends.
            clearPreparedDragImages()
            leavesAfterDrag = reason
            panel.ignoresMouseEvents = true
            return
        }
        clearPreparedDragImages()
        isExiting = true
        exitReason = reason
        generation += 1
        let finishing = generation
        stopAutoDismiss()
        stopFollowing()
        stopRelocating()
        scrollPassThrough = false
        scrollTimer?.cancel()
        scrollTimer = nil
        panel.ignoresMouseEvents = true
        model.hovered = nil
        model.pressed = nil
        // A timeout can be taken back by the pointer coming over a control,
        // so the pointer is still watched while it fades.
        let revivable = reason == .timeout
        if !revivable {
            announceClosed(content.cardId, reason)
            stopPointerWatch()
        }
        animatePresented(
            false,
            duration: revivable ? CardMotion.timeoutExitDuration : CardMotion.exitDuration,
            curve: revivable ? CardMotion.timeoutExitCurve : CardMotion.exitCurve
        ) { [weak self] in
            guard let self, self.generation == finishing else { return }
            self.finishLeaving()
        }
    }

    /// Gone in this frame: no exit (`hide` with `immediate`, or quitting).
    func closeNow(_ reason: CardCloseReason) {
        guard let content = model.content else { return }
        generation += 1
        announceClosed(content.cardId, reason)
        setPresented(false)
        finishLeaving()
    }

    /// The pointer came back over a control while a timeout faded the
    /// suggestion out: it returns from wherever the fade had got to.
    private func revive() {
        guard isExiting, exitReason == .timeout, let content = model.content else { return }
        generation += 1
        isExiting = false
        exitReason = nil
        prepareDragImages()
        animatePresented(true, duration: CardMotion.enterDuration, curve: CardMotion.enterCurve)
        startAutoDismiss(content.autoDismissMs)
    }

    func finishLeaving() {
        if let content = model.content, let exitReason { announceClosed(content.cardId, exitReason) }
        shownTicker?.cancel()
        shownTicker = nil
        stopPointerWatch()
        stopAccessibilityWatch()
        stopWindowCornerWatch()
        stopFollowing()
        stopRelocating()
        stopAutoDismiss()
        scrollTimer?.cancel()
        scrollTimer = nil
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        model.clear()
        clearPreparedDragImages()
        placement = nil
        isExiting = false
        exitReason = nil
        isDragging = false
        leavesAfterDrag = nil
        pendingWindowCornerReposition = false
        shownCardId = nil
    }

    package func quit() {
        if model.content != nil { closeNow(.quit) }
        terminate()
    }

    private func announceClosed(_ cardId: String, _ reason: CardCloseReason) {
        guard shownCardId == cardId else { return }
        shownCardId = nil
        emit(.closed(cardId: cardId, reason: reason))
    }

    // MARK: The field and the panel

    /// The field for the person's settings; true when it had to be made anew.
    @discardableResult
    private func useFieldStyle(_ style: FieldStyle) -> Bool {
        guard style != fieldStyle else { return false }
        fieldStyle = style
        field = FieldLayers(style: style)
        container.fieldView.field = field
        maskKey = nil
        return true
    }

    private func layoutField() {
        let scale = max(panel.backingScaleFactor, 1)
        let textX = model.content.map(CardMetrics.visualWidth).map { $0 + CardMetrics.visualGap } ?? 0
        let key = (width: model.contentWidth, textX: textX, upward: model.opensUpward, scale: scale)
        let masks: FieldMetrics.Masks
        if let maskKey, maskKey == key, let current = currentMasks {
            masks = current
        } else {
            masks = FieldMetrics.Masks(
                content: model.contentSize, words: FieldMetrics.Words(textX: textX, width: model.contentWidth),
                opensUpward: model.opensUpward, scale: scale
            )
            currentMasks = masks
            maskKey = key
        }
        let dark = (panel.appearance ?? NSApp.effectiveAppearance).isDark
        let insets = model.insets
        field.configure(
            size: model.fieldSize,
            content: CGRect(origin: CGPoint(x: insets.left, y: insets.top), size: model.contentSize),
            masks: masks, tone: FieldTone.of(dark: dark)
        )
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

    /// The panel: the content's frame and the field's room around it.
    func panelFrame(_ placement: CardPlacement) -> CGRect {
        let insets = FieldMetrics.insets(opensUpward: placement.opensUpward)
        let frame = placement.cardFrame
        return CGRect(
            x: frame.minX - insets.left,
            y: frame.minY - insets.bottom,
            width: frame.width + insets.left + insets.right,
            height: frame.height + insets.top + insets.bottom
        )
    }

    private func place(
        cardSize: CGSize, placementSpec: CardPlacementSpec, windowCornerTrigger: String = "show"
    ) -> Result<CardPlacement, CardSkipReason> {
        switch placementSpec {
        case let .anchored(anchorRect, .outside, _):
            CardPlacementSolver.place(cardSize: cardSize, anchor: anchorFrame(anchorRect), screens: screens())
        case let .anchored(anchorRect, .inside(avoid), _):
            CardPlacementSolver.placeInside(
                cardSize: cardSize, box: anchorFrame(anchorRect), avoid: avoid.map(anchorFrame), screens: screens()
            )
        case .windowCorner:
            placeWindowCorner(cardSize: cardSize, trigger: windowCornerTrigger)
        }
    }

    private func placeWindowCorner(cardSize: CGSize, trigger: String) -> Result<CardPlacement, CardSkipReason> {
        let currentScreens = screens()
        let windowFrame = frontmostWindowBounds.map { $0() }
            ?? Self.defaultFrontmostWindowBounds(
                primaryScreenHeight: primaryScreenHeight(),
                minSize: CardPlacementSolver.minimumWindowSize(for: cardSize),
                screens: currentScreens
            )
        let result = CardPlacementSolver.placeWindowCorner(
            cardSize: cardSize, windowFrame: windowFrame, pointerLocation: pointerLocation(), screens: currentScreens
        )
        if case let .success(placed) = result {
            let app = NSWorkspace.shared.frontmostApplication
            let winDesc = windowFrame.map {
                "\(Int($0.width.rounded()))x\(Int($0.height.rounded()))@\(Int($0.origin.x.rounded())),\(Int($0.origin.y.rounded()))"
            } ?? "none"
            logWindowCornerDiagnostic(
                "[windowCorner] trigger=\(trigger) frontmost=\(app?.bundleIdentifier ?? "none") pid=\(app?.processIdentifier ?? 0)"
                    + " match=\(windowFrame != nil ? "layer0" : "screen") win=\(winDesc)"
                    + " card=\(Int(placed.cardFrame.origin.x.rounded())),\(Int(placed.cardFrame.origin.y.rounded())) screens=\(currentScreens.count)"
            )
        }
        return result
    }

    /// Queries the frontmost other application's top normal on-screen window in AppKit screen coordinates.
    /// Zero polling, zero AX, zero Screen Recording permission: reads only PID, layer, alpha, and bounds
    /// (never `kCGWindowName`).
    static func defaultFrontmostWindowBounds(
        primaryScreenHeight: CGFloat,
        minSize: CGSize = CGSize(width: 120, height: 80),
        screens: [(frame: CGRect, visibleFrame: CGRect)] = []
    ) -> CGRect? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        return firstMatchingWindowBounds(in: list, ownerPID: pid, primaryScreenHeight: primaryScreenHeight, minSize: minSize, screens: screens)
    }

    static func firstMatchingWindowBounds(
        in list: [[String: Any]], ownerPID: pid_t, primaryScreenHeight: CGFloat,
        minSize: CGSize = CGSize(width: 120, height: 80),
        screens: [(frame: CGRect, visibleFrame: CGRect)] = []
    ) -> CGRect? {
        for entry in list {
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownerPID,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0,
                  let dict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let b = CGRect(dictionaryRepresentation: dict),
                  b.width >= minSize.width, b.height >= minSize.height,
                  b.origin.x.isFinite, b.origin.y.isFinite, b.width.isFinite, b.height.isFinite
            else { continue }
            let rect = CGRect(x: b.origin.x, y: primaryScreenHeight - (b.origin.y + b.height), width: b.width, height: b.height)
            if !screens.isEmpty {
                guard let best = screens
                    .compactMap({ s -> (CGRect, CGFloat)? in
                        let i = s.frame.intersection(rect)
                        return (!i.isNull && i.width > 0 && i.height > 0) ? (s.visibleFrame, i.width * i.height) : nil
                    })
                    .max(by: { $0.1 < $1.1 })?.0
                else { continue }
                let vis = rect.intersection(best)
                guard !vis.isNull, vis.width >= minSize.width, vis.height >= minSize.height else { continue }
            }
            return rect
        }
        return nil
    }

    private func anchorFrame(_ rect: AnchorRect) -> CGRect {
        CardPlacementSolver.appKitRect(fromAccessibility: rect, primaryScreenHeight: primaryScreenHeight())
    }

    /// Just above the window the message box is in, so a window brought over
    /// that one covers the suggestion too; ordered again on each show.
    private func orderAbove(_ windowNumber: Int, forceFront: Bool = false) {
        if forceFront {
            orderFrontPanel(panel)
        } else {
            if windowNumber > 0 { panel.order(.above, relativeTo: windowNumber) }
            // No window to stand above (or it is gone): in front, still without activating.
            if !panel.isVisible { orderFrontPanel(panel) }
        }
        panel.ensureScrollMaskedIfInteractive()
    }

    /// VoiceOver says which file is offered, politely, without taking focus.
    private func announce(_ content: CardContent) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        let words = [content.fileName, content.reason].filter { !$0.isEmpty }.joined(separator: ", ")
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: words,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    static func appearance(_ appearance: CardAppearance) -> NSAppearance? {
        switch appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    // MARK: Leaving by itself

    private func startAutoDismiss(_ milliseconds: Int) {
        stopAutoDismiss()
        guard milliseconds > 0 else { return }
        dismissRemaining = TimeInterval(milliseconds) / 1000
        updateAutoDismiss()
    }

    private func stopAutoDismiss() {
        dismissTimer?.cancel()
        dismissTimer = nil
        dismissStartedAt = nil
        dismissRemaining = 0
    }

    /// The wait runs only while nothing holds the suggestion: no control under
    /// the pointer, no press, no drag. It resumes where it stopped.
    private func updateAutoDismiss() {
        let held = model.hovered != nil || model.pressed != nil || isDragging
        if held || isExiting || model.content == nil {
            if let started = dismissStartedAt {
                dismissRemaining = max(0, dismissRemaining - (now() - started))
                dismissStartedAt = nil
                dismissTimer?.cancel()
                dismissTimer = nil
            }
            return
        }
        guard dismissRemaining > 0, dismissStartedAt == nil else { return }
        dismissStartedAt = now()
        let waiting = generation
        dismissTimer = after(dismissRemaining) { [weak self] in
            guard let self, self.generation == waiting, self.dismissStartedAt != nil else { return }
            self.dismissTimer = nil
            self.dismissStartedAt = nil
            self.dismissRemaining = 0
            self.beginLeaving(.timeout)
        }
    }

    // MARK: Pointer

    /// Which control is at a point of the host view (top-left origin): each
    /// reaches at most 4pt past what it draws, and the capsule and the × each
    /// reach half the room between them, so neither covers the other.
    func regionTarget(at viewPoint: CGPoint) -> CardTarget? {
        let insets = model.insets
        let point = CGPoint(x: viewPoint.x - insets.left, y: viewPoint.y - insets.top)
        let slop = CardMetrics.targetSlop
        let half = CardMetrics.dismissGap / 2
        func reach(_ rect: CGRect, left: CGFloat, right: CGFloat) -> CGRect {
            CGRect(x: rect.minX - left, y: rect.minY - slop, width: rect.width + left + right, height: rect.height + slop * 2)
        }
        if let primary = model.regions[.primary], reach(primary, left: slop, right: half).contains(point) { return .primary }
        if let dismiss = model.regions[.dismiss], reach(dismiss, left: half, right: slop).contains(point) { return .dismiss }
        // A file that cannot be dragged is no control: the pointer goes through it.
        if model.canDrag {
            let visualBridge = CardMetrics.visualGap / 2
            if let visual = model.regions[.visual], reach(visual, left: slop, right: visualBridge).contains(point) {
                return .visual
            }
            if let title = model.regions[.title] {
                let titleHit = CGRect(
                    x: title.minX - visualBridge,
                    y: title.minY - slop,
                    width: title.width + visualBridge + min(slop, CardMetrics.textGap / 2),
                    height: title.height + slop
                )
                if titleHit.contains(point) { return .visual }
            }
        }
        return nil
    }

    func target(at viewPoint: CGPoint) -> CardTarget? {
        guard isInteractive else { return nil }
        return regionTarget(at: viewPoint)
    }

    @discardableResult
    func pointerMoved(to viewPoint: CGPoint) -> CardTarget? {
        let target = target(at: viewPoint)
        if model.hovered != target { model.hovered = target }
        updateAutoDismiss()
        return target
    }

    func pointerLeft() {
        if model.hovered != nil { model.hovered = nil }
        updateAutoDismiss()
    }

    /// The press shows the moment the button goes down, not on release.
    @discardableResult
    func pressBegan(at viewPoint: CGPoint) -> CardTarget? {
        guard !isExiting else { return nil }
        let target = target(at: viewPoint)
        model.pressed = target
        model.hovered = target
        updateAutoDismiss()
        return target
    }

    func isPressing(_ target: CardTarget) -> Bool { model.pressed == target }

    func pressMoved(to viewPoint: CGPoint) {
        // A pressed control stays pressed only while the pointer is still on it.
        let target = target(at: viewPoint)
        model.hovered = target == model.pressed ? target : nil
    }

    func pressEnded(at viewPoint: CGPoint, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        defer {
            model.pressed = nil
            updateAutoDismiss()
        }
        guard let pressed = model.pressed, target(at: viewPoint) == pressed else { return }
        activate(pressed, now: now)
    }

    /// A finished press on a control, by the pointer or by assistive tech.
    func activate(_ target: CardTarget, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !isExiting, !isDragging, leavesAfterDrag == nil, let content = model.content else { return }
        switch target {
        case .primary:
            // One press is one action, however quickly it is repeated.
            guard now - lastPrimaryPress > 0.6 else { return }
            lastPrimaryPress = now
            emit(.action(cardId: content.cardId, action: model.actionMode == .attach ? .attach : .copy))
        case .dismiss:
            emit(.action(cardId: content.cardId, action: .dismiss))
            beginLeaving(.dismissed)
        case .visual:
            break
        }
    }

    // MARK: Dragging

    func visualFrameInView() -> CGRect? {
        guard let visual = model.regions[.visual] else { return nil }
        return visual.offsetBy(dx: model.insets.left, dy: model.insets.top)
    }

    /// Union of `.visual` and `.title` in `CardHostingView` coordinates (falls back to `.visual` when `.title` is absent).
    func dragHandleFrameInView() -> CGRect? {
        guard let visual = model.regions[.visual] else { return nil }
        let union = model.regions[.title].map { visual.union($0) } ?? visual
        return union.offsetBy(dx: model.insets.left, dy: model.insets.top)
    }

    func refreshDragImagesIfNeeded() {
        prepareDragImages()
    }

    func prepareDragImages() {
        guard !isExiting, leavesAfterDrag == nil, let content = model.content, content.canDrag else {
            clearPreparedDragImages()
            return
        }
        let dark = (panel.appearance ?? hostingView.effectiveAppearance).isDark
        let scale = max(backingScale?() ?? panel.backingScaleFactor, 1)
        let key = DragImageCacheKey(
            cardId: content.cardId,
            fileName: content.fileName,
            fileExtension: content.fileExtension,
            fileKind: content.fileKind,
            shownName: model.shownName,
            thumbnailPNG: content.thumbnailPNG,
            dark: dark,
            increasedContrast: model.increasedContrast,
            scale: scale
        )
        if dragImageCacheKey == key, preparedDragImages != nil { return }
        let scheme: ColorScheme = dark ? .dark : .light
        guard let icon = renderDragImage(
            CardDragIcon(content: content, thumbnail: model.thumbnail).environment(\.colorScheme, scheme),
            scale: scale
        ),
            let label = renderDragImage(
                CardDragLabel(name: model.shownName, increasedContrast: model.increasedContrast)
                    .environment(\.colorScheme, scheme),
                scale: scale
            )
        else {
            clearPreparedDragImages()
            return
        }
        preparedDragImages = PreparedDragImages(
            icon: icon,
            label: label,
            iconPadding: CardDragIcon.padding,
            labelInset: CardDragLabel.inset,
            scale: scale,
            isDark: dark,
            increasedContrast: model.increasedContrast
        )
        dragImageCacheKey = key
        dragImageRenderCount += 1
    }

    private func clearPreparedDragImages() {
        preparedDragImages = nil
        dragImageCacheKey = nil
    }

    private func renderDragImage<V: View>(_ view: V, scale: CGFloat) -> NSImage? {
        let renderer = ImageRenderer(content: view.environment(\.displayScale, scale))
        renderer.scale = scale
        renderer.isOpaque = false
        guard let cg = renderer.cgImage else { return nil }
        return NSImage(
            cgImage: cg,
            size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale)
        )
    }

    func dragImageComponents() -> [NSDraggingImageComponent] {
        guard let content = model.content, content.canDrag,
              let visual = model.regions[.visual],
              let handleFrame = dragHandleFrameInView(),
              let prepared = preparedDragImages
        else { return [] }
        let insets = model.insets
        let flipped = hostingView.isFlipped
        func localBase(_ region: CGRect) -> CGRect {
            let inView = region.offsetBy(dx: insets.left, dy: insets.top)
            let x = inView.minX - handleFrame.minX
            let y = flipped ? handleFrame.maxY - inView.maxY : inView.minY - handleFrame.minY
            return CGRect(x: x, y: y, width: inView.width, height: inView.height)
        }
        var components: [NSDraggingImageComponent] = []
        let iconBase = localBase(visual)
        let icon = NSDraggingImageComponent(key: .icon)
        icon.contents = prepared.icon
        icon.frame = CGRect(
            x: iconBase.midX - prepared.icon.size.width / 2,
            y: iconBase.midY - prepared.icon.size.height / 2,
            width: prepared.icon.size.width,
            height: prepared.icon.size.height
        )
        components.append(icon)

        if let title = model.regions[.title], !model.shownName.isEmpty {
            let titleBase = localBase(title)
            let label = NSDraggingImageComponent(key: .label)
            label.contents = prepared.label
            label.frame = CGRect(
                x: titleBase.minX - prepared.labelInset.width,
                y: titleBase.midY - prepared.label.size.height / 2,
                width: prepared.label.size.width,
                height: prepared.label.size.height
            )
            components.append(label)
        }
        return components
    }

    func dragBegan() {
        guard let content = model.content, content.canDrag else { return }
        isDragging = true
        model.dragging = true
        model.pressed = nil
        updateAutoDismiss()
        emit(.action(cardId: content.cardId, action: .dragStarted))
    }

    func dragEnded(completed: Bool = false) {
        guard isDragging else { return }
        let cardId = model.content?.cardId
        isDragging = false
        model.dragging = false
        if let cardId {
            emit(.action(cardId: cardId, action: completed ? .dragCompleted : .dragCancelled))
        }
        if let reason = leavesAfterDrag {
            leavesAfterDrag = nil
            beginLeaving(reason)
            return
        }
        if pendingWindowCornerReposition {
            pendingWindowCornerReposition = false
            repositionForWindowCornerEvent()
        }
        updateAutoDismiss()
        syncPointerPassThrough(at: pointerLocation())
    }

    // MARK: Letting the pointer through

    /// Fallback if a scroll event reaches the view (for example, if WindowServer
    /// scroll masking is unavailable or an event is dispatched directly): lets
    /// future events through, delivers directly to an independent in-process window
    /// below with zero extra permission, or reposts cross-process only if permitted.
    func letScrollThrough(_ event: NSEvent) {
        let postedHere = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.repostMark
        scrollPassThrough = true
        model.hovered = nil
        panel.ignoresMouseEvents = true
        settleScrollLater()
        guard !postedHere else { return }
        if forwardScrollToAppWindowBelow(event) { return }
        if canPostEvents() { repostScroll(event) }
    }

    private func forwardScrollToAppWindowBelow(_ event: NSEvent) -> Bool {
        let screenPoint: NSPoint
        if let window = event.window {
            screenPoint = window.convertPoint(toScreen: event.locationInWindow)
        } else {
            let loc = event.locationInWindow
            screenPoint = panel.frame.contains(loc) ? loc : pointerLocation()
        }
        let belowNumber = windowNumberBelow(screenPoint, panel.windowNumber)
        guard belowNumber > 0, belowNumber != panel.windowNumber,
              let below = windowForNumber(belowNumber), below !== panel
        else { return false }
        let belowPoint = below.convertPoint(fromScreen: screenPoint)
        let targetView = below.contentView?.hitTest(belowPoint) ?? below.contentView
        if let targetView {
            targetView.scrollWheel(with: event)
        } else {
            below.scrollWheel(with: event)
        }
        return true
    }

    /// Once scrolling has been still for a moment the controls take the
    /// pointer again, so a click right after a scroll reaches them. One check
    /// is pending at a time; each scroll event moves it later.
    private func settleScrollLater() {
        scrollTimer?.cancel()
        scrollTimer = after(Self.scrollSettle) { [weak self] in
            guard let self, self.scrollPassThrough else { return }
            self.scrollTimer = nil
            self.scrollPassThrough = false
            self.syncPointerPassThrough(at: self.pointerLocation())
        }
    }

    /// True when scrolling over interactive controls cannot swallow a first scroll tick destined for
    /// another process: either WindowServer confirmed `scrollWheel` is masked out of the panel, or
    /// the host holds PostEvent permission to forward a captured tick cross-process.
    private func canGuaranteeScrollPassThrough() -> Bool {
        if canPostEvents() { return true }
        return panel.verifyInteractiveScrollMask()
    }

    /// The pointer reaches the panel only over a control; everywhere else
    /// (the words, the room between, the field) it reaches the window below.
    func syncPointerPassThrough(at screenPoint: NSPoint) {
        guard model.content != nil else {
            panel.ignoresMouseEvents = true
            return
        }
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        let viewPoint = hostingView.convert(windowPoint, from: nil)
        if isExiting {
            guard exitReason == .timeout, regionTarget(at: viewPoint) != nil else {
                panel.ignoresMouseEvents = true
                return
            }
            revive()
        }
        // Another app's press or drag passing over a control is not ours to
        // catch: the panel stays out of its way until the buttons are up.
        if pressedMouseButtons() != 0, model.pressed == nil, !isDragging {
            panel.ignoresMouseEvents = true
            return
        }
        let target = target(at: viewPoint)
        var ignore = target == nil || scrollPassThrough
        if !ignore {
            if panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = false
            } else {
                panel.ensureScrollMaskedIfInteractive()
            }
            // Fail closed: never keep the panel accepting mouse events if WindowServer scroll
            // masking could not be confirmed and PostEvent forwarding is unavailable.
            if !panel.scrollMaskedAtWindowServer && !canPostEvents() {
                panel.ignoresMouseEvents = true
                ignore = true
                model.hovered = nil
                if let cardId = model.content?.cardId {
                    if shownCardId == cardId {
                        announceClosed(cardId, .scrollPassThroughUnavailable)
                    } else {
                        emit(.skipped(cardId: cardId, reason: .scrollPassThroughUnavailable))
                    }
                }
                finishLeaving()
                return
            }
        } else if !panel.ignoresMouseEvents {
            panel.ignoresMouseEvents = true
        }
        if !isDragging, model.pressed == nil {
            let hovered = ignore ? nil : target
            if model.hovered != hovered { model.hovered = hovered }
        }
        updateAutoDismiss()
    }

    private func pointerEvent(_ event: NSEvent) {
        if event.type == .scrollWheel {
            // The conversation is still scrolling (momentum included): stay out of its way.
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

    private func startAccessibilityWatch() {
        guard accessibilityObserver == nil else { return }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.accessibilityDisplayOptionsDidChange() }
        }
    }

    private func stopAccessibilityWatch() {
        if let observer = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            accessibilityObserver = nil
        }
    }

    func accessibilityDisplayOptionsDidChange() {
        guard isShowing else { return }
        model.reduceMotion = reduceMotion()
        model.increasedContrast = increaseContrast()
        let restyled = useFieldStyle(reduceTransparency() || model.increasedContrast ? .plate : .backdrop)
        layoutField()
        if restyled, !relocating { setPresented(true) }
        prepareDragImages()
    }

    private func startWindowCornerWatch() {
        if appActivationObserver == nil {
            appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.repositionForWindowCornerEvent() }
            }
        }
        if activeSpaceObserver == nil {
            activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.repositionForWindowCornerEvent() }
            }
        }
        if screenParametersObserver == nil {
            screenParametersObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.repositionForWindowCornerEvent() }
            }
        }
    }

    private func stopWindowCornerWatch() {
        if let observer = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appActivationObserver = nil
        }
        if let observer = activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            activeSpaceObserver = nil
        }
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
    }

    private func orderWindowCornerFront() {
        orderFrontPanel(panel)
        let current = generation
        let raise: @MainActor () -> Void = { [weak self] in
            guard let self, self.generation == current, self.isShowing,
                  case .windowCorner = self.model.content?.placementSpec
            else { return }
            self.orderFrontPanel(self.panel)
        }
        if let afterFirstFrame {
            afterFirstFrame(raise)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(raise) }
        }
    }

    func repositionForWindowCornerEvent() {
        guard isShowing,
              let content = model.content,
              case .windowCorner = content.placementSpec
        else { return }
        if isDragging {
            pendingWindowCornerReposition = true
            return
        }
        pendingWindowCornerReposition = false
        guard case let .success(next) = place(
            cardSize: model.contentSize, placementSpec: .windowCorner, windowCornerTrigger: "event"
        ) else {
            return
        }
        guard next.cardFrame != placement?.cardFrame else {
            orderWindowCornerFront()
            return
        }
        let target = panelFrame(next)
        if model.reduceMotion {
            stopFollowing()
            stopRelocating()
            panel.setFrame(target, display: true)
            orderWindowCornerFront()
        } else {
            relocate(to: target)
        }
        self.placement = next
        syncPointerPassThrough(at: pointerLocation())
    }

    /// For tests: whether anything is left running.
    var isIdle: Bool {
        monitors.isEmpty && accessibilityObserver == nil
            && appActivationObserver == nil && activeSpaceObserver == nil && screenParametersObserver == nil
            && dismissTimer == nil && scrollTimer == nil
            && ticker == nil && shownTicker == nil && settleTimer == nil
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}
