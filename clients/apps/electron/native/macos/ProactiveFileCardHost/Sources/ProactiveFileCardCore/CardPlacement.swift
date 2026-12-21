import CoreGraphics

/// Where the card goes, in AppKit screen points (origin at the bottom-left of
/// the primary display, y up).
public struct CardPlacement: Equatable, Sendable {
    /// The content itself, without the blur around it.
    public var cardFrame: CGRect
    /// The card sits above the message box; false when there was no room and it
    /// sits below it.
    public var opensUpward: Bool
    /// Where the message box's trailing edge meets the content's edge nearest
    /// it, as a share of the content's width.
    public var anchorUnitX: Double

    public init(cardFrame: CGRect, opensUpward: Bool, anchorUnitX: Double) {
        self.cardFrame = cardFrame
        self.opensUpward = opensUpward
        self.anchorUnitX = anchorUnitX
    }
}

public enum CardPlacementSolver {
    /// Space between the message box and the content: the blur around the
    /// content needs 8pt of it to fade out and still end 2pt short of the box.
    public static let gap: CGFloat = 10
    /// The card keeps this far inside the screen's visible area.
    public static let screenInset: CGFloat = 8

    /// An Accessibility frame (top-left origin of the primary display, y down)
    /// in AppKit screen coordinates.
    public static func appKitRect(fromAccessibility rect: AnchorRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.x,
            y: primaryScreenHeight - (rect.y + rect.height),
            width: rect.width,
            height: rect.height
        )
    }

    /// The content on the message box's top-right outer corner (its trailing
    /// end, clear of the latest message, which sits on the left), or below the box
    /// when the screen has no room above it, kept inside the screen the box is
    /// on. Skipped (`no_screen`) when the box has no usable frame or there is
    /// no screen; skipped (`no_room`) when no position leaves the box
    /// uncovered: a card over the text being typed is worse than none.
    ///
    /// - Parameters:
    ///   - cardSize: the content's own size; the blur around it may run off screen.
    ///   - anchor: the message box, in AppKit screen coordinates.
    ///   - screens: each display's full frame and its visible frame (without
    ///     the menu bar and Dock), in AppKit screen coordinates.
    public static func place(
        cardSize: CGSize,
        anchor: CGRect,
        screens: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> Result<CardPlacement, CardSkipReason> {
        guard anchor.width > 0, anchor.height > 0,
              anchor.origin.x.isFinite, anchor.origin.y.isFinite,
              anchor.width.isFinite, anchor.height.isFinite,
              let screen = screen(for: anchor, among: screens)
        else { return .failure(.noScreen) }
        let visible = screen.visibleFrame.insetBy(dx: screenInset, dy: screenInset)
        guard visible.width >= cardSize.width, visible.height >= cardSize.height else { return .failure(.noRoom) }

        let roomAbove = visible.maxY - (anchor.maxY + gap)
        let roomBelow = (anchor.minY - gap) - visible.minY
        let opensUpward: Bool
        if roomAbove >= cardSize.height {
            opensUpward = true
        } else if roomBelow >= cardSize.height {
            opensUpward = false
        } else {
            return .failure(.noRoom)
        }
        let y = opensUpward ? anchor.maxY + gap : anchor.minY - gap - cardSize.height
        let x = min(max(anchor.maxX - cardSize.width, visible.minX), visible.maxX - cardSize.width)
        let cardFrame = CGRect(origin: CGPoint(x: x, y: y), size: cardSize)
        let anchorUnitX = cardSize.width > 0
            ? Double(min(max((anchor.maxX - x) / cardSize.width, 0), 1))
            : 1
        return .success(CardPlacement(cardFrame: cardFrame, opensUpward: opensUpward, anchorUnitX: anchorUnitX))
    }

    /// How far inside a mail body the card keeps from its edges (as the T and R cards keep from a window's).
    public static let insideInset: CGFloat = 16
    /// How far the card keeps from the text already in a mail body.
    public static let textClearance: CGFloat = 8

    /// The content inside a mail body: its bottom-right corner, or its top-right one when the text reaches down
    /// there, never over the text (`avoid`) and never over anything outside the body (the format bar, the header
    /// fields). Skipped (`no_room`) when both corners would cover the text or the body's visible part is too small.
    /// On the bottom the field's short side faces up, toward the text; on the top it faces down.
    public static func placeInside(
        cardSize: CGSize,
        box: CGRect,
        avoid: CGRect?,
        screens: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> Result<CardPlacement, CardSkipReason> {
        guard box.width > 0, box.height > 0,
              box.origin.x.isFinite, box.origin.y.isFinite, box.width.isFinite, box.height.isFinite,
              let screen = screen(for: box, among: screens)
        else { return .failure(.noScreen) }
        let shown = box.intersection(screen.visibleFrame.insetBy(dx: screenInset, dy: screenInset))
        guard !shown.isNull else { return .failure(.noRoom) }
        let area = shown.insetBy(dx: insideInset, dy: insideInset)
        guard area.width >= cardSize.width, area.height >= cardSize.height else { return .failure(.noRoom) }
        let text = avoid.map { $0.insetBy(dx: -textClearance, dy: -textClearance) }
        let x = area.maxX - cardSize.width
        for (y, opensUpward) in [(area.minY, false), (area.maxY - cardSize.height, true)] {
            let frame = CGRect(x: x, y: y, width: cardSize.width, height: cardSize.height)
            if let text, frame.intersects(text) { continue }
            return .success(CardPlacement(cardFrame: frame, opensUpward: opensUpward, anchorUnitX: 1))
        }
        return .failure(.noRoom)
    }

    /// Margin from the focused window's (or screen's) bottom-right corner.
    public static let cornerInset: CGFloat = 16

    /// Minimum visible window size that can hold a corner-anchored card with `cornerInset` on every edge.
    public static func minimumWindowSize(for cardSize: CGSize) -> CGSize {
        CGSize(width: cardSize.width + cornerInset * 2, height: cardSize.height + cornerInset * 2)
    }

    /// Bottom-right corner of the focused normal window (inset `cornerInset`), or of the screen holding
    /// `pointerLocation` when there is no focused normal window. Always clamped inside `screen.visibleFrame`
    /// inset by `cornerInset` so the Dock, menu bar, and display edges never clip the card.
    public static func placeWindowCorner(
        cardSize: CGSize,
        windowFrame: CGRect?,
        pointerLocation: CGPoint,
        screens: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> Result<CardPlacement, CardSkipReason> {
        guard let pointerScreen = screen(for: CGRect(origin: pointerLocation, size: .zero), among: screens) else {
            return .failure(.noScreen)
        }
        let screen: (frame: CGRect, visibleFrame: CGRect)
        let anchorArea: CGRect
        if let window = windowFrame,
           window.width > 0, window.height > 0,
           window.origin.x.isFinite, window.origin.y.isFinite,
           window.width.isFinite, window.height.isFinite
        {
            let overlapsAny = screens.contains { !$0.frame.intersection(window).isNull }
            screen = overlapsAny ? (Self.screen(for: window, among: screens) ?? pointerScreen) : pointerScreen
            let visibleWindow = window.intersection(screen.visibleFrame)
            let minSize = minimumWindowSize(for: cardSize)
            anchorArea = (!visibleWindow.isNull && visibleWindow.width >= minSize.width && visibleWindow.height >= minSize.height)
                ? visibleWindow
                : screen.visibleFrame
        } else {
            screen = pointerScreen
            anchorArea = screen.visibleFrame
        }

        let rawX = anchorArea.maxX - cornerInset - cardSize.width
        let rawY = anchorArea.minY + cornerInset
        let safe = screen.visibleFrame.insetBy(dx: cornerInset, dy: cornerInset)
        let x: CGFloat = if safe.width >= cardSize.width {
            min(max(rawX, safe.minX), safe.maxX - cardSize.width)
        } else {
            max(screen.visibleFrame.minX, screen.visibleFrame.maxX - cardSize.width)
        }
        let y: CGFloat = if safe.height >= cardSize.height {
            min(max(rawY, safe.minY), safe.maxY - cardSize.height)
        } else {
            screen.visibleFrame.minY
        }
        return .success(CardPlacement(
            cardFrame: CGRect(x: x, y: y, width: cardSize.width, height: cardSize.height),
            opensUpward: false,
            anchorUnitX: 1
        ))
    }

    /// The display holding most of the box; the nearest one when the box is on none.
    public static func screen(
        for anchor: CGRect,
        among screens: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> (frame: CGRect, visibleFrame: CGRect)? {
        let overlapping = screens
            .map { screen -> (screen: (frame: CGRect, visibleFrame: CGRect), area: CGFloat) in
                let shared = screen.frame.intersection(anchor)
                return (screen, shared.isNull ? 0 : shared.width * shared.height)
            }
            .filter { $0.area > 0 }
        if let best = overlapping.max(by: { $0.area < $1.area }) {
            return best.screen
        }
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        return screens.min { distance(from: center, to: $0.frame) < distance(from: center, to: $1.frame) }
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
