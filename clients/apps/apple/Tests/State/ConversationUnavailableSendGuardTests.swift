import Foundation
import SwiftUI
import UIKit
import Vision
import XCTest
import CommaCore
@testable import Comma

/// Sending, retry, draft recovery, and UI guards when a conversation is unavailable (404 / 403) vs. temporarily unreadable (500).
@MainActor
final class ConversationUnavailableSendGuardTests: XCTestCase {
    private func openTaskPane(
        harness: StoreHarness,
        id: String,
        problem: String?,
        withConversation: Bool = false,
        pending: [[String: String]] = []
    ) async throws -> ConversationPane {
        harness.core.serve("chatView") { topic in
            let convID = topic["conversation"] as? String ?? ""
            var state: [String: Any] = [
                "status": problem == nil ? "ready" : "error",
                "loaded": true,
                "draft": "",
            ]
            if let problem { state["errorKind"] = problem }
            if !pending.isEmpty { state["pending"] = pending }
            if withConversation {
                state["conversation"] = [
                    "id": convID,
                    "group_id": "g1",
                    "title": "Task \(convID)",
                    "status": "active",
                    "kind": "agent_task",
                    "updated_at": 1,
                ]
            }
            return ["revision": 1, "state": state]
        }
        await harness.start()
        await harness.store.openTask(id: id)
        let pane = try XCTUnwrap(harness.store.task)
        await until { pane.state.loaded && (problem == nil ? pane.state.problem == nil : pane.state.problem != nil) }
        return pane
    }

