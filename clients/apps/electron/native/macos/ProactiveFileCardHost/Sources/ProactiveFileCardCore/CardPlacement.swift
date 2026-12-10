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

    /// The display holding most of the box; the nearest one when the box is on none.
    static func screen(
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
