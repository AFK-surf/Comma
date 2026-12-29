import Foundation
import XCTest
@testable import Comma

/// What the store makes of the core's topics and answers: the Home list, an open Task the member archives, and the
/// account changing.
@MainActor
final class CommaStoreTests: XCTestCase {
    private func item(_ id: String, group: String = "g1", section: String = "in_progress", archiveVersion: Int = 7) -> [String: Any] {
        ["conversationId": id, "groupId": group, "title": "Task \(id)", "status": "active", "statusBucket": section,
         "kind": "agent_task", "updatedAt": 1, "archiveVersion": archiveVersion]
    }

    /// The list shows the Workspace's Tasks once the server answered; another Group's rows never show.
    func testTheListShowsTheWorkspacesTasksOnceRead() async throws {
        let harness = try StoreHarness()
        let store = harness.store
        await harness.start()
        XCTAssertFalse(store.tasksLoaded)

        harness.core.publish("tasks", matching: ["workspace": "w1"], [
            "source": "live-sync", "activeWorkspaceId": "w1", "hasMore": true,
            "items": [item("a"), item("other", group: "g2"), item("b", section: "needs_review")],
            "workspaces": [["id": "w1", "group_id": "g1", "name": "Mine"]],
        ])
        await until { store.tasksLoaded }
        XCTAssertEqual(store.tasks.map(\.id), ["a", "b"])
        XCTAssertEqual(store.tasks.map(\.bucket), [.inProgress, .needsReview])
        XCTAssertTrue(store.hasMoreTasks)
        XCTAssertEqual(store.workspace?.name, "Mine", "The Workspace takes the name the list knows")
    }

    /// The list has the Tasks the Workspace's stations host among the others, with where each runs and what it
    /// cannot take.
    func testTheListHasTheTasksTheStationsHost() async throws {
        let harness = try StoreHarness()
        let store = harness.store
        await harness.start()
        XCTAssertEqual(harness.core.topics("tasks").first?["hosted"] as? String, "1")
        var hosted = item("station:st_a:7")
        hosted["host"] = ["station": "st_a", "thread": "7", "machine": ["name": "Studio", "online": false]]
        hosted["unsupported"] = ["archive", "pin", "share"]
        harness.core.publish("tasks", matching: ["workspace": "w1", "hosted": "1"], [
            "source": "live-sync", "activeWorkspaceId": "w1", "items": [hosted, item("a")], "workspaces": [],
        ])
        await until { store.tasksLoaded }
        XCTAssertEqual(store.tasks.map(\.id), ["station:st_a:7", "a"])
        XCTAssertEqual(store.tasks[0].host?.machine, "Studio")
        XCTAssertEqual(store.tasks[0].host?.online, false)
        XCTAssertEqual(store.tasks[0].unsupported, ["archive", "pin", "share"])
        XCTAssertNil(store.tasks[1].host)
        XCTAssertTrue(store.tasks[1].unsupported.isEmpty)
    }

    /// A list kept on the device whose read failed is a list read and failed: Home leaves the skeleton.
    func testAKeptListWhoseReadFailedIsShownAsFailed() async throws {
        let harness = try StoreHarness()
        let store = harness.store
        await harness.start()

        harness.core.publish("tasks", matching: ["workspace": "w1"], [
            "source": "cache", "errorCode": "network_unavailable", "activeWorkspaceId": "w1", "items": [], "workspaces": [],
        ])
        await until { store.tasksLoaded }
        XCTAssertTrue(store.taskListFailed)
    }

    /// Archiving the open Task names the version the list had and closes its sheet.
    func testArchivingTheOpenTaskClosesItWithItsListedVersion() async throws {
        let harness = try StoreHarness()
        harness.core.on("tasks.archive") { _ in true }
        let store = harness.store
        await harness.start()
        await store.openTask(id: "a")
        XCTAssertEqual(store.task?.taskID, "a")

        let archived = await store.setTaskArchived(.listed("a", group: "g1", extra: ["archiveVersion": 7]), archived: true)
        XCTAssertTrue(archived)
        XCTAssertNil(store.task)
        let call = try XCTUnwrap(harness.core.calls("tasks.archive").first)
        XCTAssertEqual(call["conversation"] as? String, "a")
        XCTAssertEqual(call["group"] as? String, "g1")
        XCTAssertEqual(call["action"] as? String, "archive")
        XCTAssertEqual(call["version"] as? Int, 7)
    }