    func testNotFoundConversationIsUnavailableBlocksSendAttachmentsAndPreservesDraft() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "inline-review", problem: "not-found")

        XCTAssertTrue(pane.isUnavailable)
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(pane.attachmentRoom, 0)

        pane.draftText = "hello"
        XCTAssertNil(pane.enqueueSend())
        XCTAssertEqual(pane.draftText, "hello", "Refused send must not clear the draft")
        XCTAssertTrue(pane.pendingSends.isEmpty)

        let payload = AttachmentPayload(filename: "photo.jpg", contentType: "image/jpeg", data: Data([1, 2, 3]))
        await pane.attach(payload, thumbnail: nil).value
        await pane.attachLocalFile(ref: "local-1", name: "doc.pdf", size: 12, mediaType: "application/pdf").value
        XCTAssertTrue(harness.core.calls("chatView.attach").isEmpty)
        XCTAssertTrue(harness.core.calls("chatView.attachLocalFiles").isEmpty)
        XCTAssertNotEqual(pane.error, String(localized: "You can attach up to eight files to a message."))
    }

    func testForbiddenConversationIsUnavailableBlocksSendAndPreservesDraft() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "private-task", problem: "forbidden")

        XCTAssertTrue(pane.isUnavailable)
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(pane.attachmentRoom, 0)

        pane.draftText = "keep me"
        XCTAssertNil(pane.enqueueSend())
        XCTAssertEqual(pane.draftText, "keep me")
        XCTAssertTrue(pane.pendingSends.isEmpty)
    }

    func testTemporaryServerReadFailureStillAllowsSendingAndShowsPendingRow() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "flaky-task", problem: "network")

        XCTAssertFalse(pane.isUnavailable)
        XCTAssertTrue(pane.canSend)
        XCTAssertGreaterThan(pane.attachmentRoom, 0)

        pane.draftText = "retry later"
        let attempt = try XCTUnwrap(pane.enqueueSend())
        XCTAssertEqual(attempt.text, "retry later")
        XCTAssertEqual(pane.pendingSends.count, 1)

        harness.core.publish("chatView", matching: ["conversation": "flaky-task"], [
            "revision": 2,
            "state": [
                "status": "error",
                "loaded": true,
                "errorKind": "network",
                "draft": "",
                "pending": [[
                    "clientRequestId": attempt.id,
                    "text": attempt.text,
                    "status": "failed",
                    "error": "Could not send",
                ]],
            ],
        ])
        await until { !ChatTranscriptModel.rows(for: pane).isEmpty }
        XCTAssertNil(pane.conversation)
        XCTAssertEqual(pane.state.problem, .network)
        XCTAssertEqual(ChatTranscriptModel.rows(for: pane).count, 1,
                       "Pending/failed send row must remain visible instead of hidden under failedState")
    }

    func testLoadedConversationThatBecomesUnavailableBlocksSend() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "loaded-gone", problem: "not-found", withConversation: true)

        XCTAssertTrue(pane.isUnavailable)
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(pane.attachmentRoom, 0)
    }

    func testLoadedConversationWithNetworkProblemRemainsAvailable() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "loaded-flaky", problem: "network", withConversation: true)

        XCTAssertFalse(pane.isUnavailable)
        XCTAssertTrue(pane.canSend)
    }

    func testDeliverRefusalRestoresDraftAndPersistsToCore() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "race-task", problem: nil, withConversation: true)
        let mention = try XCTUnwrap(TaskMention(title: "Launch check", conversationID: "cnv_other"))
        let model = try XCTUnwrap(ModelMention(name: "GPT 5.5", modelID: "gpt-5.5"))
        let command = try XCTUnwrap(AgentCommand(body: "status"))

        pane.draftText = "/status Ask \(mention.displayText) via \(model.displayText)"
        pane.draftMentions = [mention]
        pane.draftModels = [model]
        pane.draftCommands = [command]
        let expectedOutgoing = pane.outgoingDraft

        harness.core.on("chatView.send") { _ in
            throw CoreError(code: "chat_refused", message: "This task is no longer available.")
        }

        let attempt = try XCTUnwrap(pane.enqueueSend())
        XCTAssertEqual(pane.draftText, "")
        XCTAssertTrue(pane.draftMentions.isEmpty)

        harness.core.publish("chatView", matching: ["conversation": "race-task"], [
            "revision": 2,
            "state": [
                "status": "error",
                "loaded": true,
                "errorKind": "not-found",
                "draft": "",
            ],
        ])
        await until { pane.state.problem == .notFound }

        await pane.deliver(attempt)

        XCTAssertEqual(pane.draftText, "/status Ask \(mention.displayText) via \(model.displayText)")
        XCTAssertEqual(pane.draftMentions, [mention])
        XCTAssertEqual(pane.draftModels, [model])
        XCTAssertEqual(pane.draftCommands, [command])
        let savedDrafts = harness.core.calls("chatView.setDraft").compactMap { $0["draft"] as? String }
        XCTAssertEqual(savedDrafts.last, expectedOutgoing,
                       "Restored draft must be persisted back to core so reopening preserves it")
    }

    func testDeliverRefusalDoesNotOverwriteNewUserInput() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "race-typed", problem: nil, withConversation: true)
        pane.draftText = "original draft"

        harness.core.on("chatView.send") { _ in
            throw CoreError(code: "chat_refused", message: "This task is no longer available.")
        }

        let attempt = try XCTUnwrap(pane.enqueueSend())
        pane.draftText = "fresh user text"
        await pane.deliver(attempt)

        XCTAssertEqual(pane.draftText, "fresh user text",
                       "Refusal recovery must never overwrite text the user typed in the meantime")
    }

    func testDeliverFailureAfterCoreEnqueuedDoesNotRestoreDraft() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "enqueued-500", problem: nil, withConversation: true)
        pane.draftText = "already in pending"

        harness.core.on("chatView.send") { _ in
            throw CoreError(code: "network", message: "HTTP 500")
        }

        let attempt = try XCTUnwrap(pane.enqueueSend())
        harness.core.publish("chatView", matching: ["conversation": "enqueued-500"], [
            "revision": 2,
            "state": [
                "status": "ready",
                "loaded": true,
                "draft": "",
                "pending": [[
                    "clientRequestId": attempt.id,
                    "text": attempt.text,
                    "status": "failed",
                    "error": "HTTP 500",
                ]],
            ],
        ])
        await until { pane.state.timeline.contains { $0.key == ChatViewReader.requestKey(attempt.id) } }

        await pane.deliver(attempt)

        XCTAssertEqual(pane.draftText, "",
                       "When core already enqueued the pending row, draft must not be restored to avoid duplicate sends")
    }

    func testRetryIsBlockedWhenUnavailableAndAllowedOnNetworkError() async throws {
        let unavailableHarness = try StoreHarness()
        let unavailablePane = try await openTaskPane(harness: unavailableHarness, id: "gone-retry", problem: "not-found", withConversation: true)
        await unavailablePane.retry("req-1")
        XCTAssertTrue(unavailableHarness.core.calls("chatView.retry").isEmpty)

        let networkHarness = try StoreHarness()
        let networkPane = try await openTaskPane(harness: networkHarness, id: "net-retry", problem: "network", withConversation: true)
        await networkPane.retry("req-2")
        XCTAssertEqual(networkHarness.core.calls("chatView.retry").count, 1)
        XCTAssertEqual(networkHarness.core.calls("chatView.retry").first?["clientRequestId"] as? String, "req-2")
    }

    func testHostedPhoneConversationViewUnavailableEmptyHidesComposerAndShowsUnavailableState() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "inline-review", problem: "not-found")
        let hosted = try HostedConversation(harness: harness, pane: pane)
        addTeardownBlock { @MainActor in hosted.close() }
        await hosted.settle()

        XCTAssertFalse(hosted.hasEditableComposerField, "Unavailable conversation must not render an editable composer")
        let rendered = try hosted.renderedText()
        XCTAssertTrue(rendered.contains("This task is no longer available"),
                      "Unavailable empty conversation must show the unavailable message; rendered: \(rendered)")
        XCTAssertFalse(rendered.contains("Try Again"),
                       "Unavailable conversation must not offer Try Again; rendered: \(rendered)")
    }

    func testHostedPhoneConversationViewUnavailableWithFailedRowKeepsRowHidesComposerAndRetry() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(
            harness: harness,
            id: "gone-with-pending",
            problem: "not-found",
            withConversation: true,
            pending: [[
                "clientRequestId": "req-failed-1",
                "text": "Unsent message stays visible",
                "status": "failed",
                "error": "Could not send",
            ]]
        )
        await until { !ChatTranscriptModel.rows(for: pane).isEmpty }

        let hosted = try HostedConversation(harness: harness, pane: pane)
        addTeardownBlock { @MainActor in hosted.close() }
        await hosted.settle()

        XCTAssertFalse(hosted.hasEditableComposerField,
                       "Unavailable conversation with failed rows must still hide the composer")
        let rendered = try hosted.renderedText()
        XCTAssertTrue(rendered.contains("Unsent message stays visible"),
                      "Failed pending message must remain visible; rendered: \(rendered)")
        XCTAssertFalse(rendered.contains("Retry"),
                       "Unavailable conversation must not show an interactive Retry button on failed rows; rendered: \(rendered)")
        XCTAssertTrue(rendered.contains("Not delivered"),
                      "Unavailable conversation must show non-interactive Not delivered status; rendered: \(rendered)")
        XCTAssertTrue(rendered.contains("This task is no longer available"),
                      "Unavailable conversation with rows must show the bottom unavailable banner; rendered: \(rendered)")
    }

    func testHostedPhoneConversationViewLoadedEmptyUnavailableShowsFailedStateNotEmptyState() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(
            harness: harness,
            id: "loaded-empty-gone",
            problem: "not-found",
            withConversation: true,
            pending: []
        )
        let hosted = try HostedConversation(harness: harness, pane: pane)
        addTeardownBlock { @MainActor in hosted.close() }
        await hosted.settle()

        XCTAssertFalse(hosted.hasEditableComposerField,
                       "Loaded empty unavailable conversation must hide the composer")
        let rendered = try hosted.renderedText()
        XCTAssertTrue(rendered.contains("This task is no longer available"),
                      "Loaded empty unavailable conversation must enter failedState; rendered: \(rendered)")
        XCTAssertFalse(rendered.contains("No updates yet"),
                       "Loaded empty unavailable conversation must not show emptyState; rendered: \(rendered)")
        XCTAssertFalse(rendered.contains("Try Again"),
                       "Loaded empty unavailable conversation must not offer Try Again; rendered: \(rendered)")
    }

    func testHostedPhoneConversationViewUnloadedUnavailableWithFailedRowKeepsRowAndHidesRetry() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(
            harness: harness,
            id: "unloaded-gone-with-pending",
            problem: "not-found",
            withConversation: false,
            pending: [[
                "clientRequestId": "req-failed-2",
                "text": "Unsent message stays visible",
                "status": "failed",
                "error": "Could not send",
            ]]
        )
        await until { !ChatTranscriptModel.rows(for: pane).isEmpty }

        let hosted = try HostedConversation(harness: harness, pane: pane)
        addTeardownBlock { @MainActor in hosted.close() }
        await hosted.settle()

        XCTAssertFalse(hosted.hasEditableComposerField,
                       "Unloaded unavailable conversation with failed rows must hide the composer")
        let rendered = try hosted.renderedText()
        XCTAssertTrue(rendered.contains("Unsent message stays visible"),
                      "Failed pending message must remain visible even when conversation is nil; rendered: \(rendered)")
        XCTAssertFalse(rendered.contains("Retry"),
                       "Unavailable conversation must not show an interactive Retry button; rendered: \(rendered)")
        XCTAssertTrue(rendered.contains("Not delivered"),
                      "Unavailable conversation must show non-interactive Not delivered status; rendered: \(rendered)")
        XCTAssertTrue(rendered.contains("This task is no longer available"),
                      "Unavailable conversation with failed rows must show the bottom unavailable banner; rendered: \(rendered)")
    }

    func testClosingDuringBlockedOrImmediateSendPreservesDraftOnReopen() async throws {
        let harness = try StoreHarness()
        let savedDraft = LockedBox("")
        harness.core.serve("chatView") { topic in
            let convID = topic["conversation"] as? String ?? ""
            return [
                "revision": 1,
                "state": [
                    "status": "ready",
                    "loaded": true,
                    "draft": savedDraft.value,
                    "conversation": [
                        "id": convID,
                        "group_id": "g1",
                        "title": "Task \(convID)",
                        "status": "active",
                        "kind": "agent_task",
                        "updated_at": 1,
                    ],
                ],
            ]
        }
        harness.core.on("chatView.setDraft") { params in
            savedDraft.value = params["draft"] as? String ?? ""
            return ["revision": 2]
        }
        let sendRelease = LockedBox<CheckedContinuation<Void, Error>?>(nil)
        harness.core.onAsync("chatView.send") { _ in
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                sendRelease.value = cont
            }
            return ["revision": 3]
        }

        await harness.start()
        await harness.store.openTask(id: "close-during-send")
        let pane = try XCTUnwrap(harness.store.task)
        await until { pane.state.loaded }

        pane.draftText = "unsent before close"
        let attempt = try XCTUnwrap(pane.enqueueSend())
        let deliverTask = Task { await pane.deliver(attempt) }
        let sendStarted = await pollUntil { sendRelease.value != nil }
        XCTAssertTrue(sendStarted, "chatView.send should reach the core stub")

        // Close while send is still blocked in flight, then refuse the send.
        pane.close()
        sendRelease.value?.resume(throwing: CoreError(code: "chat_refused", message: "Not available"))
        sendRelease.value = nil
        await deliverTask.value
        let savedFirst = await pollUntil { savedDraft.value == "unsent before close" }
        XCTAssertTrue(savedFirst, "Pre-send draft save must persist unsent draft before close")

        await harness.store.openTask(id: "close-during-send")
        let reopened = try XCTUnwrap(harness.store.task)
        await until { reopened.state.loaded }
        XCTAssertEqual(reopened.draftText, "unsent before close",
                       "Closing while send is in flight must not overwrite core draft with empty string")

        // Also verify closing immediately after enqueueSend() (before deliver runs).
        savedDraft.value = ""
        reopened.draftText = "closed before deliver"
        _ = try XCTUnwrap(reopened.enqueueSend())
        reopened.close()
        let savedSecond = await pollUntil { savedDraft.value == "closed before deliver" }
        XCTAssertTrue(savedSecond, "Immediate close after enqueueSend must persist the pending draft")

        await harness.store.openTask(id: "close-during-send")
        let reopenedAgain = try XCTUnwrap(harness.store.task)
        await until { reopenedAgain.state.loaded }
        XCTAssertEqual(reopenedAgain.draftText, "closed before deliver",
                       "Immediate close after enqueueSend must persist and keep the pending draft")
    }

    func testClosingAfterSuccessfulSendDoesNotResurrectDraftOnReopen() async throws {
        let harness = try StoreHarness()
        let savedDraft = LockedBox("")
        harness.core.serve("chatView") { topic in
            let convID = topic["conversation"] as? String ?? ""
            return [
                "revision": 1,
                "state": [
                    "status": "ready",
                    "loaded": true,
                    "draft": savedDraft.value,
                    "conversation": [
                        "id": convID,
                        "group_id": "g1",
                        "title": "Task \(convID)",
                        "status": "active",
                        "kind": "agent_task",
                        "updated_at": 1,
                    ],
                ],
            ]
        }
        harness.core.on("chatView.setDraft") { params in
            savedDraft.value = params["draft"] as? String ?? ""
            return ["revision": 2]
        }
        harness.core.on("chatView.send") { _ in
            savedDraft.value = ""
            return ["revision": 3]
        }

        await harness.start()
        await harness.store.openTask(id: "send-then-close")
        let pane = try XCTUnwrap(harness.store.task)
        await until { pane.state.loaded }

        pane.draftText = "sent cleanly"
        let attempt = try XCTUnwrap(pane.enqueueSend())
        await pane.deliver(attempt)
        pane.close()

        await harness.store.openTask(id: "send-then-close")
        let reopened = try XCTUnwrap(harness.store.task)
        await until { reopened.state.loaded }
        XCTAssertEqual(reopened.draftText, "",
                       "Successful send followed by close must not resurrect the old draft on reopen")
    }

    func testTypingAfterEnqueueAndClosingSavesNewDraftWithoutOverwrite() async throws {
        let harness = try StoreHarness()
        let savedDraft = LockedBox("")
        harness.core.serve("chatView") { topic in
            let convID = topic["conversation"] as? String ?? ""
            return [
                "revision": 1,
                "state": [
                    "status": "ready",
                    "loaded": true,
                    "draft": savedDraft.value,
                    "conversation": [
                        "id": convID,
                        "group_id": "g1",
                        "title": "Task \(convID)",
                        "status": "active",
                        "kind": "agent_task",
                        "updated_at": 1,
                    ],
                ],
            ]
        }
        harness.core.on("chatView.setDraft") { params in
            savedDraft.value = params["draft"] as? String ?? ""
            return ["revision": 2]
        }
        harness.core.on("chatView.send") { _ in
            throw CoreError(code: "chat_refused", message: "Not available")
        }

        await harness.start()
        await harness.store.openTask(id: "typed-then-close")
        let pane = try XCTUnwrap(harness.store.task)
        await until { pane.state.loaded }

        pane.draftText = "old draft"
        let attempt = try XCTUnwrap(pane.enqueueSend())
        pane.draftText = "new draft"
        pane.close()
        let savedNew = await pollUntil { savedDraft.value == "new draft" }
        XCTAssertTrue(savedNew, "Closing after typing new draft must persist the new draft")
        await pane.deliver(attempt)

        await harness.store.openTask(id: "typed-then-close")
        let reopened = try XCTUnwrap(harness.store.task)
        await until { reopened.state.loaded }
        XCTAssertEqual(reopened.draftText, "new draft",
                       "New text typed after enqueueSend must be saved on close and not overwritten by late refusal")
    }

    func testAttachedTextsAndDraftOnlyRestoreOnPreEnqueueRefusal() async throws {
        // 1. already_sent must NOT restore attachedTexts or draftText (even before timeline updates).
        let alreadySentHarness = try StoreHarness()
        let alreadySentPane = try await openTaskPane(harness: alreadySentHarness, id: "already-sent", problem: nil, withConversation: true)
        alreadySentPane.draftText = "once only"
        alreadySentPane.attachText(ChatAttachedText(source: "Linear", text: "ISSUE-1"))
        alreadySentHarness.core.on("chatView.send") { _ in
            throw CoreError(code: "already_sent", message: "Already sent")
        }
        let attempt1 = try XCTUnwrap(alreadySentPane.enqueueSend())
        await alreadySentPane.deliver(attempt1)
        XCTAssertEqual(alreadySentPane.draftText, "", "already_sent must not restore draftText")
        XCTAssertTrue(alreadySentPane.draftTexts.isEmpty, "already_sent must not restore attachedTexts")

        // 2. Post-enqueue network/500 error (even before timeline projection arrives) must NOT restore attachedTexts or draftText.
        let networkHarness = try StoreHarness()
        let networkPane = try await openTaskPane(harness: networkHarness, id: "network-500", problem: nil, withConversation: true)
        networkPane.draftText = "queued on server"
        networkPane.attachText(ChatAttachedText(source: "Linear", text: "ISSUE-2"))
        networkHarness.core.on("chatView.send") { _ in
            throw CoreError(code: "network", message: "HTTP 500")
        }
        let attempt2 = try XCTUnwrap(networkPane.enqueueSend())
        await networkPane.deliver(attempt2)
        XCTAssertEqual(networkPane.draftText, "", "Post-enqueue network error must not restore draftText before timeline arrives")
        XCTAssertTrue(networkPane.draftTexts.isEmpty, "Post-enqueue network error must not restore attachedTexts before timeline arrives")

        // 3. Deterministic pre-enqueue refusal (chat_refused) MUST restore both draftText and attachedTexts.
        let refusedHarness = try StoreHarness()
        let refusedPane = try await openTaskPane(harness: refusedHarness, id: "refused-404", problem: nil, withConversation: true)
        refusedPane.draftText = "keep both"
        refusedPane.attachText(ChatAttachedText(source: "Linear", text: "ISSUE-3"))
        refusedHarness.core.on("chatView.send") { _ in
            throw CoreError(code: "chat_refused", message: "Not available")
        }
        let attempt3 = try XCTUnwrap(refusedPane.enqueueSend())
        await refusedPane.deliver(attempt3)
        XCTAssertEqual(refusedPane.draftText, "keep both", "chat_refused must restore draftText")
        XCTAssertEqual(refusedPane.draftTexts.map(\.attached.text), ["ISSUE-3"], "chat_refused must restore attachedTexts")
    }

    func testClosingWithNewDraftWhilePreSendSaveInFlightPreservesOrderAndNewDraft() async throws {
        let harness = try StoreHarness()
        let savedDraft = LockedBox("")
        let completedOrder = LockedBox<[String]>([])
        let oldDraftRelease = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        let oldDraftCompleted = LockedBox(false)
        let newDraftStartedBeforeOldCompleted = LockedBox(false)
        let notRetainedErrors = LockedBox(0)

        let makePayload: @Sendable (String, Int) -> [String: Any] = { convID, revision in
            [
                "revision": revision,
                "state": [
                    "status": "ready",
                    "loaded": true,
                    "draft": savedDraft.value,
                    "conversation": [
                        "id": convID,
                        "group_id": "g1",
                        "title": "Task \(convID)",
                        "status": "active",
                        "kind": "agent_task",
                        "updated_at": 1,
                    ],
                ],
            ]
        }

        harness.core.serve("chatView") { topic in
            let convID = topic["conversation"] as? String ?? ""
            return makePayload(convID, 1)
        }
        harness.core.onAsync("chatView.setDraft") { params in
            let convID = params["conversation"] as? String ?? ""
            let retained = harness.core.topics("chatView").contains { $0["conversation"] as? String == convID }
            if !retained {
                notRetainedErrors.value += 1
                throw CoreError(code: "not_retained", message: "This window does not show that conversation.")
            }
            let draft = params["draft"] as? String ?? ""
            if draft == "old draft" {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    oldDraftRelease.value = cont
                }
                oldDraftCompleted.value = true
            } else if draft == "new draft", !oldDraftCompleted.value {
                newDraftStartedBeforeOldCompleted.value = true
            }
            savedDraft.value = draft
            var order = completedOrder.value
            order.append(draft)
            completedOrder.value = order
            return ["revision": 2]
        }
        harness.core.on("chatView.send") { _ in
            throw CoreError(code: "chat_refused", message: "Not available")
        }

        await harness.start()

        // Sub-scenario 1: pane is closed & deallocated while old preSendDraftSave is blocked, and a chatView update arrives during drain.
        func openEnqueueTypeAndClose() async throws -> WeakPaneBox {
            await harness.store.openTask(id: "presend-race")
            let pane = try XCTUnwrap(harness.store.task)
            await until { pane.state.loaded }
            let weakBox = WeakPaneBox(pane)

            pane.draftText = "old draft"
            _ = try XCTUnwrap(pane.enqueueSend())
            let oldEntered = await pollUntil { oldDraftRelease.value != nil }
            XCTAssertTrue(oldEntered, "preSendDraftSave must enter chatView.setDraft with old draft")

            pane.draftText = "new draft"
            harness.store.closeTask()
            return weakBox
        }

        let weakBox = try await openEnqueueTypeAndClose()
        let deallocated = await pollUntil { weakBox.pane == nil }
        XCTAssertTrue(deallocated, "Closed ConversationPane must deallocate while drain keeps chatView lease alive")

        // Publish a chatView update after close/deallocation while old draft write is still blocked.
        harness.core.publish("chatView", matching: ["conversation": "presend-race"], makePayload("presend-race", 2))
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(
            harness.core.topics("chatView").contains { $0["conversation"] as? String == "presend-race" },
            "chatView subscription must stay alive during drain even after pane deallocation and a published update"
        )

        oldDraftRelease.value?.resume()
        oldDraftRelease.value = nil

        let bothSaved = await pollUntil { completedOrder.value.count >= 2 || notRetainedErrors.value > 0 }
        XCTAssertTrue(bothSaved, "Both old and new draft saves should complete")
        XCTAssertEqual(notRetainedErrors.value, 0, "chatView.setDraft must not fail with not_retained during close drain")
        XCTAssertFalse(newDraftStartedBeforeOldCompleted.value,
                       "flushDraft on close must wait for in-flight preSendDraftSave before sending new draft")
        XCTAssertEqual(completedOrder.value, ["old draft", "new draft"],
                       "New draft setDraft must complete strictly after old draft preSendDraftSave")

        let unsubscribed = await pollUntil {
            !harness.core.topics("chatView").contains { $0["conversation"] as? String == "presend-race" }
        }
        XCTAssertTrue(unsubscribed, "chatView subscription must be cancelled once pending draft writes finish")

        await harness.store.openTask(id: "presend-race")
        let reopened = try XCTUnwrap(harness.store.task)
        await until { reopened.state.loaded }
        XCTAssertEqual(reopened.draftText, "new draft",
                       "Reopening task must preserve the new draft without being overwritten by late old draft save")
        harness.store.closeTask()
        _ = await pollUntil {
            !harness.core.topics("chatView").contains { $0["conversation"] as? String == "presend-race" }
        }

        // Sub-scenario 2: deliver(_:) is already awaiting preSendDraftSave when user types new draft and closes.
        savedDraft.value = ""
        completedOrder.value = []
        oldDraftCompleted.value = false
        newDraftStartedBeforeOldCompleted.value = false
        notRetainedErrors.value = 0

        await harness.store.openTask(id: "presend-race-deliver")
        let pane2 = try XCTUnwrap(harness.store.task)
        await until { pane2.state.loaded }

        pane2.draftText = "old draft"
        let attempt2 = try XCTUnwrap(pane2.enqueueSend())
        let deliverTask2 = Task { await pane2.deliver(attempt2) }
        let oldEntered2 = await pollUntil { oldDraftRelease.value != nil }
        XCTAssertTrue(oldEntered2, "preSendDraftSave must enter chatView.setDraft with old draft")
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        pane2.draftText = "new draft"
        harness.store.closeTask()
        harness.core.publish("chatView", matching: ["conversation": "presend-race-deliver"], makePayload("presend-race-deliver", 3))
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(
            harness.core.topics("chatView").contains { $0["conversation"] as? String == "presend-race-deliver" },
            "chatView subscription must stay alive while deliver(_:) and close() drain draft writes"
        )

        oldDraftRelease.value?.resume()
        oldDraftRelease.value = nil
        await deliverTask2.value

        let bothSaved2 = await pollUntil { completedOrder.value.count >= 2 || notRetainedErrors.value > 0 }
        XCTAssertTrue(bothSaved2, "Both old and new draft saves should complete when deliver(_:) is in flight")
        XCTAssertEqual(notRetainedErrors.value, 0, "chatView.setDraft must not fail with not_retained")
        XCTAssertFalse(newDraftStartedBeforeOldCompleted.value,
                       "flushDraft on close must wait for in-flight preSendDraftSave even while deliver(_:) is awaiting it")
        XCTAssertEqual(completedOrder.value, ["old draft", "new draft"],
                       "New draft setDraft must complete strictly after old draft preSendDraftSave")

        let unsubscribed2 = await pollUntil {
            !harness.core.topics("chatView").contains { $0["conversation"] as? String == "presend-race-deliver" }
        }
        XCTAssertTrue(unsubscribed2, "chatView subscription must be cancelled after deliver+close drain completes")

        await harness.store.openTask(id: "presend-race-deliver")
        let reopened2 = try XCTUnwrap(harness.store.task)
        await until { reopened2.state.loaded }
        XCTAssertEqual(reopened2.draftText, "new draft",
                       "Reopening task after deliver+close race must preserve the new draft")
    }

    func testDeliverRefusalWithAttachedTextDoesNotLeakQuoteIntoNewDraft() async throws {
        let harness = try StoreHarness()
        let pane = try await openTaskPane(harness: harness, id: "refused-quote-leak", problem: nil, withConversation: true)
        pane.draftText = "draft A"
        pane.attachText(ChatAttachedText(source: "Linear", text: "QUOTE-A"))
        harness.core.on("chatView.send") { _ in
            throw CoreError(code: "chat_refused", message: "Not available")
        }

        let attempt = try XCTUnwrap(pane.enqueueSend())
        pane.draftText = "draft B"
        await pane.deliver(attempt)

        XCTAssertEqual(pane.draftText, "draft B", "New user draft must not be overwritten on late refusal")
        XCTAssertTrue(pane.draftTexts.isEmpty, "Refused send's attachedText quote must not leak into a newly typed draft")
    }
}

