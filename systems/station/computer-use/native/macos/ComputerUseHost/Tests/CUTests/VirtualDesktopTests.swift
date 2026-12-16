import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import QuartzCore
import Testing
@testable import CUBackground
@testable import CUShared

struct VirtualDesktopTests {
    @Test
    func notchPanelFrameCentersAndFlushesToTopEdge() {
        let anchor = NotchAnchorMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            hasHardwareNotch: true,
            notchWidth: 188,
            notchHeight: 32
        )
        let expanded = NotchDimensions.target(for: .expanded, anchor: anchor)
        let frame = NotchDimensions.panelFrame(for: anchor, shadowPadding: 20)

        #expect(abs(frame.midX - anchor.screenFrame.midX) <= 1.0)
        #expect(abs(frame.maxY - anchor.screenFrame.maxY) <= 1.0)
        // Minimal card: far narrower than the old 624pt three-row island.
        #expect((460...510).contains(expanded.totalWidth))
        #expect(expanded.topContentInset == anchor.notchHeight)
    }

    @Test
    func compactNotchIsMinimalAndFlushWithNotchAndMenuBar() {
        let notched = NotchDimensions.target(for: .compact, anchor: Self.notchedAnchor)
        #expect(notched.topContentInset == 0)
        #expect(notched.bodyHeight == Self.notchedAnchor.notchHeight)
        #expect(notched.bodyWidth == Self.notchedAnchor.notchWidth + NotchCompactLayout.notchedWingWidth * 2)
        #expect(NotchCompactLayout.previewCornerRadius == notched.bottomCornerRadius - NotchCompactLayout.edgeInset)
        #expect(abs(NotchCompactLayout.previewSize.width / NotchCompactLayout.previewSize.height - 1440.0 / 900.0) < 0.01)

        let plainAnchor = NotchAnchorMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            hasHardwareNotch: false,
            notchWidth: 200,
            notchHeight: 28
        )
        let plain = NotchDimensions.target(for: .compact, anchor: plainAnchor)
        #expect(plain.topContentInset == 0)
        #expect(plain.bodyHeight == NotchCompactLayout.minNonNotchedHeight)
        #expect(plain.bodyWidth == NotchCompactLayout.nonNotchedBodyWidth)

        // Compact silhouette stays flush with the menu bar / notch so transparent padding below passes clicks through.
        let compactRect = NotchDimensions.islandScreenRect(for: .compact, anchor: plainAnchor)
        let expandedRect = NotchDimensions.islandScreenRect(for: .expanded, anchor: plainAnchor)
        #expect(compactRect.height < expandedRect.height)
        #expect(compactRect.maxY == plainAnchor.screenFrame.maxY)
        // A point 20pt below the compact bar must be outside its hit rect.
        #expect(!compactRect.contains(CGPoint(x: plainAnchor.screenFrame.midX, y: compactRect.minY - 20)))
    }

    @Test @MainActor
    func notchCompactHoverFeedbackAndClickExpandCollapseMatchCommaNotch() {
        let vm = NotchViewModel(
            anchor: Self.notchedAnchor,
            stream: VirtualDesktopStream(),
            taskTitle: "Check build"
        )
        vm.setPresentationState(.compact, animated: false)

        let compactRect = NotchDimensions.islandScreenRect(for: .compact, anchor: Self.notchedAnchor)
        let insideCompact = CGPoint(x: compactRect.midX, y: compactRect.midY)
        let topEdgePoint = CGPoint(x: compactRect.midX, y: Self.notchedAnchor.screenFrame.maxY)
        let belowCompact = CGPoint(x: compactRect.midX, y: compactRect.minY - 24)

        // Hovering compact notch (including slammed against screen top edge) triggers tactile hover feedback.
        vm.handleMouseMoved(at: topEdgePoint)
        #expect(vm.isCompactHovered)
        #expect(vm.presentationState == .compact)
        #expect(vm.containsInteractivePoint(topEdgePoint))
        #expect(!vm.containsInteractivePoint(belowCompact))

        // Leaving compact notch clears hover feedback.
        vm.handleMouseMoved(at: belowCompact)
        #expect(!vm.isCompactHovered)

        // Clicking compact notch expands immediately and clears compact hover.
        vm.handleMouseMoved(at: insideCompact)
        #expect(vm.isCompactHovered)
        vm.handleMouseDown(at: insideCompact)
        #expect(vm.presentationState == .expanded)
        #expect(!vm.isCompactHovered)

        // Clicking inside expanded body (below the top notch band) keeps the island open for controls.
        let expandedRect = NotchDimensions.islandScreenRect(for: .expanded, anchor: Self.notchedAnchor)
        let expandedBodyPoint = CGPoint(x: expandedRect.midX, y: expandedRect.minY + 24)
        vm.handleMouseDown(at: expandedBodyPoint)
        #expect(vm.presentationState == .expanded)

        // Clicking the top notch band while expanded collapses back to compact.
        vm.handleMouseDown(at: insideCompact)
        #expect(vm.presentationState == .compact)

        // Clicking outside while expanded also collapses back to compact.
        vm.handleMouseDown(at: insideCompact)
        #expect(vm.presentationState == .expanded)
        vm.handleMouseDown(at: CGPoint(x: expandedRect.midX, y: expandedRect.minY - 40))
        #expect(vm.presentationState == .compact)
    }

    @Test
    func expandedNotchPreviewIsConcentricWithIslandAndClearsTheNotch() {
        let anchor = NotchAnchorMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            hasHardwareNotch: true,
            notchWidth: 188,
            notchHeight: 32
        )
        let body = NotchDimensions.target(for: .expanded, anchor: anchor)
        let preview = NotchExpandedLayout.previewFrame(in: body)
        let details = NotchExpandedLayout.detailsFrame(in: body)

        // Equal inset on the left wall and the bottom edge, and corner radii that
        // share a center, so the preview corner nests inside the island corner.
        #expect(preview.minX == body.bodyHeight - preview.maxY)
        #expect(NotchExpandedLayout.previewCornerRadius == body.bottomCornerRadius - preview.minX)
        #expect(abs(preview.width / preview.height - 1440.0 / 900.0) < 0.01)
        // Content starts below the hardware notch with breathing room.
        #expect(preview.minY > anchor.notchHeight)
        #expect(details.minX > preview.maxX)
        #expect(details.maxX < body.bodyWidth)
        // Title + status hang from the preview's top, the action row sits on
        // its bottom edge: the column spans exactly the preview's height.
        #expect(details.minY == preview.minY)
        #expect(details.maxY == preview.maxY)
        #expect(details.height >= 18 + 7 + 18 + NotchExpandedLayout.actionRowHeight + 8)
        #expect(details.width >= 260)
    }

    @Test
    func notchEntranceGrowsFromNotchWithoutOvershootAndSettlesExpanded() {
        let anchor = NotchAnchorMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            hasHardwareNotch: false,
            notchWidth: 200,
            notchHeight: 24
        )
        let hidden = NotchDimensions.target(for: .hidden, anchor: anchor)
        let expanded = NotchDimensions.target(for: .expanded, anchor: anchor)

        let s0 = NotchEntranceSample.sample(elapsed: 0.0, anchor: anchor)
        #expect(s0.width == hidden.bodyWidth)
        #expect(s0.height == hidden.bodyHeight)
        #expect(s0.previewOpacity == 0)
        #expect(s0.detailsOpacity == 0)
        #expect(!s0.isSettled)

        // Critically damped: every frame grows monotonically and never passes the target.
        var previous = s0
        var t = 1.0 / 60.0
        while t < NotchEntranceSample.totalDuration {
            let s = NotchEntranceSample.sample(elapsed: t, anchor: anchor)
            #expect(s.width >= previous.width)
            #expect(s.height >= previous.height)
            #expect(s.width <= expanded.bodyWidth)
            #expect(s.height <= expanded.bodyHeight)
            #expect(s.bottomCornerRadius <= expanded.bottomCornerRadius)
            // Preview and details ride opposite walls; once text is visible the
            // body is close enough to full width that they never overlap.
            if s.detailsOpacity > 0 {
                #expect(expanded.bodyWidth - s.width <= NotchExpandedLayout.previewToDetailsGap)
            }
            previous = s
            t += 1.0 / 60.0
        }

        let sMid = NotchEntranceSample.sample(elapsed: 0.30, anchor: anchor)
        #expect(sMid.width > hidden.bodyWidth)
        #expect(sMid.height > hidden.bodyHeight)
        #expect(sMid.previewOpacity > 0)

        let sEnd = NotchEntranceSample.sample(elapsed: NotchEntranceSample.totalDuration, anchor: anchor)
        #expect(sEnd.isSettled)
        #expect(sEnd.width == expanded.bodyWidth)
        #expect(sEnd.height == expanded.bodyHeight)
        #expect(sEnd.previewOpacity == 1.0)
        #expect(sEnd.detailsOpacity == 1.0)
        #expect(sEnd.detailsOffsetY == 0)
    }

    @Test
    func virtualDesktopLayoutCentersAndClampsWindowsWithinBounds() {
        let displayBounds = CGRect(x: 1440, y: 900, width: 1440, height: 900)

        let normal = VirtualDesktopLayout.targetFrame(
            for: CGSize(width: 900, height: 620),
            in: displayBounds,
            windowIndex: 0
        )
        #expect(normal.width == 900)
        #expect(normal.height == 620)
        #expect(displayBounds.contains(normal))
        #expect(normal.minY >= displayBounds.minY + VirtualDesktopLayout.menuBarReserve)

        let oversized = VirtualDesktopLayout.targetFrame(
            for: CGSize(width: 2400, height: 1600),
            in: displayBounds,
            windowIndex: 0
        )
        #expect(oversized.width <= displayBounds.width - VirtualDesktopLayout.outerMargin * 2)
        #expect(oversized.height <= displayBounds.height - VirtualDesktopLayout.menuBarReserve - VirtualDesktopLayout.outerMargin * 2)
        #expect(displayBounds.contains(oversized))
    }

    @Test
    func virtualDesktopRecoverySnapshotRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cu-vd-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("snapshot.json")

        let record = MigratedWindowRecord(
            pid: 4242,
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowID: 99,
            windowTitle: "Draft.txt",
            originX: 120,
            originY: 80,
            width: 840,
            height: 600
        )
        let snapshot = VirtualDesktopSnapshot(virtualDisplayID: 9, windows: [record])
        try VirtualDesktopRecovery.writeSnapshot(snapshot, to: fileURL)

        #expect(VirtualDesktopRecovery.hasSnapshot(at: fileURL))
        let loaded = try VirtualDesktopRecovery.loadSnapshot(from: fileURL)
        #expect(loaded.virtualDisplayID == 9)
        #expect(loaded.windows == [record])

        VirtualDesktopRecovery.discardSnapshot(at: fileURL)
        #expect(!VirtualDesktopRecovery.hasSnapshot(at: fileURL))
    }

    @Test
    func streamCapturesThumbnailSizeUntilTheViewerAsksForFullPixels() {
        let points = CGSize(width: 1440, height: 900)
        let pixels = CGSize(width: 2880, height: 1800)
        #expect(VirtualDesktopStream.captureSize(pointSize: points, pixelSize: pixels, quality: .preview) == points)
        #expect(VirtualDesktopStream.captureSize(pointSize: points, pixelSize: pixels, quality: .full) == pixels)
    }

    @Test @MainActor
    func islandShowsOneLiveStatusLineFromRealSessionData() {
        let vm = NotchViewModel(anchor: Self.notchedAnchor, stream: VirtualDesktopStream())
        // Nothing passed yet: one honest default per line, no placeholder steps.
        #expect(vm.headline == NotchViewModel.defaultTitle)
        #expect(vm.statusLine == NotchViewModel.idleStatus)

        vm.recordStatus("Clicking “Run Preview” in Comma Studio", appName: "Comma Studio")
        #expect(vm.headline == "Comma Studio")
        #expect(vm.compactName == "Comma Studio")
        #expect(vm.statusLine == "Clicking “Run Preview” in Comma Studio")

        // A newer action or thinking replaces the line; multi-line thinking
        // collapses onto one line; blank input keeps the current line.
        vm.recordStatus("  Checking the build\n   output ")
        #expect(vm.statusLine == "Checking the build output")
        vm.recordStatus("   ")
        #expect(vm.statusLine == "Checking the build output")

        let titled = NotchViewModel(
            anchor: Self.notchedAnchor,
            stream: VirtualDesktopStream(),
            taskTitle: " Write an NSPanel component ",
            activeAppName: "Comma Studio"
        )
        #expect(titled.headline == "Write an NSPanel component")
        #expect(titled.compactName == "Comma Studio")
    }

    @Test @MainActor
    func stopCollapsesTheIslandOnceThenEndsTheSession() {
        var scheduled: [(delay: TimeInterval, cancelled: Bool, action: @MainActor () -> Void)] = []
        let vm = NotchViewModel(
            anchor: Self.notchedAnchor,
            stream: VirtualDesktopStream(),
            taskTitle: "Run build",
            scheduleAfter: { delay, action in
                let index = scheduled.count
                scheduled.append((delay: delay, cancelled: false, action: action))
                return { scheduled[index].cancelled = true }
            }
        )
        vm.setPresentationState(.expanded, animated: false)

        var stops = 0
        vm.onStop = { stops += 1 }

        vm.requestStop()
        vm.requestStop()
        vm.setPresentationState(.expanded, animated: false)

        #expect(vm.isStopping)
        #expect(vm.presentationState == .hidden)
        #expect(stops == 0)
        #expect(scheduled.count == 1)
        #expect(scheduled[0].delay == NotchViewModel.exitDuration)

        if !scheduled[0].cancelled {
            scheduled[0].action()
        }
        #expect(stops == 1)
    }

    @Test @MainActor
    func userStopEndsTheActiveSessionAndTellsTheAgentWhy() async throws {
        let registry = SessionRegistry()
        var made: [FakeRuntime] = []
        registry.registerBackground(factory: {
            let runtime = FakeRuntime()
            made.append(runtime)
            return runtime
        })
        _ = await registry.handle(session: SessionControl(op: .start))
        let runtime = try #require(made.first)

        // Only the active session's island can stop it.
        #expect(!registry.stopByUser(FakeRuntime()))
        #expect(registry.active === runtime)

        #expect(registry.stopByUser(runtime))
        #expect(runtime.deactivations == 1)
        #expect(registry.active == nil)
        #expect(registry.activeMode == nil)
        #expect(!registry.stopByUser(runtime))
        #expect(runtime.deactivations == 1)

        let next = await registry.handle(action: ["click", "--snapshot-id", "s1", "--element-index", "3"])
        #expect(!next.ok)
        #expect(next.error == SessionRegistry.stoppedByUserMessage)
        #expect(runtime.dispatches == 0)

        // A new start clears the reason.
        _ = await registry.handle(session: SessionControl(op: .start))
        #expect(!registry.stoppedByUser)
        #expect(made.count == 2)
    }

    @Test @MainActor
    func singleActiveSessionIsolatesConcurrentCallersBySessionID() async throws {
        let registry = SessionRegistry()
        var made: [FakeRuntime] = []
        registry.registerBackground(factory: {
            let runtime = FakeRuntime()
            made.append(runtime)
            return runtime
        })

        let startA = await registry.handle(session: SessionControl(
            op: .start,
            mode: .background,
            background: BackgroundStartArgs(apps: ["Keynote"], title: "Edit Keynote deck"),
            sessionId: "agent-a"
        ))
        #expect(startA.ok)
        let runtimeA = try #require(made.first)
        #expect(registry.activeSessionID == "agent-a")
        #expect(registry.activeTitle == "Edit Keynote deck")

        // Same caller starting twice gets the already-active error.
        let doubleStartA = await registry.handle(session: SessionControl(op: .start, sessionId: "agent-a"))
        #expect(!doubleStartA.ok)
        #expect(doubleStartA.error?.contains("already active") == true)

        // Another session starting gets a clear busy error naming the active task.
        let startB = await registry.handle(session: SessionControl(
            op: .start,
            background: BackgroundStartArgs(title: "Check email"),
            sessionId: "agent-b"
        ))
        #expect(!startB.ok)
        #expect(startB.error?.contains("busy") == true)
        #expect(startB.error?.contains("Edit Keynote deck") == true)
        #expect(registry.active === runtimeA)

        // Foreign callers (another session ID or nil) cannot dispatch actions, stop, or overwrite thinking.
        let foreignClick = await registry.handle(
            action: ["click", "--snapshot-id", "s1", "--element-index", "1"],
            sessionId: "agent-b"
        )
        #expect(!foreignClick.ok)
        #expect(foreignClick.error?.contains("Edit Keynote deck") == true)
        #expect(runtimeA.dispatches == 0)

        let untaggedClick = await registry.handle(
            action: ["click", "--snapshot-id", "s1", "--element-index", "1"],
            sessionId: nil
        )
        #expect(!untaggedClick.ok)
        #expect(runtimeA.dispatches == 0)

        registry.recordThinking("Foreign thinking must be ignored", sessionId: "agent-b")
        registry.recordThinking("Untagged thinking must be ignored", sessionId: nil)
        #expect(runtimeA.recordedThinking.isEmpty)

        registry.recordThinking("Exporting slides", sessionId: "agent-a")
        #expect(runtimeA.recordedThinking == ["Exporting slides"])

        let foreignStop = await registry.handle(session: SessionControl(op: .stop, sessionId: "agent-b"))
        #expect(!foreignStop.ok)
        #expect(foreignStop.error?.contains("Edit Keynote deck") == true)
        #expect(runtimeA.deactivations == 0)
        #expect(registry.active === runtimeA)

        // Status JSON reports busy, title, and ownership accurately for each caller.
        let statusAData = try #require(registry.sessionStatusJSON(for: "agent-a").data(using: .utf8))
        let statusA = try #require(JSONSerialization.jsonObject(with: statusAData) as? [String: Any])
        #expect(statusA["busy"] as? Bool == true)
        #expect(statusA["mode"] as? String == "background")
        #expect(statusA["title"] as? String == "Edit Keynote deck")
        #expect(statusA["owned_by_caller"] as? Bool == true)

        let statusBData = try #require(registry.sessionStatusJSON(for: "agent-b").data(using: .utf8))
        let statusB = try #require(JSONSerialization.jsonObject(with: statusBData) as? [String: Any])
        #expect(statusB["busy"] as? Bool == true)
        #expect(statusB["owned_by_caller"] as? Bool == false)

        // The owner can act and stop; afterwards another session can start cleanly.
        let ownClick = await registry.handle(
            action: ["click", "--snapshot-id", "s1", "--element-index", "1"],
            sessionId: "agent-a"
        )
        #expect(ownClick.ok)
        #expect(runtimeA.dispatches == 1)

        let stopA = await registry.handle(session: SessionControl(op: .stop, sessionId: "agent-a"))
        #expect(stopA.ok)
        #expect(runtimeA.deactivations == 1)
        #expect(registry.active == nil)
        #expect(registry.activeSessionID == nil)

        let startBAfter = await registry.handle(session: SessionControl(
            op: .start,
            background: BackgroundStartArgs(title: "Check email"),
            sessionId: "agent-b"
        ))
        #expect(startBAfter.ok)
        #expect(registry.activeSessionID == "agent-b")
        #expect(registry.activeTitle == "Check email")
        #expect(made.count == 2)
    }

    @Test @MainActor
    func userStopReasonTargetsOnlyTheStoppedSession() async throws {
        let registry = SessionRegistry()
        var made: [FakeRuntime] = []
        registry.registerBackground(factory: {
            let runtime = FakeRuntime()
            made.append(runtime)
            return runtime
        })

        _ = await registry.handle(session: SessionControl(op: .start, sessionId: "agent-a"))
        let runtimeA = try #require(made.first)
        #expect(registry.stopByUser(runtimeA))

        // Session A is told the user stopped its session.
        let nextA = await registry.handle(action: ["click", "--snapshot-id", "s1", "--element-index", "1"], sessionId: "agent-a")
        #expect(!nextA.ok)
        #expect(nextA.error == SessionRegistry.stoppedByUserMessage)

        // Session B (never started) gets the regular "no active session" error and can start cleanly.
        let nextB = await registry.handle(action: ["click", "--snapshot-id", "s1", "--element-index", "1"], sessionId: "agent-b")
        #expect(!nextB.ok)
        #expect(nextB.error == "no active session; run `start` first")

        let startB = await registry.handle(session: SessionControl(op: .start, sessionId: "agent-b"))
        #expect(startB.ok)
        #expect(!registry.stoppedByUser)
        #expect(registry.activeSessionID == "agent-b")
    }

    @Test @MainActor
    func computerUseNotchPreferenceControlsVirtualDesktopAndDefaultsOn() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cu-prefs-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("preferences.json")

        // Missing file defaults to enabled.
        #expect(ComputerUsePreferences.showInNotch(from: fileURL))
        #expect(BackgroundModeRuntime.shouldUseVirtualDesktop(explicit: nil, preferenceURL: fileURL))

        // Writing false disables virtual desktop + notch unless caller explicitly overrides.
        try ComputerUsePreferences.write(showInNotch: false, to: fileURL)
        #expect(!ComputerUsePreferences.showInNotch(from: fileURL))
        #expect(!BackgroundModeRuntime.shouldUseVirtualDesktop(explicit: nil, preferenceURL: fileURL))
        #expect(BackgroundModeRuntime.shouldUseVirtualDesktop(explicit: true, preferenceURL: fileURL))

        // Writing true re-enables it; explicit false still wins.
        try ComputerUsePreferences.write(showInNotch: true, to: fileURL)
        #expect(ComputerUsePreferences.showInNotch(from: fileURL))
        #expect(BackgroundModeRuntime.shouldUseVirtualDesktop(explicit: nil, preferenceURL: fileURL))
        #expect(!BackgroundModeRuntime.shouldUseVirtualDesktop(explicit: false, preferenceURL: fileURL))

        // Malformed file safely falls back to enabled.
        try Data("not-json".utf8).write(to: fileURL)
        #expect(ComputerUsePreferences.showInNotch(from: fileURL))
    }

    @Test
    func statusLineNamesTheRealTargetAndNeverLeaksPasswords() {
        let target = NotchActivityText.Target(appName: "Comma Studio", elements: [
            Self.element(role: "AXWindow", title: "PreviewDemo.swift"),
            Self.element(role: "AXButton", title: "Run Preview"),
            Self.element(role: "AXButton", title: ""),
            Self.element(role: "AXTextField", subrole: "AXSecureTextField", title: "Password"),
            Self.element(role: "AXTextField", title: "Search"),
        ])
        func line(_ command: ComputerUseCLICommand) -> String? {
            NotchActivityText.describe(command, target: target)
        }
        #expect(line(.click(snapshotID: "s", elementIndex: 1, x: nil, y: nil)) == "Clicking “Run Preview” in Comma Studio")
        #expect(line(.click(snapshotID: "s", elementIndex: 2, x: nil, y: nil)) == "Clicking the button in Comma Studio")
        #expect(line(.click(snapshotID: "s", elementIndex: nil, x: 10, y: 20)) == "Clicking in Comma Studio")
        #expect(line(.typeText(snapshotID: "s", text: "hunter2", elementIndex: 3)) == "Entering a password in Comma Studio")
        #expect(line(.setValue(snapshotID: "s", elementIndex: 3, value: "hunter2")) == "Entering a password in Comma Studio")
        // Without a known target field the typed text is not shown.
        #expect(line(.typeText(snapshotID: "s", text: "hunter2", elementIndex: nil)) == "Typing in Comma Studio")
        #expect(line(.typeText(snapshotID: "s", text: "NotchPanel component and more", elementIndex: 4))
            == "Typing “NotchPanel component an…” in Comma Studio")
        #expect(line(.scroll(snapshotID: "s", elementIndex: 0, direction: "down", pages: 1)) == "Scrolling down in Comma Studio")
        #expect(line(.permissions(.status)) == nil)
        #expect(NotchActivityText.describe(.getAppState(app: "Safari", windowTitle: nil), target: nil) == "Looking at Safari")
    }

    @Test
    func displayStyleDetectsDynamicIslandVsLegacyNotchAndExternalDisplay() {
        // External monitor never resolves to a notch or Dynamic Island even with non-zero safe area.
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: false,
                safeAreaTop: 32,
                screenWidth: 2560,
                rawCutoutWidth: 120,
                nativePixelSize: CGSize(width: 5120, height: 2880),
                hardwareModel: "Mac17,10"
            ) == .none
        )

        // Non-notched built-in display resolves to .none.
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 0,
                screenWidth: 1440,
                rawCutoutWidth: nil,
                nativePixelSize: CGSize(width: 2560, height: 1600),
                hardwareModel: "MacBookAir10,1"
            ) == .none
        )

        // Legacy 14" MacBook Pro at default Retina and at "Larger Text" scaling (1024pt logical width):
        // cutout ratio remains ~12.4% (>= 9.5%), so scaling never falsely triggers Dynamic Island.
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 32,
                screenWidth: 1512,
                rawCutoutWidth: 188,
                nativePixelSize: CGSize(width: 3024, height: 1964),
                hardwareModel: "Mac15,3"
            ) == .legacyNotch
        )
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 32,
                screenWidth: 1024,
                rawCutoutWidth: 127,
                nativePixelSize: CGSize(width: 3024, height: 1964),
                hardwareModel: "Mac15,3"
            ) == .legacyNotch
        )
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 37,
                screenWidth: 1728,
                rawCutoutWidth: 188,
                nativePixelSize: CGSize(width: 3456, height: 2234),
                hardwareModel: "Mac15,7"
            ) == .legacyNotch
        )

        // 2026 PROLED MacBook Pro models via hw.model, native resolution, or narrow cutout ratio.
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 38,
                screenWidth: 1512,
                rawCutoutWidth: 122,
                nativePixelSize: CGSize(width: 3024, height: 1986),
                hardwareModel: "Mac17,10"
            ) == .dynamicIsland
        )
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 38,
                screenWidth: 1736,
                rawCutoutWidth: 124,
                nativePixelSize: CGSize(width: 3472, height: 2266),
                hardwareModel: "Mac17,12"
            ) == .dynamicIsland
        )
        // Future Dynamic Island MacBook without a hardcoded model ID: detected by native panel or ratio.
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 38,
                screenWidth: 1512,
                rawCutoutWidth: 120,
                nativePixelSize: CGSize(width: 3024, height: 1986),
                hardwareModel: "Mac18,10"
            ) == .dynamicIsland
        )
        #expect(
            NotchAnchorMetrics.detectDisplayStyle(
                isBuiltIn: true,
                safeAreaTop: 38,
                screenWidth: 1600,
                rawCutoutWidth: 120,
                nativePixelSize: CGSize(width: 3200, height: 2100),
                hardwareModel: "Mac19,4"
            ) == .dynamicIsland
        )
    }

    @Test @MainActor
    func dynamicIslandFloatingCapsuleGeometryEntranceAndInteraction() {
        let anchor = Self.dynamicIslandAnchor
        #expect(anchor.displayStyle == .dynamicIsland)
        #expect(anchor.isFloatingCapsule)
        #expect(anchor.hasHardwareNotch)
        #expect(anchor.topMargin == NotchDynamicIslandLayout.topMargin)

        // Compact floating pill: zero ears, full semicircular radius, floats topMargin below top edge,
        // and stays flush with the menu bar safe area bottom.
        let compact = NotchDimensions.target(for: .compact, anchor: anchor)
        #expect(compact.earRadius == 0)
        #expect(compact.bottomCornerRadius == compact.bodyHeight / 2)
        #expect(compact.bodyHeight == anchor.notchHeight - anchor.topMargin)
        #expect(compact.bodyWidth == anchor.notchWidth + NotchDynamicIslandLayout.wingWidth * 2)

        let compactRect = NotchDimensions.islandScreenRect(for: .compact, anchor: anchor)
        #expect(compactRect.maxY == anchor.screenFrame.maxY - anchor.topMargin)
        #expect(compactRect.minY == anchor.screenFrame.maxY - anchor.notchHeight)

        // Fitts's law: slamming pointer against top bezel hits compactHitRect.
        let hitRect = NotchDimensions.compactHitRect(for: anchor)
        #expect(hitRect.maxY >= anchor.screenFrame.maxY)
        #expect(!hitRect.contains(CGPoint(x: anchor.screenFrame.midX, y: compactRect.minY - 20)))

        // Expanded floating card (staggered Plan B): zero ears, 122pt tall, 30pt continuous
        // corners, triple-concentric 150×94 left preview (14pt inset, clears centered camera cutout),
        // details column starting cleanly below camera band (36pt).
        let expanded = NotchDimensions.target(for: .expanded, anchor: anchor)
        #expect(expanded.earRadius == 0)
        #expect(expanded.bottomCornerRadius == NotchDynamicIslandLayout.expandedCornerRadius)
        #expect(expanded.bodyHeight == 122)
        #expect(expanded.topContentInset == anchor.notchHeight - anchor.topMargin)
        let preview = NotchDynamicIslandLayout.expandedPreviewFrame(in: expanded)
        let details = NotchDynamicIslandLayout.expandedDetailsFrame(in: expanded)
        #expect(preview.minX == NotchDynamicIslandLayout.expandedEdgeInset)
        #expect(preview.minY == NotchDynamicIslandLayout.expandedEdgeInset)
        #expect(expanded.bodyHeight - preview.maxY == NotchDynamicIslandLayout.expandedEdgeInset)
        #expect(NotchDynamicIslandLayout.expandedPreviewCornerRadius == expanded.bottomCornerRadius - preview.minX)
        let cutoutMinX = (expanded.bodyWidth - anchor.notchWidth) / 2
        #expect(preview.maxX < cutoutMinX)
        #expect(details.minY >= expanded.topContentInset + 4)
        #expect(details.height >= NotchDynamicIslandLayout.expandedMinDetailsHeight)

        let expandedRect = NotchDimensions.islandScreenRect(for: .expanded, anchor: anchor)
        #expect(expandedRect.maxY == anchor.screenFrame.maxY - anchor.topMargin)

        // Entrance animation grows monotonically from floating camera pill with zero ears.
        let hidden = NotchDimensions.target(for: .hidden, anchor: anchor)
        #expect(hidden.earRadius == 0)
        #expect(hidden.bottomCornerRadius == hidden.bodyHeight / 2)
        var prev = NotchEntranceSample.sample(elapsed: 0, anchor: anchor)
        #expect(prev.earRadius == 0)
        var t = 1.0 / 60.0
        while t < NotchEntranceSample.totalDuration {
            let s = NotchEntranceSample.sample(elapsed: t, anchor: anchor)
            #expect(s.earRadius == 0)
            #expect(s.width >= prev.width)
            #expect(s.height >= prev.height)
            #expect(s.bottomCornerRadius <= expanded.bottomCornerRadius)
            // Floating capsule content stays hidden until shell has expanded enough to avoid clipping.
            if s.previewOpacity > 0 {
                #expect(s.width >= 410)
            }
            if s.detailsOpacity > 0 {
                #expect(s.width >= 425)
            }
            prev = s
            t += 1.0 / 60.0
        }

        // Compact hover + click-expand + top-band-collapse interaction on floating capsule.
        let vm = NotchViewModel(anchor: anchor, stream: VirtualDesktopStream(), taskTitle: "Review PR")
        vm.setPresentationState(.compact, animated: false)
        let topEdgePoint = CGPoint(x: compactRect.midX, y: anchor.screenFrame.maxY)
        let insidePill = CGPoint(x: compactRect.midX, y: compactRect.midY)
        vm.handleMouseMoved(at: topEdgePoint)
        #expect(vm.isCompactHovered)
        vm.handleMouseDown(at: insidePill)
        #expect(vm.presentationState == .expanded)
        #expect(!vm.isCompactHovered)

        // Clicking the top-right corner of the staggered preview tile (where its hover
        // expand icon sits, overlapping the compact left wing) must NOT collapse the island.
        let previewScreen = NotchDimensions.expandedPreviewScreenRect(for: anchor)
        let previewTopRight = CGPoint(x: previewScreen.maxX - 10, y: previewScreen.maxY - 10)
        #expect(NotchDimensions.compactHitRect(for: anchor).contains(previewTopRight))
        vm.handleMouseDown(at: previewTopRight)
        #expect(vm.presentationState == .expanded)

        // Clicking the center camera cutout band still collapses back to compact.
        vm.handleMouseDown(at: insidePill)
        #expect(vm.presentationState == .compact)

        // Automatic entrance must not steal key focus; explicit click-expand may focus glass.
        vm.playEntranceAnimation()
        #expect(!vm.lastTransitionWasUserInitiated)
        vm.setPresentationState(.compact, animated: false)
        vm.handleMouseDown(at: insidePill)
        #expect(vm.presentationState == .expanded)
        #expect(vm.lastTransitionWasUserInitiated)
    }

    @Test @MainActor
    func concurrentStartDuringSuspendedActivationRejectsSecondCallerAndHandlesMidStartStop() async throws {
        let registry = SessionRegistry()
        var created: [SuspendingRuntime] = []
        registry.registerBackground(factory: {
            let rt = SuspendingRuntime()
            created.append(rt)
            return rt
        })

        let firstTask = Task<Bool, Never> { @MainActor in
            let response = await registry.handle(session: SessionControl(
                op: .start,
                background: BackgroundStartArgs(title: "Deploy release"),
                sessionId: "agent-a"
            ))
            return response.ok
        }
        await Task.yield()
        let firstRuntime = try #require(created.first)
        #expect(firstRuntime.isSuspended)

        // Concurrent caller B is rejected immediately without creating a second runtime.
        let secondStart = await registry.handle(session: SessionControl(
            op: .start,
            background: BackgroundStartArgs(title: "Other task"),
            sessionId: "agent-b"
        ))
        #expect(!secondStart.ok)
        #expect(secondStart.error?.contains("busy") == true)
        #expect(created.count == 1)

        // Status hides the title from foreign callers while reporting busy.
        let statusBData = try #require(registry.sessionStatusJSON(for: "agent-b").data(using: .utf8))
        let statusB = try #require(JSONSerialization.jsonObject(with: statusBData) as? [String: Any])
        #expect(statusB["busy"] as? Bool == true)
        #expect(statusB["owned_by_caller"] as? Bool == false)
        #expect(statusB["title"] == nil)

        // Owner calling `stop` during activation cancels it cleanly once `activate` returns.
        let midStop = await registry.handle(session: SessionControl(op: .stop, sessionId: "agent-a"))
        #expect(midStop.ok)
        firstRuntime.resumeActivation()

        let firstOk = await firstTask.value
        #expect(!firstOk)
        #expect(firstRuntime.deactivations == 1)
        #expect(registry.active == nil)
        #expect(registry.activeSessionID == nil)

        // Subsequent start succeeds cleanly without deadlock.
        let thirdTask = Task<Bool, Never> { @MainActor in
            let response = await registry.handle(session: SessionControl(op: .start, sessionId: "agent-b"))
            return response.ok
        }
        await Task.yield()
        let secondRuntime = try #require(created.last)
        secondRuntime.resumeActivation()
        let thirdOk = await thirdTask.value
        #expect(thirdOk)
        #expect(registry.activeSessionID == "agent-b")
    }

    @Test @MainActor
    func idleSessionLeaseExpiresAutomaticallyForFailOpenLiveness() async throws {
        var currentTime = Date(timeIntervalSince1970: 1_000_000)
        let registry = SessionRegistry(now: { currentTime }, idleTimeout: 600)
        var created: [FakeRuntime] = []
        registry.registerBackground(factory: {
            let rt = FakeRuntime()
            created.append(rt)
            return rt
        })

        let startA = await registry.handle(session: SessionControl(op: .start, sessionId: "agent-a"))
        #expect(startA.ok)
        let rtA = try #require(created.first)

        // Still within idle lease -> caller B is rejected.
        currentTime = currentTime.addingTimeInterval(300)
        let busyB = await registry.handle(session: SessionControl(op: .start, sessionId: "agent-b"))
        #expect(!busyB.ok)
        #expect(rtA.deactivations == 0)

        // Past idle lease -> stale session auto-deactivates and caller B acquires cleanly.
        currentTime = currentTime.addingTimeInterval(301)
        let startB = await registry.handle(session: SessionControl(op: .start, sessionId: "agent-b"))
        #expect(startB.ok)
        #expect(rtA.deactivations == 1)
        #expect(registry.activeSessionID == "agent-b")
    }

    @Test
    func cursorBarrierClampsPointerOnlyInsideVirtualDisplay() {
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let virtual = CGRect(x: 1512, y: 0, width: 1440, height: 900)

        #expect(CursorBarrierRunner.clampedPoint(CGPoint(x: 700, y: 500), mainBounds: main, virtualBounds: virtual) == nil)
        let clamped = CursorBarrierRunner.clampedPoint(CGPoint(x: 1600, y: 400), mainBounds: main, virtualBounds: virtual)
        #expect(clamped == CGPoint(x: 1510, y: 400))
    }

    @Test
    func virtualDesktopIsFrameRejectsWindowBleedingOntoMainDisplay() {
        let virtualBounds = CGRect(x: 1512, y: 0, width: 1440, height: 900)

        // Fully inside virtual display.
        #expect(VirtualDesktopLayout.isFrame(CGRect(x: 1532, y: 48, width: 1200, height: 800), inside: virtualBounds))
        // Center is inside virtual display (midX = 1600 >= 1512), but 512pt still bleeds onto main display.
        #expect(!VirtualDesktopLayout.isFrame(CGRect(x: 1000, y: 48, width: 1200, height: 800), inside: virtualBounds))
        // Entirely on main display.
        #expect(!VirtualDesktopLayout.isFrame(CGRect(x: 100, y: 100, width: 1200, height: 800), inside: virtualBounds))
    }

    @Test @MainActor
    func axFrameApplierShrinksBeforeMovingSuspendsEnhancedUIAndRetriesWhenClamped() {
        let virtualBounds = CGRect(x: 1512, y: 0, width: 1440, height: 900)
        let target = VirtualDesktopLayout.targetFrame(
            for: CGSize(width: 1512, height: 950),
            in: virtualBounds
        )

        // Simulate macOS WindowServer clamping any position write while window is oversized,
        // and Chromium having AXEnhancedUserInterface enabled.
        let backend = FakeAXWindowFrameBackend(
            initialFrame: CGRect(x: 0, y: 32, width: 1512, height: 950),
            enhancedUI: true,
            virtualBounds: virtualBounds,
            clampFirstMove: true
        )

        let applied = AXWindowFrameApplier.apply(
            target: target,
            to: backend,
            fallbackDisplayBounds: virtualBounds,
            verifyInside: { VirtualDesktopLayout.isFrame($0, inside: virtualBounds) }
        )

        // Must shrink BEFORE first setPosition, suspend AXEnhancedUserInterface during writes,
        // restore it afterwards, and retry until the frame lands inside virtualBounds.
        #expect(backend.ops.first == "enhancedUI(false)")
        #expect(backend.ops.last == "enhancedUI(true)")
        let firstSizeIdx = backend.ops.firstIndex(where: { $0.hasPrefix("size(") })
        let firstPosIdx = backend.ops.firstIndex(where: { $0.hasPrefix("pos(") })
        #expect(firstSizeIdx != nil && firstPosIdx != nil && firstSizeIdx! < firstPosIdx!)
        #expect(backend.enhancedUI == true)
        #expect(VirtualDesktopLayout.isFrame(applied, inside: virtualBounds))
    }

    @Test
    func appIdentifierMatcherHandlesLocalizedNamesBundleStemsAndAppSuffix() {
        let candidates = [
            AppIdentity(bundleIdentifier: "com.apple.Notes", localizedName: "备忘录", bundleName: "Notes"),
            AppIdentity(bundleIdentifier: "com.tencent.xinWeChat", localizedName: "微信", bundleName: "WeChat"),
            AppIdentity(bundleIdentifier: "com.google.Chrome", localizedName: "Google Chrome", bundleName: "Google Chrome"),
        ]

        #expect(AppIdentifierMatcher.bestMatchIndex(for: "com.apple.Notes", in: candidates) == 0)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "Notes", in: candidates) == 0)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "Notes.app", in: candidates) == 0)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "备忘录", in: candidates) == 0)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "WeChat", in: candidates) == 1)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "微信", in: candidates) == 1)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "Chrome", in: candidates) == 2)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "Nonexistent", in: candidates) == nil)
    }

    @Test
    func appIdentifierMatcherRequiresWordBoundaries() {
        let names = ["Lark", "Lark Helper", "Archive Utility", "Arc", "Search", "Visual Studio Code",
                     "WeChat", "Google Chrome", "企业飞书", "Pro-Éditeur_Texte.app"]
        let apps = names.map { AppIdentity(localizedName: $0) }
        func match(_ query: String) -> String? {
            AppIdentifierMatcher.bestMatchIndex(for: query, in: apps).map { names[$0] }
        }

        #expect(match("Ark") == nil)
        #expect(match("Arc") == "Arc")
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "Arc", in: [AppIdentity(localizedName: "Archive Utility")]) == nil)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "arc", in: [AppIdentity(bundleName: "Search")]) == nil)
        #expect(match("Code") == "Visual Studio Code")
        #expect(match("studio code") == "Visual Studio Code")
        #expect(match("studio cod") == nil)
        #expect(match("studio co") == nil)
        #expect(match("go") == nil)
        #expect(match("chat") == "WeChat")
        #expect(match("飞书") == "企业飞书")
        #expect(match("éditeur") == "Pro-Éditeur_Texte.app")
        #expect(match("diteur") == nil)
        #expect(match("texte") == "Pro-Éditeur_Texte.app")
    }

    @Test
    func appIdentifierMatcherHandlesNumbersAndMixedScripts() {
        func matches(_ query: String, in name: String) -> Bool {
            AppIdentifierMatcher.bestMatchIndex(for: query, in: [AppIdentity(localizedName: name)]) == 0
        }

        #expect(matches("iTerm", in: "iTerm2"))
        #expect(matches("QQ", in: "QQ音乐"))
        #expect(matches("QQ", in: "腾讯QQ"))
        #expect(matches("Arc", in: "Arc浏览器"))
        #expect(matches("WeChat", in: "WeChat微信"))
        #expect(matches("360", in: "360安全浏览器"))
        #expect(!matches("12", in: "123"))
        #expect(!matches("ндекс", in: "Яндекс"))
        #expect(!matches("θήνα", in: "Αθήνα"))
    }

    private final class App: NSRunningApplication, @unchecked Sendable {
        let name: String
        let pid: pid_t
        let policy: NSApplication.ActivationPolicy

        init(_ name: String, _ policy: NSApplication.ActivationPolicy, pid: pid_t = 0) {
            self.pid = pid
            self.name = name
            self.policy = policy
            super.init()
        }

        override var processIdentifier: pid_t { pid }
        override var activationPolicy: NSApplication.ActivationPolicy { policy }
        override var localizedName: String? { name }
        override var bundleIdentifier: String? { "org.example." + name.replacingOccurrences(of: " ", with: "") }
        override var bundleURL: URL? { nil }
    }

    @Test
    func runningAppMatcherUsesExactNamesForAccessories() {
        let helper = App("Lark Helper", .accessory)
        let regular = App("Lark Helper Tools", .regular)
        let hidden = App("Lark", .prohibited)
        let apps = [helper, hidden]
        #expect(AppIdentifierMatcher.runningApplication(matching: "Lark", in: apps) == nil)
        #expect(AppIdentifierMatcher.runningApplication(matching: "Lark Helper", in: apps) === helper)
        #expect(AppIdentifierMatcher.runningApplication(matching: "org.example.LarkHelper", in: apps) === helper)
        #expect(AppIdentifierMatcher.runningApplication(matching: "Lark Helper", in: apps + [regular]) === helper)
        #expect(AppIdentifierMatcher.runningApplication(matching: "Lark", in: apps + [regular]) === regular)
        let exactRegular = App("Lark Helper", .regular)
        #expect(AppIdentifierMatcher.runningApplication(matching: "Lark Helper", in: apps + [exactRegular]) === exactRegular)
    }

    @Test
    func missingAppSuggestsNearbyGUIAppsThenRunningApps() {
        let apps = [App("Lark", .regular), App("Safari", .regular), App("Lark Helper", .accessory),
                    App("Hidden", .prohibited), App("Computer Use", .regular, pid: getpid())]
        let installed = ["Arc", "LARK", "Spotify", "Lark Helper", "Computer Use"]
        func candidates(_ query: String, limit: Int = 15) -> [String] {
            AppIdentifierMatcher.suggestCandidateAppNames(for: query, runningApps: apps, installedAppNames: installed, limit: limit)
        }
        #expect(candidates("Ark").first == "Arc")
        #expect(candidates("Spotfy").first == "Spotify")
        #expect(candidates("飞书") == ["Lark", "Safari", "Arc", "Spotify"])
        #expect(candidates("飞书", limit: 1) == ["Lark"])
        #expect(candidates("Ark", limit: 0).isEmpty)
        #expect(ComputerUseError.appNotRunning("Ark").description == "appNotRunning Ark")
        #expect(ComputerUseError.appNotRunning("Ark", candidates: candidates("Ark", limit: 2)).description
            == "appNotRunning Ark (available apps: Arc, Lark)")
    }

    @Test
    func windowSelectorSkipsMinimizedAndTinyHelpersAndPrefersMainOrTitle() {
        let candidates = [
            VirtualDesktopWindowCandidate(title: "Status", subrole: "AXFloatingWindow", frame: CGRect(x: 0, y: 0, width: 24, height: 24)),
            VirtualDesktopWindowCandidate(title: "Minimized Doc", subrole: "AXStandardWindow", isMain: true, isMinimized: true, frame: CGRect(x: 0, y: 0, width: 1000, height: 700)),
            VirtualDesktopWindowCandidate(title: "Secondary", subrole: "AXStandardWindow", frame: CGRect(x: 50, y: 50, width: 600, height: 400)),
            VirtualDesktopWindowCandidate(title: "Primary Workspace", subrole: "AXStandardWindow", isMain: true, frame: CGRect(x: 100, y: 100, width: 1200, height: 800)),
        ]

        #expect(VirtualDesktopWindowSelector.selectIndex(from: candidates, preferredTitle: nil) == 3)
        #expect(VirtualDesktopWindowSelector.selectIndex(from: candidates, preferredTitle: "secondary") == 2)
    }

    @Test
    func focusGuardRestoresOnlyWhenTargetAppStoleFocusFromAnotherApp() {
        // User was in Cursor (100), launched/migrated Notes (200), Notes stole focus -> restore.
        #expect(VirtualDesktopFocusGuard.shouldRestoreFrontmost(previousPID: 100, targetPID: 200, currentFrontmostPID: 200))
        // User was already in Notes (200) -> do not fight focus.
        #expect(!VirtualDesktopFocusGuard.shouldRestoreFrontmost(previousPID: 200, targetPID: 200, currentFrontmostPID: 200))
        // User stayed in Cursor (100) -> nothing to restore.
        #expect(!VirtualDesktopFocusGuard.shouldRestoreFrontmost(previousPID: 100, targetPID: 200, currentFrontmostPID: 100))
        // User intentionally switched to Slack (300) mid-launch -> never yank back to Cursor.
        #expect(!VirtualDesktopFocusGuard.shouldRestoreFrontmost(previousPID: 100, targetPID: 200, currentFrontmostPID: 300))
    }

    @Test @MainActor
    func appResolverFindsInstalledBundleByNameOrIDAndExcludesSelf() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cu-app-resolver-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeFakeApp(folder: String, bundleID: String, displayName: String, agent: Bool = false) throws -> URL {
            let appURL = dir.appendingPathComponent("\(folder).app", isDirectory: true)
            let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleDisplayName": displayName,
                "CFBundleName": displayName,
                "LSUIElement": agent,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
            return appURL
        }

        let notesURL = try makeFakeApp(folder: "Notes", bundleID: "com.apple.Notes", displayName: "备忘录")
        _ = try makeFakeApp(folder: "Comma Computer Use", bundleID: "surf.comma.CommaComputerUse", displayName: "Comma Computer Use")

        _ = try makeFakeApp(folder: "Menu Agent", bundleID: "org.example.agent", displayName: "Menu Agent", agent: true)
        #expect(VirtualDesktopAppResolver.installedGUIAppNames(in: [dir], selfBundleID: "surf.comma.CommaComputerUse") == ["Notes"])

        let expectedPath = notesURL.resolvingSymlinksInPath().standardizedFileURL.path
        #expect(
            VirtualDesktopAppResolver.resolveAppBundleURL(
                matching: "Notes",
                searchDirectories: [dir],
                selfBundleID: "surf.comma.CommaComputerUse",
                allowLaunchServicesLookup: false
            )?.resolvingSymlinksInPath().standardizedFileURL.path == expectedPath
        )
        #expect(
            VirtualDesktopAppResolver.resolveAppBundleURL(
                matching: "备忘录",
                searchDirectories: [dir],
                selfBundleID: "surf.comma.CommaComputerUse",
                allowLaunchServicesLookup: false
            )?.resolvingSymlinksInPath().standardizedFileURL.path == expectedPath
        )
        #expect(
            VirtualDesktopAppResolver.resolveAppBundleURL(
                matching: "com.apple.Notes",
                searchDirectories: [dir],
                selfBundleID: "surf.comma.CommaComputerUse",
                allowLaunchServicesLookup: false
            )?.resolvingSymlinksInPath().standardizedFileURL.path == expectedPath
        )
        // Must never resolve self.
        #expect(
            VirtualDesktopAppResolver.resolveAppBundleURL(
                matching: "Comma Computer Use",
                searchDirectories: [dir],
                selfBundleID: "surf.comma.CommaComputerUse",
                allowLaunchServicesLookup: false
            ) == nil
        )
    }

    @Test
    func appLaunchPolicyDoesNotReopenRunningAppWithOffSpaceCGWindow() {
        // Not running -> launch when allowed, skip when disallowed.
        #expect(
            VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
                isRunning: false,
                hasVisibleAXWindow: false,
                hasAnyLayerZeroCGWindow: false,
                allowLaunch: true
            )
        )
        #expect(
            !VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
                isRunning: false,
                hasVisibleAXWindow: false,
                hasAnyLayerZeroCGWindow: false,
                allowLaunch: false
            )
        )

        // Running with visible AX window on current Space -> never launch/reopen.
        #expect(
            !VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
                isRunning: true,
                hasVisibleAXWindow: true,
                hasAnyLayerZeroCGWindow: true,
                allowLaunch: true
            )
        )

        // Running with NO AX window on current Space, but has a layer-0 CGWindow on
        // another Mission Control Space or Full-Screen Space -> MUST NOT reopen
        // (calling openApplication would swipe Spaces or pop a foreground window).
        #expect(
            !VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
                isRunning: true,
                hasVisibleAXWindow: false,
                hasAnyLayerZeroCGWindow: true,
                allowLaunch: true
            )
        )

        // Running with zero windows anywhere (e.g. after Cmd+W) -> safe to reopen in background.
        #expect(
            VirtualDesktopAppLaunchPolicy.shouldLaunchOrReopen(
                isRunning: true,
                hasVisibleAXWindow: false,
                hasAnyLayerZeroCGWindow: false,
                allowLaunch: true
            )
        )
    }

    @Test
    func appIdentifierMatcherPrefersShortestSubstringDeterministicallyRegardlessOfOrder() {
        let canaryFirst = [
            AppIdentity(bundleIdentifier: "com.google.Chrome.canary", localizedName: "Google Chrome Canary", bundleName: "Google Chrome Canary"),
            AppIdentity(bundleIdentifier: "com.google.Chrome", localizedName: "Google Chrome", bundleName: "Google Chrome"),
        ]
        let chromeFirst = Array(canaryFirst.reversed())

        #expect(AppIdentifierMatcher.bestMatchIndex(for: "Chrome", in: canaryFirst) == 1)
        #expect(AppIdentifierMatcher.bestMatchIndex(for: "Chrome", in: chromeFirst) == 0)
    }

    @Test @MainActor
    func appResolverDeterministicallyPrefersShorterSubstringMatchOverCanary() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cu-app-resolver-order-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeFakeApp(folder: String, bundleID: String, displayName: String) throws -> URL {
            let appURL = dir.appendingPathComponent("\(folder).app", isDirectory: true)
            let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleDisplayName": displayName,
                "CFBundleName": displayName,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
            return appURL
        }

        _ = try makeFakeApp(folder: "Google Chrome Canary", bundleID: "com.google.Chrome.canary", displayName: "Google Chrome Canary")
        let chromeURL = try makeFakeApp(folder: "Google Chrome", bundleID: "com.google.Chrome", displayName: "Google Chrome")

        #expect(
            VirtualDesktopAppResolver.resolveAppBundleURL(
                matching: "Chrome",
                searchDirectories: [dir],
                selfBundleID: "surf.comma.CommaComputerUse",
                allowLaunchServicesLookup: false
            )?.resolvingSymlinksInPath().standardizedFileURL.path
                == chromeURL.resolvingSymlinksInPath().standardizedFileURL.path
        )
    }

    @Test
    func windowSelectorSkipsFullScreenWhenMovableExistsAndSelectsPreferredMinimizedWindow() {
        let mixed = [
            VirtualDesktopWindowCandidate(
                title: "Full Screen Workspace",
                subrole: "AXStandardWindow",
                isMain: true,
                isFullScreen: true,
                frame: CGRect(x: 0, y: 0, width: 1512, height: 982)
            ),
            VirtualDesktopWindowCandidate(
                title: "Movable Window",
                subrole: "AXStandardWindow",
                frame: CGRect(x: 100, y: 100, width: 900, height: 600)
            ),
        ]
        #expect(VirtualDesktopWindowSelector.selectIndex(from: mixed, preferredTitle: nil) == 1)

        let onlyMinimized = [
            VirtualDesktopWindowCandidate(title: "Alpha", subrole: "AXStandardWindow", isMinimized: true, frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
            VirtualDesktopWindowCandidate(title: "Target Notes", subrole: "AXStandardWindow", isMinimized: true, frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
        ]
        #expect(VirtualDesktopWindowSelector.selectIndex(from: onlyMinimized, preferredTitle: "Target") == 1)
    }

    @Test
    func virtualDesktopLayoutDidFrameChangeIgnoresSubToleranceJitter() {
        let original = CGRect(x: 100, y: 120, width: 1200, height: 800)
        #expect(!VirtualDesktopLayout.didFrameChange(from: original, to: original))
        #expect(!VirtualDesktopLayout.didFrameChange(from: original, to: CGRect(x: 101, y: 121, width: 1201, height: 799)))
        #expect(VirtualDesktopLayout.didFrameChange(from: original, to: CGRect(x: 1532, y: 120, width: 1200, height: 800)))
        #expect(VirtualDesktopLayout.didFrameChange(from: original, to: CGRect(x: 100, y: 120, width: 1180, height: 800)))
    }

    @Test
    func cursorBarrierMultiDisplayClampsToNearestPhysicalDisplay() {
        let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let secondary = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let virtual = CGRect(x: 3432, y: 0, width: 1440, height: 900)
        let physical = [primary, secondary]

        // Pointer inside primary or secondary physical display must never be clamped.
        #expect(CursorBarrierRunner.clampedPoint(CGPoint(x: 800, y: 400), physicalBounds: physical, virtualBounds: virtual) == nil)
        #expect(CursorBarrierRunner.clampedPoint(CGPoint(x: 2400, y: 500), physicalBounds: physical, virtualBounds: virtual) == nil)

        // Crossing from secondary into virtual must clamp to secondary's edge, NOT warp across to primary.
        let clamped = CursorBarrierRunner.clampedPoint(CGPoint(x: 3500, y: 500), physicalBounds: physical, virtualBounds: virtual)
        #expect(clamped == CGPoint(x: 3430, y: 500))

        // Virtual display positioned to the left (negative x) clamps cleanly back to left-most physical edge.
        let leftPhysical = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let leftVirtual = CGRect(x: -3360, y: 0, width: 1440, height: 900)
        let clampedLeft = CursorBarrierRunner.clampedPoint(
            CGPoint(x: -1930, y: 400),
            physicalBounds: [primary, leftPhysical],
            virtualBounds: leftVirtual
        )
        #expect(clampedLeft == CGPoint(x: -1918, y: 400))
    }

    @Test
    func colorfulBorderPlacementClipsGlowToVirtualDisplayAndHidesWhenTargetOutside() throws {
        let virtualAppKit = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        // Window placed at outerMargin=20pt from virtual display's left edge (would spill 62pt onto physical display).
        let targetAppKit = CGRect(x: 1460, y: 48, width: 1200, height: 800)

        let unclipped = try #require(
            BorderOverlay.computePlacement(
                appKitTargetFrame: targetAppKit,
                glowPadding: 80,
                clipToAppKitBounds: nil
            )
        )
        #expect(unclipped.windowFrame.minX == 1378)
        #expect(unclipped.innerRect.origin == CGPoint(x: 80, y: 80))

        let clipped = try #require(
            BorderOverlay.computePlacement(
                appKitTargetFrame: targetAppKit,
                glowPadding: 80,
                clipToAppKitBounds: virtualAppKit
            )
        )
        // Clipped frame must stay strictly inside virtualAppKit (zero bleed onto physical display x < 1440).
        #expect(virtualAppKit.contains(clipped.windowFrame))
        #expect(clipped.windowFrame.minX == 1440)
        #expect(clipped.windowFrame.minY == 0)
        // Shader innerRect must stay pixel-aligned with extendedFrame (target inset by -2pt).
        let extended = targetAppKit.insetBy(dx: -2, dy: -2)
        #expect(clipped.windowFrame.minX + clipped.innerRect.minX == extended.minX)
        #expect(clipped.windowFrame.minY + clipped.innerRect.minY == extended.minY)
        #expect(clipped.innerRect.size == extended.size)

        // Window flush against top-right corner of virtual display clips both top & right cleanly.
        let topRightTarget = CGRect(x: 2080, y: 200, width: 800, height: 700)
        let clippedTopRight = try #require(
            BorderOverlay.computePlacement(
                appKitTargetFrame: topRightTarget,
                glowPadding: 80,
                clipToAppKitBounds: virtualAppKit
            )
        )
        #expect(virtualAppKit.contains(clippedTopRight.windowFrame))
        #expect(clippedTopRight.windowFrame.maxX == virtualAppKit.maxX)
        #expect(clippedTopRight.windowFrame.maxY == virtualAppKit.maxY)
        let topRightExt = topRightTarget.insetBy(dx: -2, dy: -2)
        #expect(clippedTopRight.windowFrame.minX + clippedTopRight.innerRect.minX == topRightExt.minX)
        #expect(clippedTopRight.windowFrame.minY + clippedTopRight.innerRect.minY == topRightExt.minY)

        // Target completely on physical display (disjoint from virtualAppKit) must return nil (hide border),
        // NEVER fall back to unclippedFrame on the physical display.
        let onPhysical = CGRect(x: 100, y: 48, width: 1200, height: 800)
        #expect(
            BorderOverlay.computePlacement(
                appKitTargetFrame: onPhysical,
                glowPadding: 80,
                clipToAppKitBounds: virtualAppKit
            ) == nil
        )

        // Target on physical display whose 80pt glow overlaps virtual display by 1pt or 40pt must ALSO return nil
        // (target body itself does not intersect the virtual display).
        let glowOnlyOverlap1pt = CGRect(x: 159, y: 48, width: 1200, height: 800)
        let glowOnlyOverlap40pt = CGRect(x: 198, y: 48, width: 1200, height: 800)
        #expect(
            BorderOverlay.computePlacement(
                appKitTargetFrame: glowOnlyOverlap1pt,
                glowPadding: 80,
                clipToAppKitBounds: virtualAppKit
            ) == nil
        )
        #expect(
            BorderOverlay.computePlacement(
                appKitTargetFrame: glowOnlyOverlap40pt,
                glowPadding: 80,
                clipToAppKitBounds: virtualAppKit
            ) == nil
        )
    }

    @Test
    func cursorEffectsBadgeAndRippleStayConfinedToVirtualDisplay() throws {
        let virtualAppKit = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        let badgeSize = CGSize(width: 82, height: 22)

        // Click 5pt inside the right edge and 8pt above the bottom edge: badge must flip left & up, strictly inside.
        let edgePoint = CGPoint(x: 2875, y: 8)
        let badgeOrigin = VirtualDesktopClickRipple.badgeOrigin(for: edgePoint, size: badgeSize, in: virtualAppKit)
        let badgeRect = CGRect(origin: badgeOrigin, size: badgeSize)
        #expect(virtualAppKit.contains(badgeRect))
        #expect(badgeRect.maxX <= edgePoint.x)
        #expect(badgeRect.minY >= edgePoint.y)

        // Ripple at edgePoint clips strictly inside virtualAppKit while keeping local center exact.
        let ripple = try #require(
            VirtualDesktopClickRipple.ripplePlacement(for: edgePoint, size: 96, in: virtualAppKit)
        )
        #expect(virtualAppKit.contains(ripple.frame))
        #expect(ripple.frame.minX + ripple.center.x == edgePoint.x)
        #expect(ripple.frame.minY + ripple.center.y == edgePoint.y)

        // Ripple far outside virtual display is suppressed.
        #expect(
            VirtualDesktopClickRipple.ripplePlacement(for: CGPoint(x: 400, y: 400), size: 96, in: virtualAppKit) == nil
        )
    }

    @Test
    func virtualDesktopIsolationPredicateRejectsMirroredMainAndOverlappingDisplays() {
        let vdID: CGDirectDisplayID = 42
        let mainID: CGDirectDisplayID = 1
        let physical = [CGRect(x: 0, y: 0, width: 1512, height: 982)]
        let isolatedVD = CGRect(x: 1512, y: 0, width: 1440, height: 900)

        #expect(
            VirtualDesktopManager.isVirtualDisplayIsolated(
                virtualDisplayID: vdID,
                virtualBounds: isolatedVD,
                physicalBounds: physical,
                mainDisplayID: mainID,
                isMirrored: false
            )
        )
        // Virtual display became main display -> must reject.
        #expect(
            !VirtualDesktopManager.isVirtualDisplayIsolated(
                virtualDisplayID: vdID,
                virtualBounds: isolatedVD,
                physicalBounds: physical,
                mainDisplayID: vdID,
                isMirrored: false
            )
        )
        // Mirrored -> must reject.
        #expect(
            !VirtualDesktopManager.isVirtualDisplayIsolated(
                virtualDisplayID: vdID,
                virtualBounds: isolatedVD,
                physicalBounds: physical,
                mainDisplayID: mainID,
                isMirrored: true
            )
        )
        // Overlaps physical display -> must reject.
        #expect(
            !VirtualDesktopManager.isVirtualDisplayIsolated(
                virtualDisplayID: vdID,
                virtualBounds: CGRect(x: 1500, y: 0, width: 1440, height: 900),
                physicalBounds: physical,
                mainDisplayID: mainID,
                isMirrored: false
            )
        )
        // Empty physical display list -> must reject.
        #expect(
            !VirtualDesktopManager.isVirtualDisplayIsolated(
                virtualDisplayID: vdID,
                virtualBounds: isolatedVD,
                physicalBounds: [],
                mainDisplayID: mainID,
                isMirrored: false
            )
        )
    }

    @Test
    func postLaunchWatchPolicyDecouplesFocusFromWindowIsolationAndHonorsManagedPIDs() {
        let userA: pid_t = 100
        let targetB: pid_t = 200
        let userC: pid_t = 300
        let managedD: pid_t = 400

        // User switches to third app C during virtual-desktop launch: stop guarding focus so C is never yanked,
        // while keeping window isolation active for B's late-spawning main window.
        let switchedToC = VirtualDesktopPostLaunchWatchPolicy.step(
            isolateToVirtualDesktop: true,
            guardingFocus: true,
            remainingRestoreAttempts: 5,
            previousPID: userA,
            launchedPID: targetB,
            currentFrontmostPID: userC,
            managedPIDs: [targetB]
        )
        #expect(switchedToC.shouldIsolateWindows)
        #expect(!switchedToC.shouldKeepGuardingFocus)
        #expect(!switchedToC.shouldAttemptFocusRestore)
        #expect(switchedToC.shouldContinueWatch)

        // Plain background mode (no virtual desktop) exits watch once user switches to C.
        let plainSwitchedToC = VirtualDesktopPostLaunchWatchPolicy.step(
            isolateToVirtualDesktop: false,
            guardingFocus: true,
            remainingRestoreAttempts: 5,
            previousPID: userA,
            launchedPID: targetB,
            currentFrontmostPID: userC,
            managedPIDs: [targetB]
        )
        #expect(!plainSwitchedToC.shouldContinueWatch)

        // Multi-app launch: another managed app D self-activating must NOT abort B's focus guard.
        let managedSelfActivated = VirtualDesktopPostLaunchWatchPolicy.step(
            isolateToVirtualDesktop: true,
            guardingFocus: true,
            remainingRestoreAttempts: 5,
            previousPID: userA,
            launchedPID: targetB,
            currentFrontmostPID: managedD,
            managedPIDs: [targetB, managedD]
        )
        #expect(managedSelfActivated.shouldKeepGuardingFocus)
        #expect(!managedSelfActivated.shouldAttemptFocusRestore)
        #expect(managedSelfActivated.shouldContinueWatch)

        // Target B steals focus -> attempt focus restore.
        let stolenByB = VirtualDesktopPostLaunchWatchPolicy.step(
            isolateToVirtualDesktop: true,
            guardingFocus: true,
            remainingRestoreAttempts: 2,
            previousPID: userA,
            launchedPID: targetB,
            currentFrontmostPID: targetB,
            managedPIDs: [targetB]
        )
        #expect(stolenByB.shouldAttemptFocusRestore)
        #expect(stolenByB.shouldKeepGuardingFocus)
    }

    @Test @MainActor
    func restoreAllWindowsCancelsPendingLaunchWatchesRevokesEpochAndIsolatesSnapshotPath() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cu-restore-watches-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let isolatedSnapshotURL = dir.appendingPathComponent("isolated-snapshot.json")
        let sentinelSnapshotURL = dir.appendingPathComponent("untouched-sentinel.json")
        try VirtualDesktopRecovery.writeSnapshot(
            VirtualDesktopSnapshot(virtualDisplayID: 7, windows: []),
            to: isolatedSnapshotURL
        )
        try VirtualDesktopRecovery.writeSnapshot(
            VirtualDesktopSnapshot(virtualDisplayID: 8, windows: []),
            to: sentinelSnapshotURL
        )

        let manager = VirtualDesktopManager(snapshotURL: isolatedSnapshotURL)
        let generation = manager.currentSessionGeneration
        let epochBefore = manager.migrationEpoch

        #expect(
            manager.canContinueMigration(
                generation: generation,
                migrationEpoch: epochBefore,
                isolateToVirtualDesktop: false
            )
        )
        manager.schedulePostLaunchWatch(
            launchedPID: getpid(),
            previousPID: nil,
            preferredWindowTitle: nil,
            isolateToVirtualDesktop: false,
            generation: generation,
            migrationEpoch: epochBefore,
            remainingRestoreAttempts: 1
        )
        #expect(manager.activeLaunchWatchCount == 1)

        // Explicit "Bring Windows Here": cancels pending watches, advances migrationEpoch so
        // in-flight launches/dispatches cannot re-migrate or register new watches, and only
        // discards the manager's injected snapshot path (never touching unrelated snapshots).
        _ = manager.restoreAllWindows()
        #expect(manager.activeLaunchWatchCount == 0)
        #expect(manager.migrationEpoch == epochBefore &+ 1)
        #expect(
            !manager.canContinueMigration(
                generation: generation,
                migrationEpoch: epochBefore,
                isolateToVirtualDesktop: false
            )
        )
        #expect(
            !manager.canContinueMigration(
                generation: generation,
                migrationEpoch: epochBefore,
                isolateToVirtualDesktop: true
            )
        )
        #expect(!VirtualDesktopRecovery.hasSnapshot(at: isolatedSnapshotURL))
        #expect(VirtualDesktopRecovery.hasSnapshot(at: sentinelSnapshotURL))

        // A stale in-flight launch that wakes up after restoreAllWindows() cannot register a watch.
        manager.schedulePostLaunchWatch(
            launchedPID: getpid(),
            previousPID: nil,
            preferredWindowTitle: nil,
            isolateToVirtualDesktop: false,
            generation: generation,
            migrationEpoch: epochBefore,
            remainingRestoreAttempts: 1
        )
        #expect(manager.activeLaunchWatchCount == 0)
    }

    @Test @MainActor
    func focusTrackerPreservesUserSwitchAndTargetFrontmostAcrossAllActivationSequences() {
        let userA: pid_t = 100
        let targetB: pid_t = 200
        let userC: pid_t = 300
        let targetB2: pid_t = 400
        let selfPID: pid_t = 999

        // 1. A -> B (target self-activates even BEFORE addSuppressedTarget(B) runs): restores A.
        var earlySteal = VirtualDesktopFocusTracker(initialFrontmostPID: userA, selfPID: selfPID)
        earlySteal.recordActivation(targetB)
        earlySteal.addSuppressedTarget(targetB)
        #expect(earlySteal.restorePIDIfStolen(by: targetB, currentFrontmostPID: targetB) == userA)

        // 2. A -> C (user switches to C): preserves C.
        var switchedToC = VirtualDesktopFocusTracker(initialFrontmostPID: userA, selfPID: selfPID)
        switchedToC.addSuppressedTarget(targetB)
        switchedToC.recordActivation(userC)
        #expect(switchedToC.restoreTargetPID == userC)
        #expect(switchedToC.restorePIDIfStolen(by: targetB, currentFrontmostPID: userC) == nil)

        // 3. A -> C -> B (user switches to C mid-launch, then B self-activates): restores C, NEVER stale A.
        var switchThenSteal = VirtualDesktopFocusTracker(initialFrontmostPID: userA, selfPID: selfPID)
        switchThenSteal.addSuppressedTarget(targetB)
        switchThenSteal.recordActivation(userC)
        switchThenSteal.recordActivation(targetB)
        #expect(switchThenSteal.restorePIDIfStolen(by: targetB, currentFrontmostPID: targetB) == userC)

        // 4. B -> B (user was ALREADY working in target B) and B -> C -> B: fail-open (never claim ownership of B).
        var alreadyInTarget = VirtualDesktopFocusTracker(initialFrontmostPID: targetB, selfPID: selfPID)
        alreadyInTarget.addSuppressedTarget(targetB)
        #expect(alreadyInTarget.restoreTargetPID == targetB)
        #expect(alreadyInTarget.restorePIDIfStolen(by: targetB, currentFrontmostPID: targetB) == nil)
        alreadyInTarget.recordActivation(userC)
        alreadyInTarget.recordActivation(targetB)
        #expect(alreadyInTarget.restorePIDIfStolen(by: targetB, currentFrontmostPID: targetB) == nil)

        // 5. Batch [B, B2] when user started in B: B untouched, B2 stealing restores B.
        var batchFromTargetB = VirtualDesktopFocusTracker(initialFrontmostPID: targetB, selfPID: selfPID)
        batchFromTargetB.addSuppressedTarget(targetB)
        batchFromTargetB.addSuppressedTarget(targetB2)
        batchFromTargetB.recordActivation(targetB2)
        #expect(batchFromTargetB.restorePIDIfStolen(by: targetB2, currentFrontmostPID: targetB2) == targetB)

        // 6. Post-launch watch handover boundary: once user switches A -> C, watch permanently relinquishes
        //    focus guarding so a subsequent switch C -> B (even between two ticks!) NEVER yanks back to C or A,
        //    while virtual-desktop window isolation continues.
        var watchTracker = VirtualDesktopFocusTracker(
            initialFrontmostPID: userA,
            suppressedTargetPIDs: [targetB],
            selfPID: selfPID
        )
        #expect(!watchTracker.userSwitchedAwayFromInitial)
        watchTracker.recordActivation(userC)
        #expect(watchTracker.userSwitchedAwayFromInitial)
        let afterUserSwitchToC = VirtualDesktopPostLaunchWatchPolicy.step(
            isolateToVirtualDesktop: true,
            guardingFocus: true,
            remainingRestoreAttempts: 5,
            previousPID: userA,
            launchedPID: targetB,
            currentFrontmostPID: userC,
            managedPIDs: watchTracker.suppressedTargetPIDs,
            userTookOverFocus: watchTracker.userSwitchedAwayFromInitial
        )
        #expect(!afterUserSwitchToC.shouldKeepGuardingFocus)
        #expect(!afterUserSwitchToC.shouldAttemptFocusRestore)
        #expect(afterUserSwitchToC.shouldIsolateWindows)

        // Even if A -> C -> B happens completely between two watch ticks (so frontmost is B at poll time),
        // userSwitchedAwayFromInitial permanently blocks restoring C or A.
        watchTracker.recordActivation(targetB)
        let afterUserSwitchCToB = VirtualDesktopPostLaunchWatchPolicy.step(
            isolateToVirtualDesktop: true,
            guardingFocus: true,
            remainingRestoreAttempts: 5,
            previousPID: userA,
            launchedPID: targetB,
            currentFrontmostPID: targetB,
            managedPIDs: watchTracker.suppressedTargetPIDs,
            userTookOverFocus: watchTracker.userSwitchedAwayFromInitial
        )
        #expect(!afterUserSwitchCToB.shouldKeepGuardingFocus)
        #expect(!afterUserSwitchCToB.shouldAttemptFocusRestore)
        #expect(afterUserSwitchCToB.shouldIsolateWindows)

        // 6. Batch [B, B2] when user started in A, B stole, user switched to C, then B2 stole: restores C.
        var batchMidSwitch = VirtualDesktopFocusTracker(initialFrontmostPID: userA, selfPID: selfPID)
        batchMidSwitch.addSuppressedTarget(targetB)
        batchMidSwitch.recordActivation(targetB)
        #expect(batchMidSwitch.restorePIDIfStolen(by: targetB, currentFrontmostPID: targetB) == userA)
        batchMidSwitch.recordActivation(userA)
        batchMidSwitch.recordActivation(userC)
        batchMidSwitch.addSuppressedTarget(targetB2)
        batchMidSwitch.recordActivation(targetB2)
        #expect(batchMidSwitch.restorePIDIfStolen(by: targetB2, currentFrontmostPID: targetB2) == userC)

        // 7. Live manager currentExternalFrontmostPID returns the real frontmost PID and never restores self.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cu-focus-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = VirtualDesktopManager(snapshotURL: dir.appendingPathComponent("snapshot.json"))
        if let liveFront = manager.currentExternalFrontmostPID() {
            #expect(liveFront != getpid())
            #expect(!manager.restoreFocusIfStolen(previousPID: liveFront, targetPID: liveFront))
        }
    }

    @Test @MainActor
    func postMigrationRecaptureRequiresVerifiedAXWindowIDHandlesPartialResizeAndNeverReturnsStaleSnapshot() throws {
        let sameFrame = CGRect(x: 1500, y: 40, width: 1200, height: 800)
        let cgCandidates = [
            CUWindowSnapshot(windowID: 100, ownerName: "Google Chrome", name: "Docs", layer: 0, alpha: 1, bounds: sameFrame),
            CUWindowSnapshot(windowID: 200, ownerName: "Google Chrome", name: "Docs", layer: 0, alpha: 1, bounds: sameFrame),
        ]

        // Strict recapture: sibling listed FIRST with same frame and nil AX window ID MUST NOT match target 100,
        // even though target 100 is still alive in cgCandidates (prevents target screenshot + sibling AX tree mix).
        #expect(
            ComputerUseCore.matchCGWindow(
                axWindowID: nil,
                candidates: cgCandidates,
                preferredWindowID: 100,
                title: "Docs",
                frame: sameFrame,
                requireExactWindowID: true
            ) == nil
        )
        // Sibling with a different verified AX window ID (200) must also fail strict match for 100.
        #expect(
            ComputerUseCore.matchCGWindow(
                axWindowID: 200,
                candidates: cgCandidates,
                preferredWindowID: 100,
                title: "Docs",
                frame: sameFrame,
                requireExactWindowID: true
            ) == nil
        )
        // Only the verified AX window ID 100 matches under strict recapture.
        #expect(
            ComputerUseCore.matchCGWindow(
                axWindowID: 100,
                candidates: cgCandidates,
                preferredWindowID: 100,
                title: "Docs",
                frame: sameFrame,
                requireExactWindowID: true
            )?.windowID == 100
        )
        // Exact window ID list lookup refuses sibling fallback when migrated window closed.
        #expect(ComputerUseCore.exactWindowIndex(in: [200, 300], requiredWindowID: 100) == nil)
        #expect(ComputerUseCore.exactWindowIndex(in: [200, 100, 300], requiredWindowID: 100) == 1)

        let virtualBounds = CGRect(x: 1512, y: 0, width: 1440, height: 900)

        // Concurrent migration before ensureWindowIDOnVirtualDesktop: snapshot still holds physical-screen frame,
        // while live window already entered virtualBounds -> MUST report .geometryChanged(insideVirtualDesktop: true)
        // so dispatch recaptures instead of returning stale physical-screen coordinates.
        let concurrentMovedOutcome = VirtualDesktopManager.migrationOutcome(
            initialFrame: CGRect(x: 0, y: 32, width: 1200, height: 800),
            finalFrame: CGRect(x: 1632, y: 64, width: 1200, height: 800),
            displayBounds: virtualBounds
        )
        #expect(concurrentMovedOutcome == .geometryChanged(insideVirtualDesktop: true))

        // Partial migration: app accepted shrink (1512x950 -> 1400x832) but stayed on physical display ->
        // outcome MUST report .geometryChanged(insideVirtualDesktop: false) so dispatch recaptures/invalidates.
        let partialOutcome = VirtualDesktopManager.migrationOutcome(
            initialFrame: CGRect(x: 0, y: 32, width: 1512, height: 950),
            finalFrame: CGRect(x: 0, y: 32, width: 1400, height: 832),
            displayBounds: virtualBounds
        )
        #expect(partialOutcome == .geometryChanged(insideVirtualDesktop: false))
        let movedOutcome = VirtualDesktopManager.migrationOutcome(
            initialFrame: CGRect(x: 0, y: 32, width: 1200, height: 800),
            finalFrame: CGRect(x: 1632, y: 64, width: 1200, height: 800),
            displayBounds: virtualBounds
        )
        #expect(movedOutcome == .geometryChanged(insideVirtualDesktop: true))
        let unchangedOutcome = VirtualDesktopManager.migrationOutcome(
            initialFrame: CGRect(x: 0, y: 32, width: 1200, height: 800),
            finalFrame: CGRect(x: 1, y: 32, width: 1200, height: 800),
            displayBounds: virtualBounds
        )
        #expect(unchangedOutcome == .unchanged)

        // When recapture throws after migration/resize, never return a stale snapshot ID; instruct caller to re-query.
        let failedOutput = try BackgroundModeRuntime.resolvePostMigrationOutput(
            appName: "Google Chrome",
            windowTitle: "Docs",
            insideVirtualDesktop: false
        ) {
            throw ComputerUseError.windowNotFound(app: "Google Chrome", title: "Docs")
        }
        #expect(failedOutput.metadata == nil)
        #expect(!failedOutput.text.contains("ComputerUseNext Snapshot:"))
        #expect(failedOutput.text.contains("get_app_state"))

        // When recapture succeeds with fresh metadata, pass it through unchanged.
        let freshMeta = ComputerUseSnapshotMetadata(
            id: "fresh-snap-1",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            pid: 555,
            windowTitle: "Docs",
            windowID: 100,
            windowFrame: CGRectCodable(sameFrame),
            screenshotPath: nil,
            screenshotSize: nil,
            fingerprint: "fp-fresh",
            nodeSignatures: []
        )
        let okOutput = try BackgroundModeRuntime.resolvePostMigrationOutput(
            appName: "Google Chrome",
            windowTitle: "Docs"
        ) {
            ComputerUseCommandOutput(
                text: "Computer Use state (ComputerUseNext Snapshot: fresh-snap-1)",
                metadata: freshMeta
            )
        }
        #expect(okOutput.metadata == freshMeta)
        #expect(okOutput.text.contains("fresh-snap-1"))
    }

    @Test @MainActor
    func axFrameApplierStopsImmediatelyWhenWatchDeadlineAlreadyExpired() {
        let virtualBounds = CGRect(x: 1512, y: 0, width: 1440, height: 900)
        let initial = CGRect(x: 0, y: 32, width: 1512, height: 950)
        let target = VirtualDesktopLayout.targetFrame(for: initial.size, in: virtualBounds)
        let backend = FakeAXWindowFrameBackend(
            initialFrame: initial,
            enhancedUI: true,
            virtualBounds: virtualBounds,
            clampFirstMove: true
        )

        let applied = AXWindowFrameApplier.apply(
            target: target,
            to: backend,
            fallbackDisplayBounds: virtualBounds,
            verifyInside: { VirtualDesktopLayout.isFrame($0, inside: virtualBounds) },
            deadline: 99.0,
            now: { 100.0 }
        )
        #expect(applied == initial)
        #expect(backend.ops.isEmpty)

        // When a retry setPosition succeeds AND exhausts the watch budget at the exact same moment,
        // apply MUST still return the moved post-write frame (never stale pre-write x=0) so
        // VirtualDesktopManager records the window for "Bring Windows Here" restoration.
        var fakeClock: TimeInterval = 50.0
        let retryBackend = BudgetExhaustingRetryBackend(
            initialFrame: CGRect(x: 0, y: 32, width: 800, height: 600),
            onRetryMoveSucceeded: { fakeClock = 100.0 }
        )
        let retryTarget = CGRect(x: 1840, y: 80, width: 800, height: 600)
        let retryApplied = AXWindowFrameApplier.apply(
            target: retryTarget,
            to: retryBackend,
            fallbackDisplayBounds: virtualBounds,
            verifyInside: { VirtualDesktopLayout.isFrame($0, inside: virtualBounds) },
            deadline: 100.0,
            now: { fakeClock }
        )
        #expect(retryApplied.origin.x == 1840)
        #expect(VirtualDesktopLayout.didFrameChange(from: CGRect(x: 0, y: 32, width: 800, height: 600), to: retryApplied))

        // Even if post-write readFrame() returns nil after exhausting budget, `didIssueWrite` stays true
        // while `observedFrame` stays nil — conservatively recording recovery AND triggering recapture,
        // without falsely claiming `insideVirtualDesktop == true`.
        fakeClock = 50.0
        let nilReadBackend = BudgetExhaustingRetryBackend(
            initialFrame: CGRect(x: 0, y: 32, width: 800, height: 600),
            failReadAfterRetryMove: true,
            onRetryMoveSucceeded: { fakeClock = 100.0 }
        )
        let nilReadResult = AXWindowFrameApplier.applyWithResult(
            target: retryTarget,
            to: nilReadBackend,
            fallbackDisplayBounds: virtualBounds,
            verifyInside: { VirtualDesktopLayout.isFrame($0, inside: virtualBounds) },
            deadline: 100.0,
            now: { fakeClock }
        )
        #expect(nilReadResult.didIssueWrite)
        #expect(nilReadResult.observedFrame == nil)
        #expect(
            VirtualDesktopManager.shouldRecordMigrationRecovery(
                initialFrame: CGRect(x: 0, y: 32, width: 800, height: 600),
                applyResult: nilReadResult
            )
        )
        #expect(
            VirtualDesktopManager.migrationOutcome(
                initialFrame: CGRect(x: 0, y: 32, width: 800, height: 600),
                applyResult: nilReadResult,
                displayBounds: virtualBounds
            ) == .geometryChanged(insideVirtualDesktop: false)
        )

        // Transient nil readback after retry #1 (while moves 1 & 2 were rejected and budget remains)
        // MUST NOT fabricate `target` or short-circuit `verifyInside`: it must continue to move #3
        // so the window actually relocates to x=1840 instead of staying stranded at x=0.
        let transientNilBackend = TransientNilReadBackend(
            initialFrame: CGRect(x: 0, y: 32, width: 800, height: 600)
        )
        let transientResult = AXWindowFrameApplier.applyWithResult(
            target: retryTarget,
            to: transientNilBackend,
            fallbackDisplayBounds: virtualBounds,
            verifyInside: { VirtualDesktopLayout.isFrame($0, inside: virtualBounds) },
            maxRetries: 2,
            deadline: 100.0,
            now: { 50.0 }
        )
        #expect(transientNilBackend.moveCalls == 3)
        #expect(transientNilBackend.frame.origin.x == 1840)
        #expect(transientResult.observedFrame?.origin.x == 1840)
        #expect(transientResult.didIssueWrite)
        #expect(
            VirtualDesktopManager.migrationOutcome(
                initialFrame: CGRect(x: 0, y: 32, width: 800, height: 600),
                applyResult: transientResult,
                displayBounds: virtualBounds
            ) == .geometryChanged(insideVirtualDesktop: true)
        )
    }

    @Test
    func displayTopologySeparatesOnlineIsolationFromAwakeCursorBarrierAndTracksPrimaryHeight() {
        let primaryAwake = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondaryAsleep = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        let virtualBounds = CGRect(x: 2880, y: 0, width: 1440, height: 900)

        let mixedDisplays = [
            VirtualDesktopManager.DisplayDescriptor(id: 1, bounds: primaryAwake, isAsleep: false, isMirroredSecondary: false),
            VirtualDesktopManager.DisplayDescriptor(id: 2, bounds: secondaryAsleep, isAsleep: true, isMirroredSecondary: false),
            VirtualDesktopManager.DisplayDescriptor(id: 3, bounds: primaryAwake, isAsleep: false, isMirroredSecondary: true),
            VirtualDesktopManager.DisplayDescriptor(id: 99, bounds: virtualBounds, isAsleep: false, isMirroredSecondary: false),
        ]
        let mixedTopology = VirtualDesktopManager.resolveDisplayTopology(displays: mixedDisplays, excluding: 99)
        // Isolation keeps sleeping Display 2 (and excludes mirrored secondary Display 3 and virtual Display 99).
        #expect(mixedTopology.onlineBounds == [primaryAwake, secondaryAsleep])
        // Cursor barrier targets ONLY awake Display 1 so the human pointer is never trapped on sleeping Display 2.
        #expect(mixedTopology.interactiveBounds == [primaryAwake])
        let clamped = CursorBarrierRunner.clampedPoint(
            CGPoint(x: 2885, y: 400),
            physicalBounds: mixedTopology.interactiveBounds,
            virtualBounds: virtualBounds
        )
        #expect(clamped == CGPoint(x: 1438, y: 400))

        // When ALL physical displays are asleep, isolation still sees them and cursor barrier falls back to onlineBounds.
        let allAsleepDisplays = [
            VirtualDesktopManager.DisplayDescriptor(id: 1, bounds: primaryAwake, isAsleep: true, isMirroredSecondary: false),
            VirtualDesktopManager.DisplayDescriptor(id: 99, bounds: virtualBounds, isAsleep: false, isMirroredSecondary: false),
        ]
        let asleepTopology = VirtualDesktopManager.resolveDisplayTopology(displays: allAsleepDisplays, excluding: 99)
        #expect(asleepTopology.onlineBounds == [primaryAwake])
        #expect(asleepTopology.interactiveBounds == [primaryAwake])
        #expect(
            VirtualDesktopManager.isVirtualDisplayIsolated(
                virtualDisplayID: 99,
                virtualBounds: virtualBounds,
                physicalBounds: asleepTopology.onlineBounds,
                mainDisplayID: 1,
                isMirrored: false
            )
        )

        // Primary display height changing 900 -> 1080 shifts the AppKit confinement rect vertically by +180pt
        // even when the virtual display's Quartz rect stays unchanged.
        let vdQuartz = CGRect(x: 1512, y: 0, width: 1440, height: 900)
        let appKitAt900 = VirtualDesktopClickRipple.appKitRect(fromScreenRect: vdQuartz, primaryDisplayHeight: 900)
        let appKitAt1080 = VirtualDesktopClickRipple.appKitRect(fromScreenRect: vdQuartz, primaryDisplayHeight: 1080)
        #expect(appKitAt900 == CGRect(x: 1512, y: 0, width: 1440, height: 900))
        #expect(appKitAt1080 == CGRect(x: 1512, y: 180, width: 1440, height: 900))
    }

    @Test
    func daemonCursorPanelPlacementClipsArrowSpriteToVirtualDisplayAndPreservesHotspot() throws {
        let virtualAppKit = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        let cursorSize = CGSize(width: 160, height: 160)

        // Hotspot 5pt inside right edge and 8pt above bottom edge: panel clips strictly inside virtualAppKit,
        // while offsetting subview origin so hotspot (view midX/midY) remains pixel-exact.
        let rightEdgePoint = CGPoint(x: 2875, y: 8)
        let rightPlacement = try #require(
            DaemonCursor.panelPlacement(forScreen: rightEdgePoint, size: cursorSize, in: virtualAppKit)
        )
        #expect(virtualAppKit.contains(rightPlacement.panelFrame))
        #expect(rightPlacement.panelFrame.maxX == virtualAppKit.maxX)
        #expect(rightPlacement.panelFrame.minY == virtualAppKit.minY)
        #expect(rightPlacement.panelFrame.minX + rightPlacement.viewOrigin.x + cursorSize.width / 2 == rightEdgePoint.x)
        #expect(rightPlacement.panelFrame.minY + rightPlacement.viewOrigin.y + cursorSize.height / 2 == rightEdgePoint.y)

        // Hotspot 5pt inside left edge and 5pt below top edge: zero bleed onto physical monitor x < 1440.
        let leftEdgePoint = CGPoint(x: 1445, y: 895)
        let leftPlacement = try #require(
            DaemonCursor.panelPlacement(forScreen: leftEdgePoint, size: cursorSize, in: virtualAppKit)
        )
        #expect(virtualAppKit.contains(leftPlacement.panelFrame))
        #expect(leftPlacement.panelFrame.minX == virtualAppKit.minX)
        #expect(leftPlacement.panelFrame.maxY == virtualAppKit.maxY)
        #expect(leftPlacement.panelFrame.minX + leftPlacement.viewOrigin.x + cursorSize.width / 2 == leftEdgePoint.x)
        #expect(leftPlacement.panelFrame.minY + leftPlacement.viewOrigin.y + cursorSize.height / 2 == leftEdgePoint.y)

        // Point on the physical display outside virtualAppKit returns nil so the cursor panel is hidden.
        #expect(
            DaemonCursor.panelPlacement(forScreen: CGPoint(x: 1410, y: 400), size: cursorSize, in: virtualAppKit) == nil
        )
    }

    @Test @MainActor
    func notchOverlayControllerDynamicIgnoresMouseEventsClickThrough() throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }
        let controller = NotchOverlayController()
        let stream = VirtualDesktopStream()
        defer { controller.tearDown() }

        controller.show(
            stream: stream,
            virtualDisplayID: nil,
            virtualDisplayBounds: CGRect(x: 1920, y: 0, width: 1440, height: 900),
            taskTitle: "Linear",
            playEntrance: false
        )
        let vm = try #require(controller.viewModel)
        vm.setPresentationState(.compact, animated: false)

        let compactHit = NotchDimensions.compactHitRect(for: vm.anchor)
        let expandedFrame = NotchDimensions.panelFrame(for: vm.anchor, state: .expanded)
        let pointBelowCompact = CGPoint(x: expandedFrame.midX, y: compactHit.minY - 40)
        let pointSideOfCompact = CGPoint(x: expandedFrame.minX + 12, y: compactHit.midY)
        let pointInsideCompact = CGPoint(x: compactHit.midX, y: compactHit.midY)

        // In compact state, moving anywhere outside the compact pill makes the panel click-through at WindowServer level.
        controller.updatePointerInteraction(at: pointBelowCompact)
        #expect(controller.currentPanelIgnoresMouseEvents == true)

        controller.updatePointerInteraction(at: pointSideOfCompact)
        #expect(controller.currentPanelIgnoresMouseEvents == true)

        // Hovering the compact pill enables mouse reception for the click-to-expand interaction.
        controller.updatePointerInteraction(at: pointInsideCompact)
        #expect(controller.currentPanelIgnoresMouseEvents == false)

        // Expanding and hovering inside expanded card keeps interactive controls clickable,
        // while moving into the outer shadow margin passes clicks through.
        vm.handleMouseDown(at: pointInsideCompact)
        #expect(vm.presentationState == .expanded)
        controller.updatePointerInteraction(at: pointBelowCompact)
        #expect(controller.currentPanelIgnoresMouseEvents == false)

        let pointInShadowMargin = CGPoint(x: expandedFrame.midX, y: expandedFrame.minY + 4)
        controller.updatePointerInteraction(at: pointInShadowMargin)
        #expect(controller.currentPanelIgnoresMouseEvents == true)

        // Collapsing via clicking outside immediately restores click-through on frame 0.
        vm.handleMouseDown(at: pointInShadowMargin)
        #expect(vm.presentationState == .compact)
        controller.updatePointerInteraction(at: pointBelowCompact)
        #expect(controller.currentPanelIgnoresMouseEvents == true)

        // Stopping transitions to hidden and keeps click-through enabled.
        vm.requestStop()
        #expect(vm.presentationState == .hidden)
        #expect(controller.currentPanelIgnoresMouseEvents == true)
    }

    @Test @MainActor
    func notchTransitionsClearHoverAndGateClickThroughWithConstantExpandedPanel() {
        let anchor = NotchAnchorMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            hasHardwareNotch: false,
            notchWidth: 200,
            notchHeight: 28,
            displayStyle: NotchDisplayStyle.none
        )
        let vm = NotchViewModel(anchor: anchor, stream: VirtualDesktopStream(), taskTitle: "Linear")
        vm.setPresentationState(.compact, animated: false)

        let compactHit = NotchDimensions.compactHitRect(for: anchor)
        let compactCenter = CGPoint(x: compactHit.midX, y: compactHit.midY)
        let expandedFrame = NotchDimensions.panelFrame(for: anchor, state: .expanded)
        let pointInExpandedPaddingBelowCompact = CGPoint(x: expandedFrame.midX, y: compactHit.minY - 30)

        // Hover compact pill, then expand: hover clears and expanded body becomes interactive.
        vm.handleMouseMoved(at: compactCenter)
        #expect(vm.isCompactHovered)
        vm.handleMouseDown(at: compactCenter)
        #expect(vm.presentationState == .expanded)
        #expect(!vm.isCompactHovered)
        #expect(vm.containsInteractivePoint(pointInExpandedPaddingBelowCompact))

        // Collapse via top-band click: hover remains false (no competing hover spring on collapse),
        // and the lower region of the constant expanded panel immediately passes clicks through.
        vm.handleMouseDown(at: compactCenter)
        #expect(vm.presentationState == .compact)
        #expect(!vm.isCompactHovered)
        #expect(!vm.containsInteractivePoint(pointInExpandedPaddingBelowCompact))
        #expect(vm.containsInteractivePoint(compactCenter))
    }

    @Test
    func daemonCursorAndEffectsOrderingStaysElevatedOnVirtualDesktopAndWindowAnchoredOnPhysicalDisplay() {
        let vdBounds = CGRect(x: 1920, y: 0, width: 1440, height: 900)
        let screenSaver = 1000
        let targetAnchor = CursorAnchor.window(number: 4242, layer: 0)

        // Confined to the isolated virtual desktop: pointer (+2), ripple (+1), and badge (+3)
        // must never be demoted to layer 0 on `.window` actions (otherwise popovers/sheets/windows bury them).
        #expect(
            DaemonCursor.resolvedWindowOrdering(
                for: targetAnchor,
                confinementAppKitBounds: vdBounds,
                screenSaverLevel: screenSaver
            ) == .elevated(level: 1002)
        )
        #expect(
            VirtualDesktopClickRipple.resolvedRippleOrdering(
                confinementAppKitBounds: vdBounds,
                windowAnchor: targetAnchor,
                screenSaverLevel: screenSaver
            ) == .elevated(level: 1001)
        )
        #expect(
            VirtualDesktopClickRipple.resolvedBadgeOrdering(
                confinementAppKitBounds: vdBounds,
                windowAnchor: targetAnchor,
                cursorWindowNumber: 7777,
                screenSaverLevel: screenSaver
            ) == .elevated(level: 1003)
        )

        // Physical display (plain background mode or after "Bring Windows Here"):
        // cursor, ripple, and badge stay anchored at the target window's layer so
        // unrelated user foreground windows occlude them naturally.
        #expect(
            DaemonCursor.resolvedWindowOrdering(
                for: targetAnchor,
                confinementAppKitBounds: nil,
                screenSaverLevel: screenSaver
            ) == .aboveWindow(number: 4242, layer: 0)
        )
        #expect(
            VirtualDesktopClickRipple.resolvedRippleOrdering(
                confinementAppKitBounds: nil,
                windowAnchor: targetAnchor,
                screenSaverLevel: screenSaver
            ) == .aboveWindow(number: 4242, layer: 0)
        )
        #expect(
            VirtualDesktopClickRipple.resolvedBadgeOrdering(
                confinementAppKitBounds: nil,
                windowAnchor: targetAnchor,
                cursorWindowNumber: 7777,
                screenSaverLevel: screenSaver
            ) == .aboveWindow(number: 7777, layer: 0)
        )
        #expect(
            VirtualDesktopClickRipple.resolvedBadgeOrdering(
                confinementAppKitBounds: nil,
                windowAnchor: targetAnchor,
                cursorWindowNumber: 0,
                screenSaverLevel: screenSaver
            ) == .aboveWindow(number: 4242, layer: 0)
        )
        #expect(
            DaemonCursor.resolvedWindowOrdering(
                for: .display(screenID: 1),
                confinementAppKitBounds: nil,
                screenSaverLevel: screenSaver
            ) == .elevated(level: 1002)
        )
    }

    @Test
    func cursorConfinementPolicyReleasesConfinementForPhysicalWindows() {
        let vdBounds = CGRect(x: 1920, y: 0, width: 1440, height: 900)
        let windowOnVD = CGRect(x: 2000, y: 100, width: 1000, height: 700)
        let windowOnMain = CGRect(x: 100, y: 80, width: 1000, height: 700)

        #expect(
            BackgroundModeRuntime.shouldConfineCursorToVirtualDesktop(
                virtualDesktopActive: true,
                virtualDisplayBounds: vdBounds,
                targetWindowFrame: windowOnVD
            )
        )
        // Window brought back to main screen (or refused migration) must release
        // virtual-display confinement so `hiddenByConfinement` does not hide the pointer.
        #expect(
            !BackgroundModeRuntime.shouldConfineCursorToVirtualDesktop(
                virtualDesktopActive: true,
                virtualDisplayBounds: vdBounds,
                targetWindowFrame: windowOnMain
            )
        )
        // Inactive virtual desktop or empty bounds never confines.
        #expect(
            !BackgroundModeRuntime.shouldConfineCursorToVirtualDesktop(
                virtualDesktopActive: false,
                virtualDisplayBounds: vdBounds,
                targetWindowFrame: windowOnVD
            )
        )
        #expect(
            !BackgroundModeRuntime.shouldConfineCursorToVirtualDesktop(
                virtualDesktopActive: true,
                virtualDisplayBounds: .zero,
                targetWindowFrame: windowOnVD
            )
        )
        // Nil target frame on active virtual desktop stays confined.
        #expect(
            BackgroundModeRuntime.shouldConfineCursorToVirtualDesktop(
                virtualDesktopActive: true,
                virtualDisplayBounds: vdBounds,
                targetWindowFrame: nil
            )
        )
    }

    @Test
    @MainActor
    func aPhysicalScreenStartReleasesAnEarlierVirtualDesktopConfinement() async throws {
        let stale = CGRect(x: 1920, y: 0, width: 1440, height: 900)
        DaemonCursor.shared.confinementAppKitBounds = stale
        VirtualDesktopClickRipple.shared.confinementAppKitBounds = stale
        defer { DaemonCursor.shared.tearDown() }

        let runtime = BackgroundModeRuntime()
        try await runtime.activate(payload: SessionControl(op: .start, background: BackgroundStartArgs(virtualDesktop: false)))

        #expect(DaemonCursor.shared.confinementAppKitBounds == nil)
        #expect(VirtualDesktopClickRipple.shared.confinementAppKitBounds == nil)
        #expect(DaemonCursor.shared.emitClickRipples)
        #expect(DaemonCursor.panelPlacement(forScreen: CGPoint(x: 400, y: 300), in: DaemonCursor.shared.confinementAppKitBounds) != nil)
    }

    @Test
    @MainActor
    func virtualDesktopStreamDeliversFramesOffMainActorAndDropsStaleGenerations() {
        guard #available(macOS 14.0, *) else { return }

        let stream = VirtualDesktopStream()
        let hostView = SurfaceHostNSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        hostView.attach(to: stream)
        defer { hostView.detach() }

        #expect(hostView.contentLayer.delegate == nil)
        #expect(hostView.contentLayer.contents == nil)

        let activeGen = stream.currentSinkGeneration
        let group = DispatchGroup()
        let result = LockedDeliveryResult()

        // Deliver a real IOSurface from a background thread while MainActor is synchronously
        // blocked inside `group.wait()` — proving frame updates never stall on MainActor during
        // `DaemonCursor` approach animations or synchronous click priming.
        group.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            defer { group.leave() }
            let ranOffMain = !Thread.isMainThread
            let props: [CFString: Any] = [
                kIOSurfaceWidth: 16,
                kIOSurfaceHeight: 16,
                kIOSurfaceBytesPerElement: 4,
                kIOSurfaceBytesPerRow: 64,
                kIOSurfaceAllocSize: 16 * 64,
                kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
            ]
            if let surface = IOSurfaceCreate(props as CFDictionary) {
                let updated = stream.deliverSurfaceOffMainActor(surface, generation: activeGen)
                result.record(updated: updated, ranOffMain: ranOffMain)
            }
        }

        group.wait()
        let recorded = result.snapshot()
        #expect(recorded.ranOffMain)
        #expect(recorded.updated == 1)
        #expect(hostView.contentLayer.contents != nil)

        // Stopping invalidates the previous generation so stale in-flight frames are dropped.
        stream.stopSync()
        let staleProps: [CFString: Any] = [
            kIOSurfaceWidth: 8,
            kIOSurfaceHeight: 8,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: 32,
            kIOSurfaceAllocSize: 8 * 32,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ]
        let staleSurface = IOSurfaceCreate(staleProps as CFDictionary)!
        #expect(stream.deliverSurfaceOffMainActor(staleSurface, generation: activeGen) == 0)
    }

    @Test
    @MainActor
    func vectorFallbackDrawsBlueCursor() {
        let width = 64
        let height = 64
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            Issue.record("Failed to allocate RGBA bitmap context")
            return
        }

        ActionOverlayCursorView.drawVectorFallback(
            in: ctx,
            rect: CGRect(x: 0, y: 0, width: width, height: height)
        )

        var bluePixels = 0
        var whitePixels = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i])
            let g = Int(pixels[i + 1])
            let b = Int(pixels[i + 2])
            let a = Int(pixels[i + 3])
            if a > 200 && b > 180 && r < 80 {
                bluePixels += 1
            } else if a > 200 && r > 220 && g > 220 && b > 220 {
                whitePixels += 1
            }
        }
        #expect(bluePixels > 100)
        #expect(whitePixels > 50)
    }

    private static let notchedAnchor = NotchAnchorMetrics(
        screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        hasHardwareNotch: true,
        notchWidth: 188,
        notchHeight: 32
    )

    private static let dynamicIslandAnchor = NotchAnchorMetrics(
        screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 993),
        hasHardwareNotch: true,
        notchWidth: 122,
        notchHeight: 38,
        displayStyle: .dynamicIsland
    )

    private static func element(role: String, subrole: String = "", title: String) -> CachedNodeSignature {
        CachedNodeSignature(depth: 1, role: role, subrole: subrole, title: title, identifier: "", childIndexAmongSameRole: 0)
    }
}

