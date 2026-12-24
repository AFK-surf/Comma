import AppKit
@testable import CUShared
import os
import SwiftUI
import XCTest
@testable import CommaComputerUseDaemon

final class PermissionGuideStepsTests: XCTestCase {
    private let appURL = URL(fileURLWithPath: "/Users/example/Applications/Comma Computer Use.app")

    private func variant(_ major: Int, _ minor: Int) -> PermissionGuideVariant {
        PermissionGuideVariant(
            systemVersion: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
        )
    }

    func testStepGuideStartsAtMacOS27Point3() {
        for (major, minor) in [(14, 0), (26, 4), (27, 0), (27, 2)] {
            XCTAssertEqual(variant(major, minor), .addToList, "\(major).\(minor)")
        }
        for (major, minor) in [(27, 3), (27, 4), (28, 0)] {
            XCTAssertEqual(variant(major, minor), .steps, "\(major).\(minor)")
        }
    }

    @MainActor
    func testScreenRecordingRequestAddsTheAppOnlyFromMacOS27Point3() async {
        func requests(_ variant: PermissionGuideVariant, _ pane: PermissionPane) async -> Int {
            let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: variant)
            var opened: [PermissionPane] = []
            var count = 0
            controller.openSettings = { opened.append($0) }
            controller.requestScreenRecording = { count += 1 }
            controller.waitForSettings = {}
            controller.authorize(pane: pane)
            await controller.screenRecordingRequest?.value
            controller.closePanel()
            XCTAssertEqual(opened, [pane])
            return count
        }
        let before = await requests(variant(27, 2), .screenRecording)
        let screenRecording = await requests(variant(27, 3), .screenRecording)
        let accessibility = await requests(variant(27, 3), .accessibility)
        XCTAssertEqual([before, screenRecording, accessibility], [0, 1, 0])
    }

    @MainActor
    func testLeavingScreenRecordingCancelsItsRequest() async {
        for leave in [{ $0.closePanel() }, { $0.authorize(pane: .accessibility) }] as [(PermissionGuideController) -> Void] {
            let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: variant(27, 3))
            var count = 0
            controller.openSettings = { _ in }
            controller.requestScreenRecording = { count += 1 }
            let (settings, comeForward) = AsyncStream<Void>.makeStream()
            controller.waitForSettings = { for await _ in settings { break } }
            controller.authorize(pane: .screenRecording)
            let request = controller.screenRecordingRequest
            XCTAssertNotNil(request)
            leave(controller)
            comeForward.yield()
            await request?.value
            XCTAssertEqual(count, 0)
            controller.closePanel()
        }
    }

    @MainActor
    func testCopyPathOpensFinderOnlyBeforeMacOS27Point3() {
        func result(_ variant: PermissionGuideVariant) -> (copied: [String], revealed: [URL]) {
            let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: variant)
            var copied: [String] = []
            var revealed: [URL] = []
            controller.copyPathToPasteboard = { copied.append($0) }
            controller.revealAppInFinder = { revealed.append($0) }
            controller.revealAndCopyTargetApp()
            XCTAssertEqual(controller.actionFeedback, .copiedAndRevealed)
            controller.closePanel()
            return (copied, revealed)
        }
        XCTAssertEqual(result(variant(27, 2)).copied, [appURL.path])
        XCTAssertEqual(result(variant(27, 2)).revealed, [appURL])
        XCTAssertEqual(result(variant(27, 3)).copied, [appURL.path])
        XCTAssertEqual(result(variant(27, 3)).revealed, [])
    }

    /// The warning dialog is centered on System Settings and reaches 50 pt below it; its Allow button is at the bottom.
    func testStepGuideLeavesSystemSettingsAndItsDialogsUncovered() {
        let screen = CGRect(x: 0, y: 80, width: 1440, height: 787)
        for x in [12.0, 350.0, 688.0] {
            let settings = CGRect(x: x, y: 186, width: 740, height: 625)
            let dialogs = settings.union(settings.offsetBy(dx: 0, dy: -50))
            let placement = PermissionGuidePlacement.beside(settings, in: screen, height: { _ in 300 })
            XCTAssertFalse(placement.frame.intersects(dialogs), "Settings at \(x)")
            XCTAssertTrue(screen.contains(placement.frame), "Settings at \(x)")
            XCTAssertEqual(placement.settingsDirection, placement.frame.minX > settings.minX ? .left : .right)
        }
    }

    /// Places measured in macOS 27.3: System Settings is 740 pt wide, its sidebar 230 pt; the warning dialog is 540 pt
    /// wide.
    func testStepGuideLeavesControlsUncoveredOnANarrowScreen() {
        let screen = CGRect(x: 0, y: 80, width: 1024, height: 658)
        for x in stride(from: 0.0, through: 284, by: 4) {
            let settings = CGRect(x: x, y: 86, width: 740, height: 625)
            let controls = [
                "list switches": CGRect(x: settings.maxX - 70, y: settings.minY, width: 44, height: 625),
                "add button": CGRect(x: x + 252, y: settings.minY, width: 24, height: 625),
                "warning buttons": CGRect(x: settings.midX + 170, y: settings.minY, width: 54, height: 575),
                "Override System Protections": CGRect(x: settings.midX - 250, y: settings.minY + 164, width: 200, height: 26),
                "Allow and Cancel": CGRect(x: settings.midX - 250, y: settings.minY - 30, width: 490, height: 26),
            ]
            let placement = PermissionGuidePlacement.beside(settings, in: screen, height: { _ in 420 })
            XCTAssertTrue(screen.contains(placement.frame), "Settings at \(x)")
            for (name, frame) in controls {
                XCTAssertFalse(placement.frame.intersects(frame), "\(name), Settings at \(x)")
            }
        }
    }

    func testStepsNameTheButtonsOfMacOS27Point3() {
        func steps(_ pane: PermissionPane, _ locale: String) -> String {
            PermissionGuideSteps.make(pane: pane, appDisplayName: "Comma Computer Use", localeIdentifier: locale)
                .steps.joined(separator: "\n")
        }
        let expected: [(PermissionPane, String, [String])] = [
            (.accessibility, "en", ["Recently Requested", "Choose App…", "Override System Protections", "Choose Apps"]),
            (.accessibility, "zh-Hans", ["最近请求", "选取App…", "覆盖系统保护", "选取App”"]),
            (.accessibility, "zh-Hant-TW", ["最近要求", "選擇 App⋯", "覆蓋系統防護", "選擇App」"]),
            (.accessibility, "zh-Hant-HK", ["最近要求", "選擇App⋯", "覆蓋系統保護", "選擇App」"]),
            (.screenRecording, "en", ["Open System Settings", "Later"]),
            (.screenRecording, "zh-Hans", ["打开系统设置", "以后"]),
            (.screenRecording, "zh-Hant-TW", ["打開系統設定", "稍後"]),
        ]
        for (pane, locale, names) in expected {
            let text = steps(pane, locale)
            for name in names + ["Comma Computer Use"] {
                XCTAssertTrue(text.contains(name), "\(name) missing for \(locale)")
            }
        }
    }

    /// macOS offers full access only when the app is added. An app that is in the list with chosen apps comes off first.
    func testOnlyAnAppWithChosenAppsIsRemovedFirst() {
        for locale in ["en", "zh-Hans", "zh-Hant-TW", "zh-Hant-HK"] {
            func steps(_ pane: PermissionPane, chosenAppsOnly: Bool) -> [String] {
                PermissionGuideSteps.make(
                    pane: pane, appDisplayName: "Comma Computer Use", localeIdentifier: locale, chosenAppsOnly: chosenAppsOnly
                ).steps
            }
            let first = steps(.accessibility, chosenAppsOnly: false)
            let chosen = steps(.accessibility, chosenAppsOnly: true)
            XCTAssertEqual(first.count, 3, locale)
            XCTAssertEqual(Array(chosen.dropFirst()), first, locale)
            XCTAssertTrue(chosen[0].contains("−") && chosen[0].contains("Comma Computer Use"), locale)
            XCTAssertEqual(steps(.screenRecording, chosenAppsOnly: true), steps(.screenRecording, chosenAppsOnly: false))
        }
    }

    @MainActor
    func testOpenPanelGrowsInPlaceForTheRemovalStep() throws {
        let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: variant(27, 3))
        controller.openSettings = { _ in }
        controller.authorize(pane: .accessibility)
        defer { controller.closePanel() }
        let panel = try XCTUnwrap(controller.panel)
        let screen = NSScreen.screens.first?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        panel.snap(to: CGRect(x: screen.minX, y: screen.maxY - 640, width: 740, height: 625))
        let before = panel.frame
        controller.chosenAppsOnly = true
        XCTAssertGreaterThan(panel.frame.height, before.height)
        XCTAssertEqual(panel.frame.maxY, before.maxY, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minX, before.minX, accuracy: 0.5)
        controller.chosenAppsOnly = false
        XCTAssertEqual(panel.frame, before)
    }

    /// The real panel heights on a narrow screen. While the app is in the list, only the buttons that remove it are
    /// there; the dialogs of the grant come after the removal, when the panel has three steps again.
    @MainActor
    func testPanelLeavesTheButtonsOfItsStepsUncovered() {
        let screen = CGRect(x: 0, y: 80, width: 1024, height: 658)
        for locale in ["en", "zh-Hans", "zh-Hant-TW"] {
            for chosenAppsOnly in [false, true] {
                let controller = PermissionGuideController(
                    targetAppURL: appURL, localeIdentifier: locale, variant: variant(27, 3)
                )
                controller.openSettings = { _ in }
                controller.authorize(pane: .accessibility)
                controller.chosenAppsOnly = chosenAppsOnly
                defer { controller.closePanel() }
                func height(_ width: CGFloat) -> CGFloat {
                    let host = NSHostingView(rootView: PermissionGuidePanelView(controller: controller).frame(width: width))
                    host.layoutSubtreeIfNeeded()
                    return host.fittingSize.height
                }
                let measured = height(250)
                for x in stride(from: 0.0, through: 284, by: 4) {
                    let settings = CGRect(x: x, y: 86, width: 740, height: 625)
                    let controls = [
                        "+, − and the app's name": CGRect(x: x + 252, y: settings.minY, width: 460, height: 625),
                        "Done": CGRect(x: settings.midX + 146, y: settings.minY, width: 64, height: 625),
                        "Modify Settings and Cancel": CGRect(x: settings.midX - 114, y: settings.minY, width: 228, height: 625),
                    ].merging(chosenAppsOnly ? [:] : [
                        "Override System Protections": CGRect(x: settings.midX - 250, y: settings.minY + 164, width: 200, height: 26),
                        "Allow and Cancel": CGRect(x: settings.midX - 250, y: settings.minY - 30, width: 490, height: 26),
                    ]) { $1 }
                    let placement = PermissionGuidePlacement.beside(settings, in: screen, height: { width in
                        width == 250 ? measured : height(width)
                    })
                    XCTAssertTrue(screen.contains(placement.frame), "\(locale), Settings at \(x)")
                    for (name, frame) in controls {
                        XCTAssertFalse(placement.frame.intersects(frame), "\(name), \(locale), Settings at \(x)")
                    }
                }
            }
        }
    }

    @MainActor
    func testCopyFeedbackDoesNotChangeStepGuideHeight() {
        for pane in PermissionPane.allCases {
            let controller = PermissionGuideController(targetAppURL: appURL, localeIdentifier: "en", variant: variant(27, 3))
            controller.openSettings = { _ in }
            controller.requestScreenRecording = {}
            controller.copyPathToPasteboard = { _ in }
            controller.authorize(pane: pane)
            func height() -> CGFloat {
                let host = NSHostingView(rootView: PermissionGuidePanelView(controller: controller).frame(width: 250))
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
            let before = height()
            controller.revealAndCopyTargetApp()
            XCTAssertGreaterThan(before, 0)
            XCTAssertEqual(height(), before, accuracy: 0.5)
            controller.closePanel()
        }
    }

    func testChosenAppsAloneAreNotFullAccessFromMacOS27Point3() {
        let answers = [(false, false), (false, true), (true, false), (true, true)]
        func full(_ variant: PermissionGuideVariant) -> [Bool] {
            answers.map { variant.hasFullAccessibility(trusted: $0.0, postsEvents: $0.1) }
        }
        XCTAssertEqual(full(variant(27, 2)), [false, false, true, true])
        XCTAssertEqual(full(variant(27, 3)), [false, false, false, true])
    }

    /// "Choose Apps" makes this process trusted. Its answer stays the same when the user then gives full access.
    @MainActor
    func testChosenAppsKeepTheGuideOpenUntilFullAccess() async {
        let full = OSAllocatedUnfairLock(initialState: false)
        var trusted = false
        var closes = 0
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .screenRecording || trusted },
            freshProbe: { newProcess(true, chosenAppsOnly: !full.withLock { $0 }) },
            showSuccess: {}
        )
        model.onAllGranted = { closes += 1 }
        model.onAuthorize = { opened.append($0) }
        model.beginAuthorization(.accessibility)
        trusted = true
        for _ in 0 ..< 3 {
            model.refresh()
            XCTAssertFalse(model.allGranted)
            _ = await model.freshCheck?.value
        }
        XCTAssertFalse(model.allGranted)
        XCTAssertNil(model.autoCloseTask)

        full.withLock { $0 = true }
        for _ in 0 ..< 5 {
            model.refresh()
            _ = await model.freshCheck?.value
        }
        XCTAssertTrue(model.allGranted)
        await model.autoCloseTask?.value
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(opened, [.accessibility])
        model.stopPolling()
    }

    /// The guide's removal step follows the list: there while the app has chosen apps only, never on the way from no
    /// access to full access.
    @MainActor
    func testRemovalStepIsThereOnlyWhileTheAppHasChosenApps() async {
        let list = OSAllocatedUnfairLock(initialState: newProcess(true, accessibility: false))
        var trusted = false
        var told: [Bool] = []
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .screenRecording || trusted }, freshProbe: { list.withLock { $0 } }, showSuccess: {}
        )
        model.onChosenAppsOnly = { if told.last != $0 { told.append($0) } }
        func change(to answer: FreshPermissions?, trusted now: Bool) async {
            list.withLock { $0 = answer }
            trusted = now
            for _ in 0 ..< 2 {
                model.refresh()
                _ = await model.freshCheck?.value
            }
        }
        model.beginAuthorization(.accessibility)
        await change(to: newProcess(true, accessibility: false), trusted: false)
        XCTAssertEqual(told, [false], "not in the list")
        await change(to: newProcess(true, chosenAppsOnly: true), trusted: true)
        XCTAssertEqual(told, [false, true], "Choose Apps")
        await change(to: newProcess(true, accessibility: false), trusted: false)
        XCTAssertEqual(told, [false, true, false], "removed")
        await change(to: newProcess(true), trusted: true)
        XCTAssertTrue(model.allGranted)
        XCTAssertEqual(told, [false, true, false], "full access")
        model.stopPolling()
    }

    /// This process can say for about a second longer that it is trusted. Only the new process tells an app that was
    /// removed from an app with chosen apps.
    @MainActor
    func testOnlyTheNewProcessTellsChosenAppsFromRemoved() async {
        func told(_ answer: FreshPermissions?) async -> Bool? {
            var last: Bool?
            let model = PermissionAuthViewModel(
                permissionProbe: { _ in true }, freshProbe: { answer }, showSuccess: {}
            )
            model.onChosenAppsOnly = { last = $0 }
            model.beginAuthorization(.accessibility)
            model.startPolling()
            _ = await model.freshCheck?.value
            XCTAssertFalse(model.allGranted)
            model.stopPolling()
            return last
        }
        let removed = await told(newProcess(true, accessibility: false))
        let chosenApps = await told(newProcess(true, chosenAppsOnly: true))
        XCTAssertEqual(removed, false)
        XCTAssertEqual(chosenApps, true)
    }

    /// Screen recording is turned off while the last process before the close is still busy. Its old yes does not close
    /// the window.
    @MainActor
    func testAnswerFromBeforeAChangeDoesNotCloseTheWindow() async {
        let mayAnswer = DispatchSemaphore(value: 0)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let (asked, didAsk) = AsyncStream<Void>.makeStream()
        var recording = true
        var closes = 0
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility || recording },
            freshProbe: {
                switch calls.withLock({ $0 += 1; return $0 }) {
                case 1: return newProcess(true)
                case 2:
                    didAsk.yield()
                    mayAnswer.wait()
                    return newProcess(true)
                default: return newProcess(false)
                }
            },
            showSuccess: {}
        )
        model.onAllGranted = { closes += 1 }
        model.startPolling()
        let close = model.autoCloseTask
        XCTAssertNotNil(close)
        for await _ in asked { break }
        recording = false
        model.refresh()
        mayAnswer.signal()
        await close?.value
        XCTAssertEqual(closes, 0)
        model.refresh()
        while let check = model.freshCheck { _ = await check.value }
        await model.autoCloseTask?.value
        XCTAssertFalse(isScreenRecordingGranted(model))
        XCTAssertEqual(closes, 0)
        model.stopPolling()
    }

    /// The guide stays open with chosen apps: few processes while nothing changes, one at once after a change.
    @MainActor
    func testStableChosenAppsAreAskedLessOften() async {
        let count = OSAllocatedUnfairLock(initialState: 0)
        var trusted = false
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .screenRecording || trusted },
            freshProbe: { count.withLock { $0 += 1 }; return newProcess(true, chosenAppsOnly: true) }
        )
        func processes(_ refreshes: Int) async -> Int {
            count.withLock { $0 = 0 }
            for _ in 0 ..< refreshes {
                model.refresh()
                while let check = model.freshCheck { _ = await check.value }
            }
            return count.withLock { $0 }
        }
        model.beginAuthorization(.accessibility)
        trusted = true
        _ = await processes(3)
        let stable = await processes(12)
        XCTAssertEqual(stable, 3)
        trusted = false
        let changed = await processes(1)
        XCTAssertGreaterThanOrEqual(changed, 1)
        model.stopPolling()
    }

    /// Full access became chosen apps, and this process saw no change.
    @MainActor
    func testComingBackToTheWindowAsksAgain() async {
        let answer = OSAllocatedUnfairLock(initialState: newProcess(false))
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility }, freshProbe: { answer.withLock { $0 } }, showSuccess: {}
        )
        model.startPolling()
        while let check = model.freshCheck { _ = await check.value }
        XCTAssertEqual(model.rows.filter(\.granted).map(\.pane), [.accessibility])
        answer.withLock { $0 = newProcess(false, chosenAppsOnly: true) }
        model.windowDidBecomeKey()
        while let check = model.freshCheck { _ = await check.value }
        XCTAssertEqual(model.rows.filter(\.granted).map(\.pane), [])
        model.stopPolling()
    }

    /// A process that started before the grant says no after it. That is not "Choose Apps".
    @MainActor
    func testAnswerFromBeforeAGrantIsNotChosenApps() async {
        let mayAnswer = DispatchSemaphore(value: 0)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        var trusted = false
        var told: Set<Bool> = []
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .screenRecording || trusted },
            freshProbe: {
                let first = calls.withLock { $0 += 1; return $0 == 1 }
                if first { mayAnswer.wait() }
                return newProcess(true, accessibility: !first)
            },
            showSuccess: {}
        )
        model.onChosenAppsOnly = { told.insert($0) }
        model.startPolling()
        let check = model.freshCheck
        XCTAssertNotNil(check)
        trusted = true
        model.refresh()
        mayAnswer.signal()
        _ = await check?.value
        model.refresh()
        _ = await model.freshCheck?.value
        XCTAssertTrue(model.allGranted)
        XCTAssertEqual(told, [false])
        model.stopPolling()
    }

    /// The window opens when only some apps are allowed already.
    @MainActor
    func testWindowShownWithChosenAppsAsksForFullAccess() async {
        var closes = 0
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(
            permissionProbe: { _ in true }, freshProbe: { newProcess(true, chosenAppsOnly: true) }, showSuccess: {}
        )
        model.onAllGranted = { closes += 1 }
        model.onAuthorize = { opened.append($0) }
        model.startPolling()
        let close = model.autoCloseTask
        _ = await model.freshCheck?.value
        await close?.value
        XCTAssertEqual(model.rows.filter(\.granted).map(\.pane), [.screenRecording])
        XCTAssertEqual(closes, 0)
        XCTAssertEqual(opened, [])
        model.stopPolling()
    }

    @MainActor
    func testGuideClosedWithChosenAppsStaysClosed() async {
        var trusted = false
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .screenRecording || trusted }, freshProbe: { newProcess(true, chosenAppsOnly: true) }
        )
        model.onAuthorize = { opened.append($0) }
        model.beginAuthorization(.accessibility)
        trusted = true
        model.refresh()
        model.guideDidClose()
        for _ in 0 ..< 3 {
            model.refresh()
            _ = await model.freshCheck?.value
        }
        XCTAssertFalse(model.allGranted)
        XCTAssertEqual(opened, [.accessibility])
        model.stopPolling()
    }

    /// Access is taken away while the guide is open, after a new process had it.
    @MainActor
    func testAccessibilityTurnedOffIsMissingAtOnce() async {
        var trusted = true
        let model = PermissionAuthViewModel(permissionProbe: { _ in trusted }, freshProbe: { newProcess(true) })
        model.startPolling()
        _ = await model.freshCheck?.value
        XCTAssertTrue(model.isConfirmed)
        trusted = false
        model.refresh()
        XCTAssertEqual(model.rows.filter(\.granted).map(\.pane), [.screenRecording])
        model.stopPolling()
    }

    /// "Later" leaves this process with its old answer, while a new process has the grant.
    @MainActor
    func testScreenRecordingGrantedWithLaterFinishesTheGuide() async {
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility }, freshProbe: { newProcess(true) }
        )
        model.refresh()
        XCTAssertNil(model.freshCheck, "no process before the guide is on the pane")
        XCTAssertFalse(model.allGranted)
        model.beginAuthorization(.screenRecording)
        model.refresh()
        _ = await model.freshCheck?.value
        XCTAssertTrue(model.allGranted)
        model.stopPolling()
    }

    @MainActor
    func testScreenRecordingStaysMissingUntilANewProcessHasIt() async {
        let model = PermissionAuthViewModel(permissionProbe: { $0 == .accessibility }, freshProbe: { newProcess(false) })
        model.beginAuthorization(.screenRecording)
        model.refresh()
        _ = await model.freshCheck?.value
        XCTAssertFalse(model.allGranted)
        model.stopPolling()
    }

    /// Screen recording is granted, then turned off while the guide is on the other pane.
    @MainActor
    func testScreenRecordingTurnedOffDuringTheGuideKeepsTheWindowOpen() async {
        let screenRecording = OSAllocatedUnfairLock(initialState: true)
        var accessibility = false
        var closes = 0
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility && accessibility },
            freshProbe: { newProcess(screenRecording.withLock { $0 }) },
            showSuccess: {}
        )
        model.onAllGranted = { closes += 1 }
        model.onAuthorize = { opened.append($0) }
        model.beginAuthorization(.screenRecording)
        model.refresh()
        _ = await model.freshCheck?.value
        XCTAssertTrue(isScreenRecordingGranted(model))

        screenRecording.withLock { $0 = false }
        accessibility = true
        // A process that was asked before the change can answer first.
        for _ in 0 ..< 2 {
            model.refresh()
            _ = await model.freshCheck?.value
        }
        await model.autoCloseTask?.value
        XCTAssertFalse(isScreenRecordingGranted(model))
        XCTAssertEqual(closes, 0)
        XCTAssertEqual(opened, [.screenRecording, .accessibility, .screenRecording])
        model.stopPolling()
    }

    /// macOS 27.3 asks to quit the app after the switch. System Settings stays on its page until that is answered.
    @MainActor
    func testGuideWaitsForTheSystemSettingsDialogBeforeTheNextPane() async {
        var dialog = true
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(permissionProbe: { _ in false }, freshProbe: { newProcess(true) })
        model.onAuthorize = { opened.append($0) }
        model.canAdvance = { !dialog }
        model.beginAuthorization(.screenRecording)
        model.refresh()
        _ = await model.freshCheck?.value
        XCTAssertTrue(isScreenRecordingGranted(model))
        XCTAssertEqual(opened, [.screenRecording])
        dialog = false
        model.refresh()
        XCTAssertEqual(opened, [.screenRecording, .accessibility])
        model.stopPolling()
    }

    /// The daemon shows the same window again, after screen recording was turned off.
    @MainActor
    func testScreenRecordingTurnedOffWhileClosedIsMissingWhenShownAgain() async {
        let screenRecording = OSAllocatedUnfairLock(initialState: true)
        var closes = 0
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility },
            freshProbe: { newProcess(screenRecording.withLock { $0 }) },
            showSuccess: {}
        )
        model.onAllGranted = { closes += 1 }
        model.beginAuthorization(.screenRecording)
        model.refresh()
        _ = await model.freshCheck?.value
        XCTAssertTrue(model.allGranted)
        model.stopPolling()

        screenRecording.withLock { $0 = false }
        model.startPolling()
        let close = model.autoCloseTask
        _ = await model.freshCheck?.value
        await close?.value
        XCTAssertFalse(isScreenRecordingGranted(model))
        XCTAssertEqual(closes, 0)
        model.stopPolling()
    }

    @MainActor
    func testShownAgainScreenRecordingIsAskedUntilANewProcessAnswers() async {
        await showAgainWithoutAnAnswer(accessibility: false)
    }

    @MainActor
    func testShownAgainWindowDoesNotReportSuccessWithoutAnAnswer() async {
        await showAgainWithoutAnAnswer(accessibility: true)
    }

    /// Screen recording is turned off while the window is closed. This process still has its old grant, and the first
    /// new process does not answer.
    @MainActor
    private func showAgainWithoutAnAnswer(accessibility: Bool) async {
        let answer = OSAllocatedUnfairLock<Bool?>(initialState: true)
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .screenRecording || accessibility }, freshProbe: { newProcess(answer.withLock { $0 }) },
            showSuccess: {}
        )
        model.startPolling()
        _ = await model.freshCheck?.value
        XCTAssertEqual(model.isConfirmed, accessibility)
        model.stopPolling()

        answer.withLock { $0 = nil }
        model.startPolling()
        _ = await model.freshCheck?.value
        XCTAssertFalse(model.isConfirmed)
        answer.withLock { $0 = false }
        // A process that was asked before the change can answer first.
        for _ in 0 ..< 2 {
            model.refresh()
            _ = await model.freshCheck?.value
        }
        XCTAssertFalse(isScreenRecordingGranted(model))
        model.stopPolling()
    }

    @MainActor
    func testGuideClosedBehindTheSystemSettingsDialogStaysClosed() async {
        var dialog = true
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(permissionProbe: { _ in false }, freshProbe: { newProcess(true) })
        model.onAuthorize = { opened.append($0) }
        model.canAdvance = { !dialog }
        model.beginAuthorization(.screenRecording)
        model.refresh()
        _ = await model.freshCheck?.value
        model.guideDidClose()
        dialog = false
        model.refresh()
        _ = await model.freshCheck?.value
        model.refresh()
        XCTAssertTrue(isScreenRecordingGranted(model))
        XCTAssertEqual(opened, [.screenRecording])
        model.stopPolling()
    }

    @MainActor
    func testGuideClosedBeforeTheNewProcessAnswersStaysClosed() async {
        let mayAnswer = DispatchSemaphore(value: 0)
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(
            permissionProbe: { _ in false }, freshProbe: { mayAnswer.wait(); mayAnswer.signal(); return newProcess(true) }
        )
        model.onAuthorize = { opened.append($0) }
        model.beginAuthorization(.screenRecording)
        model.refresh()
        let check = model.freshCheck
        XCTAssertNotNil(check)
        model.guideDidClose()
        mayAnswer.signal()
        _ = await check?.value
        XCTAssertTrue(isScreenRecordingGranted(model))
        XCTAssertEqual(opened, [.screenRecording])
        model.stopPolling()
    }

    @MainActor
    func testClosedGuideStillAdvancesBeforeMacOS27Point3() {
        var granted: Set<PermissionPane> = []
        var opened: [PermissionPane] = []
        let model = PermissionAuthViewModel(permissionProbe: { granted.contains($0) }, freshProbe: nil)
        model.onAuthorize = { opened.append($0) }
        model.beginAuthorization(.screenRecording)
        model.guideDidClose()
        granted = [.screenRecording]
        model.refresh()
        XCTAssertEqual(opened, [.screenRecording, .accessibility])
        model.stopPolling()
    }

    @MainActor
    func testWindowStaysOpenBehindTheSystemSettingsDialog() async {
        var dialog = true
        var closes = 0
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility }, freshProbe: { newProcess(true) }, showSuccess: {}
        )
        model.onAllGranted = { closes += 1 }
        model.canAdvance = { !dialog }
        model.beginAuthorization(.screenRecording)
        model.refresh()
        _ = await model.freshCheck?.value
        model.refresh()
        XCTAssertNotNil(model.autoCloseTask)
        await model.autoCloseTask?.value
        XCTAssertEqual(closes, 0)
        dialog = false
        model.refresh()
        await model.autoCloseTask?.value
        XCTAssertEqual(closes, 1)
        model.stopPolling()
    }

    @MainActor
    func testWindowClosesOnlyAfterANewProcessConfirms() async {
        let answer = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        var closes = 0
        let model = PermissionAuthViewModel(
            permissionProbe: { _ in true }, freshProbe: { newProcess(answer.withLock { $0 }) }, showSuccess: {}
        )
        model.onAllGranted = { closes += 1 }
        model.refresh()
        await model.autoCloseTask?.value
        XCTAssertEqual(closes, 0)
        answer.withLock { $0 = true }
        model.refresh()
        await model.autoCloseTask?.value
        XCTAssertEqual(closes, 1)
        model.stopPolling()
    }

    @MainActor
    func testClosingTheGuideStopsNewProcesses() async {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let model = PermissionAuthViewModel(
            permissionProbe: { $0 == .accessibility },
            freshProbe: { count.withLock { $0 += 1 }; return newProcess(false) }
        )
        func refresh(_ times: Int) async -> Int {
            count.withLock { $0 = 0 }
            for _ in 0 ..< times {
                model.refresh()
                while let check = model.freshCheck { _ = await check.value }
            }
            return count.withLock { $0 }
        }
        model.beginAuthorization(.screenRecording)
        // The first answer changes the row, which asks again at once.
        _ = await refresh(1)
        let open = await refresh(5)
        XCTAssertEqual(open, 5)
        model.guideDidClose()
        let closed = await refresh(5)
        XCTAssertEqual(closed, 1, "one last answer")
        model.stopPolling()
    }

    func testStatusProcessThatHangsIsEnded() throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("hang-\(UUID().uuidString)")
        let program = #"$| = 1; print "{\"permissions\":{\"accessibility\":true,\"screenRecording\":true}}\n"; sleep 20;"#
        try Data("#!/usr/bin/perl\n\(program)\n".utf8).write(to: script)
        defer { try? FileManager.default.removeItem(at: script) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        XCTAssertNil(PermissionStatusProbe.freshGrants(executable: script, timeout: 0.3))
    }

    func testStatusProcessSaysWhetherOnlySomeAppsAreChosen() throws {
        func answer(_ permissions: String) throws -> FreshPermissions? {
            let script = FileManager.default.temporaryDirectory.appendingPathComponent("status-\(UUID().uuidString)")
            try Data("#!/bin/sh\necho '{\"permissions\":{\(permissions)}}'\n".utf8).write(to: script)
            defer { try? FileManager.default.removeItem(at: script) }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            return PermissionStatusProbe.freshGrants(executable: script, timeout: 10)
        }
        XCTAssertEqual(
            try answer(#""accessibility":false,"screenRecording":true,"chosenAppsOnly":true"#),
            newProcess(true, chosenAppsOnly: true)
        )
        XCTAssertEqual(
            try answer(#""accessibility":false,"screenRecording":true"#), newProcess(true, accessibility: false)
        )
    }

    /// What the Agent is told when it asks the running daemon.
    @MainActor
    func testReportTakesTheNewProcessWhereItAnswers() async {
        let own = PermissionStatusReport(bundlePath: nil, statuses: [
            PermissionPaneStatus(pane: .accessibility, granted: true),
            PermissionPaneStatus(pane: .screenRecording, granted: false),
        ])
        func granted(_ probe: (@Sendable () -> FreshPermissions?)?) async -> [PermissionPane] {
            await PermissionStatusProbe.report(own: own, freshProbe: probe).statuses.filter(\.granted).map(\.pane)
        }
        let chosenApps = await granted { XCTAssertFalse(Thread.isMainThread); return newProcess(true, chosenAppsOnly: true) }
        let full = await granted { newProcess(true) }
        let silent = await granted { nil }
        let before27Point3 = await granted(nil)
        XCTAssertEqual(chosenApps, [.screenRecording])
        XCTAssertEqual(full, [.accessibility, .screenRecording])
        XCTAssertEqual(silent, [.accessibility], "no answer keeps this process's own")
        XCTAssertEqual(before27Point3, [.accessibility])
    }

    func testAccessibilityRowNamesTheSystemSettingsPage() {
        XCTAssertEqual(PermissionPane.accessibility.authorizationDisplayName(variant(27, 2)), "Accessibility")
        XCTAssertEqual(
            PermissionPane.accessibility.authorizationDisplayName(variant(27, 3)), "System & App Protection Override"
        )
    }

    @MainActor
    private func isScreenRecordingGranted(_ model: PermissionAuthViewModel) -> Bool {
        model.rows.contains { $0.pane == .screenRecording && $0.granted }
    }
}

/// What a new process answers. Nil when it does not answer.
private func newProcess(
    _ screenRecording: Bool?, accessibility: Bool = true, chosenAppsOnly: Bool = false
) -> FreshPermissions? {
    screenRecording.map {
        FreshPermissions(
            grants: [.screenRecording: $0, .accessibility: accessibility && !chosenAppsOnly], chosenAppsOnly: chosenAppsOnly
        )
    }
}