@MainActor
private final class WeakPaneBox {
    weak var pane: ConversationPane?
    init(_ pane: ConversationPane) { self.pane = pane }
}

@MainActor
private func pollUntil(
    timeout: Duration = .seconds(3),
    _ condition: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

/// Hosts `PhoneConversationView` in an isolated `UIWindow` so assertions only inspect this task pane.
@MainActor
private final class HostedConversation {
    private let harness: StoreHarness
    private let window: UIWindow
    private let original: UIWindow?
    private let host: UIHostingController<AnyView>

    init(harness: StoreHarness, pane: ConversationPane) throws {
        self.harness = harness
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        original = scene.windows.first(where: \.isKeyWindow)
        window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host = UIHostingController(rootView: AnyView(
            PhoneConversationView(store: harness.store, pane: pane)
                .environment(\.locale, Locale(identifier: "en_US"))
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
    }

    func settle() async {
        for _ in 0..<8 {
            await Task.yield()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    var hasEditableComposerField: Bool {
        func findEditable(_ view: UIView) -> Bool {
            if let tv = view as? UITextView, tv.isEditable { return true }
            return view.subviews.contains(where: findEditable)
        }
        return findEditable(window)
    }

    /// Captures the rendered SwiftUI pixels of this isolated task window and reads visible text via Vision OCR.
    func renderedText() throws -> String {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        original?.makeKeyAndVisible()
        harness.store.suspend()
    }
}
