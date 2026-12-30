import os
import SwiftUI
import XCTest
import CommaCore
@testable import Comma

/// Generated UI in the transcript: rendered natively in SwiftUI via `CirCardView` with zero hidden WebViews.
@MainActor final class DynamicUIPicturesTests: XCTestCase {
    private func ui(_ id: String, version: Int = 6) throws -> PhoneDynamicUI {
        try XCTUnwrap(PhoneDynamicUI([
            "contentId": id, "conversationId": "router", "messageId": "m-" + id,
            "attachmentIndex": 0, "version": version, "summary": "Three steps",
        ] as NSDictionary))
    }

    private nonisolated static func legacyV4View(rows: Int) -> [String: Any] {
        ["type": "surface", "title": "Steps", "children": (0..<rows).map { ["type": "text", "text": "Step \($0 + 1)"] }]
    }

    private nonisolated static func cirPayload(rows: Int) -> [String: Any] {
        var nodes: [[String: Any]] = [
            ["type": "Surface", "props": ["title": "CIR Steps"], "children": Array(1...rows)]
        ]
        for i in 1...rows {
            nodes.append(["type": "Text", "props": ["text": "Item \(i)"]])
        }
        return [
            "version": 6,
            "format": "cir/1",
            "summary": "CIR Steps",
            "consts": [],
            "data": [:],
            "state": [:],
            "exprs": [],
            "handlers": [],
            "nodes": nodes,
            "root": 0,
        ]
    }

    func testCirV1AndLegacyV4PayloadsLoadAndCacheWithoutWebView() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { topic in
            if topic["message"] as? String == "m-cir" {
                return ["status": "ready", "ui": Self.cirPayload(rows: 4)]
            }
            return ["status": "ready", "ui": ["version": 4, "summary": "Three steps", "state": [:], "view": Self.legacyV4View(rows: 3)]]
        }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let pictures = DynamicUIPictures()

        let cirLoaded = await pictures.load(try ui("cir", version: 6), stateKey: "cir", scope: scope)
        let cirEntry = try XCTUnwrap(cirLoaded)
        XCTAssertEqual(cirEntry.payload.format, "cir/1")
        XCTAssertEqual(cirEntry.payload.nodes.count, 5)
        XCTAssertEqual(pictures.cached("cir"), cirEntry)

