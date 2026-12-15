import AppIntents
import CommaCore
import SwiftUI
import XCTest
@testable import Comma

private final class SafeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Bool, Error>?
    private var continuation: CheckedContinuation<Bool, Error>?

    func wait() async throws -> Bool {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let immediate: Result<Bool, Error>? = lock.withLock {
                    if let outcome { return outcome }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    continuation = c
                    return nil
                }
                if let immediate { c.resume(with: immediate) }
            }
        } onCancel: {
            resolve(.failure(CancellationError()))
        }
    }

    func resolve(_ result: Result<Bool, Error>) {
        let waiting: CheckedContinuation<Bool, Error>? = lock.withLock {
            outcome = result
            let c = continuation; continuation = nil; return c
        }
        waiting?.resume(with: result)
    }
}

@MainActor
final class CallActivityIntentTests: XCTestCase {
    func testMuteIntentWaitsForActivityUpdateBeforeCompleting() async throws {
        let previous = ToggleCallMuteIntent.toggleMute
        defer { ToggleCallMuteIntent.toggleMute = previous }
        let updateStarted = expectation(description: "Live Activity update started")
        let gate = SafeGate()
        var completed = false
        ToggleCallMuteIntent.toggleMute = {
            updateStarted.fulfill()
            _ = try? await gate.wait()
        }

        let action = Task {
            _ = try await ToggleCallMuteIntent().perform()
            completed = true
        }
        await fulfillment(of: [updateStarted], timeout: 2)
        XCTAssertFalse(completed, "The optimistic Toggle must wait for the authoritative update before reconciling.")
        gate.resolve(.success(true))
        try await action.value
        XCTAssertTrue(completed)
    }
}

/// Real VoiceSession with an in-process peer. No microphone, server or audio frames.
private final class CommandPeer: VoiceCredentialSource, VoiceTransport, VoiceSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    var cancellations: [[String: String]] {
        lock.withLock { sent }.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
            .filter { $0["type"] == "call.task_cancelled" }
    }

    func endpoint() async throws -> VoiceEndpoint {
        try VoiceEndpoint(sessionsURL: "wss://voice.example.com/session", readinessURL: "https://voice.example.com/ready", bearer: "test")
    }
    func invalidate() async {}
    func readiness(_ endpoint: VoiceEndpoint) async throws {}
    func connect(_ endpoint: VoiceEndpoint, events: @escaping @Sendable (VoiceSocketEvent) -> Void) -> any VoiceSocket {
        events(.opened(subprotocol: VoiceProtocol.subprotocol))
        events(.text(#"{"type":"session.started","call_id":"c","audio_format":"pcm16_24k","max_duration_s":60,"router_call":true}"#))
        return self
    }
    var queuedBytes: Int { 0 }
    func send(text: String) -> Bool {
        lock.withLock { sent.append(text) }
        return true
    }
    func send(audio: Data) -> Bool { true }
    func close() {}
    func cancel() {}
}

private final class LockCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    @discardableResult func inc() -> Int { lock.withLock { n += 1; return n } }
    var value: Int { lock.withLock { n } }
}

