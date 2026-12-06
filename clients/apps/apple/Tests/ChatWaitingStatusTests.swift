import Foundation
import XCTest
@testable import Comma

final class ChatWaitingStatusTests: XCTestCase {
    private func read(_ state: [String: Any]) -> ChatViewState {
        let value = try! JSONSerialization.jsonObject(
            with: JSONSerialization.data(withJSONObject: ["revision": 1, "state": state])
        )
        return ChatViewReader().read(value)
    }

    private func messages(from state: ChatViewState) -> [ChatItem] {
        state.timeline.compactMap { if case .message(_, let item) = $0 { item } else { nil } }
    }

    func testChatViewReaderDecodesParticipantWaitingFields() throws {
        let state = read([
            "status": "ready",
            "serverMessages": [],
            "participantStatus": [
                "participantId": "router-1",
                "state": "active",
                "status": "waiting for taxi driver",
                "updatedAt": 1_700_000_001.0,
                "waiting": true,
                "waitTool": "wait_for",
                "waitStartedAt": 1_700_000_000.0,
                "loopWake": true,
            ],
        ])

        let participant = try XCTUnwrap(state.participant)
        XCTAssertEqual(participant.participantID, "router-1")
        XCTAssertEqual(participant.state, "active")
        XCTAssertEqual(participant.status, "waiting for taxi driver")
        XCTAssertTrue(participant.waiting)
        XCTAssertEqual(participant.waitTool, "wait_for")
        XCTAssertEqual(participant.waitStartedAt, 1_700_000_000.0)
        XCTAssertTrue(participant.loopWake)

        let defaults = read([
            "status": "ready",
            "serverMessages": [],
            "participantStatus": [
                "participantId": "router-1",
                "state": "active",
            ],
        ])
        XCTAssertEqual(defaults.participant?.waiting, false)
        XCTAssertNil(defaults.participant?.waitTool)
        XCTAssertNil(defaults.participant?.waitStartedAt)
        XCTAssertEqual(defaults.participant?.loopWake, false)
    }

    @MainActor func testReplyActivityShowsWaitingForAnUpdateOverStaleWorkingSummary() {
        let state = read([
            "status": "ready",
            "serverMessages": [
                ["messageId": "m1", "role": "user", "actorType": "user", "text": "叫到后告诉我"],
            ],
            "reply": [
                "coming": true,
                "thinking": false,
                "streaming": false,
                "working": true,
                "failed": false,
                "timedOut": false,
            ],
            "participantStatus": [
                "participantId": "router-1",
                "state": "active",
                "status": "private internal wait reason",
                "waiting": true,
                "waitTool": "wait_for",
                "waitStartedAt": 1_700_000_000.0,
                "loopWake": false,
            ],
            "activity": [
                "phase": "tool",
                "status": "running",
                "summaryClass": "public",
                "summary": "Working",
                "toolName": "wait_for",
            ],
        ])

        let label = ConversationPane.replyActivity(for: state, streaming: false, messages: messages(from: state))
        XCTAssertEqual(label, String(localized: "Waiting for an update"))
        XCTAssertNotEqual(label, "Working")
        XCTAssertNotEqual(label, "private internal wait reason")

        let loopWake = read([
            "status": "ready",
            "serverMessages": [
                ["messageId": "m1", "role": "user", "actorType": "user", "text": "叫到后告诉我"],
            ],
            "reply": [
                "coming": true,
                "thinking": false,
                "streaming": false,
                "working": true,
                "failed": false,
                "timedOut": false,
            ],
            "participantStatus": [
                "participantId": "router-1",
                "state": "active",
                "waiting": true,
                "loopWake": true,
            ],
            "activity": [
                "phase": "tool",
                "status": "running",
                "summaryClass": "public",
                "summary": "Working",
            ],
        ])
        XCTAssertEqual(
            ConversationPane.replyActivity(for: loopWake, streaming: false, messages: messages(from: loopWake)),
            "Working"
        )
    }

    @MainActor func testReplyActivityFallsBackToPublicSummaryOrWorkingWhenNotWaiting() {
        let withPublicSummary = read([
            "status": "ready",
            "serverMessages": [
                ["messageId": "m1", "role": "user", "actorType": "user", "text": "帮我查订单"],
            ],
            "reply": ["coming": true, "thinking": false, "streaming": false, "working": true, "failed": false, "timedOut": false],
            "participantStatus": ["participantId": "router-1", "state": "active", "waiting": false],
            "activity": ["phase": "tool", "status": "running", "summaryClass": "public", "summary": "Checking order"],
        ])
        XCTAssertEqual(
            ConversationPane.replyActivity(for: withPublicSummary, streaming: false, messages: messages(from: withPublicSummary)),
            "Checking order"
        )

        let afterAgentReply = read([
            "status": "ready",
            "serverMessages": [
                ["messageId": "m1", "role": "user", "actorType": "user", "text": "帮我查订单"],
                ["messageId": "m2", "role": "assistant", "actorType": "agent", "text": "好的，我帮你看着"],
            ],
            "reply": ["coming": true, "thinking": false, "streaming": false, "working": true, "failed": false, "timedOut": false],
            "participantStatus": ["participantId": "router-1", "state": "active", "waiting": false],
        ])
        XCTAssertEqual(
            ConversationPane.replyActivity(for: afterAgentReply, streaming: false, messages: messages(from: afterAgentReply)),
            String(localized: "Working…")
        )

        let afterUserMessage = read([
            "status": "ready",
            "serverMessages": [
                ["messageId": "m1", "role": "user", "actorType": "user", "text": "帮我查订单"],
            ],
            "reply": ["coming": true, "thinking": false, "streaming": false, "working": true, "failed": false, "timedOut": false],
            "participantStatus": ["participantId": "router-1", "state": "active", "waiting": false],
        ])
        XCTAssertEqual(
            ConversationPane.replyActivity(for: afterUserMessage, streaming: false, messages: messages(from: afterUserMessage)),
            String(localized: "Thinking…")
        )
    }
}
