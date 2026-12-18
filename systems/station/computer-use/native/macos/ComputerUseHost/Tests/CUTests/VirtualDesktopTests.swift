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
        let manager = VirtualDesktopManager()
        if let liveFront = manager.currentExternalFrontmostPID() {
            #expect(liveFront != getpid())
            #expect(!manager.restoreFocusIfStolen(previousPID: liveFront, targetPID: liveFront))
        }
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
