import XCTest
import CommaCore
@testable import Comma

final class InboxProjectionTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    /// 2026-10-04 12:00 UTC, in seconds.
    private let noon: Double = 1_791_115_200

    private func task(_ id: String, status: String = "ready_for_review", at updatedAt: Double,
                      origin: String? = nil) -> TaskSummary {
        .withStatus(id, status, updatedAt: updatedAt, extra: origin.map { ["origin": $0] } ?? [:])
    }

    func testDefaultRowsIncludeAllNonArchivedTasksNewestFirstWithoutCleared() {
        let tasks = [task("review", at: noon - 60),
                     task("done", status: "completed", at: (noon - 30) * 1000),
                     task("failed", status: "failed", at: noon - 90),
                     task("running", status: "in_progress", at: noon),
                     .listed("loop", title: "loop", status: "active", section: "loops", updatedAt: noon - 15),
                     task("archived", status: "archived", at: noon),
                     task("cleared", status: "completed", at: noon - 10)]
        var marks = InboxMarks()
        marks.cleared["cleared"] = noon - 10
        let rows = InboxProjection.rows(tasks, marks: marks, filter: InboxProjection.defaultFilter)
        XCTAssertEqual(rows.map(\.id), ["running", "loop", "done", "review", "failed"],
                       "Default Inbox shows all non-archived statuses (including in progress and loops), newest first")
        let narrowed = TaskListFilter(statuses: [.needsReview, .done, .cancelled])
        XCTAssertEqual(InboxProjection.rows(tasks, marks: marks, filter: narrowed).map(\.id), ["done", "review", "failed"])
        XCTAssertEqual(InboxProjection.listed(tasks, marks: marks).count, 5)
    }

    func testUnreadOnlyAndPlatformNarrowTheRows() {
        let tasks = [task("a", at: noon, origin: "slack"), task("b", at: noon - 1),
                     task("c", status: "completed", at: noon - 2, origin: "slack")]
        var marks = InboxMarks()
        marks.seen["b"] = noon - 1
        XCTAssertEqual(InboxProjection.rows(tasks, marks: marks, filter: InboxProjection.defaultFilter, unreadOnly: true)
            .map(\.id), ["a"])
        var slack = InboxProjection.defaultFilter
        slack.origins = ["slack"]
        XCTAssertEqual(InboxProjection.rows(tasks, marks: marks, filter: slack).map(\.id), ["a", "c"])
    }

    func testDaysGroupConsecutiveRowsByCalendarDay() {
        let rows = [task("today", at: noon), task("morning", at: noon - 11 * 3600),
                    task("yesterday", at: noon - 86_400), task("older", at: noon - 5 * 86_400)]
        let days = InboxProjection.days(rows, calendar: calendar)
        XCTAssertEqual(days.map { $0.tasks.map(\.id) }, [["today", "morning"], ["yesterday"], ["older"]])
        XCTAssertEqual(days.first?.id, calendar.startOfDay(for: Date(timeIntervalSince1970: noon)))
    }

    func testHasUnreadIgnoresArchivedAndClearedRowsButNotTheFilter() {
        let review = task("a", at: noon)
        var marks = InboxMarks()
        XCTAssertTrue(InboxProjection.hasUnread([review], marks: marks))
        XCTAssertFalse(InboxProjection.hasUnread([task("b", status: "archived", at: noon)], marks: marks))
        marks.cleared["a"] = noon
        XCTAssertFalse(InboxProjection.hasUnread([review], marks: marks))
        let running = task("c", status: "in_progress", at: noon)
        marks.unread["c"] = noon
        XCTAssertTrue(InboxProjection.hasUnread([review, running], marks: marks))
    }

    func testEmptyStatesSayWhetherNothingArrivedEverythingWasHandledOrTheFilterHidesRows() {
        let review = task("a", at: noon, origin: "slack")
        let running = task("b", status: "in_progress", at: noon)
        var marks = InboxMarks()
        let unfiltered = InboxProjection.defaultFilter
        XCTAssertEqual(InboxProjection.emptyState([task("archived", status: "archived", at: noon)], marks: marks, filter: unfiltered),
                       .nothingYet)
        XCTAssertEqual(InboxProjection.emptyState([running], marks: marks, filter: TaskListFilter(statuses: [.done])),
                       .filtered(hidden: 1), "Status filters hiding an in-progress row report it as filtered")
        marks.cleared["b"] = noon
        XCTAssertEqual(InboxProjection.emptyState([running], marks: marks, filter: unfiltered), .caughtUp,
                       "Clearing an in-progress row counts as caught up")
        var telegram = unfiltered
        telegram.origins = ["telegram"]
        XCTAssertEqual(InboxProjection.emptyState([review], marks: marks, filter: telegram), .filtered(hidden: 1))
        marks.cleared["a"] = noon
        XCTAssertEqual(InboxProjection.emptyState([review], marks: marks, filter: telegram), .caughtUp,
                       "Nothing to bring back once every row is cleared")
        XCTAssertEqual(InboxProjection.emptyState([review], marks: marks, filter: unfiltered), .caughtUp)
    }

    func testPeopleAndRequestEntriesMergeChronologicallyWithTasks() {
        let tasks = [task("done-1", status: "completed", at: noon - 3_600)]
        let people = InboxPeopleData(
            incoming: [InboxIncomingRequest(id: "req-1", title: "Review venue", senderID: "maya",
                                            senderName: "Maya Chen", createdAt: Date(timeIntervalSince1970: noon - 7_200))],
            invitations: [InboxCollaborationInvite(id: "invite-1", title: "Pick dinner", hostID: "maya",
                                                   hostName: "Maya Chen", invitedAt: Date(timeIntervalSince1970: noon - 600))],
            sent: [
                InboxSentRequest(id: "sent-1", title: "Book train", recipientName: "Maya Chen",
                                 status: "accepted", taskStatus: "completed",
                                 updatedAt: Date(timeIntervalSince1970: noon - 1_800)),
                InboxSentRequest(id: "sent-withdrawn", title: "Withdrawn", recipientName: "Maya Chen",
                                 status: "withdrawn", taskStatus: nil,
                                 updatedAt: Date(timeIntervalSince1970: noon - 300)),
            ],
            joined: [InboxPeopleJoined(id: "grant-1", granteeID: "sam", granteeName: "Sam Rivera",
                                       acceptedAt: Date(timeIntervalSince1970: noon - 5_400))]
        )
        var marks = InboxMarks()

        let entries = InboxProjection.entries(tasks, people: people, marks: marks, filter: InboxProjection.defaultFilter)
        XCTAssertEqual(entries.map(\.id), [
            "collaboration:invite-1",
            "task-request-sent:sent-1",
            "task:done-1",
            "people-joined:grant-1",
            "task-request:req-1",
        ])
        XCTAssertTrue(InboxProjection.hasUnread([], people: people, marks: marks))

        // Unread only keeps pending incoming requests and collaboration invitations, hiding sent & joined.
        let unreadOnly = InboxProjection.entries(tasks, people: people, marks: marks,
                                                 filter: InboxProjection.defaultFilter, unreadOnly: true)
        XCTAssertEqual(unreadOnly.map(\.id), ["collaboration:invite-1", "task-request:req-1"])
        XCTAssertTrue(InboxProjection.hidesRead([], people: InboxPeopleData(sent: people.sent), marks: marks,
                                                filter: InboxProjection.defaultFilter, unreadOnly: true))

        // Status filters match each request/invitation/joined entry's bucket, matching Web applyInboxRequestFilters.
        let doneOnly = InboxProjection.entries(tasks, people: people, marks: marks,
                                               filter: TaskListFilter(statuses: [.done]))
        XCTAssertEqual(doneOnly.map(\.id), ["task-request-sent:sent-1", "task:done-1", "people-joined:grant-1"])

        let reviewOnly = InboxProjection.entries(tasks, people: people, marks: marks,
                                                 filter: TaskListFilter(statuses: [.needsReview]))
        XCTAssertEqual(reviewOnly.map(\.id), ["collaboration:invite-1", "task-request:req-1"])

        let pendingSent = InboxSentRequest(id: "sent-pending", title: "Draft memo", recipientName: "Maya Chen",
                                           status: "pending", taskStatus: nil,
                                           updatedAt: Date(timeIntervalSince1970: noon - 900))
        let declinedSent = InboxSentRequest(id: "sent-declined", title: "Old ask", recipientName: "Maya Chen",
                                            status: "declined", taskStatus: nil,
                                            updatedAt: Date(timeIntervalSince1970: noon - 1_200))
        var peopleWithStatuses = people
        peopleWithStatuses.sent.append(contentsOf: [pendingSent, declinedSent])
        XCTAssertEqual(
            InboxProjection.entries(tasks, people: peopleWithStatuses, marks: marks,
                                    filter: TaskListFilter(statuses: [.inProgress])).map(\.id),
            ["task-request-sent:sent-pending"]
        )
        XCTAssertEqual(
            InboxProjection.entries(tasks, people: peopleWithStatuses, marks: marks,
                                    filter: TaskListFilter(statuses: [.cancelled])).map(\.id),
            ["task-request-sent:sent-declined"]
        )

        // Platform and schedule filters hide request/invitation/joined rows (they have no platform or Loop).
        let platformFiltered = InboxProjection.entries(tasks, people: people, marks: marks,
                                                       filter: TaskListFilter(origins: ["slack"]))
        XCTAssertEqual(platformFiltered, [])
        let scheduleFiltered = InboxProjection.entries(tasks, people: people, marks: marks,
                                                       filter: TaskListFilter(schedules: [TaskListFilter.scheduled]))
        XCTAssertEqual(scheduleFiltered, [])

        // Clearing a sent request or joined entry hides it until its revision advances past the mark.
        marks.cleared["task-request-sent:sent-1"] = (noon - 1_800) * 1000
        marks.cleared["people-joined:grant-1"] = (noon - 5_400) * 1000
        let afterClear = InboxProjection.entries(tasks, people: people, marks: marks, filter: InboxProjection.defaultFilter)
        XCTAssertEqual(afterClear.map(\.id), ["collaboration:invite-1", "task:done-1", "task-request:req-1"])

        var updatedPeople = people
        updatedPeople.sent[0] = InboxSentRequest(id: "sent-1", title: "Book train", recipientName: "Maya Chen",
                                                 status: "accepted", taskStatus: "completed",
                                                 updatedAt: Date(timeIntervalSince1970: noon - 100))
        let resurfaced = InboxProjection.entries(tasks, people: updatedPeople, marks: marks, filter: InboxProjection.defaultFilter)
        XCTAssertEqual(resurfaced.first?.id, "task-request-sent:sent-1")
    }

    func testTabUnreadDotLightsUpForIncomingRequestWithoutTasks() {
        let onlyIncoming = InboxPeopleData(incoming: [
            InboxIncomingRequest(id: "req-1", title: "Check status", senderID: "maya",
                                 senderName: "Maya Chen", createdAt: Date(timeIntervalSince1970: noon)),
        ])
        let onlySent = InboxPeopleData(sent: [
            InboxSentRequest(id: "sent-1", title: "Book train", recipientName: "Maya Chen",
                             status: "pending", taskStatus: nil, updatedAt: Date(timeIntervalSince1970: noon)),
        ])
        XCTAssertTrue(InboxProjection.hasUnread([], people: onlyIncoming, marks: InboxMarks()))
        XCTAssertFalse(InboxProjection.hasUnread([], people: onlySent, marks: InboxMarks()))
    }

    @MainActor
    func testInboxModelStartsUnfilteredAndCountsAppliedFilters() {
        let model = InboxModel()
        XCTAssertEqual(model.filter, TaskListFilter())
        XCTAssertEqual(model.appliedCount, 0)

        model.filter.statuses = [.needsReview, .done]
        XCTAssertEqual(model.appliedCount, 1)

        // Unread only has its own button, so the filter's count leaves it out.
        model.unreadOnly = true
        XCTAssertEqual(model.appliedCount, 1)

        model.clearFilters()
        XCTAssertEqual(model.filter, TaskListFilter())
        XCTAssertFalse(model.unreadOnly)
        XCTAssertEqual(model.appliedCount, 0)
    }
}
