import AppKit
import ProactiveFileCardCore
import SwiftUI

/// The suggestion's window: borderless, clear, shadowless and non-activating.
/// It can never be key or main, so showing it, clicking it or dragging from it
/// leaves the keyboard, the focus and every key press with the app being typed in.
final class CardPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: CGSize(width: CardMetrics.minWidth, height: CardMetrics.height)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        sharingType = .none
        backgroundColor = .clear
        // No container, no shadow: only the content and the blur behind it.
        hasShadow = false
        // Ordered just above the window it belongs to (`order(.above, relativeTo:)`),
        // so a window brought over that one covers the suggestion too.
        level = .normal
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        animationBehavior = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        isMovableByWindowBackground = false
        becomesKeyOnlyIfNeeded = true
        // Until the pointer is over a control, clicks go to the windows below.
        ignoresMouseEvents = true
        setAccessibilitySubrole(.floatingWindow)
        // The field samples the windows behind this one (FieldLayers).
        BackdropPrivate.hostLayersInWindowServer(self)
    }

    func configureWindowStyle(floating: Bool) {
        level = floating ? .floating : .normal
        collectionBehavior = floating
            ? [.transient, .ignoresCycle, .fullScreenAuxiliary, .moveToActiveSpace]
            : [.transient, .ignoresCycle, .fullScreenAuxiliary]
    }

    /// Clears `scrollWheel` from the WindowServer event mask; tests may override to simulate
    /// private API unavailability.
    var maskScrollWheel: @MainActor (NSWindow) -> Bool = { BackdropPrivate.maskOutScrollWheel($0) }

    /// Puts `scrollWheel` back into the WindowServer event mask (`masked: false`) or takes it out, and says whether
    /// that held; tests may override it.
    var setScrollWheelMask: @MainActor (NSWindow, Bool) -> Bool = { BackdropPrivate.setScrollWheel($0, masked: $1) }

    /// True when WindowServer has cleared `scrollWheel` from this panel's event mask (or the panel
    /// is currently click-through), so even the first scroll tick over a control passes directly to
    /// the window below without capture or PostEvent permission.
    private(set) var scrollMaskedAtWindowServer = true

    override var ignoresMouseEvents: Bool {
        didSet {
            if ignoresMouseEvents {
                scrollMaskedAtWindowServer = true
            } else if capturesScroll {
                // (a scroll the window server would not give back stays masked out: never counted as kept)
                scrollMaskedAtWindowServer = !setScrollWheelMask(self, false)
            } else {
                scrollMaskedAtWindowServer = maskScrollWheel(self)
            }
        }
    }

    @discardableResult
    func ensureScrollMaskedIfInteractive() -> Bool {
        if ignoresMouseEvents {
            scrollMaskedAtWindowServer = true
            return true
        }
        // The panel keeps this scroll (the window server gave it back): nothing is swallowed that belongs below.
        if capturesScroll, !scrollMaskedAtWindowServer { return true }
        scrollMaskedAtWindowServer = maskScrollWheel(self)
        return scrollMaskedAtWindowServer
    }

    /// Probes whether the interactive (non-click-through) event mask accepts clearing `scrollWheel`
    /// while preserving the current `ignoresMouseEvents` state.
    func verifyInteractiveScrollMask() -> Bool {
        if !ignoresMouseEvents {
            return ensureScrollMaskedIfInteractive()
        }
        ignoresMouseEvents = false
        let verified = scrollMaskedAtWindowServer
        ignoresMouseEvents = true
        return verified
    }

    /// Only while the person types into the proposal preview's refine field: the panel takes
    /// the keyboard without activating this app, and gives it back when the field lets go.
    var acceptsKey = false

    /// Only over the proposal preview's draft: the panel keeps the scroll, to move the draft,
    /// instead of masking it out for the window below.
    var capturesScroll = false {
        didSet {
            guard !ignoresMouseEvents else { return }
            if capturesScroll {
                // Asked again while the window server still has it masked out (an earlier try failed): try again.
                if !oldValue || scrollMaskedAtWindowServer {
                    scrollMaskedAtWindowServer = !setScrollWheelMask(self, false)
                }
            } else if oldValue {
                scrollMaskedAtWindowServer = maskScrollWheel(self)
            }
        }
    }

    /// Lets go of a kept scroll (leaving, or before a new arrival's scroll check): the panel no longer keeps it, and
    /// WindowServer masks it out again, so the next check is not failed by a capture left from before.
    func releaseScrollCapture() {
        guard capturesScroll else { return }
        let ignoring = ignoresMouseEvents
        capturesScroll = false
        if ignoring {
            _ = setScrollWheelMask(self, true)
            scrollMaskedAtWindowServer = true
        }
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
}