@MainActor
private final class FakeRuntime: ModeRuntime {
    var deactivations = 0
    var dispatches = 0
    var recordedThinking: [String] = []

    func activate(payload _: SessionControl) async throws {}

    func deactivate() {
        deactivations += 1
    }

    func dispatch(args _: [String]) async -> DaemonResponse {
        dispatches += 1
        return .success("ok")
    }

    func recordThinking(_ text: String) {
        recordedThinking.append(text)
    }
}

@MainActor
private final class SuspendingRuntime: ModeRuntime {
    var deactivations = 0
    private var continuation: CheckedContinuation<Void, Never>?
    var isSuspended: Bool { continuation != nil }

    func activate(payload _: SessionControl) async throws {
        await withCheckedContinuation { cont in
            self.continuation = cont
        }
    }

    func resumeActivation() {
        let cont = continuation
        continuation = nil
        cont?.resume()
    }

    func deactivate() {
        deactivations += 1
    }

    func dispatch(args _: [String]) async -> DaemonResponse {
        .success("ok")
    }
}

@MainActor
private final class FakeAXWindowFrameBackend: AXWindowFrameBackend {
    var frame: CGRect
    var enhancedUI: Bool
    let virtualBounds: CGRect
    var clampNextMove: Bool
    var ops: [String] = []

