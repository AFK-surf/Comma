import CommaCore
import XCTest
@testable import CommaWatch

final class WatchReplyActivityTests: XCTestCase {
    @MainActor func testWaitingAndLoopWakeFiltering() {
        let waiting = ParticipantStatus(
            conversationID: "c1",
            participantID: "p1",
            state: "active",
            status: "private internal wait reason",
            updatedAt: 42,
            waiting: true,
            waitTool: "wait_for",
            waitStartedAt: 40,
            loopWake: false
        )
        XCTAssertEqual(
            ConversationPane.participantReplyActivity(for: [waiting], hasResponse: true),
            String(localized: "Waiting for an update")
        )

        let loopWake = ParticipantStatus(
            conversationID: "c1",
            participantID: "p1",
            state: "active",
            status: "scheduled check",
            updatedAt: 42,
            waiting: true,
            loopWake: true
        )
        XCTAssertNil(ConversationPane.participantReplyActivity(for: [loopWake], hasResponse: true))

        let working = ParticipantStatus(
            conversationID: "c1",
            participantID: "p1",
            state: "active",
            status: "running",
            updatedAt: 42,
            waiting: false,
            loopWake: false
        )
        XCTAssertEqual(
            ConversationPane.participantReplyActivity(for: [working], hasResponse: true),
            String(localized: "Working…")
        )
        XCTAssertEqual(
            ConversationPane.participantReplyActivity(for: [working], hasResponse: false),
            String(localized: "Thinking…")
        )
    }
}
