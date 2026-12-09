import XCTest
@testable import Comma

final class PhoneUpcomingMeetingsTests: XCTestCase {
    func testUpcomingMeetingDueWindowAndFormatting() {
        let now = ISO8601DateFormatter().date(from: "2026-12-08T09:59:30Z")!

        let dueSoon = UpcomingMeeting(
            id: "gcal-1",
            title: "AFK All-Hands Meeting",
            startAt: "2026-12-08T10:00:00Z",
            endAt: "2026-12-08T10:30:00Z",
            attendeeCount: 14,
            meetingURL: "https://meet.google.com/abc-defg-hij",
            meetingPlatform: .googleMeet,
            meetCode: "abc-defg-hij",
            botEligible: true
        )
        XCTAssertTrue(dueSoon.isDue(at: now))
        XCTAssertEqual(dueSoon.countdownText(at: now), "In < 1m")
        XCTAssertEqual(dueSoon.metaLine(at: now), "In < 1m • 14 people invited")
        XCTAssertEqual(dueSoon.joinButtonTitle, "Join Google Meet")

        let tooFar = UpcomingMeeting(
            id: "gcal-2",
            title: "Later Sync",
            startAt: "2026-12-08T11:00:00Z",
            endAt: "2026-12-08T11:30:00Z",
            attendeeCount: 3,
            meetingURL: "https://zoom.us/j/123456",
            meetingPlatform: .zoom
        )
        XCTAssertFalse(tooFar.isDue(at: now))
        XCTAssertEqual(tooFar.joinButtonTitle, "Join Zoom")

        let ended = UpcomingMeeting(
            id: "gcal-3",
            title: "Past Meeting",
            startAt: "2026-12-08T09:00:00Z",
            endAt: "2026-12-08T09:30:00Z"
        )
        XCTAssertFalse(ended.isDue(at: now))
    }

    func testUpcomingMeetingMatchesActiveBotByMeetCode() {
        let meeting = UpcomingMeeting(
            id: "gcal-1",
            title: "AFK All-Hands Meeting",
            startAt: "2026-12-08T10:00:00Z",
            endAt: "2026-12-08T10:30:00Z",
            meetingURL: "https://meet.google.com/abc-defg-hij",
            meetingPlatform: .googleMeet,
            meetCode: "abc-defg-hij",
            botEligible: true
        )
        let activeBot = PersonalMeeting(
            [
                "meetingId": "mtg-1",
                "groupId": "grp-1",
                "status": "in_meeting",
                "meetCode": "ABC-DEFG-HIJ",
                "meetUrl": "https://meet.google.com/abc-defg-hij",
            ],
            fallbackGroupID: "grp-1"
        )!
        let endedBot = PersonalMeeting(
            [
                "meetingId": "mtg-2",
                "groupId": "grp-1",
                "status": "ended",
                "meetCode": "abc-defg-hij",
            ],
            fallbackGroupID: "grp-1"
        )!

        XCTAssertTrue(meeting.matchesBot(activeBot))
        XCTAssertFalse(meeting.matchesBot(endedBot))
        XCTAssertTrue(UpcomingMeeting.coversActiveBot(activeBot, in: [meeting]))
        XCTAssertFalse(UpcomingMeeting.coversActiveBot(endedBot, in: [meeting]))
        XCTAssertFalse(UpcomingMeeting.coversActiveBot(activeBot, in: []))
    }
}