    init(initialFrame: CGRect, enhancedUI: Bool, virtualBounds: CGRect, clampFirstMove: Bool) {
        self.frame = initialFrame
        self.enhancedUI = enhancedUI
        self.virtualBounds = virtualBounds
        self.clampNextMove = clampFirstMove
    }

    func readFrame() -> CGRect? {
        frame
    }

    func setPosition(_ origin: CGPoint) {
        ops.append("pos(\(Int(origin.x)),\(Int(origin.y)))")
        if frame.width > virtualBounds.width || frame.height > virtualBounds.height {
            // Oversized window cannot cross onto the smaller virtual display; WindowServer clamps it on main.
            frame.origin = CGPoint(x: min(origin.x, 120), y: max(32, origin.y))
            return
        }
        if clampNextMove {
            // Simulate a first cross-display write partially clamped across the boundary.
            clampNextMove = false
            frame.origin = CGPoint(x: virtualBounds.minX - 400, y: origin.y)
            return
        }
        frame.origin = origin
    }

    func setSize(_ size: CGSize) {
        ops.append("size(\(Int(size.width)),\(Int(size.height)))")
        frame.size = size
    }

    func isEnhancedUserInterfaceEnabled() -> Bool {
        enhancedUI
    }

    func setEnhancedUserInterfaceEnabled(_ enabled: Bool) {
        ops.append("enhancedUI(\(enabled))")
        enhancedUI = enabled
    }
}