        let v4Loaded = await pictures.load(try ui("v4", version: 4), stateKey: "v4", scope: scope)
        let v4Entry = try XCTUnwrap(v4Loaded)
        XCTAssertEqual(v4Entry.payload.format, "cir/1")
        XCTAssertEqual(v4Entry.payload.title, "Steps")
        XCTAssertEqual(v4Entry.payload.nodes.count, 4)
    }

    func testInlineTranscriptCardGrowsFromSummaryToNativeCirCard() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": Self.cirPayload(rows: 10)] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let card = DynamicUITranscriptCard(
            ui: try ui("row", version: 6),
            store: h.store,
            workspace: try XCTUnwrap(h.store.workspace),
            width: 361,
            open: nil
        )
        let host = UIHostingController(rootView: card)
        let window = UIWindow(windowScene: try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        func height() -> CGFloat { host.sizeThatFits(in: CGSize(width: 361, height: 2000)).height }
        let summary = height()
        let deadline = ContinuousClock.now + .seconds(5)
        while height() < summary + 100, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertGreaterThan(height(), summary + 100)
    }

    func testScriptWidgetReturnsNilAndRunsNothing() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": ["version": 1, "html": "<p>Timer</p>", "script": "comma.save({ran:true})", "data": [:]]] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let pictures = DynamicUIPictures()
        let entry = await pictures.load(try ui("script", version: 1), stateKey: "script", scope: scope)
        XCTAssertNil(entry)
        XCTAssertTrue(h.core.calls("dynamicUiState.save").isEmpty)
    }

    func testUntypedLegacyViewRefusesBeforeReadingState() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": ["version": 4, "summary": "s", "view": [String: Any](), "html": "<p>Timer</p>", "script": "run()"]] }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        h.core.serve("dynamicUiState") { _ in reads.withLock { $0 += 1 }; return ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let pictures = DynamicUIPictures()
        let entry = await pictures.load(try ui("untyped", version: 4), stateKey: "untyped", scope: scope)
        XCTAssertNil(entry)
        XCTAssertEqual(reads.withLock { $0 }, 0)
    }

    func testMemoryWarningAndBecomeActiveRetryAfterFailure() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": Self.cirPayload(rows: 3)] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let pictures = DynamicUIPictures()
        let card = try ui("gone", version: 6)

        let firstLoad = await pictures.load(card, stateKey: "gone", scope: scope)
        XCTAssertNotNil(firstLoad)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertNil(pictures.cached("gone"))

        h.core.serve("dynamicUi") { _ in ["status": "failed", "reason": "offline"] }
        let failedLoad = await pictures.load(card, stateKey: "gone", scope: scope)
        XCTAssertNil(failedLoad)
        let attemptBefore = pictures.attempt
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertGreaterThan(pictures.attempt, attemptBefore)
    }

    func testStateChangeBumpsRevisionAndReloadsSavedState() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in
            [
                "status": "ready",
                "ui": [
                    "version": 4,
                    "summary": "Plan",
                    "state": ["open": false],
                    "view": [
                        "type": "surface",
                        "title": "Plan",
                        "children": [
                            ["type": "stack", "when": "open", "children": [["type": "text", "text": "Detail"]]],
                        ],
                    ],
                ],
            ]
        }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let pictures = DynamicUIPictures()
        let card = try ui("plan", version: 4)

        let firstLoaded = await pictures.load(card, stateKey: "plan", scope: scope)
        let first = try XCTUnwrap(firstLoaded)
        XCTAssertNil(first.savedState)
        let revBefore = pictures.revision(for: "plan")

        h.core.serve("dynamicUiState") { _ in ["state": #"{"open":true}"#, "cards": NSNull()] }
        pictures.changed("plan")
        XCTAssertGreaterThan(pictures.revision(for: "plan"), revBefore)

        let secondLoaded = await pictures.load(card, stateKey: "plan", scope: scope)
        let second = try XCTUnwrap(secondLoaded)
        XCTAssertEqual(second.savedState?["open"], .bool(true))
    }

    func testInlineRequestStagesProposalIntoPhoneDynamicUIModel() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": Self.cirPayload(rows: 2)] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let workspace = try XCTUnwrap(h.store.workspace)
        let card = try ui("prop", version: 6)

        let stateKey = PhoneDynamicUIModel.stateKey(card, store: h.store, workspace: workspace)
        DynamicUIPictures.shared.stageProposal("Deploy canary to us-west1", for: stateKey)
        let model = PhoneDynamicUIModel(store: h.store, workspace: workspace, ui: card)
        XCTAssertEqual(model.proposal, "Deploy canary to us-west1")
        // Consumed once so reopening the sheet does not replay stale proposals
        let secondModel = PhoneDynamicUIModel(store: h.store, workspace: workspace, ui: card)
        XCTAssertNil(secondModel.proposal)
    }

    func testDebouncedScheduleSaveCoalescesRapidWritesAndUpdatesCacheOptimistically() async throws {
        let h = try StoreHarness()
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": Self.cirPayload(rows: 2)] }
        h.core.serve("dynamicUiState") { _ in ["state": NSNull(), "cards": NSNull()] }
        await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let pictures = DynamicUIPictures()
        let card = try ui("debounce", version: 6)
        _ = await pictures.load(card, stateKey: "debounce", scope: scope)

        // Rapid burst of 3 updates should coalesce into 1 save with the latest value and update cache immediately
        pictures.scheduleSave(["step": .number(1)], for: "debounce", scope: scope)
        pictures.scheduleSave(["step": .number(2)], for: "debounce", scope: scope)
        pictures.scheduleSave(["step": .number(3)], for: "debounce", scope: scope)
        XCTAssertEqual(pictures.cached("debounce")?.savedState?["step"], .number(3))

        let deadline = ContinuousClock.now + .seconds(2)
        while h.core.calls("dynamicUiState.save").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let saves = h.core.calls("dynamicUiState.save")
        XCTAssertEqual(saves.count, 1)
        let savedJson = try XCTUnwrap(saves.first?["text"] as? String)
        XCTAssertTrue(savedJson.contains("\"step\":3"))
    }

    func testCrossPageInlineAndSheetSaveRacePreservesLatestValue() async throws {
        let h = try StoreHarness()
        let persisted = OSAllocatedUnfairLock(initialState: #"{"v":0}"#)
        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": Self.cirPayload(rows: 2)] }
        h.core.serve("dynamicUiState") { _ in ["state": persisted.withLock { $0 }, "cards": NSNull()] }
        h.core.on("dynamicUiState.save") { params in
            if let text = params["text"] as? String {
                persisted.withLock { $0 = text }
            }
            return ["ok": true]
        }
        await h.start()
        let workspace = try XCTUnwrap(h.store.workspace)
        let scope = WorkspaceSettingsScope(store: h.store, workspace: workspace)
        let card = try ui("race-test", version: 6)
        let stateKey = PhoneDynamicUIModel.stateKey(card, store: h.store, workspace: workspace)

        // 1. Inline card writes v=1 (160ms debounced)
        DynamicUIPictures.shared.scheduleSave(["v": .number(1)], for: stateKey, scope: scope)

        // 2. Immediately open expanded sheet: loadState() flushes v=1 before reading Core
        let model = PhoneDynamicUIModel(store: h.store, workspace: workspace, ui: card)
        await model.loadState()
        XCTAssertEqual(DynamicUIPictures.decodeSavedState(model.saved)?["v"], .number(1))

        // 3. Sheet saves v=2 immediately
        model.receive(["type": "save", "value": ["v": 2]] as NSDictionary)
        let deadline = ContinuousClock.now + .seconds(2)
        while persisted.withLock({ !$0.contains("\"v\":2") }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        // 4. Wait past the 160ms inline debounce window — stale v=1 must NEVER clobber v=2
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(persisted.withLock { $0.contains("\"v\":2") })
        XCTAssertEqual(DynamicUIPictures.shared.latestState(for: stateKey)?["v"], .number(2))

        // 5. Reopening sheet reads v=2 cleanly
        let reopened = PhoneDynamicUIModel(store: h.store, workspace: workspace, ui: card)
        await reopened.loadState()
        XCTAssertEqual(DynamicUIPictures.decodeSavedState(reopened.saved)?["v"], .number(2))
    }

    func testSheetSuspendedWriteFollowedBySheetAndInlineEditsPersistsLatestValueInOrder() async throws {
        let h = try StoreHarness()
        let persisted = OSAllocatedUnfairLock(initialState: #"{"v":0}"#)
        let writes = OSAllocatedUnfairLock(initialState: [String]())
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let firstBlocked = OSAllocatedUnfairLock(initialState: false)

        h.core.serve("dynamicUi") { _ in ["status": "ready", "ui": Self.cirPayload(rows: 2)] }
        h.core.serve("dynamicUiState") { _ in ["state": persisted.withLock { $0 }, "cards": NSNull()] }
        h.core.onAsync("dynamicUiState.save") { params in
            let text = params["text"] as? String ?? ""
            if text.contains(#""v":3"#), !firstBlocked.withLock({ let was = $0; $0 = true; return was }) {
                await withCheckedContinuation { cont in
                    gate.withLock { $0 = cont }
                }
            }
            writes.withLock { $0.append(text) }
            persisted.withLock { $0 = text }
            return ["ok": true]
        }
        await h.start()
        let workspace = try XCTUnwrap(h.store.workspace)
        let scope = WorkspaceSettingsScope(store: h.store, workspace: workspace)
        let card = try ui("ordered-race", version: 6)
        let stateKey = PhoneDynamicUIModel.stateKey(card, store: h.store, workspace: workspace)

        let model = PhoneDynamicUIModel(store: h.store, workspace: workspace, ui: card)
        await model.loadState()

        // 1. Sheet writes 3 (suspended in-flight inside Core save)
        model.receive(["type": "save", "value": ["v": 3]] as NSDictionary)
        let gateDeadline = ContinuousClock.now + .seconds(2)
        while gate.withLock({ $0 == nil }), ContinuousClock.now < gateDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(gate.withLock { $0 })

        // 2. While 3 is suspended, sheet writes 4, then inline writes 5
        model.receive(["type": "save", "value": ["v": 4]] as NSDictionary)
        DynamicUIPictures.shared.scheduleSave(["v": .number(5)], for: stateKey, scope: scope)

        // 3. Release suspended write 3
        gate.withLock { let c = $0; $0 = nil; return c }?.resume()

        // 4. Wait for serialized flush + debounce window; final persisted & snapshot MUST be 5 (never 4 or 3)
        let flushDeadline = ContinuousClock.now + .seconds(2)
        while persisted.withLock({ !$0.contains(#""v":5"#) }), ContinuousClock.now < flushDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(persisted.withLock { $0.contains(#""v":5"#) })
        XCTAssertEqual(DynamicUIPictures.shared.latestState(for: stateKey)?["v"], .number(5))
        XCTAssertNotEqual(DynamicUIPictures.decodeSavedState(model.saved)?["v"], .number(3))
        XCTAssertFalse(writes.withLock { $0.last?.contains(#""v":4"#) == true })
    }
}