    /// Marking a Task in review as done tells the app a result was accepted; a refused one does not.
    func testMarkingATaskAsDoneCountsAsAnAcceptedResult() async throws {
        let harness = try StoreHarness()
        let store = harness.store
        await harness.start()
        var accepted = 0
        store.onWorkAccepted = { accepted += 1 }
        let task = TaskSummary.withStatus("a", "ready_for_review", extra: ["reviewVersion": 3])

        let done = await store.acceptTaskReview(task)
        XCTAssertTrue(done)
        XCTAssertEqual(accepted, 1)

        harness.core.on("tasks.accept") { _ in throw URLError(.notConnectedToInternet) }
        let refused = await store.acceptTaskReview(task)
        XCTAssertFalse(refused)
        XCTAssertEqual(accepted, 1)
    }

    /// Ending the open Task as Done counts as an accepted result; ending one as Cancelled does not.
    func testEndingTheOpenTaskAsDoneCountsAsAnAcceptedResult() async throws {
        let harness = try StoreHarness()
        harness.core.serve("chatView") { topic in
            let id = topic["conversation"] as? String ?? ""
            let conversation: [String: Any] = ["id": id, "group_id": "g1", "title": "Task \(id)", "status": "active",
                                               "kind": id == "router" ? "user_chat" : "agent_task", "updated_at": 7]
            return ["revision": 1, "state": ["status": "ready", "loaded": true, "draft": "", "conversation": conversation]]
        }
        let store = harness.store
        await harness.start()
        var accepted = 0
        store.onWorkAccepted = { accepted += 1 }
        await store.openTask(id: "a")
        let pane = try XCTUnwrap(store.task)
        await until { pane.conversation?.canSetStatus == true }

        await pane.setStatus(.cancelled)
        XCTAssertEqual(accepted, 0)
        await pane.setStatus(.completed)
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(harness.core.calls("chatView.setTaskStatus").map { $0["status"] as? String }, ["cancelled", "completed"])
    }

    /// Signing out drops what the account had: the open Task, the list and the Workspace.
    func testSigningOutClearsTheAccountsProduct() async throws {
        let harness = try StoreHarness()
        let store = harness.store
        await harness.start()
        harness.core.publish("tasks", matching: ["workspace": "w1"], [
            "source": "live-sync", "activeWorkspaceId": "w1", "items": [item("a")], "workspaces": [],
        ])
        await until { store.tasksLoaded }
        await store.openTask(id: "a")

        harness.core.publish("session", [
            "phase": "signed_out",
            "lifecycle": ["phase": "signed_out", "generation": 2, "authority": ["authorityInstanceId": "authority-1"]],
        ])
        await until { store.session == nil }
        XCTAssertNil(store.task)
        XCTAssertNil(store.workspace)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertNil(store.router.pane)
    }

    /// Hosted isolated-group collaborative tasks appear in the workspace list, open in their isolated group, and count as own tasks.
    func testHostedIsolatedCollaborativeTaskIsListedAndOpenedInItsIsolatedGroup() async throws {
        let harness = try StoreHarness()
        let store = harness.store
        await harness.start()
        var collabItem = item("collab-1")
        collabItem["groupId"] = "g-collab-iso"
        collabItem["workspaceId"] = "w1"
        collabItem["together"] = ["u-guest"]
        harness.core.publish("tasks", matching: ["workspace": "w1"], [
            "source": "live-sync", "activeWorkspaceId": "w1", "items": [item("home-1"), collabItem], "workspaces": [],
        ])
        await until { store.tasks.count == 2 }
        XCTAssertEqual(store.taskSummary(id: "collab-1")?.groupID, "g-collab-iso")

        await store.openTask(id: "collab-1")
        let pane = try XCTUnwrap(store.task)
        XCTAssertEqual(pane.workspace.groupID, "g-collab-iso")
        XCTAssertTrue(store.isOwnTask(pane))

        await store.openTask(id: "member-task", group: "g-other-host")
        let memberPane = try XCTUnwrap(store.task)
        XCTAssertEqual(memberPane.workspace.groupID, "g-other-host")
        XCTAssertFalse(store.isOwnTask(memberPane))
    }

