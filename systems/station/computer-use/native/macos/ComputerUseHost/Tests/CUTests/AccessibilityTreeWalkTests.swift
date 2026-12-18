import AppKit
import ApplicationServices
import XCTest
@testable import CUBackground
@testable import CUShared
@testable import CUStream

/// `get_app_state` reads a window's accessibility tree on the daemon's main thread. A tree that leads back to an
/// element it already holds, or that has no end, must not keep the thread and grow the daemon's memory without bound.
final class AccessibilityTreeWalkTests: XCTestCase {
    func testWebAndWindowRootsShareOneBoundedWalk() {
        let children = ["web": ["link"], "window": ["toolbar", "web"], "toolbar": ["web"]]
        for timeout in [false, true] {
            var visits: [String] = []
            let result = LiveControlMacAXProvider.walkBoundedBFS(roots: ["web", "window"], keyOf: { $0 }, inspect: { node in
                visits.append(node)
                let control = ["link", "toolbar"].contains(node) ? LiveControlAXRawElement(key: .token(node), role: "button", frame: .zero) : nil
                return (control, false)
            }, children: { node in
                if timeout && node == "toolbar" { throw LiveControlMacAXProvider.Abort.timedOut }
                return children[node] ?? []
            })
            XCTAssertEqual(visits, ["web", "window", "link", "toolbar"])
            guard case let .elements(controls, truncated) = result else { return XCTFail() }
            XCTAssertEqual(controls.map(\.key), [.token("link"), .token("toolbar")])
            XCTAssertEqual(truncated, timeout)
        }
    }

    func testCenterProbeLeavesBudgetForWindowAfterTimeoutOrEightHops() {
        final class Clock: LiveControlClock, @unchecked Sendable {
            var time: Int64 = 0
            func nowMs() -> Int64 { time }
            func sleep(ms: Int) async { time += Int64(ms) }
        }
        for cost: Int64 in [0, 2] {
            let clock = Clock()
            var steps = 0
            let roots = LiveControlMacAXProvider.scanRoots(rootWin: 0, deadlineMs: 35, clock: clock, hitTest: { deadline in
                XCTAssertEqual(deadline, 8)
                return 1
            }, step: { node, deadline in
                XCTAssertEqual(deadline, 8)
                steps += 1
                clock.time += cost
                return (false, node + 1)
            })
            XCTAssertEqual(roots, [0])
            XCTAssertEqual(steps, cost == 0 ? 8 : 4)
            XCTAssertGreaterThanOrEqual(35 - clock.time, 27)
        }
        let roots = LiveControlMacAXProvider.scanRoots(rootWin: 0, deadlineMs: 5, clock: Clock(), hitTest: { deadline in
            XCTAssertEqual(deadline, 5)
            return 1
        }, step: { node, _ in (node == 2, node + 1) })
        XCTAssertEqual(roots, [2, 0])
    }

    func testLiveControlBatchHandlesMissingAttributesAndProtectsTextFields() throws {
        let element = AXUIElementCreateSystemWide()
        var origin = CGPoint(x: 10, y: 20), size = CGSize(width: 80, height: 24)
        var error = AXError.attributeUnsupported
        let position = try XCTUnwrap(AXValueCreate(.cgPoint, &origin))
        let dimensions = try XCTUnwrap(AXValueCreate(.cgSize, &size))
        let missing = try XCTUnwrap(AXValueCreate(.axError, &error))
        func inspect(_ role: String, _ subrole: String?, at point: AnyObject) -> (element: LiveControlAXRawElement?, skipSubtree: Bool) {
            let values: [AnyObject] = [role as NSString, subrole as AnyObject,
                                       point, dimensions, missing, NSNumber(value: true), missing, "Details" as NSString]
            return LiveControlMacAXProvider.inspect(element, attributes: values, cropRect: .zero)
        }
        let button = try XCTUnwrap(inspect("AXButton", nil, at: position).element)
        XCTAssertEqual(button.frame, CGRect(origin: origin, size: size))
        XCTAssertTrue(button.enabled && button.focused)
        XCTAssertEqual(button.label, "Details")
        XCTAssertNil(inspect("AXButton", nil, at: missing).element)
        XCTAssertNil(inspect("AXButton", nil, at: NSNull()).element)
        XCTAssertTrue(inspect("AXSecureTextField", nil, at: position).skipSubtree)
        XCTAssertTrue(inspect("AXTextField", "AXSecureTextField", at: position).skipSubtree)
        for subrole in [nil, "AXSearchField"] {
            let field = try XCTUnwrap(inspect("AXTextField", subrole, at: position).element)
            XCTAssertNil(field.label)
        }
    }

    func testTheSameElementReadAgainIsOneElement() {
        let pid = getpid()
        let first = AXUIElementCreateApplication(pid)
        let again = AXUIElementCreateApplication(pid)
        XCTAssertFalse(first === again, "accessibility gives a new object each time")
        XCTAssertEqual(AXElementKey(first), AXElementKey(again))
        XCTAssertEqual(Set([AXElementKey(first), AXElementKey(again)]).count, 1)
    }

    func testATreeThatLeadsBackIsWalkedOnceInOrder() {
        // 0 → 1, 2; 1 → 3, 0 (back to the root); 3 → 1 (back to its parent).
        let children: [Int: [Int]] = [0: [1, 2], 1: [3, 0], 3: [1]]
        var seen: [(Int, Int)] = []
        let cut = ComputerUseCore.walkTree(from: 0, limit: 100, children: { children[$0] ?? [] }) { seen.append(($0, $1)) }
        XCTAssertFalse(cut)
        XCTAssertEqual(seen.map(\.0), [0, 1, 3, 2])
        XCTAssertEqual(seen.map(\.1), [0, 1, 2, 1])
    }

    func testATreeWithNoEndStopsAtTheLimit() {
        var visited = 0
        let cut = ComputerUseCore.walkTree(from: 0, limit: 50, children: { [$0 + 1, $0 + 2] }) { _, _ in visited += 1 }
        XCTAssertTrue(cut)
        XCTAssertEqual(visited, 50)
    }

    func testATreeOfExactlyTheLimitIsWhole() {
        var visited = 0
        let cut = ComputerUseCore.walkTree(from: 0, limit: 3, children: { $0 < 2 ? [$0 + 1] : [] }) { _, _ in visited += 1 }
        XCTAssertFalse(cut)
        XCTAssertEqual(visited, 3)
    }

    func testAWideContainerDoesNotEnqueueChildrenPastTheRemainingLimit() {
        let wideChildren = [1, 1, 2] + Array(3 ... 50000)
        var seen: [(Int, Int)] = []
        let cut = ComputerUseCore.walkTree(
            from: 0,
            limit: 5,
            children: { $0 == 0 ? wideChildren : [] }
        ) { seen.append(($0, $1)) }
        XCTAssertTrue(cut)
        XCTAssertEqual(seen.map(\.0), [0, 1, 2, 3, 4])
        XCTAssertEqual(seen.map(\.1), [0, 1, 1, 1, 1])
    }

    func testAXMessagingTimeoutAppliesToAppElement() {
        let appElement = AXUIElementCreateApplication(getpid())
        XCTAssertEqual(ComputerUseCore.configureAXMessagingTimeout(appElement), .success)
    }

    func testFormattedStateReportsWhenElementsAreCut() {
        let cutLine = "The window has more elements than these"
        XCTAssertTrue(formattedText(nodesCut: true).contains(cutLine))
        XCTAssertFalse(formattedText(nodesCut: false).contains(cutLine))
    }

    private func formattedText(nodesCut: Bool) -> String {
        let element = AXUIElementCreateSystemWide()
        let app = NSRunningApplication.current
        let frame = CGRect(x: 10, y: 20, width: 300, height: 200)
        let snapshot = RuntimeAppSnapshot(
            app: app,
            appElement: element,
            windowElement: element,
            windowID: 42,
            windowLayer: 0,
            windowTitle: "Test Window",
            windowFrame: frame,
            nodes: [],
            focusedElementIndex: nil,
            selectedText: nil,
            screenshotURL: nil,
            screenshotSize: nil,
            fingerprint: "fingerprint",
            nodesCut: nodesCut
        )
        let metadata = ComputerUseSnapshotMetadata(
            id: "snapshot",
            createdAt: Date(timeIntervalSince1970: 0),
            appName: app.localizedName ?? "Tests",
            bundleID: app.bundleIdentifier ?? "tests.bundle",
            pid: app.processIdentifier,
            windowTitle: "Test Window",
            windowID: 42,
            windowFrame: CGRectCodable(frame),
            screenshotPath: nil,
            screenshotSize: nil,
            fingerprint: "fingerprint",
            nodeSignatures: []
        )
        return ComputerUseCore.formattedState(snapshot: snapshot, metadata: metadata).text
    }