@MainActor
private final class BudgetExhaustingRetryBackend: AXWindowFrameBackend {
    var frame: CGRect
    var moveCalls = 0
    var failReadAfterRetryMove: Bool
    var onRetryMoveSucceeded: () -> Void

    init(
        initialFrame: CGRect,
        failReadAfterRetryMove: Bool = false,
        onRetryMoveSucceeded: @escaping () -> Void
    ) {
        self.frame = initialFrame
        self.failReadAfterRetryMove = failReadAfterRetryMove
        self.onRetryMoveSucceeded = onRetryMoveSucceeded
    }

    func readFrame() -> CGRect? {
        if failReadAfterRetryMove && moveCalls >= 2 {
            return nil
        }
        return frame
    }

    func setPosition(_ origin: CGPoint) {
        moveCalls += 1
        if moveCalls == 1 {
            // First move rejected by the app; window remains at x = 0.
            return
        }
        // Retry move succeeds AND exhausts the watch deadline simultaneously.
        frame.origin = origin
        onRetryMoveSucceeded()
    }

    func setSize(_ size: CGSize) {
        frame.size = size
    }

    func isEnhancedUserInterfaceEnabled() -> Bool { false }
    func setEnhancedUserInterfaceEnabled(_: Bool) {}
}

@MainActor
private final class TransientNilReadBackend: AXWindowFrameBackend {
    var frame: CGRect
    var moveCalls = 0
    private var nilReturnedForMove2 = false

    init(initialFrame: CGRect) {
        self.frame = initialFrame
    }

    func readFrame() -> CGRect? {
        if moveCalls == 2 && !nilReturnedForMove2 {
            nilReturnedForMove2 = true
            return nil
        }
        return frame
    }

    func setPosition(_ origin: CGPoint) {
        moveCalls += 1
        // Moves 1 and 2 are rejected by the app; move 3 succeeds.
        if moveCalls >= 3 {
            frame.origin = origin
        }
    }

    func setSize(_ size: CGSize) {
        frame.size = size
    }

    func isEnhancedUserInterfaceEnabled() -> Bool { false }
    func setEnhancedUserInterfaceEnabled(_: Bool) {}
}

private final class LockedDeliveryResult: @unchecked Sendable {
    private let lock = NSLock()
    private var updated = 0
    private var ranOffMain = false

    func record(updated: Int, ranOffMain: Bool) {
        lock.withLock {
            self.updated = updated
            self.ranOffMain = ranOffMain
        }
    }

    func snapshot() -> (updated: Int, ranOffMain: Bool) {
        lock.withLock { (updated, ranOffMain) }
    }
}