    /// A `comma://task` deep link preserves its isolated `group` query parameter even before the task list loads.
    func testTaskDeepLinkPreservesIsolatedGroupBeforeListLoads() async throws {
        let harness = try StoreHarness()
        let store = harness.store
        await harness.start()
        store.workspaces = [try XCTUnwrap(store.workspace)]
        XCTAssertTrue(store.tasks.isEmpty)

        let url = try XCTUnwrap(URL(string: "comma://task?workspace=w1&group=g-collab-iso&task=collab-1"))
        let handled = await CommaApp.handleTaskDeepLink(url, store: store)
        XCTAssertTrue(handled)
        let pane = try XCTUnwrap(store.task)
        XCTAssertEqual(pane.taskID, "collab-1")
        XCTAssertEqual(pane.workspace.groupID, "g-collab-iso")
    }

    /// Archived hosted isolated-group tasks remain recognized as own tasks via `pane.summary` and rename against their isolated group, while another host's collaborative task does not.
    func testArchivedHostedIsolatedTaskRemainsOwnTaskAndRenamesInItsIsolatedGroup() async throws {
        let harness = try StoreHarness()
        harness.core.serve("taskSummaries") { topic in
            switch (topic["group"] as? String, topic["ids"] as? String) {
            case ("g-collab-iso", "collab-arch"):
                return ["summaries": [[
                    "id": "collab-arch",
                    "group_id": "g-collab-iso",
                    "title": "Archived collab",
                    "status": "completed",
                    "archived_from_bucket": "done",
                    "kind": "agent_task",
                    "updated_at": 12,
                    "together": ["phone-user", "u-guest"],
                ]]]
            case ("g-other-host", "guest-collab"):
                return ["summaries": [[
                    "id": "guest-collab",
                    "group_id": "g-other-host",
                    "title": "Other host collab",
                    "status": "active",
                    "kind": "agent_task",
                    "updated_at": 12,
                    "together": ["u-other-host", "phone-user"],
                ]]]
            default:
                return nil
            }
        }
        let store = harness.store
        await harness.start()

        await store.openTask(id: "collab-arch", group: "g-collab-iso")
        let pane = try XCTUnwrap(store.task)
        await until { pane.summary?.id == "collab-arch" }
        XCTAssertNil(store.taskSummary(id: "collab-arch"))
        XCTAssertTrue(store.isOwnTask(pane))
        XCTAssertEqual(store.ownTaskSummary(for: pane)?.id, "collab-arch")

        let renamed = await store.renameTask(id: "collab-arch", title: "Renamed archived", group: "g-collab-iso")
        XCTAssertTrue(renamed)
        let call = try XCTUnwrap(harness.core.calls("tasks.rename").first)
        XCTAssertEqual(call["group"] as? String, "g-collab-iso")
        XCTAssertEqual(call["conversation"] as? String, "collab-arch")
        XCTAssertEqual(call["title"] as? String, "Renamed archived")

        await store.openTask(id: "guest-collab", group: "g-other-host")
        let guestPane = try XCTUnwrap(store.task)
        await until { guestPane.summary?.id == "guest-collab" }
        XCTAssertFalse(store.isOwnTask(guestPane))
        XCTAssertNil(store.ownTaskSummary(for: guestPane))
    }

    /// Cold-start `resume()` arriving before the first `indeterminate` snapshot triggers `session.recover` once when
    /// that snapshot arrives, deduplicates repeated `resume()` in the same foreground, and recovers again after a
    /// background/foreground cycle.
    func testColdStartResumeBeforeInitialIndeterminateRecoversOnceWithoutLooping() async throws {
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "CommaTests"),
                               core: core, custody: custody, apple: AppleSignInSheet(),
                               workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        await store.start()
        XCTAssertFalse(store.initialized)

        await store.resume()
        XCTAssertTrue(core.calls("session.recover").isEmpty)

        let indeterminate: [String: Any] = [
            "phase": "indeterminate",
            "lifecycle": [
                "phase": "indeterminate",
                "generation": 1,
                "authority": ["authorityInstanceId": "authority-1"],
                "problem": ["code": "credential_store_unreadable"],
            ],
        ]
        core.publish("session", indeterminate)
        await until { store.initialized && store.sessionProblem == .storage }
        _ = await core.first("session.recover")
        XCTAssertEqual(core.calls("session.recover").count, 1)

        // Repeated resume in the same foreground and another indeterminate snapshot must not trigger a second recover.
        await store.resume()
        core.publish("session", indeterminate)
        await Task.yield()
        XCTAssertEqual(core.calls("session.recover").count, 1)

        // Going to background and returning to foreground allows one fresh automatic recover.
        store.suspend()
        await store.resume()
        XCTAssertEqual(core.calls("session.recover").count, 2)
        // A second resume in this same foreground is still deduplicated.
        await store.resume()
        XCTAssertEqual(core.calls("session.recover").count, 2)