    func testBackgroundClickPrimerCacheDoesNotRenewOnHitAndHonorsGenerationAndCrossWindow() throws {
        var clock: TimeInterval = 100.0
        let cache = BackgroundClickPrimerCache(ttl: 5.0, now: { clock })
        var primes = 0
        var lightMoves = 0
        var clicks = 0

        func runClick(pid: pid_t, windowNumber: Int, focusSucceeds: Bool = true, onPrime: (() -> Void)? = nil) throws -> Bool {
            try BackgroundMouseDispatcher.performClickWithPrimer(
                pid: pid,
                windowNumber: windowNumber,
                cache: cache,
                runFullPrime: {
                    primes += 1
                    onPrime?()
                    return focusSucceeds
                },
                runLightMove: { lightMoves += 1 },
                postClick: { clicks += 1 }
            )
        }

        // First click primes and records at t=100.0.
        XCTAssertTrue(try runClick(pid: 42, windowNumber: 1001))
        XCTAssertEqual(primes, 1)
        XCTAssertEqual(lightMoves, 0)
        XCTAssertEqual(clicks, 1)

        // Hit at t=104.0 skips prime and MUST NOT renew TTL.
        clock = 104.0
        XCTAssertFalse(try runClick(pid: 42, windowNumber: 1001))
        XCTAssertEqual(primes, 1)
        XCTAssertEqual(lightMoves, 1)

        // At t=106.0 (6s after initial prime, 2s after hit), TTL has expired -> must re-prime.
        clock = 106.0
        XCTAssertTrue(try runClick(pid: 42, windowNumber: 1001))
        XCTAssertEqual(primes, 2)

        // Cross-window: click A -> drag B (invalidates) -> click A re-primes A.
        clock = 107.0
        cache.invalidate()
        XCTAssertTrue(try runClick(pid: 42, windowNumber: 1001))
        XCTAssertEqual(primes, 3)

        // focusWithoutRaise failure must NOT record a primed entry.
        cache.invalidate()
        XCTAssertTrue(try runClick(pid: 42, windowNumber: 1001, focusSucceeds: false))
        XCTAssertTrue(cache.needsPrime(pid: 42, windowNumber: 1001))

        // Asynchronous invalidate during in-flight prime bumps generation and rejects stale writeback.
        XCTAssertTrue(try runClick(pid: 42, windowNumber: 1001, focusSucceeds: true, onPrime: {
            cache.invalidate()
        }))
        XCTAssertTrue(cache.needsPrime(pid: 42, windowNumber: 1001))

        // Negative elapsed time (clock jump backwards) forces re-prime.
        cache.recordPrimed(pid: 42, windowNumber: 1001)
        XCTAssertFalse(cache.needsPrime(pid: 42, windowNumber: 1001))
        clock = 106.0
        XCTAssertTrue(cache.needsPrime(pid: 42, windowNumber: 1001))

        // windowNumber == 0 invalidates any previously primed window and always primes.
        clock = 108.0
        cache.recordPrimed(pid: 42, windowNumber: 1001)
        XCTAssertFalse(cache.needsPrime(pid: 42, windowNumber: 1001))
        XCTAssertTrue(try runClick(pid: 42, windowNumber: 0))
        XCTAssertTrue(cache.needsPrime(pid: 42, windowNumber: 1001))

        // ComputerUseSnapshotStore.invalidateAll() clears the shared click primer cache.
        defer { BackgroundClickPrimerCache.shared.invalidate() }
        BackgroundClickPrimerCache.shared.recordPrimed(pid: 77, windowNumber: 2002, now: 10.0)
        XCTAssertFalse(BackgroundClickPrimerCache.shared.needsPrime(pid: 77, windowNumber: 2002, now: 11.0))
        _ = ComputerUseSnapshotStore.invalidateAll()
        XCTAssertTrue(BackgroundClickPrimerCache.shared.needsPrime(pid: 77, windowNumber: 2002, now: 11.0))
    }

    func testBackgroundClickPrimerCacheClearsOldWindowOnMissErrorFocusFailureAndUnfocusedHit() throws {
        enum SyntheticClickError: Error { case postFailed }

        var clock: TimeInterval = 200.0
        let cache = BackgroundClickPrimerCache(ttl: 5.0, now: { clock })

        // 1) A click succeeds -> B focuses then postClick throws -> clicking A again MUST full-prime.
        XCTAssertTrue(try BackgroundMouseDispatcher.performClickWithPrimer(
            pid: 42,
            windowNumber: 1001,
            cache: cache,
            runFullPrime: { true },
            runLightMove: {},
            postClick: {}
        ))
        clock = 201.0
        XCTAssertThrowsError(try BackgroundMouseDispatcher.performClickWithPrimer(
            pid: 42,
            windowNumber: 1002,
            cache: cache,
            runFullPrime: { true },
            runLightMove: {},
            postClick: { throw SyntheticClickError.postFailed }
        ))
        clock = 202.0
        XCTAssertTrue(try BackgroundMouseDispatcher.performClickWithPrimer(
            pid: 42,
            windowNumber: 1001,
            cache: cache,
            runFullPrime: { true },
            runLightMove: {},
            postClick: {}
        ))

        // 2) A click succeeds -> B runFullPrime returns focused=false (even if postClick succeeds) -> A MUST full-prime.
        clock = 203.0
        XCTAssertTrue(try BackgroundMouseDispatcher.performClickWithPrimer(
            pid: 42,
            windowNumber: 1002,
            cache: cache,
            runFullPrime: { false },
            runLightMove: {},
            postClick: {}
        ))
        clock = 204.0
        XCTAssertTrue(try BackgroundMouseDispatcher.performClickWithPrimer(
            pid: 42,
            windowNumber: 1001,
            cache: cache,
            runFullPrime: { true },
            runLightMove: {},
            postClick: {}
        ))

        // 3) A click succeeds -> same window loses focus (isWindowStillFocused=false) -> clicking A MUST full-prime.
        clock = 205.0
        var lightMoves = 0
        XCTAssertTrue(try BackgroundMouseDispatcher.performClickWithPrimer(
            pid: 42,
            windowNumber: 1001,
            cache: cache,
            isWindowStillFocused: { false },
            runFullPrime: { true },
            runLightMove: { lightMoves += 1 },
            postClick: {}
        ))
        XCTAssertEqual(lightMoves, 0)
    }

