import CoreGraphics
import Testing

@testable import CUBackground
@testable import CUShared

/// The agent's cursor and window glow when a session works on the person's own screens (in the suite CI runs).
extension CursorActionEffectTests {
    @Test func onThePersonsScreensTheCursorFirstLandsInTheMiddleOfTheScreen() {
        let screen = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let window = CGPoint(x: 1600, y: 300)
        #expect(
            DaemonCursor.firstLanding(windowCenter: window, screen: screen, confinementAppKitBounds: nil)
                == CGPoint(x: 2400, y: 540)
        )
        // On an isolated virtual display it lands on its window, as before.
        let display = CGRect(x: 5000, y: 0, width: 1440, height: 900)
        #expect(
            DaemonCursor.firstLanding(windowCenter: window, screen: screen, confinementAppKitBounds: display)
                == window
        )
    }

    @Test func onlyASessionThatAsksForThePhysicalScreenDropsTheWindowGlow() {
        #expect(!BackgroundModeRuntime.shouldShowBorderOverlay(explicitVirtualDesktop: false))
        #expect(BackgroundModeRuntime.shouldShowBorderOverlay(explicitVirtualDesktop: true))
        #expect(BackgroundModeRuntime.shouldShowBorderOverlay(explicitVirtualDesktop: nil))
    }

    @Test func theCursorIsTenPercentOverItsEarlierSize() {
        #expect(ActionOverlayCursorGeometry.renderSize == 30.8)
    }
}