/// The panel's content: the field's layers behind, the SwiftUI content in
/// front. Neither takes a click anywhere but on a control.
final class CardContainerView: NSView {
    let fieldView: FieldView
    let hostingView: CardHostingView

    init(field: FieldLayers, hostingView: CardHostingView) {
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

/// Holds the field's layers; the pointer passes through it everywhere.
final class FieldView: NSView {
    /// Replaced when the person turns Reduce Transparency or Increase Contrast
    /// on or off (FieldStyle).
    var field: FieldLayers {
        didSet {
            oldValue.root.removeFromSuperlayer()
            layer?.addSublayer(field.root)
            needsLayout = true
        }
    }

    init(field: FieldLayers) {
        self.field = field
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(field.root)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        field.root.frame = bounds
        CATransaction.commit()
    }
}

/// Owns the pointer over the content: hover, press, the click that acts, and
/// the drag that carries the file out. SwiftUI draws; it never sees the mouse,
/// so the suggestion works the same in a window that is never key.
final class CardHostingView: NSHostingView<CardRoot> {
    weak var controller: CardController?
    private var mouseDownEvent: NSEvent?
    private var dragOrigin: NSPoint?
    private var tracking: NSTrackingArea?
    /// NSHostingView is a dragging source of its own (for SwiftUI's drags), so
    /// the file drag answers to this one.
    private lazy var fileDragSource = FileDragSource(view: self)
    /// How far a press must travel before it is a drag, so a shaky click stays a click.
    static let dragThreshold: CGFloat = 4
    /// Test hook to intercept `beginFileDrag` before AppKit enters a modal drag session.
    var onBeginFileDrag: (([NSDraggingItem], NSEvent) -> Bool)?

    required init(rootView: CardRoot) {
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
    /// A press here starts a drag without ordering anything front.
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    /// Only the controls: the words, the space between them and the blur
    /// around them let every click, scroll and hover through.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return controller?.target(at: local) != nil ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        // `.activeAlways`: the host is never the active app, and hover must still work.
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        controller?.refreshDragImagesIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        controller?.refreshDragImagesIfNeeded()
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved(event) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(event) }
    override func cursorUpdate(with event: NSEvent) { pointerMoved(event) }

    override func mouseExited(with event: NSEvent) {
        controller?.pointerLeft()
        NSCursor.arrow.set()
    }

    private func pointerMoved(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let target = controller?.pointerMoved(to: point)
        (target == .visual && controller?.model.canDrag == true ? NSCursor.openHand : NSCursor.arrow).set()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        mouseDownEvent = event
        dragOrigin = point
        // The press shows at once, on the way down (CardController.pressBegan).
        if controller?.pressBegan(at: point) == .visual, controller?.model.canDrag == true {
            NSCursor.closedHand.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let controller else { return }
        if controller.isPressing(.visual), controller.model.canDrag, let origin = dragOrigin, !controller.isDragging,
           hypot(point.x - origin.x, point.y - origin.y) >= Self.dragThreshold {
            beginFileDrag(with: event)
            return
        }
        controller.pressMoved(to: point)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        mouseDownEvent = nil
        dragOrigin = nil
        controller?.pressEnded(at: point)
        pointerMoved(event)
    }

    override func rightMouseDown(with event: NSEvent) {}

    /// A scroll over the suggestion belongs to the conversation under it: the
    /// pointer goes through until the scrolling stops.
    override func scrollWheel(with event: NSEvent) {
        controller?.letScrollThrough(event)
    }

    // MARK: Dragging the file out

    private func beginFileDrag(with event: NSEvent) {
        // Never a drag without a file: a preview, or an empty path (which
        // would name the host's own folder).
        guard let controller, let content = controller.model.content, content.canDrag,
              let frame = controller.dragHandleFrameInView()
        else { return }
        let components = controller.dragImageComponents()
        guard !components.isEmpty else { return }
        let url = URL(fileURLWithPath: content.filePath, isDirectory: false)
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        // The components start pixel-aligned with the on-screen icon + filename,
        // so grabbing anywhere from the icon to the end of the title never jumps.
        item.draggingFrame = frame
        item.imageComponentsProvider = { components }
        if onBeginFileDrag?([item], mouseDownEvent ?? event) == true { return }
        let session = beginDraggingSession(with: [item], event: mouseDownEvent ?? event, source: fileDragSource)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }
}

/// Answers for the file drag: the file may be copied to another app, never
/// moved, and the controller hears when the drag begins and ends.
final class FileDragSource: NSObject, NSDraggingSource {
    private weak var view: CardHostingView?

    init(view: CardHostingView) {
        self.view = view
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        view?.controller?.dragBegan()
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        view?.controller?.dragEnded(completed: !operation.isEmpty)
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
}
