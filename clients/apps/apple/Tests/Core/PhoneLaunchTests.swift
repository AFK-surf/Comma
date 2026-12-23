import CommaCore
import Foundation
import UIKit
import XCTest
@testable import Comma

/// A launch without a scene (ActivityKit starting the app for push-to-start), on the client core the app carries and a
/// fake Comma API.
@MainActor
final class PhoneLaunchTests: XCTestCase {
    private var directory: URL?
    private var runtime: CoreRuntime?

    override func tearDown() async throws {
        await runtime?.core.closed()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// The kept session is checked, the Workspace found and the Live Activity's push-to-start token registered for it,
    /// with no conversation stream opened and no badge touched; a notification tap waits for a scene.
    func testBackgroundLaunchRestoresTheSessionAndRegistersActivityWithoutAScene() async throws {
        let server = FakeServer()
        server.on("GET", "/v1/comma/auth/session", json: [
            "expires_at": 4_102_444_800, "session_id": "bootstrap-session",
            "user": ["email": "bootstrap@example.com", "id": "bootstrap-user", "status": "active"],
        ])
        server.on("POST", "/v1/comma/me/bootstrap", json: [
            "status": "ready", "workspace": ["id": "bootstrap-workspace", "group_id": "bootstrap-group", "name": "Background"],
        ])
        server.on("POST", "/v1/comma/groups/bootstrap-group/assistant-chat", json: [
            "id": "router-chat", "group_id": "bootstrap-group", "title": "Router", "status": "active", "kind": "user_chat",
        ])
        server.on("POST", "/v1/comma/notifications/push-to-start") { request in
            (200, ["id": request.body["registration_id"] as? String ?? "", "status": "active"])
        }
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: server.origin)
        custody.adoptEarlier(StoredBearer(token: "bootstrap-bearer", audience: custody.audience, sessionId: "bootstrap-session",
                                          userId: "bootstrap-user", email: "bootstrap@example.com",
                                          expiresAtEpochSeconds: 4_102_444_800))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.directory = directory
        let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runtime = try CoreRuntime.make(custody: custody, dataDirectory: directory.appendingPathComponent("core"),
                                           downloadRoot: downloads, configuration: server.configuration)
        self.runtime = runtime
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: server.origin)!, credentialService: "PhoneLaunchTests"),
                               runtime: runtime, workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        store.automaticallyFollowTasks = true

        let activity = TaskActivityCoordinator(startToken: { Data(repeating: 0x42, count: 32) })
        var constructions = 0
        let delegate = PhoneAppDelegate(activity: activity, makeStore: {
            constructions += 1
            return store
        }, notificationSetup: { delegate, store in delegate.attach(store: store) },
        badgePermission: { XCTFail("A background launch must not synchronize ordinary badges"); return false },
        setBadge: { _ in XCTFail("A background launch must not acknowledge or reset a badge") })

        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
        delegate.background()
        XCTAssertTrue(delegate.store === store, "The UIKit launch owns the store before any scene exists")
        async let first: Void = delegate.bootstrap()
        async let second: Void = delegate.bootstrap()
        await first
        await second
        delegate.launch(state: .background)
        await delegate.bootstrap()
        XCTAssertEqual(constructions, 1, "Scene and notification entry points join one launch")

        await until { store.workspace?.groupID == "bootstrap-group" }
        XCTAssertEqual(store.session?.id, "bootstrap-session")
        let registration = await server.first("POST", "/v1/comma/notifications/push-to-start")
        XCTAssertEqual(registration.authorization, "Bearer bootstrap-bearer")
        XCTAssertEqual(registration.body["group_id"] as? String, "bootstrap-group")
        XCTAssertEqual(registration.body["activity_schema"] as? String, "tasks_v1")
        XCTAssertNil(activity.availabilityMessage)

        let route = try XCTUnwrap(NativeNotificationRoute([
            "session_id": "bootstrap-session", "workspace_id": "bootstrap-workspace",
            "group_id": "bootstrap-group", "task_id": "background-task",
        ]))
        await delegate.receiveTap(route)
        XCTAssertNil(store.task, "An inactive notification tap waits for a foreground scene")
        XCTAssertEqual(store.router.pane?.isShown, false, "A background launch follows no conversation's stream")

        await activity.stop()
        await activity.settleRegistrations()
    }

    func testChooseWorkspaceWaitsForCorePublicationAndIgnoresStaleOrRejectedSwitches() async throws {
        let harness = try StoreHarness()
        await harness.start()
        XCTAssertEqual(harness.store.workspace?.id, "w1")

        var publishedWorkspaceIDs: [String] = []
        harness.store.onWorkspaceChanged = { ws in publishedWorkspaceIDs.append(ws.id) }

        // 1. Delayed Core confirmation: native workspace stays on w1 until Core publishes activeWorkspaceId == w2.
        harness.core.on("chat.resolveWorkspaceChat") { params in
            let id = params["workspaceId"] as? String ?? "w1"
            return ["status": "ready", "workspaceId": id, "groupId": "g-\(id)", "conversationId": "router-\(id)"]
        }
        harness.core.on("workspace.select") { _ in nil }
        harness.core.serve("workspaces") { _ in
            [
                "status": "ready",
                "activeWorkspaceId": "w1",
                "workspaces": [
                    ["id": "w1", "groupId": "g-w1", "name": "Personal"],
                    ["id": "w2", "groupId": "g-w2", "name": "Acme"],
                ],
            ]
        }

        let switching = Task {
            await harness.store.chooseWorkspace(Workspace(id: "w2", groupID: "g-w2", name: "Acme", kind: "team"))
        }
        _ = await harness.core.first("workspace.select") { ($0["workspace"] as? String) == "w2" }
        await until { !harness.core.topics("workspaces").isEmpty }
        XCTAssertEqual(harness.store.workspace?.id, "w1")
        XCTAssertTrue(publishedWorkspaceIDs.isEmpty)

        harness.core.publish("workspaces", [
            "status": "ready",
            "activeWorkspaceId": "w2",
            "workspaces": [
                ["id": "w1", "groupId": "g-w1", "name": "Personal"],
                ["id": "w2", "groupId": "g-w2", "name": "Acme"],
            ],
        ])
        await switching.value
        XCTAssertEqual(harness.store.workspace?.id, "w2")
        XCTAssertEqual(publishedWorkspaceIDs, ["w2"])

        // 2. Rejected switch: Core refuses w3; native workspace stays on w2 and does not notify downstream.
        harness.core.on("workspace.select") { params in
            if (params["workspace"] as? String) == "w3" {
                throw NSError(domain: "Core", code: 400, userInfo: [NSLocalizedDescriptionKey: "workspace is not in active list"])
            }
            return nil
        }
        await harness.store.chooseWorkspace(Workspace(id: "w3", groupID: "g-w3", name: "Missing", kind: "team"))
        XCTAssertEqual(harness.store.workspace?.id, "w2")
        XCTAssertEqual(publishedWorkspaceIDs, ["w2"])

        // 3. Rapid A -> B -> A reselection: Core receives workspace.select(A) to cancel pending B, so both stay on A.
        harness.core.on("workspace.select") { [weak core = harness.core] params in
            let id = params["workspace"] as? String ?? ""
            if id == "w2" {
                core?.publish("workspaces", [
                    "status": "ready",
                    "activeWorkspaceId": "w2",
                    "workspaces": [
                        ["id": "w1", "groupId": "g-w1", "name": "Personal"],
                        ["id": "w2", "groupId": "g-w2", "name": "Acme"],
                    ],
                ])
            }
            return nil
        }
        harness.core.serve("workspaces") { _ in
            [
                "status": "ready",
                "activeWorkspaceId": "w2",
                "workspaces": [
                    ["id": "w1", "groupId": "g-w1", "name": "Personal"],
                    ["id": "w2", "groupId": "g-w2", "name": "Acme"],
                ],
            ]
        }

        let beforeReselect = harness.core.calls("workspace.select").count
        let pendingSwitchToW1 = Task {
            await harness.store.chooseWorkspace(Workspace(id: "w1", groupID: "g-w1", name: "Personal"))
        }
        await until {
            harness.core.calls("workspace.select").dropFirst(beforeReselect).contains {
                ($0["workspace"] as? String) == "w1"
            }
        }
        await until { !harness.core.topics("workspaces").isEmpty }

        // User reselects w2 before Core confirms w1.
        await harness.store.chooseWorkspace(Workspace(id: "w2", groupID: "g-w2", name: "Acme", kind: "team"))
        await pendingSwitchToW1.value

        let recentSelects = harness.core.calls("workspace.select").dropFirst(beforeReselect)
            .compactMap { $0["workspace"] as? String }
        XCTAssertEqual(harness.store.workspace?.id, "w2")
        XCTAssertEqual(recentSelects, ["w1", "w2"])
        XCTAssertEqual(publishedWorkspaceIDs, ["w2"])
    }

    func testColdStartHoldsLaunchUntilRouterChatIsReadyAndReleasesOnFailure() async throws {
        let harness = try StoreHarness()
        let gate = AsyncGate()
        harness.core.onAsync("chat.resolveWorkspaceChat") { _ in
            await gate.wait()
            return ["status": "ready", "workspaceId": "w1", "groupId": "g1", "conversationId": "router"]
        }
        harness.core.serve("chatView") { topic in
            ["revision": 1, "state": ["status": "loading", "loaded": false, "draft": "",
                                      "conversation": ["id": topic["conversation"] as? String ?? ""]]]
        }

        await harness.store.start()
        await until { harness.store.initialized }
        XCTAssertNotNil(harness.store.session)
        XCTAssertNil(harness.store.router.pane)
        XCTAssertFalse(harness.store.isLaunchChatReady, "Cold start stays on LaunchLoading while router pane resolves")

        await gate.open()
        await until { harness.store.router.pane != nil }
        XCTAssertFalse(harness.store.isLaunchChatReady, "Cold start waits for first chatView frame to avoid spinner flash")

        harness.core.publish("chatView", [
            "revision": 2,
            "state": ["status": "ready", "loaded": true, "draft": "", "conversation": ["id": "router"]],
        ])
        await until { harness.store.isLaunchChatReady }
        XCTAssertTrue(harness.store.isLaunchChatReady)

        // Failure releases launch gate so the user sees the retry state instead of hanging.
        let failing = try StoreHarness()
        failing.core.on("chat.resolveWorkspaceChat") { _ in
            throw NSError(domain: "Core", code: 503, userInfo: [NSLocalizedDescriptionKey: "offline"])
        }
        await failing.store.start()
        await until { failing.store.productFailed }
        XCTAssertTrue(failing.store.isLaunchChatReady)
    }

    func testCachedColdStartPremountsAndReusesRouterPaneBeforeResolutionFinishes() async throws {
        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }

        // First launch resolves and caches (w1, g1, router-1).
        let firstCore = FakeCore()
        let firstCustody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let firstStore = CommaStore(
            configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "PhoneLaunchTests"),
            core: firstCore, custody: firstCustody, apple: AppleSignInSheet(), workspacePreferences: preferences
        )
        firstCore.on("chat.resolveWorkspaceChat") { _ in
            ["status": "ready", "workspaceId": "w1", "groupId": "g1", "conversationId": "router-1"]
        }
        firstCore.on("workspace.select") { [weak firstCore] _ in
            firstCore?.publish("workspaces", [
                "status": "ready", "activeWorkspaceId": "w1",
                "workspaces": [["id": "w1", "groupId": "g1", "name": "Personal"]],
            ])
            return nil
        }
        firstCore.serve("workspaces") { _ in
            ["status": "ready", "activeWorkspaceId": "w1",
             "workspaces": [["id": "w1", "groupId": "g1", "name": "Personal"]]]
        }
        firstCore.serve("chatView") { topic in
            ["revision": 1, "state": ["status": "ready", "loaded": true, "draft": "",
                                      "conversation": ["id": topic["conversation"] as? String ?? ""]]]
        }
        firstCore.serve("session") { _ in StoreHarness.signedIn }
        await firstStore.start()
        await until { firstStore.workspace?.id == "w1" && firstStore.router.pane?.conversationID == "router-1" }

        // Second launch holds chat.resolveWorkspaceChat open: cached pane mounts immediately and becomes ready.
        let secondCore = FakeCore()
        let secondCustody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let secondStore = CommaStore(
            configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "PhoneLaunchTests"),
            core: secondCore, custody: secondCustody, apple: AppleSignInSheet(), workspacePreferences: preferences
        )
        let gate = AsyncGate()
        secondCore.onAsync("chat.resolveWorkspaceChat") { _ in
            await gate.wait()
            return ["status": "ready", "workspaceId": "w1", "groupId": "g1", "conversationId": "router-1"]
        }
        secondCore.on("workspace.select") { [weak secondCore] _ in
            secondCore?.publish("workspaces", [
                "status": "ready", "activeWorkspaceId": "w1",
                "workspaces": [["id": "w1", "groupId": "g1", "name": "Personal"]],
            ])
            return nil
        }
        secondCore.serve("workspaces") { _ in
            ["status": "ready", "activeWorkspaceId": "w1",
             "workspaces": [["id": "w1", "groupId": "g1", "name": "Personal"]]]
        }
        secondCore.serve("chatView") { topic in
            ["revision": 1, "state": ["status": "ready", "loaded": true, "draft": "",
                                      "conversation": ["id": topic["conversation"] as? String ?? ""]]]
        }
        secondCore.serve("session") { _ in StoreHarness.signedIn }

        await secondStore.start()
        await until { secondStore.isLaunchChatReady }
        let premounted = try XCTUnwrap(secondStore.router.pane)
        XCTAssertEqual(premounted.conversationID, "router-1")
        XCTAssertNil(secondStore.workspace, "Core workspace resolution is still in flight")

        await gate.open()
        await until { secondStore.workspace?.id == "w1" }
        XCTAssertTrue(secondStore.router.pane === premounted, "Confirming the cached chat reuses the mounted pane")
    }

    func testCachedColdStartReplacesPaneWhenCachedWorkspaceIsHidden() async throws {
        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }

        // Seed cache with w-old.
        let seedCore = FakeCore()
        let seedCustody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let seedStore = CommaStore(
            configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "PhoneLaunchTests"),
            core: seedCore, custody: seedCustody, apple: AppleSignInSheet(), workspacePreferences: preferences
        )
        seedCore.on("chat.resolveWorkspaceChat") { _ in
            ["status": "ready", "workspaceId": "w-old", "groupId": "g-old", "conversationId": "router-old"]
        }
        seedCore.on("workspace.select") { [weak seedCore] _ in
            seedCore?.publish("workspaces", [
                "status": "ready", "activeWorkspaceId": "w-old",
                "workspaces": [["id": "w-old", "groupId": "g-old", "name": "Old"]],
            ])
            return nil
        }
        seedCore.serve("workspaces") { _ in
            ["status": "ready", "activeWorkspaceId": "w-old",
             "workspaces": [["id": "w-old", "groupId": "g-old", "name": "Old"]]]
        }
        seedCore.serve("chatView") { topic in
            ["revision": 1, "state": ["status": "ready", "loaded": true, "draft": "",
                                      "conversation": ["id": topic["conversation"] as? String ?? ""]]]
        }
        seedCore.serve("session") { _ in StoreHarness.signedIn }
        await seedStore.start()
        await until { seedStore.workspace?.id == "w-old" }

        // Next launch: w-old is hidden, fallback resolves to w-new.
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(
            configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "PhoneLaunchTests"),
            core: core, custody: custody, apple: AppleSignInSheet(), workspacePreferences: preferences
        )
        core.on("chat.resolveWorkspaceChat") { params in
            if (params["workspaceId"] as? String) == "w-old" {
                return ["status": "hidden"]
            }
            return ["status": "ready", "workspaceId": "w-new", "groupId": "g-new", "conversationId": "router-new"]
        }
        core.on("workspace.select") { [weak core] _ in
            core?.publish("workspaces", [
                "status": "ready", "activeWorkspaceId": "w-new",
                "workspaces": [["id": "w-new", "groupId": "g-new", "name": "New"]],
            ])
            return nil
        }
        core.serve("workspaces") { _ in
            ["status": "ready", "activeWorkspaceId": "w-new",
             "workspaces": [["id": "w-new", "groupId": "g-new", "name": "New"]]]
        }
        core.serve("chatView") { topic in
            ["revision": 1, "state": ["status": "ready", "loaded": true, "draft": "",
                                      "conversation": ["id": topic["conversation"] as? String ?? ""]]]
        }
        core.serve("session") { _ in StoreHarness.signedIn }

        await store.start()
        await until { store.workspace?.id == "w-new" }
        XCTAssertEqual(store.router.pane?.conversationID, "router-new")
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
