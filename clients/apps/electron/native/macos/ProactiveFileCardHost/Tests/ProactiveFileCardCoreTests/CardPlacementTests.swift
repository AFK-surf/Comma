import CoreGraphics
import Testing
@testable import ProactiveFileCardCore

struct CardPlacementTests {
    private let card = CGSize(width: 260, height: 44)
    /// A 1512×982 display with a 33pt menu bar and no Dock.
    private let laptop = (frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                          visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 949))

    private func place(_ box: CGRect, _ screens: [(frame: CGRect, visibleFrame: CGRect)]? = nil) -> Result<CardPlacement, CardSkipReason> {
        CardPlacementSolver.place(cardSize: card, anchor: box, screens: screens ?? [laptop])
    }

    @Test func accessibilityFramesTurnIntoAppKitCoordinates() {
        let rect = CardPlacementSolver.appKitRect(
            fromAccessibility: AnchorRect(x: 100, y: 800, width: 500, height: 40), primaryScreenHeight: 982
        )
        #expect(rect == CGRect(x: 100, y: 142, width: 500, height: 40))
    }

    /// On the box's trailing end, clear of the latest message on the left.
    @Test func theSuggestionSitsOnTheBoxsTopRightCorner() throws {
        let placement = try place(CGRect(x: 200, y: 120, width: 600, height: 40)).get()
        #expect(placement.cardFrame == CGRect(x: 540, y: 170, width: 260, height: 44))
        #expect(placement.opensUpward)
        #expect(placement.anchorUnitX == 1)
    }

    @Test func withNoRoomAboveItGoesBelow() throws {
        let box = CGRect(x: 200, y: 900, width: 600, height: 30)
        let placement = try place(box).get()
        #expect(!placement.opensUpward)
        #expect(placement.cardFrame.maxY == box.minY - CardPlacementSolver.gap)
    }

    @Test func aBoxWithNoRoomAboveOrBelowIsSkippedForRoom() {
        // The suggestion must never cover the text being typed.
        #expect(place(CGRect(x: 200, y: 40, width: 600, height: 880)) == .failure(.noRoom))
    }

    @Test func nearTheLeftEdgeItStaysOnScreen() throws {
        let placement = try place(CGRect(x: 10, y: 120, width: 200, height: 40)).get()
        #expect(placement.cardFrame.minX == laptop.visibleFrame.minX + CardPlacementSolver.screenInset)
        #expect(placement.anchorUnitX > 0 && placement.anchorUnitX < 1)
    }

    @Test func itStaysOnTheDisplayTheBoxIsOn() throws {
        let left = (frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
                    visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1055))
        let box = CGRect(x: -400, y: 60, width: 500, height: 40)
        let placement = try place(box, [laptop, left]).get()
        // The box runs 100pt onto the laptop; the suggestion stays on its own display, at its edge.
        #expect(left.visibleFrame.contains(placement.cardFrame))
        #expect(placement.cardFrame.maxX == left.visibleFrame.maxX - CardPlacementSolver.screenInset)
    }

    @Test func aBoxWithoutAFrameOrAScreenIsSkippedForScreen() {
        #expect(place(.zero) == .failure(.noScreen))
        #expect(place(CGRect(x: 10, y: 10, width: 300, height: 0)) == .failure(.noScreen))
        #expect(place(CGRect(x: 10, y: 10, width: 300, height: 30), []) == .failure(.noScreen))
    }

    /// A mail body (AppKit coordinates): its outside is the format bar and the header fields, never the card's.
    private let body = CGRect(x: 100, y: 200, width: 640, height: 384)

    private func inside(_ text: CGRect?) -> Result<CardPlacement, CardSkipReason> {
        CardPlacementSolver.placeInside(cardSize: card, box: body, avoid: text, screens: [laptop])
    }

    @Test func inAMailBodyTheCardSitsInsideItsBottomRightCorner() throws {
        // One line of text at the top of the body.
        let placement = try inside(CGRect(x: 124, y: 556, width: 300, height: 14)).get()
        let inset = CardPlacementSolver.insideInset
        #expect(placement.cardFrame == CGRect(x: body.maxX - inset - 260, y: body.minY + inset, width: 260, height: 44))
        #expect(body.contains(placement.cardFrame))
        // The field's short side faces the text above it.
        #expect(!placement.opensUpward)
    }

    @Test func textDownToTheBottomMovesTheCardToTheBodysTopRightAndTextEverywhereHidesIt() throws {
        // Full-width lines down in the bottom part of the body (blank lines above them).
        let tall = CGRect(x: 124, y: 220, width: 600, height: 120)
        let placement = try inside(tall).get()
        #expect(placement.cardFrame.maxY == body.maxY - CardPlacementSolver.insideInset)
        #expect(!placement.cardFrame.intersects(tall))
        // Full lines down the whole body: no corner leaves the text uncovered.
        #expect(inside(CGRect(x: 124, y: 220, width: 600, height: 350)) == .failure(.noRoom))
        // A body too small for the card inside it.
        #expect(CardPlacementSolver.placeInside(
            cardSize: card, box: CGRect(x: 100, y: 200, width: 640, height: 60), avoid: nil, screens: [laptop]
        ) == .failure(.noRoom))
    }

    @Test func windowCornerPlacesInFocusedWindowBottomRightWithDockAndEdgeClamping() throws {
        let inset = CardPlacementSolver.cornerInset
        let docked = (frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                      visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 879))

        // Normal focused window on docked display.
        let win = CGRect(x: 100, y: 120, width: 900, height: 680)
        let placed = try CardPlacementSolver.placeWindowCorner(
            cardSize: card, windowFrame: win, pointerLocation: CGPoint(x: 500, y: 500), screens: [docked]
        ).get()
        #expect(placed.cardFrame == CGRect(x: win.maxX - inset - card.width, y: win.minY + inset, width: card.width, height: card.height))
        #expect(!placed.opensUpward)

        // Window extending under Dock and past right screen edge: clamped to visibleFrame inset 16pt.
        let clippedWin = CGRect(x: 1100, y: 10, width: 700, height: 600)
        let clamped = try CardPlacementSolver.placeWindowCorner(
            cardSize: card, windowFrame: clippedWin, pointerLocation: CGPoint(x: 500, y: 500), screens: [docked]
        ).get()
        #expect(clamped.cardFrame == CGRect(
            x: docked.visibleFrame.maxX - inset - card.width,
            y: docked.visibleFrame.minY + inset,
            width: card.width,
            height: card.height
        ))

        // Visible intersection too small for card: falls back to screen.visibleFrame bottom-right.
        let tinyOverlap = CGRect(x: 1400, y: 120, width: 400, height: 500)
        let fallback = try CardPlacementSolver.placeWindowCorner(
            cardSize: card, windowFrame: tinyOverlap, pointerLocation: CGPoint(x: 500, y: 500), screens: [docked]
        ).get()
        #expect(fallback.cardFrame == CGRect(
            x: docked.visibleFrame.maxX - inset - card.width,
            y: docked.visibleFrame.minY + inset,
            width: card.width,
            height: card.height
        ))
    }

    @Test func windowCornerFollowsSecondaryDisplayAndPointerScreenFallback() throws {
        let inset = CardPlacementSolver.cornerInset
        let secondary = (frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
                         visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055))

        // Focused window on secondary display.
        let secondWin = CGRect(x: 1600, y: 100, width: 900, height: 700)
        let onSecondary = try CardPlacementSolver.placeWindowCorner(
            cardSize: card, windowFrame: secondWin, pointerLocation: CGPoint(x: 200, y: 200), screens: [laptop, secondary]
        ).get()
        #expect(onSecondary.cardFrame == CGRect(
            x: secondWin.maxX - inset - card.width,
            y: secondWin.minY + inset,
            width: card.width,
            height: card.height
        ))

        // No focused window (nil): lands on pointer's screen (secondary, NOT primary), including top-edge y == maxY.
        let pointerFallback = try CardPlacementSolver.placeWindowCorner(
            cardSize: card, windowFrame: nil, pointerLocation: CGPoint(x: 2200, y: 1080), screens: [laptop, secondary]
        ).get()
        #expect(pointerFallback.cardFrame == CGRect(
            x: secondary.visibleFrame.maxX - inset - card.width,
            y: secondary.visibleFrame.minY + inset,
            width: card.width,
            height: card.height
        ))

        // Empty screens fails with noScreen.
        #expect(CardPlacementSolver.placeWindowCorner(
            cardSize: card, windowFrame: nil, pointerLocation: .zero, screens: []
        ) == .failure(.noScreen))
    }
}
