import Carbon.HIToolbox
import CoreGraphics
@testable import CUBackground
@testable import CUShared
import Foundation
import XCTest

/// The global chord goes out as the keyboard sends it, never leaves a key down, and never quits, locks or logs out.
/// (In this suite so the native-test filter of client-checks runs it.)
extension AccessibilityTreeWalkTests {
    private final class KeySink {
        var events: [(type: CGEventType, key: Int, flags: CGEventFlags)] = []
        var keys: [Int] { events.map(\.key) }
        var types: [CGEventType] { events.map(\.type) }
        func record(_ event: CGEvent) {
            events.append((
                event.type,
                Int(event.getIntegerValueField(.keyboardEventKeycode)),
                event.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
            ))
        }
    }

    private static func qwerty(_ key: CGKeyCode) -> String? {
        [CGKeyCode(kVK_ANSI_A): "a", CGKeyCode(kVK_ANSI_Q): "q", CGKeyCode(kVK_ANSI_P): "p", CGKeyCode(kVK_Space): " "][key]
    }
    /// French AZERTY: the key in the US `A` place types `q`, and the one in the `Q` place types `a`.
    private static func azerty(_ key: CGKeyCode) -> String? {
        [CGKeyCode(kVK_ANSI_A): "q", CGKeyCode(kVK_ANSI_Q): "a", CGKeyCode(kVK_ANSI_P): "p", CGKeyCode(kVK_Space): " "][key]
    }

    private func globalKeys(
        _ sink: KeySink,
        layout: @escaping (CGKeyCode) -> String? = AccessibilityTreeWalkTests.qwerty,
        pressesAllowed: Int = .max
    ) -> GlobalKeyDispatcher {
        var allowed = pressesAllowed
        return GlobalKeyDispatcher(
            pressUnlessInterrupted: { event in
                guard allowed > 0 else { return ComputerUseError.pausedByUser("paused") }
                allowed -= 1
                sink.record(event)
                return nil
            },
            release: { sink.record($0) },
            characterWithCommand: layout
        )
    }

    func testGlobalKeyGoesDownInOrderAndComesUpInReverse() throws {
        let sink = KeySink()
        try globalKeys(sink).press(keyCombination: "option+command+space")

        XCTAssertEqual(sink.keys, [kVK_Option, kVK_Command, kVK_Space, kVK_Space, kVK_Command, kVK_Option])
        XCTAssertEqual(sink.types, [.flagsChanged, .flagsChanged, .keyDown, .keyUp, .flagsChanged, .flagsChanged])
        XCTAssertEqual(sink.events.map(\.flags), [
            .maskAlternate, [.maskAlternate, .maskCommand], [.maskAlternate, .maskCommand],
            [.maskAlternate, .maskCommand], .maskAlternate, [],
        ])
    }

    func testGlobalKeyTakeoverAtEachPressReleasesExactlyWhatIsDown() {
        // Stopped before ⌥, before ⌘, and before Space: what went down comes up, in reverse, and nothing else.
        for (allowed, keys) in [
            (0, [Int]()),
            (1, [kVK_Option, kVK_Option]),
            (2, [kVK_Option, kVK_Command, kVK_Command, kVK_Option]),
        ] {
            let sink = KeySink()
            XCTAssertThrowsError(try globalKeys(sink, pressesAllowed: allowed).press(keyCombination: "option+command+space"))
            XCTAssertEqual(sink.keys, keys, "after \(allowed) presses")
            XCTAssertEqual(sink.events.last?.flags ?? [], [], "after \(allowed) presses")
        }
    }

    func testGlobalKeyRefusesQuitLockLogOutRepeatsAndBareKeys() {
        let refused: [(String, (CGKeyCode) -> String?)] = [
            ("cmd+q", Self.qwerty), ("shift+cmd+q", Self.qwerty), ("opt+shift+cmd+q", Self.qwerty),
            ("ctrl+cmd+q", Self.qwerty), ("opt+cmd+escape", Self.qwerty), ("space", Self.qwerty), ("return", Self.qwerty),
            // The key that types `q`, wherever the layout puts it; and the US `Q` key on any layout.
            ("cmd+a", Self.azerty), ("ctrl+cmd+a", Self.azerty), ("cmd+q", Self.azerty),
            // An unknown layout could put `q` anywhere.
            ("cmd+a", { _ in nil }),
            // A modifier named twice would go down twice.
            ("cmd+meta+p", Self.qwerty), ("cmd+option+super+p", Self.qwerty),
        ]
        for (chord, layout) in refused {
            let sink = KeySink()
            XCTAssertThrowsError(try globalKeys(sink, layout: layout).press(keyCombination: chord), chord)
            XCTAssertTrue(sink.events.isEmpty, chord)
        }
        let allowed: [(String, (CGKeyCode) -> String?)] = [
            ("cmd+a", Self.qwerty), ("option+command+space", Self.azerty), ("option+command+space", { _ in nil }),
        ]
        for (chord, layout) in allowed {
            let sink = KeySink()
            XCTAssertNoThrow(try globalKeys(sink, layout: layout).press(keyCombination: chord), chord)
        }
    }

    func testGlobalKeyTakeoverWaitsForThePressInFlight() {
        let state = UserInterruptState()
        let generation = state.takeoverGeneration
        let tookOver = DispatchSemaphore(value: 0)
        var landedDuringPress = true
        XCTAssertTrue(state.run(ifUninterruptedSince: generation) {
            DispatchQueue.global().async {
                state.setRemoteHeld(true)
                tookOver.signal()
            }
            // The takeover holds off until the press is out.
            landedDuringPress = tookOver.wait(timeout: .now() + 0.1) == .success
        })
        XCTAssertFalse(landedDuringPress)
        // Already signalled when the lock failed to hold it off: then only this bounded wait.
        if !landedDuringPress { XCTAssertEqual(tookOver.wait(timeout: .now() + 2), .success) }
        XCTAssertFalse(state.run(ifUninterruptedSince: generation) { XCTFail("pressed after a takeover") })
        // Control given back: work started before the takeover still does not press.
        state.setRemoteHeld(false)
        XCTAssertFalse(state.run(ifUninterruptedSince: generation) { XCTFail("pressed after a takeover") })
        XCTAssertTrue(state.run(ifUninterruptedSince: state.takeoverGeneration) {})
    }

    @MainActor
    func testGlobalKeyGoesOutOnlyWhileTheCommandIsNotTakenOver() throws {
        let registry = SessionRegistry.shared
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        registry.pausedByUser = false
        registry.setRemoteUserHold(false)
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
        }
        func press(since generation: UInt64) throws -> KeySink {
            let sink = KeySink()
            _ = try ComputerUseAction.pressGlobalKey(
                "control+shift+p",
                takeoverGeneration: generation,
                interruption: ComputerUseAction.interruptionCheck(since: generation),
                post: { sink.record($0) },
                characterWithCommand: Self.qwerty
            )
            return sink
        }

        XCTAssertEqual(
            try press(since: registry.takeoverGeneration).keys,
            [kVK_Control, kVK_Shift, kVK_ANSI_P, kVK_ANSI_P, kVK_Shift, kVK_Control]
        )
        // A takeover came and went since the command came in: nothing goes down.
        XCTAssertThrowsError(try press(since: registry.takeoverGeneration &- 1))
    }
}
