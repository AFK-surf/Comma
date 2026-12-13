import XCTest
import SwiftUI
import UIKit
import CommaCore
@testable import Comma

@MainActor final class RouterOnboardingTests: XCTestCase {
    func testComputerDiscoveredTasksTakePriorityAndAuthorizeRequiredPluginOnTap() async throws {
        let harness = try StoreHarness()
        PhoneFeatureFixtures.configure(harness.core)
        harness.core.serve("plugins") { _ in
            ["status": "ready", "workspace": "w1", "plugins": [
                PhoneFeatureFixtures.plugin("github", installed: false),
                PhoneFeatureFixtures.plugin("slack", installed: false),
                PhoneFeatureFixtures.plugin("google-workspace", installed: false),
            ], "installed": [], "categories": []]
        }
        harness.core.serve("onboardingTasks") { _ in
            [
                "source": "computer",
                "deviceName": "Alex’s MacBook Pro",
                "observedAt": 1_795_627_000,
                "tasks": [
                    [
                        "id": "repo:my-saas-app",
                        "title": "Review open PRs & issues in my-saas-app",
                        "reason": "Recently active (feat/billing) on Alex’s MacBook Pro",
                        "prompt": "Check open pull requests and issues in my-saas-app (feat/billing).",
                        "brand": "github",
                        "requiredPlugins": [
                            ["id": "github", "name": "GitHub", "brand": "github", "installed": false]
                        ],
                    ],
                    [
                        "id": "starter:news",
                        "title": "Brief me on today’s top tech news",
                        "reason": NSNull(),
                        "prompt": "Brief me on today’s most important tech and AI news.",
                        "brand": "comma",
                        "requiredPlugins": [],
                    ],
                ],
            ]
        }
        harness.core.on("plugin.install") { _ in
            ["authorizationUrl": "https://github.com/login/oauth/authorize"]
        }
        await harness.start()

        let workspace = try XCTUnwrap(harness.store.workspace)
        let model = RouterOnboardingModel(store: harness.store, workspace: workspace)
        let catalog = Task { await model.follow() }
        let discovered = Task { await model.followOnboardingTasks(locale: "en_US") }
        defer { catalog.cancel(); discovered.cancel() }
        await until { model.loaded && model.isComputerDiscovered }

        XCTAssertEqual(model.deviceName, "Alex’s MacBook Pro")
        XCTAssertEqual(model.tasks.map(\.id), ["repo:my-saas-app", "starter:news"])

        // Zero-auth task runs immediately without touching plugins.
        let instantOutcome = await model.tap(model.tasks[1])
        XCTAssertEqual(instantOutcome, .startNow(model.tasks[1].prompt))
        XCTAssertTrue(harness.core.calls("plugin.install").isEmpty)

        // Tapping computer-discovered GitHub repo task triggers GitHub OAuth with origin=onboarding.
        let authOutcome = await model.tap(model.tasks[0])
        if case .authorize(let url) = authOutcome {
            XCTAssertEqual(url.host, "github.com")
        } else {
            XCTFail("Expected authorize outcome, got \(authOutcome)")
        }
        let call = try XCTUnwrap(harness.core.calls("plugin.install").first)
        XCTAssertEqual(call["plugin"] as? String, "github")
        XCTAssertEqual(call["origin"] as? String, "onboarding")
        XCTAssertTrue(model.isAuthorizing(model.tasks[0]))

        await model.cancelPending()
        let cancelCall = try XCTUnwrap(harness.core.calls("plugin.cancel").first)
        XCTAssertEqual(cancelCall["plugin"] as? String, "github")
        XCTAssertNil(model.pendingTask)
    }

    func testPureMobileFallbackShowsGmailCalendarAndZeroAuthTasksWithoutGenericConnectGoogle() async throws {
        let harness = try StoreHarness()
        harness.core.serve("plugins") { _ in
            ["status": "ready", "workspace": "w1", "plugins": [
                PhoneFeatureFixtures.plugin("google-workspace", installed: true),
            ], "installed": ["google-workspace"], "categories": []]
        }
        harness.core.on("recommendations.start") { _ in ["ok": true] }
        await harness.start()

        let workspace = try XCTUnwrap(harness.store.workspace)
        let model = RouterOnboardingModel(store: harness.store, workspace: workspace)
        let catalog = Task { await model.follow() }
        defer { catalog.cancel() }
        await until { model.loaded }

        XCTAssertFalse(model.isComputerDiscovered)
        XCTAssertEqual(model.tasks.map(\.id), ["starter:inbox", "starter:meetings", "starter:news"])
        XCTAssertEqual(model.tasks[0].primaryRequiredPlugin?.name, "Gmail")
        XCTAssertEqual(model.tasks[1].primaryRequiredPlugin?.name, "Google Calendar")
        XCTAssertTrue(model.tasks[2].requiredPlugins.isEmpty)

        let outcome = await model.tap(model.tasks[0])
        XCTAssertEqual(outcome, .startNow(model.tasks[0].prompt))

        await model.startRoutinesIfNeeded()
        await model.startRoutinesIfNeeded()
        XCTAssertEqual(harness.core.calls("recommendations.start").count, 1)
    }

    func testRendersOnboardingAndHomeConnectCard() async throws {
        let harness = try StoreHarness()
        PhoneFeatureFixtures.configure(harness.core)
        harness.core.serve("plugins") { _ in
            ["status": "ready", "workspace": "w1", "plugins": [
                PhoneFeatureFixtures.plugin("google-workspace", installed: false),
                PhoneFeatureFixtures.plugin("github", installed: false),
            ], "installed": [], "categories": []]
        }
        harness.core.serve("recommendations") { _ in
            ["refreshing": false, "failure": NSNull(), "envelope": [
                "state": "fresh",
                "settings": ["sources": []],
                "snapshot": ["generation": 1, "summary": [], "cards": []],
            ]]
        }
        harness.core.serve("tasks") { _ in
            ["status": "ready", "loaded": true, "hasMore": false, "tasks": [], "labels": []]
        }
        await harness.start()
        harness.store.profileRead = true

        let routerNav = AppNavigation(routerOpen: true)
        try await capture("ios-chat-after", view: NavigationStack {
            RouterChatRoot(store: harness.store)
        }.environment(routerNav), dark: false) {
            harness.store.router.pane != nil && harness.store.router.pane?.loading == false
        }

        await harness.store.routines.load(store: harness.store)
        await until { harness.store.routines.feed != nil }
        let homeNav = AppNavigation(tab: .home)
        try await capture("ios-home-after", view: HomeView(store: harness.store, query: HomeTaskQuery())
            .environment(homeNav), dark: false) {
            harness.store.routines.feed != nil
        }
    }

    private func capture<V: View>(_ name: String, view: V, dark: Bool, ready: @escaping @MainActor () -> Bool) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        let controller = UIHostingController(rootView: view.id(name).environment(\.colorScheme, dark ? .dark : .light))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; original?.makeKeyAndVisible() }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded(); controller.view.layoutIfNeeded()
            if ready(), controller.view.bounds.height > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded(); controller.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let data = try XCTUnwrap(image.pngData())
        XCTAssertGreaterThan(data.count, 1024)
        let attachment = XCTAttachment(image: image)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        if let outDir = ProcessInfo.processInfo.environment["COMMA_AFTER_OUT"], !outDir.isEmpty {
            let directory = URL(fileURLWithPath: outDir, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name + ".png"))
        }
    }
}