        core.publish("session", [
            "phase": "signed_out",
            "lifecycle": ["phase": "signed_out", "generation": 2, "authority": ["authorityInstanceId": "authority-1"]],
        ])
        await until { store.sessionProblem == nil }
    }

    /// If `suspend()` runs immediately after `observe(indeterminate)` schedules the cold-start recovery task, the
    /// queued task is cancelled and does not call `session.recover`.
    func testColdStartRecoveryTaskIsCancelledWhenSuspendedImmediately() async throws {
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "CommaTests"),
                               core: core, custody: custody, apple: AppleSignInSheet(),
                               workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        await store.resume()
        XCTAssertTrue(store.needsForegroundRecovery)

        let indeterminate = SessionSnapshot([
            "phase": "indeterminate",
            "lifecycle": [
                "phase": "indeterminate",
                "generation": 1,
                "authority": ["authorityInstanceId": "authority-1"],
                "problem": ["code": "credential_store_unreadable"],
            ],
        ])
        store.observe(indeterminate)
        let scheduled = store.foregroundRecoveryTask
        store.suspend()
        await scheduled?.value
        XCTAssertTrue(core.calls("session.recover").isEmpty)
    }

    /// A concurrent race that transitions out of `signed_out` while Google/Apple sign-in is in flight must not report
    /// `.googleLinked` / `.appleLinked`, while genuine server conflicts in `signed_out` / `linkVerify` still do.
    func testConcurrentConflictDoesNotReportProviderLinkedWhileRealConflictDoes() async throws {
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "CommaTests"),
                               core: core, custody: custody, apple: AppleSignInSheet(),
                               workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        let signedOut: @Sendable () -> [String: Any] = {
            [
                "phase": "signed_out",
                "lifecycle": ["phase": "signed_out", "generation": 1, "authority": ["authorityInstanceId": "authority-1"]],
            ]
        }
        let indeterminate: @Sendable () -> [String: Any] = {
            [
                "phase": "indeterminate",
                "lifecycle": [
                    "phase": "indeterminate",
                    "generation": 2,
                    "authority": ["authorityInstanceId": "authority-1"],
                    "problem": ["code": "credential_store_unreadable"],
                ],
            ]
        }
        core.serve("session") { _ in signedOut() }
        await store.start()
        await until { store.initialized }
        XCTAssertEqual(store.lifecycle?.phase, "signed_out")

        // Race: phase moves to indeterminate during the call and core returns local conflict.
        core.onAsync("session.google.desktop") { _ in
            core.publish("session", indeterminate())
            await MainActor.run {
                store.observe(SessionSnapshot(indeterminate()))
            }
            return ["ok": false, "error": ["code": "conflict"]]
        }
        let googleRace = await store.signInWithGoogle()
        XCTAssertNil(googleRace)
        XCTAssertNotEqual(googleRace, .googleLinked)

        // Back to signed_out for Apple race.
        core.publish("session", signedOut())
        await until { store.sessionProblem == nil }
        XCTAssertEqual(store.lifecycle?.phase, "signed_out")
        core.onAsync("session.apple") { _ in
            core.publish("session", indeterminate())
            await MainActor.run {
                store.observe(SessionSnapshot(indeterminate()))
            }
            return ["ok": false, "error": ["code": "conflict"]]
        }
        let appleRace = await store.signInWithApple()
        XCTAssertNil(appleRace)
        XCTAssertNotEqual(appleRace, .appleLinked)

        // Genuine server `provider_already_linked` while staying in signed_out maps to .appleLinked.
        core.publish("session", signedOut())
        await until { store.sessionProblem == nil }
        XCTAssertEqual(store.lifecycle?.phase, "signed_out")
        core.onAsync("session.apple") { _ in
            ["ok": false, "error": ["code": "provider_already_linked"]]
        }
        let appleRealConflict = await store.signInWithApple()
        XCTAssertEqual(appleRealConflict, .appleLinked)

        // Apple linkVerify `provider_already_linked` maps to .appleLinked, while generic `conflict` maps to .server.
        core.publish("session", [
            "phase": "authenticating",
            "lifecycle": ["phase": "authenticating", "generation": 1, "authority": ["authorityInstanceId": "authority-1"]],
            "attempt": [
                "ref": ["attemptId": "att-1"],
                "challenge": ["challengeId": "ch-apple-1", "purpose": "apple_link", "email": "peng@example.com", "expired": false],
            ],
        ])
        await until { store.signIn?.challengeID == "ch-apple-1" }
        core.onAsync("session.apple.linkVerify") { _ in
            ["ok": false, "error": ["code": "provider_already_linked"]]
        }
        let appleLinkConflict = await store.verify(code: "123456")
        XCTAssertEqual(appleLinkConflict, .appleLinked)

        core.onAsync("session.apple.linkVerify") { _ in
            ["ok": false, "error": ["code": "conflict"]]
        }
        let appleLinkGenericConflict = await store.verify(code: "123456")
        XCTAssertEqual(appleLinkGenericConflict, .server)
    }

    /// Re-entrant `verify(code:)` while a link verification is already in flight is rejected at the store boundary
    /// without issuing a duplicate core call or misreporting `.appleLinked` / `.googleLinked`.
    func testReentrantVerifyIsIgnoredWithoutDuplicateCallOrFalseConflict() async throws {
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "CommaTests"),
                               core: core, custody: custody, apple: AppleSignInSheet(),
                               workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        core.serve("session") { _ in
            [
                "phase": "authenticating",
                "lifecycle": ["phase": "authenticating", "generation": 1, "authority": ["authorityInstanceId": "authority-1"]],
                "attempt": [
                    "ref": ["attemptId": "att-reentrant"],
                    "challenge": ["challengeId": "ch-reentrant", "purpose": "apple_link", "email": "peng@example.com", "expired": false],
                ],
            ]
        }
        let (enteredStream, entered) = AsyncStream<Void>.makeStream()
        let (releaseStream, release) = AsyncStream<Void>.makeStream()
        core.onAsync("session.apple.linkVerify") { _ in
            entered.yield(())
            for await _ in releaseStream { break }
            return ["ok": true, "value": [:]]
        }
        await store.start()
        await until { store.signIn?.challengeID == "ch-reentrant" }

        let first = Task { await store.verify(code: "123456") }
        for await _ in enteredStream { break }
        XCTAssertTrue(store.loading)

        let second = await store.verify(code: "123456")
        XCTAssertNil(second)
        XCTAssertEqual(core.calls("session.apple.linkVerify").count, 1)

        release.yield(())
        let firstResult = await first.value
        XCTAssertNil(firstResult)
    }

    /// A local `conflict` returned while `lifecycle?.phase` reads `signed_out` maps to `.server`, never `.googleLinked`
    /// or `.appleLinked` (which are reserved for `"provider_already_linked"`).
    func testPreAuthorizationLocalConflictInSignedOutMapsToServerNotProviderLinked() async throws {
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "CommaTests"),
                               core: core, custody: custody, apple: AppleSignInSheet(),
                               workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        core.serve("session") { _ in
            [
                "phase": "signed_out",
                "lifecycle": ["phase": "signed_out", "generation": 1, "authority": ["authorityInstanceId": "authority-1"]],
            ]
        }
        core.on("session.google.desktop") { _ in ["ok": false, "error": ["code": "conflict"]] }
        core.on("session.apple") { _ in ["ok": false, "error": ["code": "conflict"]] }
        await store.start()
        await until { store.initialized }

        let googleProblem = await store.signInWithGoogle()
        XCTAssertEqual(googleProblem, .server)
        let appleProblem = await store.signInWithApple()
        XCTAssertEqual(appleProblem, .server)
    }

    /// Suspending while `resume()` is awaiting `stations.wake` must neither invoke `session.recover` in the background
    /// nor consume the next foreground entry's recovery budget.
    func testSuspendDuringStationsWakePreventsBackgroundRecoverAndPreservesNextForegroundBudget() async throws {
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "CommaTests"),
                               core: core, custody: custody, apple: AppleSignInSheet(),
                               workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        core.serve("session") { _ in
            [
                "phase": "indeterminate",
                "lifecycle": [
                    "phase": "indeterminate",
                    "generation": 1,
                    "authority": ["authorityInstanceId": "authority-1"],
                    "problem": ["code": "credential_store_unreadable"],
                ],
            ]
        }
        await store.start()
        await until { store.initialized && store.sessionProblem == .storage }

        let (wakeEnteredStream, wakeEntered) = AsyncStream<Void>.makeStream()
        let (wakeReleaseStream, wakeRelease) = AsyncStream<Void>.makeStream()
        let gateLock = NSLock()
        nonisolated(unsafe) var gatedFirstWake = false
        core.onAsync("stations.wake") { _ in
            let shouldGate = gateLock.withLock { () -> Bool in
                if gatedFirstWake { return false }
                gatedFirstWake = true
                return true
            }
            if shouldGate {
                wakeEntered.yield(())
                for await _ in wakeReleaseStream { break }
            }
            return nil
        }

        let firstResume = Task { await store.resume() }
        for await _ in wakeEnteredStream { break }
        store.suspend()
        wakeRelease.yield(())
        await firstResume.value
        XCTAssertTrue(core.calls("session.recover").isEmpty)

        await store.resume()
        XCTAssertEqual(core.calls("session.recover").count, 1)
    }

    /// Rapid background -> foreground while `PhoneAppDelegate.startForeground()` is awaiting `stations.wake` must
    /// run a fresh `store.resume()` so `store.foreground` ends `true` and triggers 1 `session.recover`.
    func testPhoneAppDelegateStartForegroundRerunsResumeAfterRapidBackgroundForeground() async throws {
        let core = FakeCore()
        let custody = try SessionCustody(record: MemoryRecord(), apiOrigin: testOrigin)
        let store = CommaStore(configuration: AppConfiguration(baseURL: URL(string: testOrigin)!, credentialService: "CommaTests"),
                               core: core, custody: custody, apple: AppleSignInSheet(),
                               workspacePreferences: UserDefaults(suiteName: UUID().uuidString)!)
        core.serve("session") { _ in
            [
                "phase": "indeterminate",
                "lifecycle": [
                    "phase": "indeterminate",
                    "generation": 1,
                    "authority": ["authorityInstanceId": "authority-1"],
                    "problem": ["code": "credential_store_unreadable"],
                ],
            ]
        }

        let (wakeEnteredStream, wakeEntered) = AsyncStream<Void>.makeStream()
        let (wakeReleaseStream, wakeRelease) = AsyncStream<Void>.makeStream()
        let gateLock = NSLock()
        nonisolated(unsafe) var gatedFirstWake = false
        core.onAsync("stations.wake") { _ in
            let shouldGate = gateLock.withLock { () -> Bool in
                if gatedFirstWake { return false }
                gatedFirstWake = true
                return true
            }
            if shouldGate {
                wakeEntered.yield(())
                for await _ in wakeReleaseStream { break }
            }
            return nil
        }

        let delegate = PhoneAppDelegate(
            activity: TaskActivityCoordinator(startToken: { nil }),
            liveStatusActivity: LiveStatusActivityCoordinator(startToken: { nil }),
            makeStore: { store },
            notificationSetup: { delegate, store in delegate.attach(store: store) },
            badgePermission: { false },
            setBadge: { _ in }
        )

        await delegate.bootstrap()
        await until { store.initialized && store.sessionProblem == .storage }

        let firstForeground = Task { await delegate.startForeground() }
        for await _ in wakeEnteredStream { break }

        delegate.background()
        let secondForeground = Task { await delegate.startForeground() }
        wakeRelease.yield(())
        await firstForeground.value
        await secondForeground.value

        XCTAssertTrue(store.foreground)
        XCTAssertEqual(core.calls("session.recover").count, 1)
    }

    /// `PhoneLoginView.verifyErrorOutcome` preserves provider-linking conflict messages on the email stage whether the
    /// `signed_out` snapshot cleared `challengeID` before or after the RPC returned.
    func testVerifyErrorOutcomePreservesProviderConflictRegardlessOfSnapshotOrder() {
        XCTAssertEqual(
            PhoneLoginView.verifyErrorOutcome(problem: .googleLinked, challengeStillActive: false, sessionBlocked: false),
            .emailStage(localError: SignInProblem.googleLinked.message)
        )
        XCTAssertEqual(
            PhoneLoginView.verifyErrorOutcome(problem: .googleLinked, challengeStillActive: true, sessionBlocked: false),
            .emailStage(localError: SignInProblem.googleLinked.message)
        )
        XCTAssertEqual(
            PhoneLoginView.verifyErrorOutcome(problem: .appleLinked, challengeStillActive: true, sessionBlocked: false),
            .emailStage(localError: SignInProblem.appleLinked.message)
        )
        XCTAssertEqual(
            PhoneLoginView.verifyErrorOutcome(problem: .googleLinked, challengeStillActive: true, sessionBlocked: true),
            .emailStage(localError: nil)
        )
        XCTAssertEqual(
            PhoneLoginView.verifyErrorOutcome(problem: .invalidCode, challengeStillActive: true, sessionBlocked: false),
            .verificationStage(codeError: SignInProblem.invalidCode.message)
        )
    }
}