@MainActor
final class CallControllerTests: XCTestCase {
    /// Settings › Advanced › Debug › Quick Control Computer turned on, in defaults of this test's own.
    private static func quickControlOn() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "qcc-\(UUID().uuidString)")!
        defaults.set(true, forKey: DebugFeatureFlags.quickControlComputerKey)
        return defaults
    }

    private nonisolated static func summaryJSON(id: String, group: String = "g1", status: String = "active", version: Int = 10) -> [String: Any] {
        ["id": id, "group_id": group, "title": "Task \(id)", "status": status, "status_bucket": "in_progress",
         "kind": "agent_task", "updated_at": version]
    }

    func testMergeDelegationPreservesFieldsAndBoundsFinishedEntries() {
        var list: [VoiceDelegation] = []
        list = CallController.mergeDelegation(
            VoiceDelegation(id: "d0", status: .started, summary: "Opening Keynote", taskID: "t0", taskTitle: "Export deck"),
            into: list
        )
        list = CallController.mergeDelegation(
            VoiceDelegation(id: "d0", status: .progress, summary: "Exporting PDF"),
            into: list
        )
        XCTAssertEqual(list, [
            VoiceDelegation(id: "d0", status: .progress, summary: "Exporting PDF", taskID: "t0", taskTitle: "Export deck")
        ])

        for i in 1...10 {
            list = CallController.mergeDelegation(VoiceDelegation(id: "done_\(i)", status: .done), into: list)
        }
        XCTAssertEqual(list.first?.id, "d0", "Active delegations are never evicted")
        XCTAssertEqual(list.filter { !$0.status.isActive }.map(\.id), (3...10).map { "done_\($0)" })
    }

    func testStopNotifiesOnlyActiveTypedDelegationsAfterTheTaskConfirms() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        let peer = CommandPeer(), answered = SafeGate()
        let voice = try VoiceSession(credentials: peer, transport: peer, sink: CallAudio(), version: "test")
        voice.onState = { if $0.startedByServer { answered.resolve(.success(true)) } }
        voice.start()
        defer { voice.close() }
        _ = try await answered.wait()
        let work = [
            VoiceDelegation(id: "voice", status: .started, taskID: "t"),
            VoiceDelegation(id: "done", status: .done, taskID: "t", clientRequestID: "q1"),
            VoiceDelegation(id: "other", status: .progress, taskID: "u", clientRequestID: "q2"),
            VoiceDelegation(id: "a", status: .started, taskID: "t", clientRequestID: "q3"),
            VoiceDelegation(id: "b", status: .progress, taskID: "t", clientRequestID: "q4"),
        ]
        call.previewActiveWorkCall(delegations: work, session: voice)
        harness.core.serve("taskSummaries") { _ in ["summaries": [Self.summaryJSON(id: "t")]] }
        harness.core.on("tasks.setStatus") { _ in false }
        await call.stopDelegationTask("t")
        voice.queue.sync {}
        XCTAssertTrue(peer.cancellations.isEmpty)

        let started = SafeGate(), confirm = SafeGate()
        harness.core.onAsync("tasks.setStatus") { _ in
            started.resolve(.success(true))
            return try await confirm.wait()
        }
        let stop = Task { await call.stopDelegationTask("t") }
        _ = try await started.wait()
        call.handleResumed()
        voice.queue.sync {}
        XCTAssertTrue(peer.cancellations.isEmpty)
        confirm.resolve(.success(true))
        await stop.value
        voice.queue.sync {}
        XCTAssertEqual(peer.cancellations.compactMap { $0["delegation_id"] }.sorted(), ["a", "b"])
        XCTAssertEqual(peer.cancellations.compactMap { $0["task_id"] }, ["t", "t"])

        let delayed = SafeGate(), finish = SafeGate()
        call.previewActiveWorkCall(delegations: work, session: voice)
        harness.core.onAsync("tasks.setStatus") { _ in
            delayed.resolve(.success(true))
            return try await finish.wait()
        }
        let oldStop = Task { await call.stopDelegationTask("t") }
        _ = try await delayed.wait()
        call.previewActiveWorkCall(delegations: work, session: voice)
        finish.resolve(.success(true))
        await oldStop.value
        voice.queue.sync {}
        XCTAssertEqual(peer.cancellations.count, 2, "The previous call cannot cancel commands on its replacement")
    }

    func testStopSalixTaskUsesSetStatusHandlesFalseAndRetries409Conflict() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d1", status: .progress, summary: "Working", taskID: "tsk_42", taskTitle: "Run script")
        ])
        harness.core.serve("taskSummaries") { topic in
            guard topic["ids"] as? String == "tsk_42" else { return nil }
            return ["summaries": [Self.summaryJSON(id: "tsk_42", version: 12)]]
        }

        // 1. tasks.setStatus returning false reports retryable error and keeps active state.
        harness.core.on("tasks.setStatus") { _ in false }
        await call.stopDelegationTask("tsk_42")
        XCTAssertNotNil(call.stopErrors["tsk_42"])
        XCTAssertTrue(call.hasActiveWork)
        let firstCall = try XCTUnwrap(harness.core.calls("tasks.setStatus").first)
        XCTAssertEqual(firstCall["group"] as? String, "g1")
        XCTAssertEqual(firstCall["conversation"] as? String, "tsk_42")
        XCTAssertEqual(firstCall["status"] as? String, "cancelled")
        XCTAssertEqual(firstCall["version"] as? Int, 12)
        XCTAssertTrue(harness.core.calls("tasks.cancel").isEmpty)

        // 2. 409 conflict refreshes summary, skips stale version 12, and retries once with fresh version 19.
        let attempts = LockCounter()
        let retrySubReady = SafeGate()
        harness.core.on("tasks.setStatus") { _ in
            if attempts.inc() == 1 {
                harness.core.serve("taskSummaries") { _ in
                    retrySubReady.resolve(.success(true))
                    return ["summaries": [Self.summaryJSON(id: "tsk_42", version: 12)]]
                }
                throw CoreError(code: "conflict", message: "stale version", status: 409)
            }
            return true
        }
        let conflictStop = Task { await call.stopDelegationTask("tsk_42") }
        _ = try await retrySubReady.wait()
        harness.core.publish("taskSummaries", matching: ["group": "g1", "ids": "tsk_42"], [
            "summaries": [Self.summaryJSON(id: "tsk_42", version: 19)]
        ])
        await conflictStop.value
        XCTAssertEqual(attempts.value, 2)
        XCTAssertEqual(harness.core.calls("tasks.setStatus").map { $0["version"] as? Int }, [12, 12, 19])
        XCTAssertTrue(call.stoppedTaskIDs.contains("tsk_42"))
        XCTAssertFalse(call.hasActiveWork)
        XCTAssertNil(call.stopErrors["tsk_42"])
    }

    func testStopFailsCleanlyOnTopicErrorPendingTimeoutAndStale409Timeout() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_err", taskTitle: "Task")
        ])

        // 1. Topic .failed immediately exits, releases token, sets error, and allows retry.
        harness.core.failNext("taskSummaries", CoreError(code: "network", message: "offline"))
        await call.stopDelegationTask("tsk_err")
        XCTAssertFalse(call.isStopping("tsk_err"))
        XCTAssertNotNil(call.stopErrors["tsk_err"])

        // 2. Persistent pending: true times out deterministically, releases token, and allows retry.
        let timeoutGate = SafeGate()
        call.waitForSummaryTimeout = { _ = try? await timeoutGate.wait() }
        let pendingSubscribed = SafeGate()
        harness.core.serve("taskSummaries") { _ in
            pendingSubscribed.resolve(.success(true))
            return ["summaries": [], "pending": true]
        }
        let pendingStop = Task { await call.stopDelegationTask("tsk_err") }
        _ = try await pendingSubscribed.wait()
        XCTAssertTrue(call.isStopping("tsk_err"))
        timeoutGate.resolve(.success(true))
        await pendingStop.value
        XCTAssertFalse(call.isStopping("tsk_err"))
        XCTAssertNotNil(call.stopErrors["tsk_err"])

        // 3. 409 conflict where summary stays at stale version 12 times out and NEVER resends version 12.
        let staleTimeout = SafeGate()
        call.waitForSummaryTimeout = { _ = try? await staleTimeout.wait() }
        let staleSub = SafeGate()
        let subCount = LockCounter()
        harness.core.serve("taskSummaries") { _ in
            if subCount.inc() >= 2 { staleSub.resolve(.success(true)) }
            return ["summaries": [Self.summaryJSON(id: "tsk_err", version: 12)]]
        }
        harness.core.on("tasks.setStatus") { _ in throw CoreError(code: "conflict", message: "stale", status: 409) }
        let staleStop = Task { await call.stopDelegationTask("tsk_err") }
        _ = try await staleSub.wait()
        staleTimeout.resolve(.success(true))
        await staleStop.value
        XCTAssertEqual(harness.core.calls("tasks.setStatus").count, 1, "Must never resend stale version 12")
        XCTAssertFalse(call.isStopping("tsk_err"))
        XCTAssertNotNil(call.stopErrors["tsk_err"])
    }

    func testStoppedDelegationSurvivesResumeAndCompletedStatusIsNotMarkedStopped() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d_stop", status: .progress, summary: "Running", taskID: "tsk_s", taskTitle: "Job")
        ])
        harness.core.serve("taskSummaries") { topic in
            guard let id = topic["ids"] as? String else { return nil }
            let status = id == "tsk_done" ? "completed" : "active"
            return ["summaries": [Self.summaryJSON(id: id, status: status, version: 3)]]
        }
        harness.core.on("tasks.setStatus") { _ in true }
        await call.stopDelegationTask("tsk_s")
        XCTAssertTrue(call.stoppedDelegationIDs.contains("d_stop"))

        // Reconnect clears transient state but preserves stoppedDelegationIDs & dismissedDelegationIDs.
        call.applyDelegation(VoiceDelegation(id: "d_dismiss", status: .done, summary: "Done file"))
        call.dismissWorkCard()
        call.handleResumed()
        call.applyDelegation(VoiceDelegation(id: "d_stop", status: .progress, summary: "Stale replay", taskID: "tsk_s", taskTitle: "Job"))
        XCTAssertFalse(call.hasActiveWork)
        XCTAssertNil(call.activeDelegation)
        call.applyDelegation(VoiceDelegation(id: "d_dismiss", status: .done, summary: "Done file"))
        XCTAssertNil(call.activeDelegation)

        // A brand-new delegation still displays normally, and already-completed task is marked .done (not "Stopped").
        call.applyDelegation(VoiceDelegation(id: "d_new", status: .progress, summary: "Exporting", taskID: "tsk_done", taskTitle: "New"))
        XCTAssertTrue(call.hasActiveWork)
        await call.stopDelegationTask("tsk_done")
        XCTAssertEqual(call.activeDelegation?.status, .done)
        XCTAssertEqual(call.activeDelegation?.summary, "Exporting")
        XCTAssertFalse(call.stoppedTaskIDs.contains("tsk_done"))
    }

    func testStopWaitsThroughPendingSummariesAndFailsOnMissingOrUncancellable() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_pending", taskTitle: "Pending")
        ])
        harness.core.on("tasks.setStatus") { _ in true }
        let subscribed = SafeGate()
        harness.core.serve("taskSummaries") { topic in
            guard topic["ids"] as? String == "tsk_pending" else { return nil }
            subscribed.resolve(.success(true))
            return ["summaries": [], "pending": true]
        }

        let stopTask = Task { await call.stopDelegationTask("tsk_pending") }
        _ = try await subscribed.wait()
        harness.core.publish("taskSummaries", matching: ["group": "g1", "ids": "tsk_pending"], [
            "summaries": [Self.summaryJSON(id: "tsk_pending", version: 7)]
        ])
        await stopTask.value
        XCTAssertTrue(call.stoppedTaskIDs.contains("tsk_pending"))
        XCTAssertEqual(harness.core.calls("tasks.setStatus").first?["version"] as? Int, 7)

        // Definitively missing summary (pending absent/false) fails cleanly without hanging.
        harness.core.serve("taskSummaries") { topic in
            guard topic["ids"] as? String == "tsk_missing" else { return nil }
            return ["summaries": []]
        }
        await call.stopDelegationTask("tsk_missing")
        XCTAssertNotNil(call.stopErrors["tsk_missing"])
    }

    func testGenerationIsolationAndPerTaskErrors() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "dA", status: .progress, taskID: "tsk_shared", taskTitle: "Call A task")
        ])
        harness.core.serve("taskSummaries") { _ in ["summaries": [Self.summaryJSON(id: "tsk_shared", version: 5)]] }

        let callAGate = SafeGate()
        harness.core.onAsync("tasks.setStatus") { _ in try await callAGate.wait() }
        let callAStop = Task { await call.stopDelegationTask("tsk_shared") }
        _ = await harness.core.first("tasks.setStatus")
        XCTAssertTrue(call.isStopping("tsk_shared"))

        // Call A ends and Call B begins with the same task ID.
        call.sessionEnded()
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "dB", status: .progress, taskID: "tsk_shared", taskTitle: "Call B task")
        ])
        let callBGate = SafeGate()
        harness.core.onAsync("tasks.setStatus") { _ in try await callBGate.wait() }
        let callBStop = Task { await call.stopDelegationTask("tsk_shared") }
        await until { call.isStopping("tsk_shared") }

        // Delayed failure from Call A must not pollute Call B's error or clear Call B's stopping state.
        callAGate.resolve(.failure(CoreError(code: "failed", message: "stale call A failure")))
        await callAStop.value
        XCTAssertNil(call.stopErrors["tsk_shared"])
        XCTAssertTrue(call.isStopping("tsk_shared"))

        // Unrelated delegation update must not clear tsk_shared's error once Call B fails.
        callBGate.resolve(.failure(CoreError(code: "failed", message: "call B failure")))
        await callBStop.value
        XCTAssertEqual(call.stopErrors["tsk_shared"], "call B failure")
        call.applyDelegation(VoiceDelegation(id: "dOther", status: .done, summary: "Unrelated"))
        XCTAssertEqual(call.stopErrors["tsk_shared"], "call B failure")
    }

    func testDismissAndOrdinaryQALeavesNoLingeringCardAndOpenRespectsWorkspaceScope() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .listening, delegations: [
            VoiceDelegation(id: "qa1", status: .done)
        ])
        XCTAssertNil(call.activeDelegation, "Ordinary Q&A without taskID or summary leaves no lingering card")

        call.applyDelegation(VoiceDelegation(id: "file1", status: .done, summary: "Sent report.pdf"))
        XCTAssertEqual(call.activeDelegation?.id, "file1")
        call.dismissWorkCard()
        XCTAssertNil(call.activeDelegation)
        call.applyDelegation(VoiceDelegation(id: "file2", status: .started, summary: "Checking next file"))
        XCTAssertEqual(call.activeDelegation?.id, "file2")

        // Open task and open chat restore the call's workspace and dismiss mini app covers.
        let shared = try XCTUnwrap(MiniAppSharedLink(
            url: URL(string: "https://app-staging.comma.surf/a/" + String(repeating: "b", count: 43))!,
            apiOrigin: URL(string: "https://salix-staging.comma.surf")!
        ))
        harness.store.miniAppPresentation = .shared(shared)
        await call.openDelegationTask("tsk_9")
        XCTAssertFalse(call.expanded)
        XCTAssertNil(harness.store.miniAppPresentation)
        XCTAssertEqual(harness.store.task?.taskID, "tsk_9")

        call.expanded = true
        let priorReveal = harness.store.router.revealRequest
        await call.openChat()
        XCTAssertFalse(call.expanded)
        XCTAssertNil(harness.store.task)
        XCTAssertEqual(harness.store.router.revealRequest, priorReveal + 1)

        // Switching away to workspace w2 and tapping openChat restores w1; ending call mid-switch aborts collapse.
        harness.store.workspace = Workspace(id: "w2", groupID: "g2", name: "Other")
        let switchGate = SafeGate()
        harness.core.onAsync("chat.resolveWorkspaceChat") { params in
            _ = try await switchGate.wait()
            return ["status": "ready", "workspaceId": params["workspaceId"] ?? "w1", "groupId": "g1", "conversationId": "c1"]
        }
        call.expanded = true
        let pendingOpen = Task { await call.openChat() }
        _ = await harness.core.first("chat.resolveWorkspaceChat") { $0["workspaceId"] as? String == "w1" }
        // Ending the call and starting a new one mid-switch must prevent stale openChat from minimizing the new call.
        call.sessionEnded()
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: true)
        switchGate.resolve(.success(true))
        await pendingOpen.value
        XCTAssertTrue(call.expanded, "Stale openChat from ended call must not minimize the new call")
    }

    func testCUAScreenPrewarmDiscoveryLifecycleControlAndComputerSwitch() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: true)

        let devSub = SafeGate(), stSub = SafeGate()
        harness.core.serve("devices") { _ in
            devSub.resolve(.success(true))
            return ["devices": [
                ["device_id": "d_off", "name": "Offline Mac", "status": "offline", "screen_view": true, "station_id": "st_0"],
                ["device_id": "d_1", "name": "MacBook Pro", "status": "connected", "screen_view": true, "station_id": "st_1"],
                ["device_id": "d_2", "name": "Mac Studio", "status": "connected", "screen_view": true, "station_id": "st_2"],
            ]]
        }
        harness.core.serve("stations") { _ in
            stSub.resolve(.success(true))
            return ["ownComputers": [
                ["id": "st_1", "link": ["via": "direct"]],
                ["id": "st_2", "link": ["via": "relay"]],
            ]]
        }

        // Start prewarm and verify online screen-capable devices + direct/relay via are discovered.
        let gen = 1 // previewActiveWorkCall bumped callID to 1
        call.startMeshPrewarm(workspaceID: "w1", generation: gen)
        _ = try await devSub.wait()
        _ = try await stSub.wait()
        await until { call.availableComputers.count == 2 && call.screenVia == "direct" }
        XCTAssertEqual(call.availableComputers.map(\.id), ["d_1", "d_2"])
        XCTAssertEqual(call.activeComputer?.id, "d_1")
        XCTAssertEqual(call.screenVia, "direct")

        // Activate CUA screen: opens PhoneMeshScreenModel in Watch mode (control == false).
        let openGate = SafeGate()
        harness.core.onAsync("devices.openScreenView") { _ in _ = try await openGate.wait(); return nil }
        call.activateCUAScreen()
        let opened1 = await harness.core.first("devices.openScreenView") { $0["device"] as? String == "d_1" }
        XCTAssertEqual(opened1["target"] as? String, "display")
        XCTAssertEqual(opened1["control"] as? Bool, false)
        XCTAssertTrue(call.cuaScreenActive)
        XCTAssertNotNil(call.screenModel)
        XCTAssertFalse(call.isCUAControlling)

        // Toggle Watch -> Control.
        call.toggleCUAControl()
        XCTAssertTrue(call.isCUAControlling)

        // Switch computer d_1 -> d_2 updates screenVia to "relay" and opens new screen view for d_2.
        call.selectCUAComputer("d_2")
        XCTAssertEqual(call.activeComputer?.id, "d_2")
        XCTAssertEqual(call.screenVia, "relay")
        let opened2 = await harness.core.first("devices.openScreenView") { $0["device"] as? String == "d_2" }
        XCTAssertEqual(opened2["device"] as? String, "d_2")

        // Minimizing keeps the stream for the bubble's picture; re-expanding shows the same one.
        let streaming = try XCTUnwrap(call.screenModel)
        call.expanded = false
        XCTAssertTrue(call.screenModel === streaming)
        XCTAssertTrue(call.cuaScreenActive)
        call.expanded = true
        XCTAssertTrue(call.screenModel === streaming)

        // Backgrounding releases PhoneMeshScreenModel; foregrounding restores it.
        call.setAppActive(false)
        XCTAssertNil(call.screenModel)
        call.setAppActive(true)
        XCTAssertNotNil(call.screenModel)

        // Deactivate stops the stream once the stage has folded away; sessionEnded cleanly tears down.
        let folded = SafeGate()
        call.screenLinger = { _ = try? await folded.wait() }
        call.deactivateCUAScreen()
        XCTAssertFalse(call.cuaScreenActive)
        folded.resolve(.success(true))
        await until { call.screenModel == nil }
        openGate.resolve(.success(true))
        call.sessionEnded()
        XCTAssertTrue(call.availableComputers.isEmpty)
        XCTAssertNil(call.screenVia)
    }

    func testClosedScreenStreamsThroughFoldReopenReusesItAndLeavingStopsAtOnce() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: true)
        harness.core.serve("devices") { _ in
            ["devices": [
                ["device_id": "d_1", "name": "MacBook Pro", "status": "connected", "screen_view": true, "station_id": "st_1"],
                ["device_id": "d_2", "name": "Mac Studio", "status": "connected", "screen_view": true, "station_id": "st_2"],
            ]]
        }
        harness.core.serve("stations") { _ in ["ownComputers": []] }
        call.startMeshPrewarm(workspaceID: "w1", generation: 1)
        await until { call.availableComputers.count == 2 }
        let openGate = SafeGate()
        harness.core.onAsync("devices.openScreenView") { _ in _ = try await openGate.wait(); return nil }
        defer { openGate.resolve(.success(true)) }

        // Closing keeps the picture while the stage folds; reopening during the fold reuses the same stream.
        var linger = SafeGate()
        call.screenLinger = { [linger] in _ = try? await linger.wait() }
        call.activateCUAScreen()
        let model = try XCTUnwrap(call.screenModel)
        call.deactivateCUAScreen()
        XCTAssertFalse(call.cuaScreenActive)
        XCTAssertTrue(call.screenModel === model, "The stage keeps its stream while it folds away")
        call.activateCUAScreen()
        XCTAssertTrue(call.screenModel === model, "Reopening during the fold reuses the stream")
        linger.resolve(.success(true))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(call.screenModel === model, "A cancelled fold never stops the reopened stream")

        // Once the fold ends, the stream stops.
        linger = SafeGate()
        call.screenLinger = { [linger] in _ = try? await linger.wait() }
        call.deactivateCUAScreen()
        XCTAssertNotNil(call.screenModel)
        linger.resolve(.success(true))
        await until { call.screenModel == nil }

        // Another computer chosen during the fold stops the old stream; reopening opens the new computer.
        call.screenLinger = { _ = try? await SafeGate().wait() }
        call.activateCUAScreen()
        XCTAssertEqual(call.screenModel?.device, "d_1")
        call.deactivateCUAScreen()
        call.selectCUAComputer("d_2")
        XCTAssertNil(call.screenModel)
        call.activateCUAScreen()
        XCTAssertEqual(call.screenModel?.device, "d_2")

        // Minimizing, backgrounding and hanging up during the fold stop the stream at once.
        call.deactivateCUAScreen()
        XCTAssertNotNil(call.screenModel)
        call.expanded = false
        XCTAssertNil(call.screenModel)
        call.expanded = true
        call.activateCUAScreen()
        call.deactivateCUAScreen()
        call.setAppActive(false)
        XCTAssertNil(call.screenModel)
        call.setAppActive(true)
        call.activateCUAScreen()
        call.deactivateCUAScreen()
        XCTAssertNotNil(call.screenModel)
        call.hangUp()
        XCTAssertNil(call.screenModel)
    }

    func testStopAnsweredAfterReconnectStillRecordsStoppedDelegation() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d_r", status: .progress, summary: "Running", taskID: "tsk_r", taskTitle: "Job")
        ])
        harness.core.serve("taskSummaries") { _ in ["summaries": [Self.summaryJSON(id: "tsk_r", version: 4)]] }
        let gate = SafeGate()
        harness.core.onAsync("tasks.setStatus") { _ in try await gate.wait() }
        let stop = Task { await call.stopDelegationTask("tsk_r") }
        _ = await harness.core.first("tasks.setStatus")

        // The voice session reconnects while the stop is in flight, and replays the delegation as still running.
        call.handleResumed()
        gate.resolve(.success(true))
        await stop.value
        XCTAssertTrue(call.stoppedDelegationIDs.contains("d_r"))
        // The card that stays says the task stopped, not that it still works.
        XCTAssertEqual(CallWorkStatus.all(call).map(\.state), [.stopped])
        XCTAssertEqual(CallWorkStatus.all(call).first?.title, "Job")
        call.applyDelegation(VoiceDelegation(id: "d_r", status: .progress, summary: "Stale replay", taskID: "tsk_r", taskTitle: "Job"))
        XCTAssertFalse(call.hasActiveWork)
        XCTAssertNil(call.activeDelegation)
        XCTAssertEqual(CallWorkStatus.all(call).map(\.state), [.stopped])

        // A reconnect with nothing running and no known outcome: the card claims no work rather than spinning.
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d_u", status: .progress, taskID: "tsk_u", taskTitle: "Unknown")
        ])
        call.handleResumed()
        XCTAssertTrue(call.showsWorkCard)
        XCTAssertEqual(CallWorkStatus.all(call).map(\.state), [.idle])
    }

    private nonisolated static func device(_ id: String, _ name: String, station: String) -> [String: Any] {
        ["device_id": id, "name": name, "status": "connected", "screen_view": true, "station_id": station]
    }

    func testStageShowsEachNewStreamAfterComputerSwitchAndRetry() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: true)
        harness.core.serve("devices") { _ in
            ["devices": [Self.device("d_1", "MacBook Pro", station: "st_1"), Self.device("d_2", "Mac Studio", station: "st_2")]]
        }
        harness.core.serve("stations") { _ in ["ownComputers": []] }
        call.startMeshPrewarm(workspaceID: "w1", generation: 1)
        await until { call.availableComputers.count == 2 }
        let openGate = SafeGate()
        harness.core.onAsync("devices.openScreenView") { _ in _ = try await openGate.wait(); return nil }
        defer { openGate.resolve(.success(true)) }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: CallPage(call: call, insets: EdgeInsets()))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func render() async {
            for _ in 0..<8 { await Task.yield(); host.view.setNeedsLayout(); host.view.layoutIfNeeded() }
        }

        call.activateCUAScreen()
        await render()
        let first = try XCTUnwrap(call.screenModel)
        XCTAssertNotNil(first.sink.layer.superlayer, "The stage shows the first computer's picture")

        call.selectCUAComputer("d_2")
        await render()
        let second = try XCTUnwrap(call.screenModel)
        XCTAssertFalse(first === second)
        XCTAssertNotNil(second.sink.layer.superlayer, "A switched computer's picture is on the stage")
        XCTAssertNil(first.sink.layer.superlayer, "The old computer's picture left with its view")

        call.retryCUAScreen()
        await render()
        let third = try XCTUnwrap(call.screenModel)
        XCTAssertFalse(second === third)
        XCTAssertNotNil(third.sink.layer.superlayer, "A retried stream's picture is on the stage")
        XCTAssertNil(second.sink.layer.superlayer)
    }

    func testHangUpStopsScreenAtOnceAndKeepsItClosedUntilTheCallEnds() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: true)
        harness.core.serve("devices") { _ in ["devices": [Self.device("d_1", "MacBook Pro", station: "st_1")]] }
        harness.core.serve("stations") { _ in ["ownComputers": []] }
        call.startMeshPrewarm(workspaceID: "w1", generation: 1)
        await until { call.availableComputers.count == 1 }
        let openGate = SafeGate()
        harness.core.onAsync("devices.openScreenView") { _ in _ = try await openGate.wait(); return nil }
        defer { openGate.resolve(.success(true)) }
        call.screenLinger = { _ = try? await SafeGate().wait() }

        call.activateCUAScreen()
        XCTAssertNotNil(call.screenModel)
        // End waits for the server's goodbye; the screen does not.
        call.previewAwaitsGoodbye = true
        call.hangUp()
        XCTAssertTrue(call.busy, "The call is still ending")
        XCTAssertFalse(call.cuaScreenActive)
        XCTAssertNil(call.screenModel)

        call.activateCUAScreen()
        XCTAssertFalse(call.cuaScreenActive, "An ending call cannot open the screen again")
        XCTAssertNil(call.screenModel)
        call.expanded = false
        call.expanded = true
        call.setAppActive(false)
        call.setAppActive(true)
        XCTAssertNil(call.screenModel)
    }

    func testOfflineComputerStopsItsScreenAndNeverOpensAnotherOnItsOwn() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: true)
        let both: @Sendable () -> [String: Any] = { ["devices": [Self.device("d_1", "MacBook Pro", station: "st_1"), Self.device("d_2", "Mac Studio", station: "st_2")]] }
        harness.core.serve("devices") { _ in both() }
        harness.core.serve("stations") { _ in ["ownComputers": [["id": "st_1", "link": ["via": "direct"]]]] }
        call.startMeshPrewarm(workspaceID: "w1", generation: 1)
        await until { call.availableComputers.count == 2 && call.screenVia == "direct" }
        let openGate = SafeGate()
        harness.core.onAsync("devices.openScreenView") { _ in _ = try await openGate.wait(); return nil }
        defer { openGate.resolve(.success(true)) }

        call.activateCUAScreen()
        XCTAssertEqual(call.screenModel?.device, "d_1")

        // Another Workspace's snapshot changes nothing.
        let opened = try XCTUnwrap(call.screenModel)
        harness.core.publish("devices", matching: ["prefer": "w1"], ["workspace": "w_other", "devices": [Self.device("d_9", "Elsewhere", station: "st_9")]])
        // The next snapshot of this Workspace arrives after it, so once it shows, the other one was read and dropped.
        harness.core.publish("devices", matching: ["prefer": "w1"], ["workspace": "w1", "devices": [
            Self.device("d_1", "MacBook Pro", station: "st_1"), Self.device("d_2", "Mac Studio", station: "st_2"), Self.device("d_3", "Mac mini", station: "st_3"),
        ]])
        await until { call.availableComputers.count == 3 }
        XCTAssertTrue(call.screenModel === opened)
        XCTAssertNil(call.lostComputer)
        XCTAssertEqual(call.availableComputers.map(\.id), ["d_1", "d_2", "d_3"])
        harness.core.publish("devices", matching: ["prefer": "w1"], ["workspace": "w1", "devices": [Self.device("d_2", "Mac Studio", station: "st_2")]])
        await until { call.lostComputer != nil }
        XCTAssertEqual(call.lostComputer?.name, "MacBook Pro")
        XCTAssertFalse(call.canSendQuickCommand)
        XCTAssertFalse(call.sendQuickCommand("go"))
        XCTAssertNil(call.screenModel, "The offline computer's screen stops")
        XCTAssertNil(call.activeComputer, "No other computer is chosen on the user's behalf")
        XCTAssertTrue(call.cuaScreenActive, "The stage stays open and says the computer is offline")
        XCTAssertNil(call.screenVia)

        // The same computer coming back resumes it; the user picking another opens that one.
        harness.core.publish("devices", matching: ["prefer": "w1"], both())
        await until { call.lostComputer == nil }
        XCTAssertEqual(call.screenModel?.device, "d_1")
        harness.core.publish("devices", matching: ["prefer": "w1"], ["devices": [Self.device("d_2", "Mac Studio", station: "st_2")]])
        await until { call.lostComputer != nil }
        call.selectCUAComputer("d_2")
        XCTAssertNil(call.lostComputer)
        XCTAssertEqual(call.screenModel?.device, "d_2")

        // Closing the stage while a computer is offline leaves the Computer button on an online one.
        harness.core.publish("devices", matching: ["prefer": "w1"], ["devices": [Self.device("d_1", "MacBook Pro", station: "st_1")]])
        await until { call.lostComputer != nil }
        call.deactivateCUAScreen()
        XCTAssertNil(call.lostComputer)
        XCTAssertEqual(call.activeComputer?.id, "d_1")

        // Without its station's link the stage no longer claims Direct or Relay.
        harness.core.publish("stations", matching: ["workspace": "w1"], ["ownComputers": []])
        await until { call.screenVia == nil }
    }

    func testWorkStatusNamesTerminalStoppedAndFailedStopStates() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)

        // A finished delegation without a title says it finished, not that it is working.
        call.previewActiveWorkCall(workState: .listening, delegations: [VoiceDelegation(id: "d_file", status: .done, summary: "Sent report.pdf")])
        var status = CallWorkStatus(call: call)
        XCTAssertEqual(status.state, .done)
        XCTAssertEqual(status.title, String(localized: "Done"))
        XCTAssertEqual(status.delegation?.summary, "Sent report.pdf")
        call.previewActiveWorkCall(workState: .listening, delegations: [VoiceDelegation(id: "d_fail", status: .failed, taskID: "tsk_f")])
        XCTAssertEqual(CallWorkStatus(call: call).state, .failed)
        XCTAssertEqual(CallWorkStatus(call: call).title, String(localized: "Task failed"))

        // A failed stop shows its error while the task still runs.
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d_run", status: .progress, summary: "Exporting", taskID: "tsk_run", taskTitle: "Export deck")
        ], stopErrors: ["tsk_run": "Network connection lost"])
        status = CallWorkStatus(call: call)
        XCTAssertEqual(status.state, .working)
        XCTAssertEqual(status.title, "Export deck")
        XCTAssertEqual(status.error, "Network connection lost")

        // A stopped task reads as stopped, never as done.
        harness.core.serve("taskSummaries") { _ in ["summaries": [Self.summaryJSON(id: "tsk_run", version: 3)]] }
        harness.core.on("tasks.setStatus") { _ in true }
        await call.stopDelegationTask("tsk_run")
        status = CallWorkStatus(call: call)
        XCTAssertEqual(status.state, .stopped)
        XCTAssertEqual(status.title, "Export deck")
        XCTAssertNil(status.error)
    }

    func testConcurrentTasksAllShowInOrderAndStopIndependently() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "dA", status: .progress, summary: "Exporting deck", taskID: "tsk_A", taskTitle: "Export deck"),
            VoiceDelegation(id: "dDone", status: .done, summary: "Sent report.pdf"),
            VoiceDelegation(id: "dB", status: .started, summary: "Opening Numbers", taskID: "tsk_B", taskTitle: "Build chart"),
        ])
        // Running work first, newest first; finished work after it.
        XCTAssertEqual(call.visibleDelegations.map(\.id), ["dB", "dA", "dDone"])
        XCTAssertEqual(CallWorkStatus.all(call).map(\.state), [.working, .working, .done])
        XCTAssertEqual(call.activeDelegation?.id, "dB")

        harness.core.serve("taskSummaries") { topic in
            guard let id = topic["ids"] as? String else { return nil }
            return ["summaries": [Self.summaryJSON(id: id, version: 5)]]
        }
        harness.core.on("tasks.setStatus") { _ in true }
        await call.stopDelegationTask("tsk_A")
        XCTAssertEqual(harness.core.calls("tasks.setStatus").map { $0["conversation"] as? String }, ["tsk_A"])
        XCTAssertEqual(call.stoppedTaskIDs, ["tsk_A"])
        XCTAssertFalse(call.isStopping("tsk_B"))
        XCTAssertTrue(call.hasActiveWork, "The other task keeps running")
        let all = CallWorkStatus.all(call)
        XCTAssertEqual(all.map(\.id), ["dB", "dDone", "dA"])
        XCTAssertEqual(all.map(\.state), [.working, .done, .stopped])
        XCTAssertEqual(all.map(\.title), ["Build chart", String(localized: "Done"), "Export deck"])

        // Each finished task is dismissed on its own; a running one cannot be.
        call.dismissDelegation("dDone")
        call.dismissDelegation("dB")
        XCTAssertEqual(call.visibleDelegations.map(\.id), ["dB", "dA"])
    }

    func testTwoStopsInFlightEachKeepTheirOwnOutcome() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "dA", status: .progress, taskID: "tsk_A", taskTitle: "Export deck"),
            VoiceDelegation(id: "dB", status: .progress, taskID: "tsk_B", taskTitle: "Build chart"),
        ])
        harness.core.serve("taskSummaries") { topic in
            guard let id = topic["ids"] as? String else { return nil }
            return ["summaries": [Self.summaryJSON(id: id, version: 5)]]
        }
        let gateA = SafeGate(), gateB = SafeGate()
        harness.core.onAsync("tasks.setStatus") { params in
            params["conversation"] as? String == "tsk_A" ? try await gateA.wait() : try await gateB.wait()
        }
        let stopA = Task { await call.stopDelegationTask("tsk_A") }
        let stopB = Task { await call.stopDelegationTask("tsk_B") }
        _ = await harness.core.first("tasks.setStatus") { $0["conversation"] as? String == "tsk_A" }
        _ = await harness.core.first("tasks.setStatus") { $0["conversation"] as? String == "tsk_B" }
        XCTAssertTrue(call.isStopping("tsk_A") && call.isStopping("tsk_B"))

        // B is stopped first; A, still in flight, is untouched.
        gateB.resolve(.success(true))
        await stopB.value
        XCTAssertTrue(call.stoppedTaskIDs.contains("tsk_B"))
        XCTAssertFalse(call.isStopping("tsk_B"))
        XCTAssertTrue(call.isStopping("tsk_A"))

        // A then fails: only A carries the error, and keeps running.
        gateA.resolve(.failure(CoreError(code: "failed", message: "A could not stop")))
        await stopA.value
        XCTAssertFalse(call.isStopping("tsk_A"))
        XCTAssertEqual(call.stopErrors, ["tsk_A": "A could not stop"])
        XCTAssertFalse(call.stoppedTaskIDs.contains("tsk_A"))
        XCTAssertEqual(CallWorkStatus.all(call).map(\.state), [.working, .stopped])
        XCTAssertEqual(CallWorkStatus.all(call).first?.error, "A could not stop")
    }

    func testWorkCardTucksToASideComesBackAndClearsWithTheWork() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())

        call.previewActiveWorkCall(workState: .listening, delegations: [])
        call.tuckWorkCard(to: .trailing)
        XCTAssertNil(call.workCardEdge, "No card, nothing to tuck")

        call.applyDelegation(VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_1", taskTitle: "Export deck"))
        call.tuckWorkCard(to: .trailing)
        XCTAssertEqual(call.workCardEdge, .trailing)
        call.applyDelegation(VoiceDelegation(id: "d2", status: .started, taskID: "tsk_2", taskTitle: "Build chart"))
        XCTAssertEqual(call.workCardEdge, .trailing, "New work keeps the card tucked; the handle's count shows it")
        call.untuckWorkCard()
        XCTAssertNil(call.workCardEdge)

        // Opening the screen puts the card back; the stage carries the work meanwhile.
        call.tuckWorkCard(to: .leading)
        call.previewSplitScreenCall(computers: [.init(id: "d", name: "Mac", stationID: nil, online: true, showsScreen: true)], active: false,
                                    workState: .working, delegations: [VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_1")])
        call.tuckWorkCard(to: .leading)
        call.activateCUAScreen()
        XCTAssertNil(call.workCardEdge)
        call.tuckWorkCard(to: .leading)
        XCTAssertNil(call.workCardEdge, "No tucking while the stage is open")
        call.deactivateCUAScreen()

        // Once shown, the card stays for the call where the user put it, work or none, and says the last task.
        call.tuckWorkCard(to: .leading)
        XCTAssertEqual(call.workCardEdge, .leading)
        call.applyDelegation(VoiceDelegation(id: "d1", status: .done, summary: "Exported", taskID: "tsk_1"))
        call.handleResumed()
        XCTAssertTrue(call.showsWorkCard)
        XCTAssertEqual(call.workCardEdge, .leading)
        XCTAssertEqual(CallWorkStatus.all(call).first?.delegation?.summary, "Exported")
        call.applyDelegation(VoiceDelegation(id: "d3", status: .progress, taskID: "tsk_3"))
        XCTAssertEqual(call.workCardEdge, .leading)
        // The call ending takes it away.
        call.sessionEnded()
        XCTAssertFalse(call.showsWorkCard)
        XCTAssertNil(call.workCardEdge)
    }

    func testFloatingTaskCardRestsInCornersStashesOnEdgesAndTakesOnlyItsOwnTouches() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d1", status: .progress, summary: "Exporting", taskID: "tsk_1", taskTitle: "Export deck")
        ])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for (size, insets) in [(CGSize(width: 402, height: 874), EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)),
                               (CGSize(width: 874, height: 402), EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62))] {
            call.untuckWorkCard()
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            let host = UIHostingController(rootView: CallPage(call: call, insets: insets))
            host.safeAreaRegions = []
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            for _ in 0..<8 { await Task.yield(); host.view.setNeedsLayout(); host.view.layoutIfNeeded() }
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
            let pip = try XCTUnwrap(views(window).compactMap { $0 as? CallTaskPipView }.first, "The card floats over the page")
            pip.layoutIfNeeded()
            func settle() { pip.card.layer.removeAllAnimations() }

            // At rest in the lower trailing corner, inside the page's safe area.
            XCTAssertEqual(pip.corner, .bottomTrailing)
            XCTAssertLessThanOrEqual(pip.card.frame.maxX, size.width - insets.trailing - 11.5)

            // A fling right stashes it with a strip on the screen's own edge, at the height it was let go.
            pip.beginDrag()
            pip.drag(by: CGPoint(x: 40, y: -60))
            pip.endDrag(velocity: CGPoint(x: 1400, y: 0))
            settle()
            XCTAssertEqual(call.workCardEdge, .trailing)
            XCTAssertEqual(pip.card.frame.minX, size.width - CallTaskPipView.strip, accuracy: 0.5)
            XCTAssertEqual(call.workCardStrip?.width, CallTaskPipView.strip)
            // Its strip takes touches; the page beside it keeps its own.
            XCTAssertNotNil(pip.hitTest(CGPoint(x: size.width - 10, y: pip.card.frame.midY), with: nil))
            XCTAssertNil(pip.hitTest(CGPoint(x: size.width - 60, y: pip.card.frame.midY), with: nil))

            // A drag the system cancels puts it back where it rested.
            let stashed = pip.card.center
            pip.beginDrag()
            pip.drag(by: CGPoint(x: -120, y: 80))
            pip.cancelDrag()
            settle()
            XCTAssertEqual(pip.card.center.x, stashed.x, accuracy: 0.5)
            XCTAssertEqual(pip.card.center.y, stashed.y, accuracy: 0.5)
            XCTAssertEqual(call.workCardEdge, .trailing)

            // Pulled back in, it lands in a corner on that side; flung left, it stashes on the leading edge.
            pip.beginDrag()
            pip.drag(by: CGPoint(x: -200, y: 0))
            pip.endDrag(velocity: .zero)
            settle()
            XCTAssertNil(call.workCardEdge)
            XCTAssertNil(call.workCardStrip)
            XCTAssertTrue([.topTrailing, .bottomTrailing].contains(pip.corner))
            pip.beginDrag()
            pip.drag(by: CGPoint(x: -80, y: 0))
            pip.endDrag(velocity: CGPoint(x: -2400, y: 0))
            settle()
            XCTAssertEqual(call.workCardEdge, .leading)
            XCTAssertEqual(pip.card.frame.maxX, CallTaskPipView.strip, accuracy: 0.5)
            XCTAssertNotNil(pip.hitTest(CGPoint(x: 10, y: pip.card.frame.midY), with: nil))
        }
    }

    func testPageEdgeSwipeLeavesAStashedCardsStripAlone() {
        let strip = CGRect(x: 0, y: 300, width: 24, height: 120)
        let right = CGPoint(x: 600, y: 20)
        XCTAssertFalse(CallSurfaceController.edgeSwipeBegins(at: CGPoint(x: 10, y: 360), velocity: right, strip: strip))
        XCTAssertTrue(CallSurfaceController.edgeSwipeBegins(at: CGPoint(x: 10, y: 200), velocity: right, strip: strip))
        XCTAssertTrue(CallSurfaceController.edgeSwipeBegins(at: CGPoint(x: 28, y: 360), velocity: right, strip: strip))
        XCTAssertTrue(CallSurfaceController.edgeSwipeBegins(at: CGPoint(x: 10, y: 360), velocity: right, strip: nil))
        XCTAssertFalse(CallSurfaceController.edgeSwipeBegins(at: CGPoint(x: 60, y: 360), velocity: right, strip: nil))
    }

    func testFloatingCardFollowsARotationMidSpringAndLeavesNoStripOnceGone() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d1", status: .progress, summary: "Exporting", taskID: "tsk_1", taskTitle: "Export deck")
        ])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let portrait = (CGSize(width: 402, height: 874), EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0))
        let landscape = (CGSize(width: 874, height: 402), EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: portrait.0)
        let host = UIHostingController(rootView: CallPage(call: call, insets: portrait.1))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func turn(_ to: (CGSize, EdgeInsets)) async {
            window.frame = CGRect(origin: .zero, size: to.0)
            host.rootView = CallPage(call: call, insets: to.1)
            for _ in 0..<8 { await Task.yield(); host.view.setNeedsLayout(); host.view.layoutIfNeeded() }
        }
        await turn(portrait)
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        let pip = try XCTUnwrap(views(window).compactMap { $0 as? CallTaskPipView }.first)

        // Flung to the leading edge, and turned to landscape while the spring still runs.
        pip.beginDrag()
        pip.drag(by: CGPoint(x: -40, y: 0))
        pip.endDrag(velocity: CGPoint(x: -2400, y: 0))
        XCTAssertEqual(call.workCardEdge, .leading)
        await turn(landscape)
        XCTAssertEqual(pip.card.frame.maxX, CallTaskPipView.strip, accuracy: 0.5)
        let strip = try XCTUnwrap(call.workCardStrip)
        XCTAssertEqual(strip.minX, 0, accuracy: 0.5)
        XCTAssertEqual(strip.width, CallTaskPipView.strip, accuracy: 0.5)
        XCTAssertLessThanOrEqual(strip.maxY, landscape.0.height)

        // Flung to the trailing edge in landscape, and turned back mid-spring: it lands on the new trailing edge.
        pip.beginDrag()
        pip.drag(by: CGPoint(x: 300, y: 0))
        pip.endDrag(velocity: CGPoint(x: 2400, y: 0))
        XCTAssertEqual(call.workCardEdge, .trailing)
        await turn(portrait)
        XCTAssertEqual(pip.card.frame.minX, portrait.0.width - CallTaskPipView.strip, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(call.workCardStrip).minX, portrait.0.width - CallTaskPipView.strip, accuracy: 0.5)

        // The work ending leaves the card where it is: it stays for the call.
        let stripPoint = CGPoint(x: portrait.0.width - 10, y: pip.card.frame.midY)
        call.handleResumed()
        await turn(portrait)
        pip.card.layer.removeAllAnimations()
        XCTAssertTrue(pip.visible)
        XCTAssertNotNil(call.workCardStrip)
        XCTAssertNotNil(pip.hitTest(CGPoint(x: stripPoint.x, y: pip.card.frame.midY), with: nil))

        // Leaving the page (minimized) sends it away: from that moment it takes no touches and leaves no strip; it
        // comes back with the page, where it was.
        call.expanded = false
        await turn(portrait)
        XCTAssertFalse(pip.visible)
        XCTAssertNil(call.workCardStrip)
        XCTAssertFalse(pip.card.isUserInteractionEnabled)
        XCTAssertNil(pip.hitTest(stripPoint, with: nil))
        call.expanded = true
        await turn(portrait)
        XCTAssertTrue(pip.visible)
        XCTAssertTrue(pip.card.isUserInteractionEnabled)
        XCTAssertEqual(call.workCardEdge, .trailing)
        pip.beginDrag()
        pip.drag(by: CGPoint(x: -200, y: 0))
        pip.endDrag(velocity: .zero)

        // The page going takes the strip with it, so the edge swipe works again.
        pip.beginDrag()
        pip.drag(by: CGPoint(x: 60, y: 0))
        pip.endDrag(velocity: CGPoint(x: 2400, y: 0))
        XCTAssertNotNil(call.workCardStrip)
        window.rootViewController = nil
        XCTAssertNil(call.workCardStrip)
    }

    func testFloatingCardTakesTheHeightOfWhatItSays() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .listening, delegations: [VoiceDelegation(id: "d0", status: .done, summary: "Sent report.pdf")])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let host = UIHostingController(rootView: CallPage(call: call, insets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func render() async { for _ in 0..<12 { await Task.yield(); host.view.setNeedsLayout(); host.view.layoutIfNeeded() } }
        await render()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        let pip = try XCTUnwrap(views(window).compactMap { $0 as? CallTaskPipView }.first)
        func fits() -> CGFloat {
            pip.hosting.sizeThatFits(in: CGSize(width: pip.card.bounds.width, height: .greatestFiniteMagnitude)).height
        }
        let done = pip.card.bounds.height
        XCTAssertEqual(done, fits(), accuracy: 0.5)

        // A finished card gives way to a running task with a longer summary and Stop: the card grows to hold them,
        // and stays clear of the controls.
        call.dismissDelegation("d0")
        await render()
        call.applyDelegation(VoiceDelegation(id: "d1", status: .progress, summary: "Exporting 18 slides to PDF, then uploading the deck",
                                             taskID: "tsk_1", taskTitle: "Export Q4 slide deck for the board meeting"))
        await render()
        await until { pip.card.bounds.height > done + 20 }
        XCTAssertEqual(pip.card.bounds.height, fits(), accuracy: 0.5)
        XCTAssertEqual(pip.hosting.view.frame, pip.card.bounds)
    }

    func testTaskOpensOverTheCallInItsSheetAndLetsItsConversationGo() async throws {
        let harness = try StoreHarness()
        harness.core.serve("chatView") { topic in
            ["revision": 1, "state": ["status": "ready", "loaded": true,
                                      "conversation": ["id": topic["conversation"] as? String ?? ""],
                                      "serverMessages": [["messageId": "m1", "role": "assistant", "actorType": "agent",
                                                          "text": "Exported 18 slides to Q4-Board-Deck.pdf"]]]]
        }
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [
            VoiceDelegation(id: "d1", status: .progress, summary: "Exporting", taskID: "tsk_1", taskTitle: "Export deck")
        ])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: CallTasksSheetRoot(call: call, close: {}, opened: "tsk_1"))
        window.isHidden = false

        // The Task's own conversation opens in the call's Workspace, and the call stays as it was.
        func taskTopics() -> [[String: Any]] { harness.core.topics("chatView").filter { $0["conversation"] as? String == "tsk_1" } }
        // The core's topics are not observable: give the view a bounded number of turns to subscribe.
        func settle(_ done: () -> Bool) async {
            for _ in 0..<400 where !done() { await Task.yield(); window.rootViewController?.view.layoutIfNeeded() }
        }
        await settle { !taskTopics().isEmpty }
        let topic = try XCTUnwrap(taskTopics().first)
        XCTAssertEqual(topic["workspace"] as? String, "w1")
        XCTAssertTrue(call.expanded, "Opening a Task never minimizes the call")
        XCTAssertNil(harness.store.task, "The app's own Task pane is not taken over")

        // Gone from the screen, it lets the conversation go.
        window.isHidden = true
        window.rootViewController = nil
        await settle { taskTopics().isEmpty }
        XCTAssertTrue(taskTopics().isEmpty)
    }

    private func taskTopics(_ harness: StoreHarness, _ id: String) -> [[String: Any]] {
        harness.core.topics("chatView").filter { $0["conversation"] as? String == id }
    }

    /// The core's topics are not observable: a bounded number of turns for subscriptions to settle.
    private func settle(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { await Task.yield() }
    }

    func testTaskOverTheCallSharesTheAppsOpenTaskAndItsDraft() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_1")])
        await harness.store.openTask(id: "tsk_1")
        let main = try XCTUnwrap(harness.store.task)
        main.draftText = "Draft A"

        // The call shows the app's own pane for the same Task: one conversation, one draft.
        let shown = try XCTUnwrap(call.taskPane("tsk_1"))
        XCTAssertTrue(shown === main)
        shown.draftText = "Draft B"
        call.returnTaskPane(shown)
        XCTAssertFalse(main.closed, "Leaving the call's sheet never closes the app's Task")
        XCTAssertEqual(harness.store.task?.draftText, "Draft B")

        // Opened over the call first, the app's Task takes the same pane, and the call giving it back keeps it open.
        harness.store.closeTask()
        let own = try XCTUnwrap(call.taskPane("tsk_1"))
        await harness.store.openTask(id: "tsk_1")
        XCTAssertTrue(harness.store.task === own)
        call.returnTaskPane(own)
        XCTAssertFalse(own.closed)
        harness.store.closeTask()
        XCTAssertTrue(own.closed)
    }

    func testTaskOverTheCallPausesInTheBackgroundSwitchesAndGoesWithTheAccount() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_1")])
        var pane = try XCTUnwrap(call.taskPane("tsk_1"))
        await settle { !taskTopics(harness, "tsk_1").isEmpty }
        XCTAssertFalse(taskTopics(harness, "tsk_1").isEmpty)

        // The app in the background lets the stream go; back, it follows it again.
        harness.store.suspend()
        await settle { taskTopics(harness, "tsk_1").isEmpty }
        XCTAssertTrue(taskTopics(harness, "tsk_1").isEmpty)
        await harness.store.resume()
        await settle { !taskTopics(harness, "tsk_1").isEmpty }
        XCTAssertFalse(taskTopics(harness, "tsk_1").isEmpty)

        // Back to the list and on to another Task: the first lets its conversation go.
        call.returnTaskPane(pane)
        pane = try XCTUnwrap(call.taskPane("tsk_2"))
        await settle { taskTopics(harness, "tsk_1").isEmpty && !taskTopics(harness, "tsk_2").isEmpty }
        XCTAssertTrue(taskTopics(harness, "tsk_1").isEmpty)
        XCTAssertFalse(taskTopics(harness, "tsk_2").isEmpty)

        // Another account signs in: the call's sheet may no longer show, and the Task goes with the account.
        XCTAssertTrue(call.scopeIsCurrent)
        XCTAssertTrue(call.canShowTasks)
        var other = StoreHarness.signedIn
        other["userId"] = "other-user"
        other["lifecycle"] = ["phase": "signed_in", "generation": 2, "authority": ["authorityInstanceId": "authority-1"],
                              "principal": ["userId": "other-user", "email": "other@example.com"],
                              "session": ["sessionId": "other-session", "audience": testOrigin, "expiresAtEpochSeconds": 9_999_999_999]]
        harness.core.publish("session", other)
        await until { harness.store.session?.user.id == "other-user" }
        XCTAssertFalse(call.scopeIsCurrent)
        XCTAssertFalse(call.canShowTasks, "The old account's tasks list no longer opens")
        XCTAssertTrue(pane.closed)
        XCTAssertNil(harness.store.callTask)
        await settle { taskTopics(harness, "tsk_2").isEmpty }
        XCTAssertTrue(taskTopics(harness, "tsk_2").isEmpty)
        XCTAssertNil(call.taskPane("tsk_2"), "Nothing of the call's account opens for another")
    }

    func testSameTaskFromAnotherWorkspaceSharesOneCoreView() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_1")])
        func views() -> Int { taskTopics(harness, "tsk_1").count }

        // The call shows the Task first (W1); the app opens it from W2 in the same Group: one pane, one view in the core,
        // so neither side closing it takes the conversation from the other.
        let callPane = try XCTUnwrap(call.taskPane("tsk_1"))
        await settle { views() == 1 }
        harness.store.workspace = Workspace(id: "w2", groupID: "g1", name: "Other")
        await harness.store.openTask(id: "tsk_1")
        XCTAssertTrue(harness.store.task === callPane)
        await settle { views() > 1 }
        XCTAssertEqual(views(), 1)
        call.returnTaskPane(callPane)
        XCTAssertFalse(callPane.closed, "The app still shows it")
        harness.store.closeTask()
        XCTAssertTrue(callPane.closed)
        await settle { views() == 0 }
        XCTAssertEqual(views(), 0)

        // The other way round: the app first (W2), then the call (W1).
        await harness.store.openTask(id: "tsk_1")
        let main = try XCTUnwrap(harness.store.task)
        XCTAssertEqual(main.workspace.id, "w2")
        let shown = try XCTUnwrap(call.taskPane("tsk_1"))
        XCTAssertTrue(shown === main)
        await settle { views() > 1 }
        XCTAssertEqual(views(), 1)
        call.returnTaskPane(shown)
        XCTAssertFalse(main.closed)
        harness.store.closeTask()
    }

    func testFloatingCardSpringsWhenATaskJoins() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store)
        call.previewActiveWorkCall(workState: .working, delegations: [VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_1", taskTitle: "One")])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let host = UIHostingController(rootView: CallPage(call: call, insets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func render() async { for _ in 0..<12 { await Task.yield(); host.view.setNeedsLayout(); host.view.layoutIfNeeded() } }
        await render()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        let pip = try XCTUnwrap(views(window).compactMap { $0 as? CallTaskPipView }.first)
        await until { pip.visible }
        await settle { pip.card.layer.animationKeys()?.isEmpty != false }
        pip.card.layer.removeAllAnimations()
        XCTAssertNil(pip.card.layer.animation(forKey: "taskAdded"))

        call.applyDelegation(VoiceDelegation(id: "d2", status: .started, taskID: "tsk_2", taskTitle: "Two"))
        await render()
        await settle { pip.card.layer.animation(forKey: "taskAdded") != nil }
        XCTAssertNotNil(pip.card.layer.animation(forKey: "taskAdded"), "A new task springs the card")

        // An update to a task already shown does not.
        pip.card.layer.removeAllAnimations()
        call.applyDelegation(VoiceDelegation(id: "d2", status: .progress, summary: "Working on it"))
        await render()
        XCTAssertNil(pip.card.layer.animation(forKey: "taskAdded"))
    }

    private func signInAnotherAccount(_ harness: StoreHarness) async {
        var other = StoreHarness.signedIn
        other["userId"] = "other-user"
        other["lifecycle"] = ["phase": "signed_in", "generation": 2, "authority": ["authorityInstanceId": "authority-1"],
                              "principal": ["userId": "other-user", "email": "other@example.com"],
                              "session": ["sessionId": "other-session", "audience": testOrigin, "expiresAtEpochSeconds": 9_999_999_999]]
        harness.core.publish("session", other)
        await until { harness.store.session?.user.id == "other-user" }
    }

    /// A call with one online computer whose screen opens on the fake core; the opens wait for `gate`.
    private func screenCall(_ harness: StoreHarness, preferences: UserDefaults, gate: SafeGate) async -> CallController {
        let call = CallController(store: harness.store, preferences: preferences)
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: true)
        harness.core.serve("devices") { _ in
            ["devices": [["device_id": "d_1", "name": "Lin's MacBook Pro", "status": "connected", "screen_view": true, "station_id": "st_1"]]]
        }
        harness.core.serve("stations") { _ in ["ownComputers": []] }
        harness.core.onAsync("devices.openScreenView") { _ in _ = try await gate.wait(); return nil }
        call.startMeshPrewarm(workspaceID: "w1", generation: 1)
        await until { call.availableComputers.count == 1 }
        call.screenLinger = { _ = try? await SafeGate().wait() }
        return call
    }

    /// The surface of `call` in a window of the test host's scene, shown as the bubble. Its scene's notifications come
    /// from `notifications`, so a test can post them without reaching UIKit's own observers of the host scene.
    private func surface(_ call: CallController, notifications: NotificationCenter = NotificationCenter()) throws
        -> (CallSurfaceController, UIWindow) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let controller = CallSurfaceController(call: call)
        controller.notifications = notifications
        controller.hostWindow = window
        window.rootViewController = controller
        window.isHidden = false
        controller.synchronize(shown: true, expanded: call.expanded)
        window.layoutIfNeeded()
        // The host scene may be inactive while tests run; the surface follows the scene's own notifications.
        notifications.post(name: UIScene.didActivateNotification, object: scene)
        return (controller, window)
    }

    /// The surface follows the call on the next turn of the main actor; its frame is not observable.
    private func settle(_ controller: CallSurfaceController, _ done: () -> Bool) async {
        for _ in 0..<400 where !done() { await Task.yield() }
    }

    func testMinimizedCallShowsItsWorkOrScreenOnlyForItsOwnAccount() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let defaults = Self.quickControlOn()
        let call = CallController(store: harness.store, preferences: defaults)
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: false)
        XCTAssertEqual(CallBubbleLayout(call), .call)
        XCTAssertEqual(CallBubbleLayout.call.size, CGSize(width: 72, height: 88), "The call alone keeps its bubble")

        call.applyDelegation(VoiceDelegation(id: "d1", status: .started, taskID: "tsk_1", taskTitle: "Export deck"))
        XCTAssertEqual(CallBubbleLayout(call), .work)
        call.applyDelegation(VoiceDelegation(id: "d1", status: .done))
        XCTAssertEqual(CallBubbleLayout(call), .work, "A finished Task stays until it is dismissed")
        call.dismissDelegation("d1")
        XCTAssertEqual(CallBubbleLayout(call), .call, "With no work to show, the call is alone")

        call.previewSplitScreenCall(computers: [Self.mac], active: true, delegations: [VoiceDelegation(id: "d2", status: .progress, taskID: "tsk_2")])
        call.expanded = false
        XCTAssertEqual(CallBubbleLayout(call), .screen)
        XCTAssertEqual(CallBubbleLayout.screen.size.width / CallBubbleLayout.screen.size.height, 1.6, accuracy: 0.001)

        // The setting turned off closes the screen; running work stays.
        defaults.set(false, forKey: DebugFeatureFlags.quickControlComputerKey)
        call.refreshQuickControlSetting()
        XCTAssertEqual(CallBubbleLayout(call), .work)
        let off = CallController(store: harness.store, preferences: UserDefaults(suiteName: "qcc-off-\(UUID().uuidString)")!)
        off.previewSplitScreenCall(computers: [Self.mac], active: true)
        XCTAssertEqual(CallBubbleLayout(off), .call, "Without the setting there is no screen to show")

        // An ending call is the call alone while it waits for its goodbye, and after.
        let ending = CallController(store: harness.store, preferences: Self.quickControlOn())
        ending.previewSplitScreenCall(computers: [Self.mac], active: true, delegations: [VoiceDelegation(id: "d4", status: .progress, taskID: "tsk_4")])
        ending.expanded = false
        XCTAssertEqual(CallBubbleLayout(ending), .screen)
        ending.previewAwaitsGoodbye = true
        ending.hangUp()
        XCTAssertTrue(ending.busy)
        XCTAssertEqual(CallBubbleLayout(ending), .call)

        // Another account signed in: the call alone, nothing of the old account's work or screen.
        let screen = CallController(store: harness.store, preferences: Self.quickControlOn())
        screen.previewSplitScreenCall(computers: [Self.mac], active: true, delegations: [VoiceDelegation(id: "d3", status: .progress, taskID: "tsk_3")])
        screen.expanded = false
        XCTAssertEqual(CallBubbleLayout(screen), .screen)
        await signInAnotherAccount(harness)
        XCTAssertEqual(CallBubbleLayout(screen), .call)
        XCTAssertEqual(CallBubbleLayout(call), .call)
    }

    func testMinimizedScreenStreamsInTheForegroundAndStopsInTheBackgroundOrWithTheSettingOff() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let defaults = Self.quickControlOn()
        let gate = SafeGate()
        defer { gate.resolve(.success(true)) }
        let call = await screenCall(harness, preferences: defaults, gate: gate)

        call.activateCUAScreen()
        let first = try XCTUnwrap(call.screenModel)
        call.expanded = false
        XCTAssertTrue(call.screenModel === first, "Minimized in the foreground, the bubble keeps the live picture")

        call.setAppActive(false)
        XCTAssertNil(call.screenModel, "Nothing streams in the background")
        call.setAppActive(true)
        XCTAssertNotNil(call.screenModel, "Back in the foreground, the bubble's picture comes back")

        // Closing the screen while minimized stops at once: there is no fold to show.
        call.deactivateCUAScreen()
        XCTAssertNil(call.screenModel)
        call.activateCUAScreen()
        XCTAssertNotNil(call.screenModel)

        // The setting turned off stops it at once.
        defaults.set(false, forKey: DebugFeatureFlags.quickControlComputerKey)
        call.refreshQuickControlSetting()
        XCTAssertNil(call.screenModel)
        XCTAssertFalse(call.cuaScreenActive)
        defaults.set(true, forKey: DebugFeatureFlags.quickControlComputerKey)
        call.refreshQuickControlSetting()

        call.activateCUAScreen()
        XCTAssertNotNil(call.screenModel)
        call.hangUp()
        XCTAssertNil(call.screenModel)
        XCTAssertEqual(CallBubbleLayout(call), .call)
    }

    func testAnotherAccountStopsTheScreenOnThePageInTheBubbleAndWhileItFoldsAndNeverReopensIt() async throws {
        for way in ["minimized", "expanded", "folding"] {
            let harness = try StoreHarness()
            await harness.start()
            let gate = SafeGate()
            let call = await screenCall(harness, preferences: Self.quickControlOn(), gate: gate)
            call.activateCUAScreen()
            XCTAssertNotNil(call.screenModel)
            switch way {
            case "minimized": call.expanded = false
            case "folding": call.deactivateCUAScreen()  // The fold keeps streaming until it has hidden the stage.
            default: break
            }
            XCTAssertNotNil(call.screenModel, way)
            XCTAssertEqual(call.requestedMode, way == "folding" ? .voice : .cua, way)
            await signInAnotherAccount(harness)
            await until { call.screenModel == nil && !call.cuaScreenActive }
            XCTAssertNil(call.screenModel, way)
            XCTAssertFalse(call.cuaScreenActive, "The computer closes: \(way)")
            XCTAssertEqual(call.requestedMode, .voice, "The call goes back to voice: \(way)")
            XCTAssertTrue(call.busy, "The call goes on")

            // Expanding, coming back to the foreground or opening the screen again opens nothing for the old account.
            let opens = harness.core.calls("devices.openScreenView").count
            call.expanded = true
            call.setAppActive(false)
            call.setAppActive(true)
            call.activateCUAScreen()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertNil(call.screenModel, way)
            XCTAssertFalse(call.cuaScreenActive, way)
            XCTAssertEqual(call.requestedMode, .voice, way)
            XCTAssertEqual(harness.core.calls("devices.openScreenView").count, opens, way)
            gate.resolve(.success(true))
            call.hangUp()
        }
    }

    func testTheSurfaceFollowsItsSceneNotOthers() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let gate = SafeGate()
        defer { gate.resolve(.success(true)) }
        let call = await screenCall(harness, preferences: Self.quickControlOn(), gate: gate)
        call.activateCUAScreen()
        call.expanded = false
        let center = NotificationCenter()
        let (controller, window) = try surface(call, notifications: center)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scene = try XCTUnwrap(window.windowScene)
        XCTAssertNotNil(call.screenModel)

        // Another scene's notifications change nothing.
        center.post(name: UIScene.willDeactivateNotification, object: NSObject())
        center.post(name: UIScene.didEnterBackgroundNotification, object: NSObject())
        XCTAssertNotNil(call.screenModel)

        // Inactive (Control Center, the app switcher) or in the background, the screen stops; active again, it streams.
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        XCTAssertNil(call.screenModel)
        center.post(name: UIScene.didActivateNotification, object: scene)
        XCTAssertNotNil(call.screenModel)
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertNil(call.screenModel)
        center.post(name: UIScene.didActivateNotification, object: NSObject())
        XCTAssertNil(call.screenModel, "Another scene coming back does not bring this one's screen back")
        center.post(name: UIScene.didActivateNotification, object: scene)
        XCTAssertNotNil(call.screenModel)

        // A surface that leaves stops the screen and hears its scene no more.
        controller.detach()
        XCTAssertNil(call.screenModel)
        center.post(name: UIScene.didActivateNotification, object: scene)
        XCTAssertNil(call.screenModel)
    }

    func testMinimizedSurfaceSpringsToEachLayoutFromItsCornerAndStaysInsideTheSafeArea() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: false)
        let (controller, window) = try surface(call)
        defer { window.isHidden = true; window.rootViewController = nil }
        let safe = window.bounds.inset(by: controller.view.safeAreaInsets).insetBy(dx: 12, dy: 12)
        func frame() -> CGRect { controller.card.frame }
        XCTAssertEqual(frame().size, CGSize(width: 72, height: 88))
        let top = frame().minY, right = frame().maxX
        XCTAssertEqual(right, safe.maxX, accuracy: 0.5, "It rests at the top right")

        call.applyDelegation(VoiceDelegation(id: "d1", status: .started, taskID: "tsk_1", taskTitle: "Export deck"))
        await settle(controller) { frame().size == CallBubbleLayout.work.size }
        XCTAssertEqual(frame().maxX, right, accuracy: 0.5, "Its corner stays put")
        XCTAssertEqual(frame().minY, top, accuracy: 0.5)
        XCTAssertTrue(safe.contains(frame()))

        call.previewSplitScreenCall(computers: [Self.mac], active: true, delegations: [VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_1")])
        call.expanded = false
        await settle(controller) { frame().size == CallBubbleLayout.screen.size }
        controller.card.layer.removeAllAnimations()
        XCTAssertEqual(frame().maxX, right, accuracy: 0.5)
        XCTAssertEqual(frame().minY, top, accuracy: 0.5)
        XCTAssertEqual(controller.card.layer.shadowPath?.boundingBox.size, CallBubbleLayout.screen.size, "The shadow takes the new shape")
        XCTAssertTrue(controller.receivesTouch(at: CGPoint(x: frame().minX + 4, y: frame().maxY - 4)), "The whole bubble takes its touches")
        XCTAssertFalse(controller.receivesTouch(at: CGPoint(x: frame().minX - 20, y: frame().maxY + 20)))

        // Another account: back to the call alone, in the same corner.
        await signInAnotherAccount(harness)
        await settle(controller) { frame().size == CallBubbleLayout.call.size }
        XCTAssertEqual(frame().maxX, right, accuracy: 0.5)
        XCTAssertEqual(frame().minY, top, accuracy: 0.5)

        // The old call ends and the new account's call starts on the same surface: it follows that call's work and screen.
        call.hangUp()
        let other = CallController.CallScope(accountID: "other-user", workspaceID: "w1", groupID: "g1")
        call.previewActiveWorkCall(workState: .working, delegations: [VoiceDelegation(id: "n1", status: .started, taskID: "tsk_n", taskTitle: "New")],
                                   expanded: false, scope: other)
        controller.synchronize(shown: true, expanded: false)
        await settle(controller) { frame().size == CallBubbleLayout.work.size }
        XCTAssertEqual(controller.card.bounds.size, CallBubbleLayout.work.size)
        call.previewSplitScreenCall(computers: [Self.mac], active: true, scope: other)
        call.expanded = false
        await settle(controller) { frame().size == CallBubbleLayout.screen.size }
        XCTAssertEqual(CallBubbleLayout(call), .screen)
        XCTAssertEqual(controller.card.bounds.size, CallBubbleLayout.screen.size)
    }

    func testADragDuringAResizeKeepsTheBubbleABubble() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewSplitScreenCall(computers: [Self.mac], active: true)
        call.expanded = false
        let (controller, window) = try surface(call)
        defer { window.isHidden = true; window.rootViewController = nil }
        func frame() -> CGRect { controller.card.frame }
        await settle(controller) { frame().size == CallBubbleLayout.screen.size }
        controller.card.layer.removeAllAnimations()

        // The screen closes: the bubble springs toward the call alone, and a finger takes it on the way.
        call.deactivateCUAScreen()
        await settle(controller) { frame().size == CallBubbleLayout.call.size }
        XCTAssertFalse(controller.card.layer.animationKeys()?.isEmpty ?? true, "Still springing")
        let start = CGPoint(x: frame().midX, y: frame().midY)
        let pan = ScriptedPan()
        pan.at = start
        pan.phase = .began
        controller.dragged(pan)
        XCTAssertEqual(controller.card.bounds.size, CallBubbleLayout.call.size)
        XCTAssertEqual(controller.card.layer.shadowPath?.boundingBox.size, CallBubbleLayout.call.size)
        XCTAssertFalse(controller.receivesTouch(at: CGPoint(x: 20, y: 800)), "Taken mid-spring, it is a bubble, not a page")
        // It stays where it showed when the finger landed.
        let grabbed = frame().midX
        pan.at = CGPoint(x: start.x - 100, y: start.y + 200)
        pan.phase = .changed
        controller.dragged(pan)
        pan.phase = .ended
        controller.dragged(pan)
        controller.card.layer.removeAllAnimations()
        XCTAssertEqual(frame().midX, grabbed - 100, accuracy: 1, "It rests where it was let go")
        XCTAssertTrue(controller.receivesTouch(at: CGPoint(x: frame().midX, y: frame().midY)))
        XCTAssertFalse(controller.receivesTouch(at: CGPoint(x: 20, y: 800)), "The app around it keeps its touches")
        XCTAssertFalse(controller.receivesTouch(at: start))
    }

    func testThePictureStaysWithTheSideThatShowsMoreWhileSwipedAndWhileAnimating() async throws {
        XCTAssertTrue(CallSurfaceController.bubbleAlpha(at: 0.71) < CallSurfaceController.pageAlpha(at: 0.71))
        XCTAssertTrue(CallSurfaceController.bubbleAlpha(at: 0.72) >= CallSurfaceController.pageAlpha(at: 0.72), "The fades cross near 0.717")
        let harness = try StoreHarness()
        await harness.start()
        let gate = SafeGate()
        defer { gate.resolve(.success(true)) }
        let call = await screenCall(harness, preferences: Self.quickControlOn(), gate: gate)
        call.activateCUAScreen()
        let model = try XCTUnwrap(call.screenModel)
        let (controller, window) = try surface(call)
        defer { window.isHidden = true; window.rootViewController = nil }
        /// The picture's view, once both sides have drawn the latest hand-over.
        func holder() async -> UIView? {
            for _ in 0..<60 { await Task.yield(); window.layoutIfNeeded(); controller.view.layoutIfNeeded() }
            return model.sink.layer.superlayer?.delegate as? UIView
        }
        func shown(_ view: UIView?) -> CGFloat {
            var alpha: CGFloat = 1, next = view
            while let v = next { if v.isHidden { return 0 }; alpha *= v.alpha; next = v.superview }
            return view == nil ? 0 : alpha
        }
        let bubbleSize = CallBubbleLayout.screen.size
        var page = await holder()
        XCTAssertNotNil(page)
        XCTAssertNotEqual(page?.bounds.size, bubbleSize, "Expanded, the page's stage holds the picture")

        let travel = window.bounds.width * 0.75
        let pan = ScriptedPan()
        pan.at = CGPoint(x: 10, y: 400)
        pan.origin = pan.at
        pan.phase = .began
        controller.swiped(pan)
        for share: CGFloat in [0.59, 0.60, 0.62, 0.72, 0.85, 0.3] {
            pan.at = CGPoint(x: 10 + travel * share, y: 400)
            pan.phase = .changed
            controller.swiped(pan)
            let view = await holder()
            if share >= 0.72 {
                XCTAssertEqual(view?.bounds.size, bubbleSize, "At \(share) the bubble holds it")
                XCTAssertGreaterThan(shown(view), 0.2, "At \(share) the bubble shows it")
            } else {
                XCTAssertNotEqual(view?.bounds.size, bubbleSize, "At \(share) the page holds it")
                XCTAssertGreaterThan(shown(view), share >= 0.59 ? 0.5 : 0.9, "At \(share) the page shows it")
            }
        }
        pan.phase = .cancelled
        controller.swiped(pan)
        page = await holder()
        XCTAssertNotEqual(page?.bounds.size, bubbleSize, "A cancelled swipe gives it back to the page")

        // Minimizing: at its start the picture stays with the page, which still shows; it reaches the bubble by the end.
        for layer in [controller.card.layer] { layer.removeAllAnimations() }
        call.expanded = false
        controller.synchronize(shown: true, expanded: false)
        let started = await holder()
        XCTAssertNotEqual(started?.bounds.size, bubbleSize, "Not handed to a bubble that has not faded in")
        XCTAssertFalse(call.screenInBubble)
        for _ in 0..<100 where !call.screenInBubble { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<100 where controller.card.layer.animationKeys()?.isEmpty == false { try await Task.sleep(for: .milliseconds(10)) }
        let landed = await holder()
        XCTAssertEqual(landed?.bounds.size, bubbleSize, "The bubble holds it once it shows")
        XCTAssertGreaterThan(shown(landed), 0.9)
    }

    func testAnEdgeSwipeHandsTheScreenToTheBubbleWhereTheFadesCross() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewSplitScreenCall(computers: [Self.mac], active: true)
        let (controller, window) = try surface(call)
        defer { window.isHidden = true; window.rootViewController = nil }
        XCTAssertFalse(call.screenInBubble, "The page holds the picture")
        let travel = window.bounds.width * 0.75
        let pan = ScriptedPan()
        pan.at = CGPoint(x: 10, y: 400)
        pan.origin = pan.at
        pan.phase = .began
        controller.swiped(pan)
        func swipe(to share: CGFloat) { pan.at = CGPoint(x: 10 + travel * share, y: 400); pan.phase = .changed; controller.swiped(pan) }
        swipe(to: 0.62)
        XCTAssertFalse(call.screenInBubble, "The bubble has not faded in yet")
        swipe(to: 0.85)
        XCTAssertTrue(call.screenInBubble, "Held near the end, the picture is in the bubble the page has faded into")
        swipe(to: 0.4)
        XCTAssertFalse(call.screenInBubble, "Back toward the page, the page has it again")
        swipe(to: 0.9)
        pan.phase = .cancelled
        controller.swiped(pan)
        XCTAssertTrue(call.screenInBubble, "The page has not faded back in yet")
        for _ in 0..<100 where call.screenInBubble { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(call.screenInBubble, "A cancelled swipe gives it back to the page")
        XCTAssertTrue(call.expanded)

        call.expanded = false
        controller.synchronize(shown: true, expanded: false)
        for _ in 0..<100 where !call.screenInBubble { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(call.screenInBubble, "Minimized, the bubble has it once the fades cross")
    }

    private static let mac = CallController.CallComputer(id: "dev_mac", name: "Mac", stationID: nil, online: true, showsScreen: true)
    private static let studio = CallController.CallComputer(id: "dev_studio", name: "Studio", stationID: nil, online: true, showsScreen: true)

    func testColdShortcutWaitsForBothTheSessionAndItsWorkspace() async throws {
        let harness = try StoreHarness()
        let key = DebugFeatureFlags.quickControlComputerKey
        let previous = UserDefaults.standard.object(forKey: key)
        let oldStart = QuickControlComputerIntent.start
        UserDefaults.standard.set(true, forKey: key)
        defer {
            QuickControlComputerIntent.start = oldStart
            UserDefaults.standard.set(previous, forKey: key)
        }
        let resolving = SafeGate(), release = SafeGate()
        harness.core.serve("session") { _ in nil }
        harness.core.onAsync("chat.resolveWorkspaceChat") { _ in
            resolving.resolve(.success(true))
            _ = try await release.wait()
            return ["status": "ready", "workspaceId": "w1", "groupId": "g1", "conversationId": "router"]
        }
        let delegate = PhoneAppDelegate(makeStore: { harness.store }, notificationSetup: { _, _ in })
        await delegate.bootstrap()
        let call = try XCTUnwrap(delegate.call)
        XCTAssertFalse(harness.store.initialized)
        let entered = SafeGate()
        let shortcut = Task {
            entered.resolve(.success(true))
            _ = try await QuickControlComputerIntent().perform()
        }
        _ = try await entered.wait()
        harness.core.publish("session", StoreHarness.signedIn)
        _ = try await resolving.wait()
        XCTAssertTrue(harness.store.initialized)
        XCTAssertNil(harness.store.workspace)
        call.previewSplitScreenCall(computers: [Self.mac], active: false,
                                    scope: .init(accountID: "phone-user", workspaceID: "w1", groupID: "g1"))
        release.resolve(.success(true))
        try await shortcut.value
        XCTAssertTrue(call.cuaScreenActive)
        XCTAssertEqual(call.requestedMode, .cua)
    }

    func testTypedCommandsRequireRouterAndTheCallsOwnWorkspace() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        for router: Bool? in [nil, false] {
            call.previewSplitScreenCall(computers: [Self.mac], active: true, routerCall: router)
            XCTAssertFalse(call.canSendQuickCommand)
            XCTAssertFalse(call.sendQuickCommand("go"))
            XCTAssertEqual(call.phase, .connected)
        }
        call.previewSplitScreenCall(computers: [Self.mac], active: true)
        XCTAssertTrue(call.canSendQuickCommand)
        await Self.choose(harness, "w2", "g2")
        XCTAssertTrue(call.scopeIsCurrent)
        XCTAssertFalse(call.callScopeIsCurrent)
        XCTAssertFalse(call.canSendQuickCommand)
        XCTAssertFalse(call.sendQuickCommand("go"))
        await Self.choose(harness, "w1", "g1")
        XCTAssertTrue(call.canSendQuickCommand)
    }

    func testQuickControlComputerIsOffByDefaultAndTurningItOffKeepsTheCall() async throws {
        let harness = try StoreHarness()
        await harness.start()

        // Off (the default): no screen, no Quick Control Computer, and the shortcut says how to turn it on.
        let off = CallController(store: harness.store, preferences: UserDefaults(suiteName: "qcc-off-\(UUID().uuidString)")!)
        off.previewSplitScreenCall(computers: [Self.mac], active: false)
        XCTAssertFalse(off.quickControlEnabled)
        off.activateCUAScreen()
        XCTAssertFalse(off.cuaScreenActive)
        let refused = await off.startQuickControl()
        XCTAssertEqual(refused, .disabled)
        XCTAssertFalse(off.cuaScreenActive)
        XCTAssertEqual(off.requestedMode, .voice)
        let previous = UserDefaults.standard.object(forKey: DebugFeatureFlags.quickControlComputerKey)
        UserDefaults.standard.removeObject(forKey: DebugFeatureFlags.quickControlComputerKey)
        defer { UserDefaults.standard.set(previous, forKey: DebugFeatureFlags.quickControlComputerKey) }
        do {
            _ = try await QuickControlComputerIntent().perform()
            XCTFail("The shortcut must refuse while the setting is off")
        } catch let error as QuickControlComputerError {
            XCTAssertEqual(error, .disabled)
        }

        // On: Quick Control Computer during a call opens the screen of the computer it knows, in `cua` mode on it.
        let defaults = Self.quickControlOn()
        let call = CallController(store: harness.store, preferences: defaults)
        call.previewSplitScreenCall(computers: [Self.mac], active: false)
        let started = await call.startQuickControl()
        XCTAssertEqual(started, .started)
        XCTAssertTrue(call.cuaScreenActive)
        XCTAssertTrue(call.expanded)
        XCTAssertEqual(call.requestedMode, .cua)

        // Turned off in Settings mid-call: the screen closes and the call goes back to voice, still connected.
        defaults.set(false, forKey: DebugFeatureFlags.quickControlComputerKey)
        await until { !call.quickControlEnabled }
        XCTAssertFalse(call.cuaScreenActive)
        XCTAssertEqual(call.requestedMode, .voice)
        XCTAssertEqual(call.phase, .connected)
        XCTAssertTrue(call.busy)
    }

    func testQuickControlNeverTouchesAnEndingOrAnotherWorkspacesCallAndRechecksAfterWaiting() async throws {
        let harness = try StoreHarness()
        await harness.start()

        // A call that is ending is left to end.
        let ending = CallController(store: harness.store, preferences: Self.quickControlOn())
        ending.previewSplitScreenCall(computers: [Self.mac], active: false)
        ending.previewAwaitsGoodbye = true
        ending.hangUp()
        let refusedEnding = await ending.startQuickControl()
        XCTAssertEqual(refusedEnding, .unavailable)
        XCTAssertFalse(ending.cuaScreenActive)

        // A minimized call of another Workspace is not changed.
        let other = CallController(store: harness.store, preferences: Self.quickControlOn())
        other.previewActiveWorkCall(expanded: false, scope: .init(accountID: "phone-user", workspaceID: "w_other", groupID: "g_other"))
        let refusedOther = await other.startQuickControl()
        XCTAssertEqual(refusedOther, .unavailable)
        XCTAssertFalse(other.expanded)
        XCTAssertEqual(other.requestedMode, .voice)

        // Turned off while availability is read: nothing dials.
        let subscribed = SafeGate()
        harness.core.serve("voice") { _ in subscribed.resolve(.success(true)); return nil }
        let defaults = Self.quickControlOn()
        let fresh = CallController(store: harness.store, preferences: defaults)
        let attempt = Task { await fresh.startQuickControl() }
        _ = try await subscribed.wait()
        defaults.set(false, forKey: DebugFeatureFlags.quickControlComputerKey)
        await until { !fresh.quickControlEnabled }
        harness.core.publish("voice", ["workspace": "w1", "integration": ["readiness": ["ready": true]]])
        let refusedOff = await attempt.value
        XCTAssertEqual(refusedOff, .disabled)
        XCTAssertEqual(fresh.phase, .idle)
        XCTAssertFalse(fresh.busy)
    }

    private nonisolated static func devices(_ workspace: String?, loading: Bool, _ ids: [String]) -> [String: Any] {
        ["workspace": workspace ?? NSNull(), "loading": loading, "devices": ids.map {
            ["device_id": $0, "name": "Mac", "status": "connected", "screen_view": true, "station_id": "st_1"]
        }]
    }

    func testQuickControlOpensOnTheFirstSettledListOfComputersOnly() async throws {
        let harness = try StoreHarness()
        await harness.start()

        // A cold list (loading, then this Workspace's computers) opens the screen once, in `cua` on that computer.
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewActiveWorkCall(workState: .listening, delegations: [], expanded: false)
        let started = await call.startQuickControl()
        XCTAssertEqual(started, .started)
        XCTAssertTrue(call.pendingQuickControl)
        XCTAssertEqual(call.requestedMode, .voice, "No `cua` without a computer to name")
        let listed = SafeGate()
        harness.core.serve("devices") { _ in listed.resolve(.success(true)); return Self.devices(nil, loading: true, []) }
        call.startMeshPrewarm(workspaceID: "w1", generation: 1)
        _ = try await listed.wait()
        XCTAssertTrue(call.pendingQuickControl, "A loading list is not an answer")
        // Still loading, with a cached computer: shown, but not an answer.
        harness.core.publish("devices", Self.devices("w1", loading: true, ["dev_mac"]))
        await until { call.availableComputers.count == 1 }
        XCTAssertTrue(call.pendingQuickControl)
        XCTAssertFalse(call.cuaScreenActive)
        harness.core.publish("devices", Self.devices("w1", loading: false, ["dev_mac"]))
        await until { call.cuaScreenActive }
        XCTAssertFalse(call.pendingQuickControl)
        XCTAssertEqual(call.requestedMode, .cua)

        // A settled empty list ends the wait: a computer coming online later opens nothing on its own.
        let empty = CallController(store: harness.store, preferences: Self.quickControlOn())
        empty.previewActiveWorkCall(workState: .listening, delegations: [], expanded: false)
        _ = await empty.startQuickControl()
        let listedAgain = SafeGate()
        harness.core.serve("devices") { _ in listedAgain.resolve(.success(true)); return Self.devices("w1", loading: true, []) }
        empty.startMeshPrewarm(workspaceID: "w1", generation: 1)
        _ = try await listedAgain.wait()
        harness.core.publish("devices", Self.devices("w1", loading: false, []))
        await until { !empty.pendingQuickControl }
        XCTAssertEqual(empty.requestedMode, .voice)
        let none = await empty.startQuickControl()
        XCTAssertEqual(none, .noComputer)
        harness.core.publish("devices", Self.devices("w1", loading: false, ["dev_mac"]))
        await until { empty.availableComputers.count == 1 }
        XCTAssertFalse(empty.cuaScreenActive)
        let opened = await empty.startQuickControl()
        XCTAssertEqual(opened, .started)
        XCTAssertTrue(empty.cuaScreenActive)
    }

    private static func choose(_ harness: StoreHarness, _ id: String, _ group: String) async {
        harness.core.on("chat.resolveWorkspaceChat") { _ in ["status": "ready", "workspaceId": id, "groupId": group, "conversationId": "router-\(id)"] }
        await harness.store.chooseWorkspace(Workspace(id: id, groupID: group, name: ""))
        XCTAssertEqual(harness.store.workspace?.id, id)
    }

    func testAnotherWorkspaceChosenMeanwhileNeitherDialsNorOpensTheOldOnesScreen() async throws {
        let harness = try StoreHarness()
        await harness.start()

        // Workspace A's availability hangs; B's request does not wait for it, and A's late answer dials nothing.
        let askedA = SafeGate()
        harness.core.serve("voice") { topic in
            if topic["prefer"] as? String == "w2" { return ["workspace": "w2", "integrationError": true] }
            askedA.resolve(.success(true))
            return nil
        }
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        let first = Task { await call.startQuickControl() }
        _ = try await askedA.wait()
        await Self.choose(harness, "w2", "g2")
        XCTAssertEqual(harness.store.workspace?.id, "w2")
        let second = await call.startQuickControl()
        XCTAssertEqual(second, .unavailable)
        let late = await first.value
        XCTAssertEqual(late, .unavailable)
        XCTAssertEqual(call.phase, .idle)

        // A Workspace chosen while the microphone is asked for: the call is not placed.
        await Self.choose(harness, "w1", "g1")
        let microphone = SafeGate()
        let starting = CallController(store: harness.store, preferences: Self.quickControlOn())
        starting.microphoneGranted = { (try? await microphone.wait()) ?? false }
        let start = Task { await starting.start() }
        await until { starting.phase == .preparing }
        await Self.choose(harness, "w2", "g2")
        microphone.resolve(.success(true))
        await start.value
        XCTAssertEqual(starting.phase, .idle)
        XCTAssertFalse(starting.busy)
        XCTAssertFalse(starting.shown)

        // The first list of computers arrives after another Workspace was chosen: the old call's screen stays closed.
        await Self.choose(harness, "w1", "g1")
        let waiting = CallController(store: harness.store, preferences: Self.quickControlOn())
        waiting.previewActiveWorkCall(workState: .listening, delegations: [], expanded: false)
        _ = await waiting.startQuickControl()
        XCTAssertTrue(waiting.pendingQuickControl)
        await Self.choose(harness, "w2", "g2")
        harness.core.serve("devices") { _ in Self.devices("w1", loading: false, ["dev_mac"]) }
        waiting.startMeshPrewarm(workspaceID: "w1", generation: 1)
        await until { !waiting.pendingQuickControl }
        XCTAssertFalse(waiting.cuaScreenActive)
        XCTAssertEqual(waiting.requestedMode, .voice)
    }

    func testTypedRequestBelongsToItsComputerAndALateTakeClearsItsTimeout() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewSplitScreenCall(computers: [Self.mac, Self.studio], active: true)

        XCTAssertTrue(call.sendQuickCommand("  open Safari  "))
        let request = try XCTUnwrap(call.quickCommand)
        XCTAssertEqual(request.text, "open Safari")
        XCTAssertEqual(request.deviceID, "dev_mac")
        XCTAssertEqual(request.state, .sending)
        XCTAssertFalse(call.sendQuickCommand("again"), "One request at a time")
        // Another request's work does not take it; its own does, and then shows as the call's work.
        call.applyDelegation(VoiceDelegation(id: "d0", status: .started, clientRequestID: "qcc-other"))
        XCTAssertEqual(call.quickCommand?.id, request.id)
        call.applyDelegation(VoiceDelegation(id: "d1", status: .started, summary: "Opening Safari", clientRequestID: request.id))
        XCTAssertNil(call.quickCommand)
        XCTAssertEqual(call.activeDelegation?.clientRequestID, request.id)
        call.applyDelegation(VoiceDelegation(id: "d1", status: .progress, taskID: "tsk_9"))
        XCTAssertEqual(call.delegations.first { $0.id == "d1" }?.clientRequestID, request.id, "Later updates keep the request")

        // Not taken in time: it times out and keeps its words; taken after all, it goes.
        var timeout = SafeGate()
        call.quickCommandTimeout = { [timeout] in _ = try? await timeout.wait() }
        XCTAssertTrue(call.sendQuickCommand("close the tab"))
        let late = try XCTUnwrap(call.quickCommand)
        timeout.resolve(.success(true))
        await until { call.quickCommand?.state == .timedOut }
        XCTAssertEqual(call.quickCommand?.text, "close the tab")
        call.applyDelegation(VoiceDelegation(id: "d2", status: .started, clientRequestID: late.id))
        XCTAssertNil(call.quickCommand)

        // A timed-out request for one computer is not kept for another.
        timeout = SafeGate()
        call.quickCommandTimeout = { [timeout] in _ = try? await timeout.wait() }
        XCTAssertTrue(call.sendQuickCommand("close the tab"))
        timeout.resolve(.success(true))
        await until { call.quickCommand?.state == .timedOut }
        call.selectCUAComputer("dev_studio")
        XCTAssertNil(call.quickCommand)

        // Words the server would refuse stay unsent.
        // 2,715 escaped control characters fit with a short request id but not with a real one: the check is exact.
        XCTAssertFalse(call.fitsQuickCommand(String(repeating: "\u{1}", count: 2_715)))
        XCTAssertFalse(call.sendQuickCommand(String(repeating: "\u{1}", count: 2_715)))
        XCTAssertTrue(call.fitsQuickCommand("close the tab"))
        XCTAssertNil(call.quickCommand)

        // Closing the screen drops what is left; nothing goes while it is closed.
        XCTAssertTrue(call.sendQuickCommand("scroll down"))
        call.deactivateCUAScreen()
        XCTAssertNil(call.quickCommand)
        XCTAssertFalse(call.sendQuickCommand("ignored"))
    }

    func testAReplacedRequestNeverOpensTheScreenOfACallItFindsLater() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.previewSplitScreenCall(computers: [Self.mac], active: false)

        // Main-actor jobs run in order: A's request starts and queues its work; before that work runs, another Workspace
        // is shown and asked for, which replaces A's request.
        let first = Task { await call.startQuickControl() }
        let shown = Task { harness.store.workspace = Workspace(id: "w2", groupID: "g2", name: "Other") }
        let second = Task { await call.startQuickControl() }
        await shown.value
        let results = (await first.value, await second.value)
        XCTAssertEqual(results.0, .unavailable)
        XCTAssertEqual(results.1, .unavailable)
        XCTAssertFalse(call.cuaScreenActive)
        XCTAssertEqual(call.requestedMode, .voice)
    }

    func testAPreparationThatOutlivesItsAccountOrRequestIsNotPlaced() async throws {
        let harness = try StoreHarness()
        await harness.start()

        // Another account signs in, without a signed-out moment, while the microphone is asked for.
        let microphone = Answer()
        let call = CallController(store: harness.store, preferences: Self.quickControlOn())
        call.microphoneGranted = { await microphone.wait() }
        let start = Task { await call.start() }
        await until { call.phase == .preparing }
        harness.store.session = CommaSession(id: "session-b", expiresAt: 4_102_444_800, user: CommaUser(id: "user-b", email: "b@example.com"))
        microphone.give(true)
        await start.value
        XCTAssertEqual(call.phase, .idle)
        XCTAssertFalse(call.busy)
        XCTAssertFalse(call.shown)
    }

    func testTurningQuickControlOffWhileTheMicrophoneIsAskedForPlacesNoCall() async throws {
        let harness = try StoreHarness()
        await harness.start()
        harness.core.serve("voice") { _ in ["workspace": "w1", "integration": ["readiness": ["ready": true]]] }
        let microphone = Answer()
        let defaults = Self.quickControlOn()
        let call = CallController(store: harness.store, preferences: defaults)
        call.microphoneGranted = { await microphone.wait() }
        let request = Task { await call.startQuickControl() }
        await until { call.phase == .preparing }
        defaults.set(false, forKey: DebugFeatureFlags.quickControlComputerKey)
        await until { !call.quickControlEnabled }
        microphone.give(true)
        let result = await request.value
        XCTAssertEqual(result, .disabled)
        XCTAssertEqual(call.phase, .idle)
        XCTAssertFalse(call.busy)
    }

    func testAvailabilityRetriesAnOutageButCachesAnExplicitAnswer() async throws {
        let harness = try StoreHarness()
        await harness.start()
        for enabled in [true, false] {
            let reads = LockCounter()
            harness.core.serve("voice") { _ in
                if reads.inc() == 1 { return ["workspace": "w1", "integrationError": true] }
                return ["workspace": "w1", "integration": ["readiness": ["ready": enabled]]]
            }
            let call = CallController(store: harness.store, preferences: Self.quickControlOn())
            await call.refreshAvailability()
            XCTAssertFalse(call.available)
            await call.refreshAvailability()
            XCTAssertEqual(call.available, enabled)
            await call.refreshAvailability()
            XCTAssertEqual(reads.value, 2)
        }
    }

    func testAVoiceIntegrationErrorBeforeTheWorkspaceIsKnownEndsTheWait() async throws {
        let harness = try StoreHarness()
        await harness.start()
        harness.core.serve("voice") { _ in ["workspace": NSNull(), "integrationError": true] }
        let available = await harness.store.voiceCallsAvailable(workspace: try XCTUnwrap(harness.store.workspace))
        XCTAssertNil(available, "An outage ends the read without a cacheable answer")
    }
}

/// An answer given once, which a waiter gets even if its task was cancelled meanwhile.
private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let now: Bool? = lock.withLock {
                if let value { return value }
                waiting.append(continuation)
                return nil
            }
            if let now { continuation.resume(returning: now) }
        }
    }

    func give(_ answer: Bool) {
        let resumed: [CheckedContinuation<Bool, Never>] = lock.withLock { value = answer; defer { waiting = [] }; return waiting }
        for continuation in resumed { continuation.resume(returning: answer) }
    }
}

/// A pan whose finger and phase a test sets.
private final class ScriptedPan: UIPanGestureRecognizer {
    var at = CGPoint.zero
    var origin = CGPoint.zero
    var phase = UIGestureRecognizer.State.possible
    override var state: UIGestureRecognizer.State { get { phase } set { phase = newValue } }
    override func location(in view: UIView?) -> CGPoint { at }
    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: at.x - origin.x, y: at.y - origin.y) }
    override func velocity(in view: UIView?) -> CGPoint { .zero }
}