    func testMousePrimitivesCLIParsingAndBatchSteps() throws {
        let clickCmd = try ComputerUseCLI.parse(arguments: [
            "click", "--snapshot-id", "s1", "--element-index", "5",
            "--button", "right", "--clicks", "2", "--modifiers", "cmd,shift",
        ])
        XCTAssertEqual(
            clickCmd,
            .click(snapshotID: "s1", elementIndex: 5, x: nil, y: nil, button: .right, clicks: 2, modifiers: ["cmd", "shift"])
        )

        let hoverElem = try ComputerUseCLI.parse(arguments: ["hover", "--snapshot-id", "s1", "--element-index", "3"])
        XCTAssertEqual(hoverElem, .hover(snapshotID: "s1", elementIndex: 3, x: nil, y: nil))

        let hoverXY = try ComputerUseCLI.parse(arguments: ["hover", "--snapshot-id", "s1", "--x", "120", "--y", "240"])
        XCTAssertEqual(hoverXY, .hover(snapshotID: "s1", elementIndex: nil, x: 120, y: 240))

        let scrollXY = try ComputerUseCLI.parse(arguments: [
            "scroll", "--snapshot-id", "s1", "--x", "300", "--y", "400", "--direction", "left", "--pages", "2",
        ])
        XCTAssertEqual(scrollXY, .scroll(snapshotID: "s1", elementIndex: nil, x: 300, y: 400, direction: "left", pages: 2))

        // Invalid button, out-of-range clicks, invalid modifier all throw invalidArgument.
        for badArgs in [
            ["click", "--snapshot-id", "s1", "--element-index", "1", "--button", "side"],
            ["click", "--snapshot-id", "s1", "--element-index", "1", "--clicks", "0"],
            ["click", "--snapshot-id", "s1", "--element-index", "1", "--clicks", "4"],
            ["click", "--snapshot-id", "s1", "--element-index", "1", "--modifiers", "cmd,bogus"],
        ] {
            XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: badArgs)) { err in
                guard case ComputerUseError.invalidArgument = err else {
                    return XCTFail("expected invalidArgument for \(badArgs), got \(err)")
                }
            }
        }

        // Batch steps parse extended click, aliases, hover, and coordinate scroll.
        let stepsJSON = """
        [
          {"op":"click","element_index":2,"button":"right","clicks":1,"modifiers":["cmd","opt"]},
          {"op":"double_click","x":50,"y":60},
          {"op":"middle_click","element_index":4},
          {"op":"hover","x":10,"y":20},
          {"op":"mouse_move","element_index":7},
          {"op":"scroll","x":300,"y":400,"direction":"right","pages":3}
        ]
        """
        let steps = try ComputerUseCLI.parseBatchSteps(json: stepsJSON)
        XCTAssertEqual(steps, [
            .click(elementIndex: 2, x: nil, y: nil, button: .right, clicks: 1, modifiers: ["cmd", "opt"]),
            .click(elementIndex: nil, x: 50, y: 60, button: .left, clicks: 2, modifiers: []),
            .click(elementIndex: 4, x: nil, y: nil, button: .middle, clicks: 1, modifiers: []),
            .hover(elementIndex: nil, x: 10, y: 20),
            .hover(elementIndex: 7, x: nil, y: nil),
            .scroll(elementIndex: nil, x: 300, y: 400, direction: "right", pages: 3),
        ])
        XCTAssertFalse(steps[0].usesCoordinates)
        XCTAssertTrue(steps[1].usesCoordinates)
        XCTAssertTrue(steps[3].usesCoordinates)
        XCTAssertFalse(steps[4].usesCoordinates)
        XCTAssertTrue(steps[5].usesCoordinates)

        // Batch rejects out-of-range clicks and unknown modifiers.
        XCTAssertThrowsError(try ComputerUseCLI.parseBatchSteps(json: #"[{"op":"click","element_index":1,"clicks":4}]"#))
        XCTAssertThrowsError(try ComputerUseCLI.parseBatchSteps(json: #"[{"op":"click","element_index":1,"modifiers":["nope"]}]"#))
        XCTAssertThrowsError(try ComputerUseCLI.parseBatchSteps(json: #"[{"op":"hover"}]"#))
        XCTAssertThrowsError(try ComputerUseCLI.parseBatchSteps(json: #"[{"op":"scroll","direction":"down"}]"#))

        // Every value is checked exactly as given: no partial direction names, no out-of-range pages, no truncated or
        // dropped numbers, no non-string button turning into a left click.
        for bad in [
            #"[{"op":"scroll","element_index":1,"direction":"downward"}]"#,
            #"[{"op":"scroll","element_index":1,"direction":"do"}]"#,
            #"[{"op":"scroll","element_index":1,"direction":"down","pages":0}]"#,
            #"[{"op":"scroll","element_index":1,"direction":"down","pages":21}]"#,
            #"[{"op":"scroll","element_index":1,"direction":"down","pages":"lots"}]"#,
            #"[{"op":"click","element_index":1,"clicks":1.5}]"#,
            #"[{"op":"click","element_index":1,"clicks":"0"}]"#,
            #"[{"op":"click","element_index":1,"clicks":"two"}]"#,
            #"[{"op":"click","element_index":1,"button":2}]"#,
            #"[{"op":"click","element_index":1.5}]"#,
            // A bad step anywhere fails the whole batch while it is read, before its first step can run.
            #"[{"op":"click","element_index":1},{"op":"scroll","element_index":2,"direction":"sideways"}]"#,
        ] {
            XCTAssertThrowsError(try ComputerUseCLI.parseBatchSteps(json: bad), bad)
        }
        XCTAssertEqual(
            try ComputerUseCLI.parseBatchSteps(json: #"[{"op":"scroll","element_index":1,"direction":" Down ","pages":"20"}]"#),
            [.scroll(elementIndex: 1, direction: "down", pages: 20)]
        )
        for bad in [["--direction", "sideways"], ["--direction", "down", "--pages", "0"], ["--direction", "down", "--pages", "21"]] {
            XCTAssertThrowsError(try ComputerUseCLI.parse(arguments: ["scroll", "--snapshot-id", "s1", "--element-index", "1"] + bad))
        }
    }

    @MainActor
    func testBackgroundMouseDispatcherEventConstructionAndAXPressBypass() throws {
        let flags = try BackgroundMouseDispatcher.parseModifierFlags(["cmd", "shift", "opt", "ctrl"])
        XCTAssertTrue(flags.contains(.maskCommand))
        XCTAssertTrue(flags.contains(.maskShift))
        XCTAssertTrue(flags.contains(.maskAlternate))
        XCTAssertTrue(flags.contains(.maskControl))
        XCTAssertThrowsError(try BackgroundMouseDispatcher.parseModifierFlags(["unknown"]))

        let dispatcher = BackgroundMouseDispatcher(
            targetPID: 1234,
            windowNumber: 9001,
            windowLayer: 0,
            windowFrame: CGRect(x: 100, y: 200, width: 800, height: 600),
            modifierFlags: [.maskCommand, .maskShift]
        )

        // Right single-click carries rightMouseDown/Up, button=1, clickState=1, and modifierFlags.
        let rightEvents = try dispatcher.makeClickEvents(at: CGPoint(x: 40, y: 50), button: .right, clicks: 1)
        XCTAssertEqual(rightEvents.count, 2)
        XCTAssertEqual(rightEvents[0].type, .rightMouseDown)
        XCTAssertEqual(rightEvents[1].type, .rightMouseUp)
        XCTAssertEqual(rightEvents[0].getIntegerValueField(.mouseEventButtonNumber), 1)
        XCTAssertEqual(rightEvents[0].getIntegerValueField(.mouseEventClickState), 1)
        XCTAssertTrue(rightEvents[0].flags.contains(.maskCommand))
        XCTAssertTrue(rightEvents[0].flags.contains(.maskShift))

        // Middle click carries otherMouseDown/Up and button=2.
        let middleEvents = try dispatcher.makeClickEvents(at: CGPoint(x: 40, y: 50), button: .middle, clicks: 1)
        XCTAssertEqual(middleEvents[0].type, .otherMouseDown)
        XCTAssertEqual(middleEvents[1].type, .otherMouseUp)
        XCTAssertEqual(middleEvents[0].getIntegerValueField(.mouseEventButtonNumber), 2)

        // Triple click emits 3 pairs with clickState 1, 1, 2, 2, 3, 3.
        let tripleEvents = try dispatcher.makeClickEvents(at: CGPoint(x: 40, y: 50), button: .left, clicks: 3)
        XCTAssertEqual(tripleEvents.map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 1, 2, 2, 3, 3])
        XCTAssertThrowsError(try dispatcher.makeClickEvents(at: CGPoint(x: 40, y: 50), button: .left, clicks: 4))

        // A real hover sends one mouseMoved with clickState=0 and leaves the click primer cache as it was.
        let cache = BackgroundClickPrimerCache(ttl: 5.0, now: { 50.0 })
        cache.recordPrimed(pid: 1234, windowNumber: 9001)
        let genBefore = cache.currentGeneration()
        var hovering = dispatcher
        var hovered: [CGEvent] = []
        hovering.eventSink = { hovered.append($0) }
        hovering.primerCache = cache
        try hovering.hover(at: CGPoint(x: 40, y: 50))
        XCTAssertEqual(hovered.map(\.type), [.mouseMoved])
        XCTAssertEqual(hovered[0].getIntegerValueField(.mouseEventClickState), 0)
        XCTAssertEqual(cache.currentGeneration(), genBefore)
        XCTAssertFalse(cache.needsPrime(pid: 1234, windowNumber: 9001))

        // 4-way scroll produces pixel wheel events with expected sign on axis1 (dy) and axis2 (dx).
        for (dir, wantYSign, wantXSign) in [("up", 1, 0), ("down", -1, 0), ("left", 0, 1), ("right", 0, -1)] {
            let ev = try dispatcher.makeScrollEvent(at: CGPoint(x: 40, y: 50), direction: dir)
            XCTAssertEqual(ev.type, .scrollWheel)
            let dy = ev.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            let dx = ev.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
            XCTAssertEqual(dy.signum(), Int64(wantYSign), "direction \(dir) dy=\(dy)")
            XCTAssertEqual(dx.signum(), Int64(wantXSign), "direction \(dir) dx=\(dx)")
        }
        XCTAssertThrowsError(try dispatcher.makeScrollEvent(at: CGPoint(x: 40, y: 50), direction: "diagonal"))

        // AXPress is used ONLY for unmodified left single-click; right/middle/double/modifier clicks bypass AXPress.
        let buttonNode = RuntimeAXNode(
            index: 1, depth: 1, element: AXUIElementCreateSystemWide(),
            role: kAXButtonRole as String, subrole: "", title: "Open", value: nil, help: "",
            identifier: "", url: nil, enabled: true, selected: nil, expanded: nil, focused: nil,
            frame: CGRect(x: 100, y: 200, width: 80, height: 30), actions: [kAXPressAction as String],
            isValueSettable: false, valueTypeDescription: nil
        )
        XCTAssertTrue(ComputerUseAction.shouldUseAXPress(node: buttonNode, button: .left, clicks: 1, modifiers: []))
        XCTAssertFalse(ComputerUseAction.shouldUseAXPress(node: buttonNode, button: .right, clicks: 1, modifiers: []))
        XCTAssertFalse(ComputerUseAction.shouldUseAXPress(node: buttonNode, button: .middle, clicks: 1, modifiers: []))
        XCTAssertFalse(ComputerUseAction.shouldUseAXPress(node: buttonNode, button: .left, clicks: 2, modifiers: []))
        XCTAssertFalse(ComputerUseAction.shouldUseAXPress(node: buttonNode, button: .left, clicks: 1, modifiers: ["cmd"]))
    }

    @MainActor
    func testStreamCursorPrefersVisibleDaemonCursorInsideBoundsAndFallsBackToSystemPointer() {
        let bounds = CGRect(x: 100, y: 200, width: 1000, height: 500)

        // DaemonCursor visible inside pointerRect takes precedence over physical mouse.
        let daemonReport = ScreenStreamSession.resolveCursorReport(
            target: .apps(["Finder"]),
            daemonCursorPoint: CGPoint(x: 350, y: 450),
            systemCursorPoint: CGPoint(x: 900, y: 600),
            systemCursorShape: "pointer",
            in: bounds
        )
        XCTAssertEqual(daemonReport?.x, 0.25)
        XCTAssertEqual(daemonReport?.y, 0.5)
        XCTAssertEqual(daemonReport?.shape, "default")

        // DaemonCursor outside pointerRect falls back to physical mouse inside bounds.
        let outsideDaemon = ScreenStreamSession.resolveCursorReport(
            target: .apps(["Finder"]),
            daemonCursorPoint: CGPoint(x: 10, y: 10),
            systemCursorPoint: CGPoint(x: 600, y: 325),
            systemCursorShape: "text",
            in: bounds
        )
        XCTAssertEqual(outsideDaemon?.x, 0.5)
        XCTAssertEqual(outsideDaemon?.y, 0.25)
        XCTAssertEqual(outsideDaemon?.shape, "text")

        // Nil DaemonCursor (hidden/torn down) with physical mouse outside bounds reports shape "none".
        let hiddenBoth = ScreenStreamSession.resolveCursorReport(
            target: .apps(["Finder"]),
            daemonCursorPoint: nil,
            systemCursorPoint: CGPoint(x: 50, y: 50),
            systemCursorShape: "default",
            in: bounds
        )
        XCTAssertEqual(hiddenBoth?.shape, "none")

        // A whole display's frames already show the agent's cursor panel: only the person's pointer is said.
        let wholeDisplay = ScreenStreamSession.resolveCursorReport(
            target: .display(nil),
            daemonCursorPoint: CGPoint(x: 350, y: 450),
            systemCursorPoint: CGPoint(x: 600, y: 325),
            systemCursorShape: "text",
            in: bounds
        )
        XCTAssertEqual(wholeDisplay?.x, 0.5)
        XCTAssertEqual(wholeDisplay?.shape, "text")

        // DaemonCursor.visibleAXScreenPoint is nil when torn down.
        DaemonCursor.shared.tearDown()
        XCTAssertNil(DaemonCursor.shared.visibleAXScreenPoint)
    }

    // MARK: - A takeover stops input

    private struct TookOver: Error {}

    private final class Recorder {
        var events: [CGEvent] = []
    }

    /// A dispatcher whose events are recorded, never posted, and whose takeover starts once `tookOver` says so.
    private func recordingDispatcher(
        _ recorder: Recorder,
        tookOver: @escaping ([CGEvent]) -> Bool
    ) -> BackgroundMouseDispatcher {
        // Window 0: no real window is focused or primed.
        var dispatcher = BackgroundMouseDispatcher(
            targetPID: 1234,
            windowNumber: 0,
            windowLayer: 0,
            windowFrame: CGRect(x: 100, y: 200, width: 800, height: 600),
            modifierFlags: []
        )
        dispatcher.eventSink = { recorder.events.append($0) }
        dispatcher.interruption = { tookOver(recorder.events) ? TookOver() : nil }
        dispatcher.primerCache = BackgroundClickPrimerCache()
        dispatcher.pause = { _ in }
        return dispatcher
    }

    func testPixelScrollTargetsTheWindowAndCommitsOnlyTheWheel() throws {
        let frame = CGRect(x: 100, y: 200, width: 800, height: 600)
        let local = CGPoint(x: 40, y: 50)
        let screen = axScreenPoint(fromWindowLocal: Point(local), windowFrame: frame).cgPoint
        var events: [CGEvent] = [], commits: [CGEventType] = []
        var dispatcher = BackgroundMouseDispatcher(
            targetPID: getpid(), windowNumber: 9001, windowLayer: 101, windowFrame: frame, modifierFlags: []
        )
        dispatcher.eventSink = { events.append($0) }
        dispatcher.onPost = { if let event = events.last { commits.append(event.type) } }
        let wheel = try dispatcher.makeScrollEvent(at: local, dx: -31, dy: 72)
        XCTAssertEqual(wheel.type, .scrollWheel)
        try dispatcher.scroll(at: local, dx: -31, dy: 72)
        XCTAssertEqual(events.map(\.type), [.mouseMoved, .scrollWheel])
        XCTAssertEqual(commits, [.scrollWheel])
        for event in [wheel] + events {
            XCTAssertEqual(event.location, screen)
            XCTAssertGreaterThan(event.timestamp, 0)
            XCTAssertEqual(event.getIntegerValueField(CGEventField(rawValue: 51)!), 9001)
            XCTAssertEqual(NSEvent(cgEvent: event)?.windowNumber, 9001)
            if event.type == .mouseMoved {
                XCTAssertEqual(event.getIntegerValueField(mouseWindowUnderPointerField), 9001)
                XCTAssertEqual(event.getIntegerValueField(mouseWindowUnderPointerThatCanHandleField), 9001)
            } else {
                XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 72)
                XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -31)
            }
        }
    }

    func testTakeoverBetweenHoverAndWheelStopsPixelScroll() {
        let recorder = Recorder()
        var dispatcher = recordingDispatcher(recorder) { !$0.isEmpty }
        dispatcher.onPost = { XCTFail("Hover must not commit a scroll") }
        XCTAssertThrowsError(try dispatcher.scroll(at: CGPoint(x: 40, y: 50), dx: 5, dy: -17)) {
            XCTAssertTrue($0 is TookOver)
        }
        XCTAssertEqual(recorder.events.map(\.type), [.mouseMoved])
    }

    func testATakeoverAfterTheFirstScrollPageSendsNoMorePages() throws {
        let recorder = Recorder()
        let dispatcher = recordingDispatcher(recorder) { !$0.isEmpty }
        XCTAssertThrowsError(try dispatcher.scroll(at: CGPoint(x: 40, y: 50), direction: "down", pages: 3)) {
            XCTAssertTrue($0 is TookOver)
        }
        XCTAssertEqual(recorder.events.map(\.type), [.scrollWheel])
        XCTAssertThrowsError(try dispatcher.scroll(at: CGPoint(x: 40, y: 50), direction: "down", pages: 21))
        XCTAssertThrowsError(try dispatcher.scroll(at: CGPoint(x: 40, y: 50), direction: "downward", pages: 1))
    }

    func testATakeoverMidTripleClickPressesNoMoreAndLeavesNothingHeld() throws {
        let recorder = Recorder()
        // The primer (move, offscreen down/up) and the first click go in; the user takes over after that click.
        let dispatcher = recordingDispatcher(recorder) { $0.count >= 5 }
        XCTAssertThrowsError(try dispatcher.click(at: CGPoint(x: 40, y: 50), button: .left, clicks: 3)) {
            XCTAssertTrue($0 is TookOver)
        }
        XCTAssertEqual(recorder.events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])

        // Taken over before the click: nothing at all goes in.
        let none = Recorder()
        let stopped = recordingDispatcher(none) { _ in true }
        XCTAssertThrowsError(try stopped.click(at: CGPoint(x: 40, y: 50), button: .right, clicks: 2))
        XCTAssertThrowsError(try stopped.hover(at: CGPoint(x: 40, y: 50)))
        XCTAssertThrowsError(try stopped.startDrag(at: CGPoint(x: 40, y: 50)))
        XCTAssertEqual(none.events.count, 0)
    }

    func testATakeoverMidDragReleasesWhereTheDragGotTo() throws {
        let recorder = Recorder()
        let dispatcher = recordingDispatcher(recorder) { $0.count >= 2 }
        var handle = try dispatcher.startDrag(at: CGPoint(x: 10, y: 10))
        try handle.move(to: CGPoint(x: 20, y: 20))
        XCTAssertThrowsError(try handle.move(to: CGPoint(x: 30, y: 30)))
        try handle.release(at: CGPoint(x: 20, y: 20))
        XCTAssertEqual(recorder.events.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(recorder.events[2].location, recorder.events[1].location)

        // The release point the action uses: the requested end only when the drag got there.
        let frame = CGRect(x: 100, y: 200, width: 800, height: 600)
        let end = overlayScreenPointForLocalPoint(windowLocalPoint: CGPoint(x: 400, y: 300), windowFrame: frame)
        let partWay = overlayScreenPointForLocalPoint(windowLocalPoint: CGPoint(x: 150, y: 120), windowFrame: frame)
        XCTAssertEqual(
            ComputerUseAction.dragReleaseLocalPoint(releasedAt: end, end: end, endLocal: CGPoint(x: 400, y: 300), windowFrame: frame),
            CGPoint(x: 400, y: 300)
        )
        let released = ComputerUseAction.dragReleaseLocalPoint(
            releasedAt: partWay, end: end, endLocal: CGPoint(x: 400, y: 300), windowFrame: frame
        )
        XCTAssertEqual(released.x, 150, accuracy: 0.001)
        XCTAssertEqual(released.y, 120, accuracy: 0.001)
    }

    @MainActor
    func testTheCursorLetsGoWhereAStoppedDragGotTo() throws {
        DaemonCursor.shared.tearDown()
        defer { DaemonCursor.shared.tearDown() }
        var moves: [CGPoint] = []
        var releasedAt: CGPoint?
        XCTAssertThrowsError(try DaemonCursor.shared.runApproachThenDrag(
            button: .left,
            target: .window(number: 0, layer: 0),
            startScreenPoint: CGPoint(x: 100, y: 100),
            endScreenPoint: CGPoint(x: 400, y: 100),
            fallbackWindowFrame: CGRect(x: 0, y: 0, width: 500, height: 500),
            approachTracking: ActionOverlayTracking { nil },
            nonBlockingApproach: true,
            onDragDown: {},
            onDragMove: { point, _ in
                if moves.count == 2 { throw TookOver() }
                moves.append(point)
            },
            onDragUp: { releasedAt = $0 }
        ))
        XCTAssertEqual(releasedAt, moves.last)
        XCTAssertNotEqual(releasedAt, CGPoint(x: 400, y: 100))
    }

    // MARK: - Pause and takeover hide the agent cursor

    /// Where the cursor first lands on the person's own screens, in AX points: the middle of the main screen.
    @MainActor
    static var mainScreenMiddle: CGPoint {
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return CGPoint(x: screen.midX, y: screen.height / 2)
    }

    @MainActor
    func testTheAgentCursorShowsOnlyWhileNeitherPausedNorTakenOver() {
        let registry = SessionRegistry.shared
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        DaemonCursor.shared.tearDown()
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
            DaemonCursor.shared.tearDown()
        }
        let frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let ripple = VirtualDesktopClickRipple.shared
        func expectHidden(_ step: String) {
            XCTAssertTrue(DaemonCursor.shared.suspended, step)
            XCTAssertNil(DaemonCursor.shared.visibleAXScreenPoint, step)
            XCTAssertEqual(ripple.emit(.release, at: CGPoint(x: 100, y: 100)), 0, step)
            XCTAssertNil(ripple.beginDragTrail(from: .zero, to: CGPoint(x: 50, y: 50)), step)
        }

        // A session that starts taken over never flashes the cursor, even once it is placed.
        registry.pausedByUser = false
        registry.setRemoteUserHold(true)
        BackgroundModeRuntime.syncCursorSuspension()
        DaemonCursor.shared.ensureVisibleInWindow(number: 0, layer: 0, frame: frame)
        expectHidden("taken over at start")

        // Taken over, then paused here, then given back: still paused, still hidden.
        registry.pausedByUser = true
        BackgroundModeRuntime.syncCursorSuspension()
        expectHidden("taken over and paused")
        registry.setRemoteUserHold(false)
        BackgroundModeRuntime.syncCursorSuspension()
        expectHidden("given back, still paused")
        DaemonCursor.shared.ensureVisibleInWindow(number: 0, layer: 0, frame: frame)
        expectHidden("placed while paused")

        // Resumed here: the cursor is back where it was (the middle of the person's screen), and the stream is told.
        registry.pausedByUser = false
        BackgroundModeRuntime.syncCursorSuspension()
        XCTAssertFalse(DaemonCursor.shared.suspended)
        XCTAssertEqual(DaemonCursor.shared.visibleAXScreenPoint, Self.mainScreenMiddle)

        // The hold flag alone (set on the socket queue before the main queue hides the cursor) already stops the report.
        registry.setRemoteUserHold(true)
        XCTAssertNil(DaemonCursor.shared.visibleAXScreenPoint)
        registry.setRemoteUserHold(false)

        // A local pause alone hides it and resuming shows it again.
        registry.pausedByUser = true
        BackgroundModeRuntime.syncCursorSuspension()
        expectHidden("paused here")
        registry.pausedByUser = false
        BackgroundModeRuntime.syncCursorSuspension()
        XCTAssertNotNil(DaemonCursor.shared.visibleAXScreenPoint)
    }

    // MARK: - The cursor's entrance

    func testTheCursorEntersFromJustPastTheNearestScreenEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertEqual(DaemonCursor.offscreenEntryPoint(for: CGPoint(x: 100, y: 450), in: screen), CGPoint(x: -56, y: 450))
        XCTAssertEqual(DaemonCursor.offscreenEntryPoint(for: CGPoint(x: 1400, y: 450), in: screen), CGPoint(x: 1496, y: 450))
        XCTAssertEqual(DaemonCursor.offscreenEntryPoint(for: CGPoint(x: 720, y: 30), in: screen), CGPoint(x: 720, y: -56))
        XCTAssertEqual(DaemonCursor.offscreenEntryPoint(for: CGPoint(x: 720, y: 880), in: screen), CGPoint(x: 720, y: 956))
        // A second display to the right: its own edges count.
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let entry = DaemonCursor.offscreenEntryPoint(for: CGPoint(x: 3300, y: 500), in: right)
        XCTAssertEqual(entry, CGPoint(x: 3416, y: 500))
        XCTAssertFalse(right.contains(entry))
    }

    @MainActor
    func testTheCursorFliesInOnItsFirstAppearanceButNotWhilePaused() {
        let registry = SessionRegistry.shared
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        DaemonCursor.shared.tearDown()
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
            DaemonCursor.shared.tearDown()
        }
        registry.pausedByUser = false
        registry.setRemoteUserHold(false)
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        // A window near the left edge of the main screen (top-left-origin frame): on the person's own screens the
        // cursor first lands in the middle of the screen, where Quick Control Computer's pointer stands.
        let frame = CGRect(x: 0, y: 200, width: 200, height: 200)
        DaemonCursor.shared.confinementAppKitBounds = nil
        let landing = CGPoint(x: screen.midX, y: screen.midY)

        BackgroundModeRuntime.syncCursorSuspension()
        DaemonCursor.shared.ensureVisibleInWindow(number: 0, layer: 0, frame: frame)
        XCTAssertFalse(screen.contains(DaemonCursor.shared.currentPoseAppKitScreenPoint), "starts past the screen edge")
        XCTAssertTrue(DaemonCursor.shared.isMoving)
        ActionOverlayRuntime.pump(for: 0.6)
        // At rest the 120 Hz driver is stopped: nothing runs while the cursor stands still.
        XCTAssertFalse(DaemonCursor.shared.isMoving)
        XCTAssertEqual(DaemonCursor.shared.currentPoseAppKitScreenPoint.x, landing.x, accuracy: 0.5)
        XCTAssertEqual(DaemonCursor.shared.currentPoseAppKitScreenPoint.y, landing.y, accuracy: 0.5)

        // Started paused: placed at its landing point, hidden, with no flight to show later.
        DaemonCursor.shared.tearDown()
        registry.pausedByUser = true
        BackgroundModeRuntime.syncCursorSuspension()
        DaemonCursor.shared.ensureVisibleInWindow(number: 0, layer: 0, frame: frame)
        XCTAssertEqual(DaemonCursor.shared.currentPoseAppKitScreenPoint, landing)
        XCTAssertNil(DaemonCursor.shared.visibleAXScreenPoint)
    }

    // MARK: - R3: last checks before input, and the entrance cut short

    func testATakeoverWhileTheDragWindowIsFocusedSendsNoPress() {
        let recorder = Recorder()
        var checks = 0
        var dispatcher = recordingDispatcher(recorder) { _ in false }
        // Clear before focusing the window; taken over by the time the press would go.
        dispatcher.interruption = {
            checks += 1
            return checks >= 2 ? TookOver() : nil
        }
        XCTAssertThrowsError(try dispatcher.startDrag(at: CGPoint(x: 10, y: 10))) { XCTAssertTrue($0 is TookOver) }
        XCTAssertEqual(recorder.events.count, 0)
    }

    @MainActor
    func testATakeoverThatCameAndWentStillStopsTheActionStartedBeforeIt() {
        let registry = SessionRegistry.shared
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
        }
        registry.pausedByUser = false
        registry.setRemoteUserHold(false)

        let localPause = ComputerUseAction.interruptionCheck()
        XCTAssertNil(localPause())
        registry.pausedByUser = true
        registry.pausedByUser = false
        XCTAssertNotNil(localPause())

        let remoteHold = ComputerUseAction.interruptionCheck()
        XCTAssertNil(remoteHold())
        registry.setRemoteUserHold(true)
        registry.setRemoteUserHold(false)
        XCTAssertNotNil(remoteHold())

        // An action started after control came back runs.
        XCTAssertNil(ComputerUseAction.interruptionCheck()())
    }

    @MainActor
    func testAHoldThatFlipsWhileTheSessionStartsStillHidesAndShowsTheCursor() throws {
        let registry = SessionRegistry.shared
        try XCTSkipIf(registry.active != nil, "a session is active in this process")
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        DaemonCursor.shared.tearDown()
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
            DaemonCursor.shared.tearDown()
        }
        registry.pausedByUser = false
        registry.setRemoteUserHold(false)
        let frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        BackgroundModeRuntime.syncCursorSuspension()
        DaemonCursor.shared.ensureVisibleInWindow(number: 0, layer: 0, frame: frame)

        // No runtime is active yet: the hold still reaches the cursor.
        registry.setRemoteUserHold(true)
        BackgroundModeRuntime.applyRemoteUserHold()
        XCTAssertTrue(DaemonCursor.shared.suspended)
        XCTAssertNil(DaemonCursor.shared.visibleAXScreenPoint)
        registry.setRemoteUserHold(false)
        BackgroundModeRuntime.applyRemoteUserHold()
        XCTAssertFalse(DaemonCursor.shared.suspended)
        XCTAssertEqual(DaemonCursor.shared.visibleAXScreenPoint, Self.mainScreenMiddle)
    }

    @MainActor
    func testAnEntrancePausedOnItsFirstFrameComesBackOnScreenAtItsLandingPoint() {
        let registry = SessionRegistry.shared
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        DaemonCursor.shared.tearDown()
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
            DaemonCursor.shared.tearDown()
        }
        registry.pausedByUser = false
        registry.setRemoteUserHold(false)
        BackgroundModeRuntime.syncCursorSuspension()
        let frame = CGRect(x: 0, y: 200, width: 200, height: 200)
        DaemonCursor.shared.ensureVisibleInWindow(number: 0, layer: 0, frame: frame)
        let main = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertFalse(
            CGRect(origin: .zero, size: main.size).contains(DaemonCursor.shared.visibleAXScreenPoint ?? .zero),
            "still past the screen edge"
        )

        registry.pausedByUser = true
        BackgroundModeRuntime.syncCursorSuspension()
        XCTAssertFalse(DaemonCursor.shared.isMoving, "a pause stops the glide at once")
        registry.pausedByUser = false
        BackgroundModeRuntime.syncCursorSuspension()
        XCTAssertEqual(DaemonCursor.shared.visibleAXScreenPoint, Self.mainScreenMiddle)
    }

    @MainActor
    func testACommandWhoseControlChangedHandsWhileItWasReadSendsNothingAndTheNextOneRuns() throws {
        let registry = SessionRegistry.shared
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
        }
        registry.pausedByUser = false
        registry.setRemoteUserHold(false)

        // The command comes in; while its target is being read the person takes control and gives it back.
        let interruption = ComputerUseAction.interruptionCheck()
        registry.setRemoteUserHold(true)
        registry.setRemoteUserHold(false)

        // Its input goes nowhere: not the press, not any later step.
        let recorder = Recorder()
        var dispatcher = recordingDispatcher(recorder) { _ in false }
        dispatcher.interruption = { interruption() }
        XCTAssertThrowsError(try dispatcher.click(at: CGPoint(x: 40, y: 50), button: .left, clicks: 2))
        XCTAssertEqual(recorder.events.count, 0)
        XCTAssertThrowsError(try ComputerUseAction.actions(
            snapshotID: "missing-snap",
            steps: [.click(elementIndex: nil, x: 10, y: 10), .scroll(elementIndex: nil, x: 10, y: 10, direction: "down", pages: 2)],
            shouldAbort: { registry.isInterruptedByUser },
            interruption: interruption
        )) { error in
            guard case let .pausedByUser(message)? = error as? ComputerUseError else {
                return XCTFail("expected user_took_control, got \(error)")
            }
            XCTAssertTrue(message.hasPrefix("user_took_control:"))
        }

        // The next command, which came in after, is not held back (it goes on to read its snapshot).
        let next = ComputerUseAction.interruptionCheck()
        XCTAssertNil(next())
        try ScreenAccess.$isScreenLocked.withValue({ false }) {
            XCTAssertThrowsError(try ComputerUseAction.actions(
                snapshotID: "missing-snap",
                steps: [.wait(milliseconds: 1)],
                interruption: next
            )) { error in
                guard case .snapshotNotFound? = error as? ComputerUseError else {
                    return XCTFail("expected the next command to read its snapshot, got \(error)")
                }
            }
        }
    }

    @MainActor
    func testADragPausedPartWayStopsAtOnceAndComesBackWhereTheButtonWentUp() {
        let registry = SessionRegistry.shared
        let (wasPaused, wasHeld) = (registry.pausedByUser, registry.heldByRemoteUser)
        DaemonCursor.shared.tearDown()
        defer {
            registry.pausedByUser = wasPaused
            registry.setRemoteUserHold(wasHeld)
            DaemonCursor.shared.tearDown()
        }
        registry.pausedByUser = false
        registry.setRemoteUserHold(false)
        BackgroundModeRuntime.syncCursorSuspension()
        var moves: [CGPoint] = []
        var releasedAt: CGPoint?
        XCTAssertThrowsError(try DaemonCursor.shared.runApproachThenDrag(
            button: .left,
            target: .window(number: 0, layer: 0),
            startScreenPoint: CGPoint(x: 100, y: 100),
            endScreenPoint: CGPoint(x: 400, y: 100),
            fallbackWindowFrame: CGRect(x: 0, y: 0, width: 500, height: 500),
            approachTracking: ActionOverlayTracking { nil },
            nonBlockingApproach: true,
            onDragDown: {},
            onDragMove: { point, _ in
                if moves.count == 2 {
                    // The person pauses, and the next move finds out.
                    registry.pausedByUser = true
                    BackgroundModeRuntime.syncCursorSuspension()
                    throw TookOver()
                }
                moves.append(point)
            },
            onDragUp: { releasedAt = $0 }
        ))
        XCTAssertEqual(releasedAt, moves.last)
        XCTAssertFalse(DaemonCursor.shared.isMoving, "no frames for a paused cursor")
        registry.pausedByUser = false
        BackgroundModeRuntime.syncCursorSuspension()
        XCTAssertFalse(DaemonCursor.shared.isMoving)
        let lastMove = moves.last.map { axScreenPoint(from: Point<AppKitScreenSpace>($0)).cgPoint }
        XCTAssertEqual(DaemonCursor.shared.visibleAXScreenPoint, lastMove)
    }

    func testChromiumActivationReadinessReturnsImmediatelyAndBoundsWait() {
        var now: CFTimeInterval = 100.0
        var pumps = 0
        // 1) Immediately ready -> 0ms, 0 pumps.
        let immediate = ChromiumAccessibilityActivation.waitForActivationReady(
            isReady: { true },
            pumpSlice: { dt in pumps += 1; now += dt },
            now: { now }
        )
        XCTAssertTrue(immediate)
        XCTAssertEqual(pumps, 0)
        XCTAssertEqual(now, 100.0, accuracy: 0.0001)

        // 2) Delayed ready (after 2 slices = 50ms) -> returns early well below 0.5s.
        var checks = 0
        let delayed = ChromiumAccessibilityActivation.waitForActivationReady(
            isReady: { checks += 1; return checks >= 3 },
            pumpSlice: { dt in pumps += 1; now += dt },
            now: { now }
        )
        XCTAssertTrue(delayed)
        XCTAssertEqual(pumps, 2)
        XCTAssertEqual(now - 100.0, 0.05, accuracy: 0.001)

        // 3) Never ready -> stops at <= 0.5s cap.
        let startTimeout = now
        let timedOut = ChromiumAccessibilityActivation.waitForActivationReady(
            isReady: { false },
            pumpSlice: { dt in now += dt },
            now: { now }
        )
        XCTAssertFalse(timedOut)
        XCTAssertLessThanOrEqual(now - startTimeout, 0.501)

        // 4) Bounded BFS only accepts non-empty AXWebArea (rejects 4-level empty AXWebArea & pure AXToolbar->AXButton).
        final class FakeAX {
            let role: String
            let children: [FakeAX]
            init(_ role: String, _ children: [FakeAX] = []) { self.role = role; self.children = children }
        }
        let emptyDeepWebArea = FakeAX("AXWindow", [FakeAX("AXGroup", [FakeAX("AXGroup", [FakeAX("AXWebArea", [])])])])
        let toolbarOnly = FakeAX("AXWindow", [FakeAX("AXToolbar", [FakeAX("AXButton", [])])])
        let populatedDeepWebArea = FakeAX("AXWindow", [FakeAX("AXGroup", [FakeAX("AXGroup", [FakeAX("AXWebArea", [FakeAX("AXGroup", [])])])])])
        XCTAssertFalse(ChromiumAccessibilityActivation.isWebTreeReady(root: emptyDeepWebArea, role: \.role, children: \.children))
        XCTAssertFalse(ChromiumAccessibilityActivation.isWebTreeReady(root: toolbarOnly, role: \.role, children: \.children))
        XCTAssertTrue(ChromiumAccessibilityActivation.isWebTreeReady(root: populatedDeepWebArea, role: \.role, children: \.children))

        // 5) Single-source waitForResolvedWebTreeReady obeys main > focused > first and returns the exact resolved window.
        struct FakeWindow: Equatable {
            let id: String
            let title: String
            let isMain: Bool
            let isFocused: Bool
            let readyAt: CFTimeInterval
            func root(at t: CFTimeInterval) -> FakeAX {
                FakeAX("AXWindow", [FakeAX("AXWebArea", t >= readyAt ? [FakeAX("AXButton")] : [])])
            }
        }
        func resolve(_ windows: [FakeWindow], titleSubstring: String?) -> FakeWindow? {
            let filtered = titleSubstring.map { needle in
                windows.filter { $0.title.localizedCaseInsensitiveContains(needle) }
            } ?? windows
            return filtered.first(where: \.isMain) ?? filtered.first(where: \.isFocused) ?? filtered.first
        }

        // 5a) Shared title substring: [Report A (ready at 0), Report B (main+focused, ready at 50ms)] -> waits 50ms and returns Report B.
        var tA: CFTimeInterval = 0
        let sharedWindows = [
            FakeWindow(id: "A", title: "Report A", isMain: false, isFocused: false, readyAt: 0),
            FakeWindow(id: "B", title: "Report B", isMain: true, isFocused: true, readyAt: 0.05),
        ]
        let resA = ChromiumAccessibilityActivation.waitForResolvedWebTreeReady(
            resolveWindow: { resolve(sharedWindows, titleSubstring: "Report") },
            rootNode: { $0.root(at: tA) }, role: \.role, children: \.children,
            pumpSlice: { tA += $0 }, now: { tA }
        )
        XCTAssertEqual(resA?.id, "B")
        XCTAssertEqual(tA, 0.05, accuracy: 0.001)

        // 5b) Untitled: focused window A (ready at 0) vs main window B (ready at 50ms) -> main wins, waits 50ms and returns B.
        var tB: CFTimeInterval = 0
        let untitledWindows = [
            FakeWindow(id: "A", title: "Doc A", isMain: false, isFocused: true, readyAt: 0),
            FakeWindow(id: "B", title: "Doc B", isMain: true, isFocused: false, readyAt: 0.05),
        ]
        let resB = ChromiumAccessibilityActivation.waitForResolvedWebTreeReady(
            resolveWindow: { resolve(untitledWindows, titleSubstring: nil) },
            rootNode: { $0.root(at: tB) }, role: \.role, children: \.children,
            pumpSlice: { tB += $0 }, now: { tB }
        )
        XCTAssertEqual(resB?.id, "B")
        XCTAssertEqual(tB, 0.05, accuracy: 0.001)

        // 5c) Unique match already ready -> returns target at 0ms.
        var tC: CFTimeInterval = 0
        let readyWindows = [FakeWindow(id: "B", title: "Report B", isMain: true, isFocused: true, readyAt: 0)]
        let resC = ChromiumAccessibilityActivation.waitForResolvedWebTreeReady(
            resolveWindow: { resolve(readyWindows, titleSubstring: "Report B") },
            rootNode: { $0.root(at: tC) }, role: \.role, children: \.children,
            pumpSlice: { tC += $0 }, now: { tC }
        )
        XCTAssertEqual(resC?.id, "B")
        XCTAssertEqual(tC, 0, accuracy: 0.0001)

        // 5d) Unresolvable window (resolveWindow returns nil) -> never early-returns, waits up to 0.5s cap and returns nil.
        var tD: CFTimeInterval = 0
        let resD: FakeWindow? = ChromiumAccessibilityActivation.waitForResolvedWebTreeReady(
            resolveWindow: { nil },
            rootNode: { $0.root(at: tD) }, role: \.role, children: \.children,
            pumpSlice: { tD += $0 }, now: { tD }
        )
        XCTAssertNil(resD)
        XCTAssertEqual(tD, 0.5, accuracy: 0.001)
    }

    func testPrimeClickChecksInterruptionBeforeMouseMoved() {
        struct TookOver: Error {}
        var postedEvents = 0
        let dispatcher = BackgroundMouseDispatcher(
            targetPID: 0,
            windowNumber: 0,
            windowLayer: 0,
            windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300),
            modifierFlags: [],
            interruption: { TookOver() },
            eventSink: { _ in postedEvents += 1 },
            pause: { _ in }
        )
        XCTAssertThrowsError(try dispatcher.primeClick(at: CGPoint(x: 50, y: 50)))
        XCTAssertEqual(postedEvents, 0)
    }

    func testStateFormatterBudgetCapsLargeTreePreservesIndicesAndSupportsForceFull() throws {
        let app = NSRunningApplication.current
        let rootEl = AXUIElementCreateApplication(app.processIdentifier)
        let winFrame = CGRect(x: 0, y: 0, width: 1200, height: 800)

        var nodes: [RuntimeAXNode] = [
            RuntimeAXNode(
                index: 0, depth: 0, element: rootEl, role: kAXWindowRole as String, subrole: "",
                title: "Spotify", value: nil, help: "", identifier: "", url: nil,
                enabled: true, selected: nil, expanded: nil, focused: nil,
                frame: winFrame, actions: [], isValueSettable: false, valueTypeDescription: nil
            ),
        ]
        // Add 1,200 nodes: mix of empty AXGroup noise, offscreen items, in-viewport buttons, and a deep focused search field.
        for i in 1 ... 1200 {
            let isFocused = (i == 950)
            let isAncestor = (i == 949)
            let isNoise = (!isFocused && !isAncestor && i % 3 == 0)
            let isOffscreen = (!isFocused && !isAncestor && !isNoise && i % 2 == 0)
            let role = isFocused ? "AXSearchField" : (isNoise || isAncestor ? "AXGroup" : "AXButton")
            let title = isNoise ? "" : (isAncestor ? "Search Container" : (isFocused ? "Search Spotify" : "Track Item Button \(i) with a descriptive label"))
            let frame = isOffscreen ? CGRect(x: 0, y: 2000 + CGFloat(i), width: 200, height: 30) : CGRect(x: 20, y: CGFloat((i % 20) * 30), width: 200, height: 24)
            let depth = isFocused ? 2 : 1
            nodes.append(RuntimeAXNode(
                index: i, depth: depth, element: rootEl, role: role, subrole: "",
                title: title, value: isFocused ? "jazz" : nil, help: "", identifier: isNoise ? "" : "id-\(i)",
                url: nil, enabled: true, selected: nil, expanded: nil, focused: isFocused ? true : nil,
                frame: frame, actions: isNoise ? [] : ["AXPress"], isValueSettable: isFocused, valueTypeDescription: nil
            ))
        }

        let snapshot = RuntimeAppSnapshot(
            app: app, appElement: rootEl, windowElement: rootEl,
            windowID: 42, windowLayer: 0, windowTitle: "Spotify", windowFrame: winFrame,
            nodes: nodes, focusedElementIndex: 950, selectedText: "jazz",
            screenshotURL: nil, screenshotSize: nil, fingerprint: "fp-large"
        )

        let compact = ComputerUseStateFormatter.format(snapshot: snapshot)
        let jsonData = try JSONSerialization.data(withJSONObject: ["content": compact])
        XCTAssertLessThan(jsonData.count, 15_000)
        XCTAssertTrue(compact.contains("full=true"))
        XCTAssertTrue(compact.contains("950 search field"))
        XCTAssertTrue(compact.contains("949 group Search Container"))
        XCTAssertTrue(compact.contains("The focused UI element is 950 search field."))
        XCTAssertTrue(compact.contains("Selected text:"))

        // 130k selectedText and 50k focused value are bounded so JSON envelope stays < 15k chars.
        var hugeNodes = nodes
        let fn = hugeNodes[950]
        hugeNodes[950] = RuntimeAXNode(
            index: fn.index, depth: fn.depth, element: fn.element, role: fn.role, subrole: fn.subrole,
            title: fn.title, value: String(repeating: "v", count: 50_000), help: fn.help,
            identifier: fn.identifier, url: fn.url, enabled: fn.enabled, selected: fn.selected,
            expanded: fn.expanded, focused: fn.focused, frame: fn.frame, actions: fn.actions,
            isValueSettable: fn.isValueSettable, valueTypeDescription: fn.valueTypeDescription
        )
        let hugeSnapshot = RuntimeAppSnapshot(
            app: app, appElement: rootEl, windowElement: rootEl,
            windowID: 42, windowLayer: 0, windowTitle: "Spotify", windowFrame: winFrame,
            nodes: hugeNodes, focusedElementIndex: 950, selectedText: String(repeating: "s", count: 130_000),
            screenshotURL: nil, screenshotSize: nil, fingerprint: "fp-huge"
        )
        let hugeCompact = ComputerUseStateFormatter.format(snapshot: hugeSnapshot)
        let hugeJson = try JSONSerialization.data(withJSONObject: ["content": hugeCompact])
        XCTAssertLessThan(hugeJson.count, 15_000)
        XCTAssertTrue(hugeCompact.contains("950 search field"))
        XCTAssertTrue(hugeCompact.contains("… [truncated]"))

        // Every emitted element line's index must resolve in snapshot.node(index:).
        let lineRegex = try NSRegularExpression(pattern: #"^[ \t]*(\d+) (.+)$"#)
        var verifiedIndices = 0
        for rawLine in compact.split(separator: "\n") {
            let line = String(rawLine)
            guard let match = lineRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let idxRange = Range(match.range(at: 1), in: line),
                  let idx = Int(line[idxRange])
            else { continue }
            let resolved = try snapshot.node(index: idx)
            XCTAssertEqual(resolved.index, idx)
            verifiedIndices += 1
        }
        XCTAssertGreaterThan(verifiedIndices, 20)

        // forceFull (maxChars: nil) emits the full >1,200-node tree without omission.
        let full = ComputerUseStateFormatter.format(snapshot: snapshot, maxChars: nil)
        XCTAssertGreaterThan(full.count, 40_000)
        XCTAssertFalse(full.contains("pass full=true"))

        // formatDiff also respects the 14k budget when a large number of nodes change.
        var modifiedNodes = nodes
        for i in 1 ... 400 {
            let n = modifiedNodes[i]
            modifiedNodes[i] = RuntimeAXNode(
                index: n.index, depth: n.depth, element: n.element, role: n.role, subrole: n.subrole,
                title: "Updated \(n.title) \(String(repeating: "x", count: 40))", value: n.value, help: n.help,
                identifier: n.identifier, url: n.url, enabled: n.enabled, selected: n.selected,
                expanded: n.expanded, focused: n.focused, frame: n.frame, actions: n.actions,
                isValueSettable: n.isValueSettable, valueTypeDescription: n.valueTypeDescription
            )
        }
        let updated = RuntimeAppSnapshot(
            app: app, appElement: rootEl, windowElement: rootEl,
            windowID: 42, windowLayer: 0, windowTitle: "Spotify", windowFrame: winFrame,
            nodes: modifiedNodes, focusedElementIndex: 950, selectedText: nil,
            screenshotURL: nil, screenshotSize: nil, fingerprint: "fp-large-2"
        )
        let diff = try XCTUnwrap(ComputerUseStateFormatter.formatDiff(previous: snapshot, previousID: "s1", current: updated))
        let diffJson = try JSONSerialization.data(withJSONObject: ["content": diff])
        XCTAssertLessThan(diffJson.count, 15_000)
        XCTAssertTrue(diff.contains("full=true"))

        // When diff lines exist but budget is too tight to keep any, must NOT claim "(no accessibility tree changes)".
        let tightDiff = try XCTUnwrap(ComputerUseStateFormatter.formatDiff(previous: snapshot, previousID: "s1", current: updated, maxChars: 200))
        XCTAssertFalse(tightDiff.contains("(no accessibility tree changes)"))
        XCTAssertTrue(tightDiff.contains("diff lines omitted"))

        // Double-layer JSON encoding ({content: JSON.stringify({result: formatted + help})}) stays < 15,500 chars:
        // Case A: 736 nodes (Window + 2 AXGroup + 733 "Save" buttons) + 4,800-char default macOS Help.
        // Case B: 736 nodes (Window + 14 nested AXGroup + 721 "Save" buttons) + 1,450-char physical Help.
        func doubleJsonLength(_ payload: String) throws -> Int {
            let inner = try JSONSerialization.data(withJSONObject: ["result": payload])
            let innerStr = try XCTUnwrap(String(data: inner, encoding: .utf8))
            let outer = try JSONSerialization.data(withJSONObject: ["content": innerStr])
            return outer.count
        }
        func buildNestedSaveSnapshot(groupDepth: Int) -> RuntimeAppSnapshot {
            var list: [RuntimeAXNode] = [
                RuntimeAXNode(
                    index: 0, depth: 0, element: rootEl, role: kAXWindowRole as String, subrole: "",
                    title: "App", value: nil, help: "", identifier: "", url: nil,
                    enabled: true, selected: nil, expanded: nil, focused: nil,
                    frame: winFrame, actions: [], isValueSettable: false, valueTypeDescription: nil
                ),
            ]
            for d in 1 ... groupDepth {
                list.append(RuntimeAXNode(
                    index: d, depth: d, element: rootEl, role: "AXGroup", subrole: "",
                    title: "", value: nil, help: "", identifier: "", url: nil,
                    enabled: true, selected: nil, expanded: nil, focused: nil,
                    frame: winFrame, actions: [], isValueSettable: false, valueTypeDescription: nil
                ))
            }
            for i in (groupDepth + 1) ..< 736 {
                list.append(RuntimeAXNode(
                    index: i, depth: groupDepth + 1, element: rootEl, role: "AXButton", subrole: "",
                    title: "Save", value: nil, help: "", identifier: "", url: nil,
                    enabled: true, selected: nil, expanded: nil, focused: nil,
                    frame: CGRect(x: 10, y: 10, width: 80, height: 24), actions: ["AXPress"],
                    isValueSettable: false, valueTypeDescription: nil
                ))
            }
            return RuntimeAppSnapshot(
                app: app, appElement: rootEl, windowElement: rootEl,
                windowID: 42, windowLayer: 0, windowTitle: "App", windowFrame: winFrame,
                nodes: list, focusedElementIndex: nil, selectedText: nil,
                screenshotURL: nil, screenshotSize: nil, fingerprint: "fp-nested-\(groupDepth)"
            )
        }
        let caseADump = ComputerUseStateFormatter.format(snapshot: buildNestedSaveSnapshot(groupDepth: 2))
        XCTAssertLessThan(try doubleJsonLength(caseADump + "\n" + String(repeating: "h", count: 4_800)), 15_500)
        let caseBDump = ComputerUseStateFormatter.format(snapshot: buildNestedSaveSnapshot(groupDepth: 14))
        XCTAssertLessThan(try doubleJsonLength(caseBDump + "\n" + String(repeating: "h", count: 1_450)), 15_500)

        // Long-text edit beyond 240-char truncation still emits a ~ diff line instead of "(no accessibility tree changes)".
        let prefix240 = String(repeating: "a", count: 240)
        func makeTextSnapshot(value: String) -> RuntimeAppSnapshot {
            var items: [RuntimeAXNode] = [
                RuntimeAXNode(
                    index: 0, depth: 0, element: rootEl, role: kAXWindowRole as String, subrole: "",
                    title: "Editor", value: nil, help: "", identifier: "", url: nil,
                    enabled: true, selected: nil, expanded: nil, focused: nil,
                    frame: winFrame, actions: [], isValueSettable: false, valueTypeDescription: nil
                ),
            ]
            for i in 1 ... 18 {
                items.append(RuntimeAXNode(
                    index: i, depth: 1, element: rootEl, role: "AXButton", subrole: "",
                    title: "Btn \(i)", value: nil, help: "", identifier: "", url: nil,
                    enabled: true, selected: nil, expanded: nil, focused: nil,
                    frame: CGRect(x: 10, y: 10, width: 60, height: 20), actions: ["AXPress"],
                    isValueSettable: false, valueTypeDescription: nil
                ))
            }
            items.append(RuntimeAXNode(
                index: 19, depth: 1, element: rootEl, role: "AXTextArea", subrole: "",
                title: "Body", value: value, help: "", identifier: "body", url: nil,
                enabled: true, selected: nil, expanded: nil, focused: true,
                frame: winFrame, actions: [], isValueSettable: true, valueTypeDescription: nil
            ))
            return RuntimeAppSnapshot(
                app: app, appElement: rootEl, windowElement: rootEl,
                windowID: 42, windowLayer: 0, windowTitle: "Editor", windowFrame: winFrame,
                nodes: items, focusedElementIndex: 19, selectedText: nil,
                screenshotURL: nil, screenshotSize: nil, fingerprint: "fp-txt-\(value.count)"
            )
        }
        let editDiff = try XCTUnwrap(ComputerUseStateFormatter.formatDiff(
            previous: makeTextSnapshot(value: prefix240 + "x"),
            previousID: "s-prev",
            current: makeTextSnapshot(value: prefix240 + "xy")
        ))
        XCTAssertTrue(editDiff.contains("19 unchanged"))
        XCTAssertTrue(editDiff.contains("~  19 text area"))
        XCTAssertTrue(editDiff.contains("[edited beyond truncation]"))
        XCTAssertFalse(editDiff.contains("(no accessibility tree changes)"))
    }

    func testCompactFormattingStripsChromiumNoiseCapsIndentAndExpandsNoHelpBudget() throws {
        let app = NSRunningApplication.current
        let rootEl = AXUIElementCreateApplication(app.processIdentifier)
        let winFrame = CGRect(x: 0, y: 0, width: 1280, height: 840)

        var nodes: [RuntimeAXNode] = [
            RuntimeAXNode(
                index: 0, depth: 0, element: rootEl, role: kAXWindowRole as String, subrole: "",
                title: "Slack - #general", value: nil, help: "", identifier: "", url: nil,
                enabled: true, selected: nil, expanded: nil, focused: nil,
                frame: winFrame, actions: [], isValueSettable: false, valueTypeDescription: nil
            ),
        ]
        // Simulate a 630-node Slack/Chromium DOM at depths 9..14 with Show Menu + Scroll To Visible on every node.
        for i in 1 ..< 630 {
            let depth = 9 + (i % 6)
            let actions = (i == 5)
                ? ["AXPress", "AXShowMenu", "AXScrollToVisible", "AXConfirm"]
                : ["AXPress", "AXShowMenu", "AXScrollToVisible"]
            nodes.append(RuntimeAXNode(
                index: i, depth: depth, element: rootEl, role: "AXButton", subrole: "",
                title: "Msg \(i)", value: nil, help: "", identifier: "", url: nil,
                enabled: true, selected: nil, expanded: nil, focused: nil,
                frame: CGRect(x: 40, y: CGFloat((i % 25) * 30), width: 320, height: 26),
                actions: actions, isValueSettable: false, valueTypeDescription: nil
            ))
        }
        let snapshot = RuntimeAppSnapshot(
            app: app, appElement: rootEl, windowElement: rootEl,
            windowID: 99, windowLayer: 0, windowTitle: "Slack - #general", windowFrame: winFrame,
            nodes: nodes, focusedElementIndex: nil, selectedText: nil,
            screenshotURL: nil, screenshotSize: nil, fingerprint: "fp-slack"
        )
        let metadata = ComputerUseSnapshotMetadata(
            id: "snap-slack-1",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            appName: "Slack",
            bundleID: "com.tinyspeck.slackmacgap",
            pid: app.processIdentifier,
            windowTitle: "Slack - #general",
            windowID: 99,
            windowFrame: CGRectCodable(winFrame),
            screenshotPath: "/tmp/capture-slack-123456.jpg",
            screenshotSize: CGSizeCodable(CGSize(width: 1280, height: 840)),
            fingerprint: "fp-slack",
            nodeSignatures: []
        )

        func doubleJsonLength(_ payload: String) throws -> Int {
            let inner = try JSONSerialization.data(withJSONObject: ["result": payload])
            let innerStr = try XCTUnwrap(String(data: inner, encoding: .utf8))
            let outer = try JSONSerialization.data(withJSONObject: ["content": innerStr])
            return outer.count
        }

        let withHelpOut = ComputerUseCore.formattedState(snapshot: snapshot, metadata: metadata, includeHelp: true).text
        let noHelpOut = ComputerUseCore.formattedState(snapshot: snapshot, metadata: metadata, includeHelp: false).text
        let fullOut = ComputerUseCore.formattedState(snapshot: snapshot, metadata: metadata, forceFull: true).text

        // Non-full mode uses <= 8 spaces (no tabs), strips Show Menu / Scroll To Visible, keeps Confirm.
        XCTAssertFalse(noHelpOut.contains("\t"))
        XCTAssertFalse(noHelpOut.contains("Show Menu"))
        XCTAssertFalse(noHelpOut.contains("Scroll To Visible"))
        XCTAssertTrue(noHelpOut.contains("        5 button Msg 5, Secondary Actions: Confirm"))
        XCTAssertFalse(noHelpOut.contains("         ")) // never > 8 leading spaces

        // Full mode preserves tabs and raw secondary actions.
        XCTAssertTrue(fullOut.contains("\t\t\t\t\t\t\t\t\t"))
        XCTAssertTrue(fullOut.contains("Show Menu, Scroll To Visible"))

        // No-help dynamic budget packs significantly more nodes (>= 350) while double-JSON stays < 15,800 < 16,000.
        let lineRegex = try NSRegularExpression(pattern: #"^ {0,8}(\d+) button "#)
        func countButtons(_ text: String) -> Int {
            text.split(separator: "\n").reduce(0) { n, raw in
                let line = String(raw)
                return n + (lineRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil ? 1 : 0)
            }
        }
        let withHelpCount = countButtons(withHelpOut)
        let noHelpCount = countButtons(noHelpOut)
        XCTAssertGreaterThan(noHelpCount, withHelpCount)
        XCTAssertGreaterThanOrEqual(noHelpCount, 350)
        XCTAssertLessThan(try doubleJsonLength(noHelpOut), 15_800)
        XCTAssertLessThan(try doubleJsonLength(withHelpOut + "\n" + String(repeating: "h", count: 4_800)), 16_000)

        // Compact diff ignores changes solely in stripped Chromium noise actions (Show Menu / Scroll To Visible).
        var noiseOnlyNodes = nodes
        for i in 1 ..< 25 {
            let n = noiseOnlyNodes[i]
            noiseOnlyNodes[i] = RuntimeAXNode(
                index: n.index, depth: n.depth, element: n.element, role: n.role, subrole: n.subrole,
                title: n.title, value: n.value, help: n.help, identifier: n.identifier, url: n.url,
                enabled: n.enabled, selected: n.selected, expanded: n.expanded, focused: n.focused,
                frame: n.frame, actions: i == 5 ? ["AXPress", "AXConfirm"] : ["AXPress"],
                isValueSettable: n.isValueSettable, valueTypeDescription: n.valueTypeDescription
            )
        }
        let noiseUpdated = RuntimeAppSnapshot(
            app: app, appElement: rootEl, windowElement: rootEl,
            windowID: 99, windowLayer: 0, windowTitle: "Slack - #general", windowFrame: winFrame,
            nodes: noiseOnlyNodes, focusedElementIndex: nil, selectedText: nil,
            screenshotURL: nil, screenshotSize: nil, fingerprint: "fp-slack-noise"
        )
        let noiseDiff = try XCTUnwrap(ComputerUseStateFormatter.formatDiff(
            previous: snapshot, previousID: "snap-slack-1", current: noiseUpdated
        ))
        XCTAssertTrue(noiseDiff.contains("(no accessibility tree changes)"))
        XCTAssertFalse(noiseDiff.contains("[edited beyond truncation]"))
    }

    func testAXRoleSkipListsPreserveNativeSettableScrollBar() {
        XCTAssertTrue(ComputerUseCore.shouldQueryValueSettable(forRole: "AXScrollBar", enabled: true))
        XCTAssertTrue(ComputerUseCore.shouldQueryActions(forRole: "AXScrollBar"))
        XCTAssertFalse(ComputerUseCore.shouldQueryValueSettable(forRole: "AXStaticText", enabled: true))
        XCTAssertFalse(ComputerUseCore.shouldQueryActions(forRole: "AXImage"))
    }
}
