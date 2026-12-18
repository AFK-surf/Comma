@testable import CUBackground
import Foundation
import XCTest

final class BackgroundFocusGuardTests: XCTestCase {
    private let daemonPID: pid_t = 999
    private let userAppA: pid_t = 100
    private let targetAppB: pid_t = 200
    private let thirdAppC: pid_t = 300

    func testRestoresFocusWhenGuardedTargetStealsDuringActionWithoutPhysicalSwitch() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        policy.beginGuard(pid: targetAppB, tailSeconds: 0.5, now: 10.0, currentFrontmostPID: userAppA)

        // User is typing in App A (no recent mouse down, no Command modifier held) when App B self-activates.
        let restore = policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.1,
            secondsSincePhysicalMouseDown: 12.0,
            commandModifierHeld: false
        )
        XCTAssertEqual(restore, userAppA)
        XCTAssertEqual(policy.userFrontmostPID, userAppA)
    }

    func testRelinquishesGuardWhenUserClicksTargetApp() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        policy.beginGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)

        // User physically clicked target App B's Dock icon or window 40ms ago.
        let first = policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.2,
            secondsSincePhysicalMouseDown: 0.04,
            commandModifierHeld: false
        )
        XCTAssertNil(first)
        XCTAssertEqual(policy.userFrontmostPID, targetAppB)

        // Subsequent activations of App B within the same window are never fought.
        let second = policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.5,
            secondsSincePhysicalMouseDown: 5.0,
            commandModifierHeld: false
        )
        XCTAssertNil(second)
    }

    func testRelinquishesGuardWhenUserSwitchesWithCommandModifier() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        policy.beginGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)

        let restore = policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.3,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: true
        )
        XCTAssertNil(restore)
        XCTAssertEqual(policy.userFrontmostPID, targetAppB)
    }

    func testNeverStealsFromTargetAppUserWasAlreadyIn() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: targetAppB)
        policy.beginGuard(pid: targetAppB, tailSeconds: 0.5, now: 10.0, currentFrontmostPID: targetAppB)

        let restore = policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.1,
            secondsSincePhysicalMouseDown: 30.0,
            commandModifierHeld: false
        )
        XCTAssertNil(restore)
    }

    func testAcceptsUnmanagedThirdAppAndRestoresThirdAppInsteadOfStaleInitialApp() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        policy.extendGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)

        // User switches to unmanaged App C (e.g. via Spotlight or trackpad gesture).
        XCTAssertNil(policy.handleAppActivated(
            activatedPID: thirdAppC,
            now: 10.5,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ))
        XCTAssertEqual(policy.userFrontmostPID, thirdAppC)

        // Target App B then steals focus during its launch tail -> must restore App C, never stale App A.
        let restore = policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 11.0,
            secondsSincePhysicalMouseDown: 10.5,
            commandModifierHeld: false
        )
        XCTAssertEqual(restore, thirdAppC)
    }

    func testGuardExpiresAfterTailWindow() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        policy.beginGuard(pid: targetAppB, tailSeconds: 0.5, now: 10.0, currentFrontmostPID: userAppA)
        policy.endGuard(pid: targetAppB, tailSeconds: 0.5, now: 10.2)

        // Still guarded within tail (until 10.7).
        XCTAssertEqual(policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.6,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ), userAppA)

        // Expired after 10.7 -> accepted as normal user switch.
        XCTAssertNil(policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.8,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ))
        XCTAssertEqual(policy.userFrontmostPID, targetAppB)
    }

    func testCapsRestoreAttemptsToPreventPingPongLoop() {
        var policy = BackgroundFocusGuardPolicy(
            selfPID: daemonPID,
            initialFrontmostPID: userAppA,
            maxRestoresPerWindow: 2
        )
        policy.extendGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)

        XCTAssertEqual(policy.handleAppActivated(activatedPID: targetAppB, now: 10.1, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false), userAppA)
        XCTAssertEqual(policy.handleAppActivated(activatedPID: targetAppB, now: 10.2, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false), userAppA)
        XCTAssertNil(policy.handleAppActivated(activatedPID: targetAppB, now: 10.3, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false))
    }

    func testRestoresFocusOnUnexpectedDaemonSelfActivation() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        // Outside an active guard window, daemon activation is not fought.
        XCTAssertNil(policy.handleAppActivated(
            activatedPID: daemonPID,
            now: 9.0,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ))

        policy.beginGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)
        let restore = policy.handleAppActivated(
            activatedPID: daemonPID,
            now: 10.1,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        )
        XCTAssertEqual(restore, userAppA)
        XCTAssertEqual(policy.userFrontmostPID, userAppA)
    }

    func testCommandShortcutDuringBackgroundActivationDoesNotPermanentlyDisableGuard() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        policy.extendGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)

        // User was pressing Cmd+C in App A when App B self-activated -> accepted once.
        XCTAssertNil(policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.1,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: true
        ))
        // User returns to App A.
        XCTAssertNil(policy.handleAppActivated(
            activatedPID: userAppA,
            now: 10.3,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ))
        // App B self-activates again without user switch -> must still restore App A.
        XCTAssertEqual(policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.5,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ), userAppA)
    }

    func testDaemonRestoreNotificationDoesNotResetRetryBudget() {
        var policy = BackgroundFocusGuardPolicy(
            selfPID: daemonPID,
            initialFrontmostPID: userAppA,
            maxRestoresPerWindow: 2
        )
        policy.extendGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)

        XCTAssertEqual(policy.handleAppActivated(activatedPID: daemonPID, now: 10.1, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false), userAppA)
        // Restore notification bringing App A back must not reset selfRestoresUsed.
        XCTAssertNil(policy.handleAppActivated(activatedPID: userAppA, now: 10.15, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false))
        XCTAssertEqual(policy.handleAppActivated(activatedPID: daemonPID, now: 10.2, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false), userAppA)
        XCTAssertNil(policy.handleAppActivated(activatedPID: userAppA, now: 10.25, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false))
        // 3rd attempt in the same guard window must stop.
        XCTAssertNil(policy.handleAppActivated(activatedPID: daemonPID, now: 10.3, secondsSincePhysicalMouseDown: 10.0, commandModifierHeld: false))
    }

    func testSuspendDisablesGuardingAndResumeReSeedsFrontmost() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        policy.beginGuard(pid: targetAppB, tailSeconds: 5.0, now: 10.0, currentFrontmostPID: userAppA)
        policy.setSuspended(true, currentFrontmostPID: userAppA)

        XCTAssertNil(policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.1,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ))

        policy.setSuspended(false, currentFrontmostPID: thirdAppC)
        XCTAssertEqual(policy.userFrontmostPID, thirdAppC)
    }

    func testAXRoleQueryFiltersSkipPurelyDecorativeAndNonSettableRoles() {
        XCTAssertFalse(ComputerUseCore.shouldQueryValueSettable(forRole: "AXStaticText", enabled: true))
        XCTAssertFalse(ComputerUseCore.shouldQueryValueSettable(forRole: "AXButton", enabled: true))
        XCTAssertFalse(ComputerUseCore.shouldQueryValueSettable(forRole: "AXTextField", enabled: false))
        XCTAssertTrue(ComputerUseCore.shouldQueryValueSettable(forRole: "AXTextField", enabled: true))
        XCTAssertTrue(ComputerUseCore.shouldQueryValueSettable(forRole: "AXTextArea", enabled: nil))
        XCTAssertTrue(ComputerUseCore.shouldQueryValueSettable(forRole: "AXGroup", enabled: true))

        XCTAssertFalse(ComputerUseCore.shouldQueryActions(forRole: "AXImage"))
        XCTAssertTrue(ComputerUseCore.shouldQueryActions(forRole: "AXScrollBar"))
        XCTAssertTrue(ComputerUseCore.shouldQueryValueSettable(forRole: "AXScrollBar", enabled: true))
        XCTAssertTrue(ComputerUseCore.shouldQueryActions(forRole: "AXButton"))
        XCTAssertTrue(ComputerUseCore.shouldQueryActions(forRole: "AXScrollArea"))
        XCTAssertTrue(ComputerUseCore.shouldQueryActions(forRole: "AXStaticText"))
    }

    func testPrimerCacheDefaultTTLCoversMultiSecondLLMTurns() {
        XCTAssertGreaterThanOrEqual(BackgroundClickPrimerCache.defaultTTL, 30.0)
    }

    func testColdLaunchSelfActivationBeforeRegistrationStillRestoresPreLaunchApp() {
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        // App B self-activated during openApplication before extendGuard registered its PID.
        let immediateRestore = policy.extendGuard(
            pid: targetAppB,
            tailSeconds: 5.0,
            now: 10.0,
            currentFrontmostPID: targetAppB,
            preLaunchFrontmostPID: userAppA,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        )
        XCTAssertEqual(immediateRestore, userAppA)
        XCTAssertEqual(policy.userFrontmostPID, userAppA)

        // Subsequent unsolicited activation of B still restores A.
        XCTAssertEqual(
            policy.handleAppActivated(
                activatedPID: targetAppB,
                now: 10.5,
                secondsSincePhysicalMouseDown: 10.0,
                commandModifierHeld: false
            ),
            userAppA
        )
    }

    func testRejectsCommaSelfTargetByResolvedBundleID() throws {
        XCTAssertThrowsError(try ComputerUseCore.rejectCommaSelfTarget(bundleIdentifier: "surf.comma.desktop"))
        XCTAssertThrowsError(try ComputerUseCore.rejectCommaSelfTarget(bundleIdentifier: "surf.comma.desktop.staging"))
        XCTAssertNoThrow(try ComputerUseCore.rejectCommaSelfTarget(bundleIdentifier: "surf.cue.other"))
        XCTAssertNoThrow(try ComputerUseCore.rejectCommaSelfTarget(bundleIdentifier: "com.apple.Notes"))
    }

    func testExtendGuardPreservesNewerUserSwitchDuringLaunchAndClearsOldTargetOwnershipOnClick() {
        // 1. User in A launches B, clicks C while waiting -> extendGuard(B, preLaunch: A) must keep C.
        var policy = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        XCTAssertNil(policy.handleAppActivated(
            activatedPID: thirdAppC,
            now: 10.1,
            secondsSincePhysicalMouseDown: 0.05,
            commandModifierHeld: false
        ))
        XCTAssertEqual(policy.userFrontmostPID, thirdAppC)
        XCTAssertNil(policy.extendGuard(
            pid: targetAppB,
            tailSeconds: 5.0,
            now: 10.2,
            currentFrontmostPID: thirdAppC,
            preLaunchFrontmostPID: userAppA
        ))
        XCTAssertEqual(policy.userFrontmostPID, thirdAppC)
        XCTAssertEqual(policy.handleAppActivated(
            activatedPID: targetAppB,
            now: 10.3,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ), thirdAppC)

        // 2. User in A launches B, switches to C, then B self-activates BEFORE extendGuard -> must restore C (not stale A).
        var policySwitchBeforeReg = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        XCTAssertNil(policySwitchBeforeReg.handleAppActivated(
            activatedPID: thirdAppC,
            now: 15.1,
            secondsSincePhysicalMouseDown: 0.05,
            commandModifierHeld: false
        ))
        // B self-activates before registration arrives:
        XCTAssertNil(policySwitchBeforeReg.handleAppActivated(
            activatedPID: targetAppB,
            now: 15.2,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ))
        // Registration arrives with preLaunchFrontmostPID = A and currentFrontmostPID = B -> must restore C!
        XCTAssertEqual(policySwitchBeforeReg.extendGuard(
            pid: targetAppB,
            tailSeconds: 5.0,
            now: 15.25,
            currentFrontmostPID: targetAppB,
            preLaunchFrontmostPID: userAppA,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ), thirdAppC)
        XCTAssertEqual(policySwitchBeforeReg.userFrontmostPID, thirdAppC)

        // 3. User initially in B clicks C -> B's userOwnedBeforeGuard must clear so B's later steal restores C.
        var policy2 = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: targetAppB)
        policy2.extendGuard(pid: targetAppB, tailSeconds: 5.0, now: 20.0, currentFrontmostPID: targetAppB)
        XCTAssertNil(policy2.handleAppActivated(
            activatedPID: thirdAppC,
            now: 20.1,
            secondsSincePhysicalMouseDown: 0.05,
            commandModifierHeld: false
        ))
        XCTAssertEqual(policy2.handleAppActivated(
            activatedPID: targetAppB,
            now: 20.3,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ), thirdAppC)

        // 4. User in A Cmd+Tabs into launching B BEFORE extendGuard arrives -> extendGuard must keep B (commutative).
        var policyUserPickedB = BackgroundFocusGuardPolicy(selfPID: daemonPID, initialFrontmostPID: userAppA)
        XCTAssertNil(policyUserPickedB.handleAppActivated(
            activatedPID: targetAppB,
            now: 30.1,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: true
        ))
        XCTAssertNil(policyUserPickedB.extendGuard(
            pid: targetAppB,
            tailSeconds: 5.0,
            now: 30.11,
            currentFrontmostPID: targetAppB,
            preLaunchFrontmostPID: userAppA,
            secondsSincePhysicalMouseDown: 10.0,
            commandModifierHeld: false
        ))
        XCTAssertEqual(policyUserPickedB.userFrontmostPID, targetAppB)
    }
}
