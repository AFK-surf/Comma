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
}
