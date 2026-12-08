import CommaCore
import Foundation

/// One day of Inbox rows, newest first.
struct InboxDay: Equatable, Identifiable, Sendable {
    /// The start of the day, in the calendar the rows were grouped with.
    let id: Date
    internal(set) var tasks: [TaskSummary]
}

/// Why the Inbox shows no rows.
enum InboxEmptyState: Equatable, Sendable {
    /// No non-archived tasks or notifications have arrived yet.
    case nothingYet
    /// Every notification was cleared, or read while showing unread only.
    case caughtUp
    /// The filter hides this many rows that the default Inbox shows.
    case filtered(hidden: Int)
}

/// The Inbox as a projection of the loaded Task list, matching the Web/Desktop Inbox rail: every non-archived
/// Task newest first, never archived Tasks or rows the member cleared.
enum InboxProjection {
    /// Unfiltered Inbox until the member changes its filter, matching Web/Desktop (`unfilteredInbox`):
    /// In progress, Needs review, Done, Cancelled (including Failed), and Loops.
    static let defaultFilter = TaskListFilter()

    /// Every row the Inbox can show before filtering: Tasks neither archived nor cleared. Filter counts and
    /// the bulk actions' scope start here.
    static func listed(_ tasks: [TaskSummary], marks: InboxMarks) -> [TaskSummary] {
        tasks.filter { !$0.isArchived && !marks.isCleared($0) }
    }

    /// The rows that pass `filter`, and with `unreadOnly` only the unread ones, newest first.
    static func rows(_ tasks: [TaskSummary], marks: InboxMarks, filter: TaskListFilter,
                            unreadOnly: Bool = false) -> [TaskSummary] {
        listed(tasks, marks: marks)
            .filter { filter.matches($0, knownLabelIDs: []) && (!unreadOnly || marks.isUnread($0)) }
            .sorted { date(of: $0) > date(of: $1) }
    }

    /// `rows`, in order, grouped by the day each Task last changed.
    static func days(_ rows: [TaskSummary], calendar: Calendar) -> [InboxDay] {
        var days: [InboxDay] = []
        for task in rows {
            let day = calendar.startOfDay(for: date(of: task))
            if days.last?.id == day { days[days.count - 1].tasks.append(task) }
            else { days.append(InboxDay(id: day, tasks: [task])) }
        }
        return days
    }

    /// Whether the Inbox tab shows its dot: any row it can show is unread, whatever the filter.
    static func hasUnread(_ tasks: [TaskSummary], marks: InboxMarks) -> Bool {
        listed(tasks, marks: marks).contains(where: marks.isUnread)
    }

    /// Why `rows` came back empty. Rows the default filter shows count as hidden by the filter; Clear Filters
    /// brings them back, Unread only included.
    static func emptyState(_ tasks: [TaskSummary], marks: InboxMarks, filter: TaskListFilter) -> InboxEmptyState {
        if filter != defaultFilter {
            let hidden = rows(tasks, marks: marks, filter: defaultFilter).count
            if hidden > 0 { return .filtered(hidden: hidden) }
        }
        let arrived = tasks.contains { !$0.isArchived && defaultFilter.matches($0, knownLabelIDs: []) }
        return arrived ? .caughtUp : .nothingYet
    }

    /// When the Task last changed; a Task without times sorts last.
    static func date(of task: TaskSummary) -> Date { task.updatedDate ?? Date(timeIntervalSince1970: 0) }
}

/// One non-task entry's clear mark (`inboxDeleted`): its id and revision in Unix milliseconds.
struct InboxClearedEntry: Equatable, Hashable, Sendable {
    let id: String
    let revision: Double
}

/// Incoming Task Request waiting in the Inbox (`taskRequests.incoming`).
struct InboxIncomingRequest: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let senderID: String?
    let senderName: String
    let createdAt: Date

    var entryID: String { "task-request:" + id }
}

/// Pending Collaborative Task invitation waiting in the Inbox (`collaborations`).
struct InboxCollaborationInvite: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let hostID: String?
    let hostName: String
    let invitedAt: Date

    var entryID: String { "collaboration:" + id }
}

/// Sent Task Request tracked in the Inbox (`taskRequests.sent`, excluding `withdrawn`).
struct InboxSentRequest: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let recipientName: String
    /// Raw status (`pending`, `accepted`, `declined`, `expired`).
    let status: String
    /// Raw task status when accepted (`in_progress`, `completed`, `ready_for_review`, etc.).
    let taskStatus: String?
    let updatedAt: Date

    var entryID: String { "task-request-sent:" + id }
    /// Revision in Unix milliseconds, matching the desktop's `inboxDeleted` mark key.
    var revision: Double { updatedAt.timeIntervalSince1970 * 1000 }
    var isPending: Bool { status == "pending" }

    /// Status bucket for filtering, matching Web's `requestRowFacts` in `inboxFilters.ts`.
    var statusBucket: TaskBucket {
        if status == "accepted",
           let trimmed = taskStatus?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return TaskBucket(status: trimmed)
        }
        return (status == "pending" || status == "accepted") ? .inProgress : .cancelled
    }
}

/// Person-joined notification (`taskRequests.grants` with `status == "active"` and `from_invite == true`).
struct InboxPeopleJoined: Equatable, Identifiable, Sendable {
    let id: String
    let granteeID: String
    let granteeName: String
    let acceptedAt: Date

    var entryID: String { "people-joined:" + id }
    /// Revision in Unix milliseconds, matching the desktop's `inboxDeleted` mark key.
    var revision: Double { acceptedAt.timeIntervalSince1970 * 1000 }
}

/// Snapshot of People/Request items projected into the Inbox alongside Tasks.
struct InboxPeopleData: Equatable, Sendable {
    var incoming: [InboxIncomingRequest] = []
    var invitations: [InboxCollaborationInvite] = []
    var sent: [InboxSentRequest] = []
    var joined: [InboxPeopleJoined] = []

    static let empty = InboxPeopleData()

    /// Whether any actionable People item waits on the member (lights the Inbox tab's unread dot).
    var hasWaiting: Bool { !incoming.isEmpty || !invitations.isEmpty }
}

/// A single row in the merged chronological Inbox feed.
enum InboxEntry: Equatable, Identifiable, Sendable {
    case task(TaskSummary)
    case incomingRequest(InboxIncomingRequest)
    case collaborationInvite(InboxCollaborationInvite)
    case sentRequest(InboxSentRequest)
    case peopleJoined(InboxPeopleJoined)

    var id: String {
        switch self {
        case .task(let task): "task:" + task.id
        case .incomingRequest(let req): req.entryID
        case .collaborationInvite(let invite): invite.entryID
        case .sentRequest(let req): req.entryID
        case .peopleJoined(let joined): joined.entryID
        }
    }

    var date: Date {
        switch self {
        case .task(let task): InboxProjection.date(of: task)
        case .incomingRequest(let req): req.createdAt
        case .collaborationInvite(let invite): invite.invitedAt
        case .sentRequest(let req): req.updatedAt
        case .peopleJoined(let joined): joined.acceptedAt
        }
    }

    var clearableEntry: InboxClearedEntry? {
        switch self {
        case .sentRequest(let req) where !req.isPending:
            InboxClearedEntry(id: req.entryID, revision: req.revision)
        case .peopleJoined(let joined):
            InboxClearedEntry(id: joined.entryID, revision: joined.revision)
        default:
            nil
        }
    }
}

/// One day of mixed Inbox rows, newest first.
struct InboxSection: Equatable, Identifiable, Sendable {
    let id: Date
    internal(set) var entries: [InboxEntry]
}

extension InboxProjection {
    /// Non-task entries that pass `filter`, `unreadOnly`, and `inboxDeleted` marks, matching Web's
    /// `applyInboxRequestFilters` and `TaskRequestInbox` rules:
    /// - Platform, Loop, Label, and Client platform filters hide request/invitation/joined rows.
    /// - Status filters match each entry's bucket (incoming/invitations: `needsReview`; joined: `done`;
    ///   sent requests: `statusBucket`).
    /// - `unreadOnly` keeps pending incoming requests and collaboration invitations, hiding sent and joined rows.
    static func peopleEntries(_ people: InboxPeopleData, marks: InboxMarks, filter: TaskListFilter,
                              unreadOnly: Bool = false) -> [InboxEntry] {
        guard filter.origins == nil, filter.schedules == nil,
              filter.labels == nil, filter.clientPlatforms == nil else { return [] }
        let allows: (TaskBucket) -> Bool = { bucket in
            filter.statuses.map { $0.contains(bucket) } ?? true
        }
        var out: [InboxEntry] = []
        if allows(.needsReview) {
            for req in people.incoming { out.append(.incomingRequest(req)) }
            for invite in people.invitations { out.append(.collaborationInvite(invite)) }
        }
        if !unreadOnly {
            for req in people.sent where req.status != "withdrawn"
                && allows(req.statusBucket)
                && !marks.isCleared(id: req.entryID, revision: req.revision) {
                out.append(.sentRequest(req))
            }
            if allows(.done) {
                for item in people.joined where !marks.isCleared(id: item.entryID, revision: item.revision) {
                    out.append(.peopleJoined(item))
                }
            }
        }
        return out
    }

    /// Merged Tasks and People/Request entries that pass `filter` and `unreadOnly`, newest first.
    static func entries(_ tasks: [TaskSummary], people: InboxPeopleData, marks: InboxMarks,
                        filter: TaskListFilter, unreadOnly: Bool = false) -> [InboxEntry] {
        let taskEntries = rows(tasks, marks: marks, filter: filter, unreadOnly: unreadOnly).map(InboxEntry.task)
        let extraEntries = peopleEntries(people, marks: marks, filter: filter, unreadOnly: unreadOnly)
        return (taskEntries + extraEntries).sorted { a, b in
            if a.date != b.date { return a.date > b.date }
            return a.id < b.id
        }
    }

    /// `entries`, in order, grouped by calendar day.
    static func sections(_ entries: [InboxEntry], calendar: Calendar) -> [InboxSection] {
        var result: [InboxSection] = []
        for entry in entries {
            let day = calendar.startOfDay(for: entry.date)
            if result.last?.id == day { result[result.count - 1].entries.append(entry) }
            else { result.append(InboxSection(id: day, entries: [entry])) }
        }
        return result
    }

    /// Whether the Inbox tab shows its dot: any unread Task, pending incoming request, or pending invitation.
    static func hasUnread(_ tasks: [TaskSummary], people: InboxPeopleData, marks: InboxMarks) -> Bool {
        people.hasWaiting || hasUnread(tasks, marks: marks)
    }

    /// Empty state accounting for both Tasks and People/Request items.
    static func emptyState(_ tasks: [TaskSummary], people: InboxPeopleData, marks: InboxMarks,
                           filter: TaskListFilter) -> InboxEmptyState {
        if filter != defaultFilter {
            let hidden = entries(tasks, people: people, marks: marks, filter: defaultFilter).count
            if hidden > 0 { return .filtered(hidden: hidden) }
        }
        let arrivedTask = tasks.contains { !$0.isArchived && defaultFilter.matches($0, knownLabelIDs: []) }
        let arrivedPeople = !people.incoming.isEmpty || !people.invitations.isEmpty
            || people.sent.contains { $0.status != "withdrawn" } || !people.joined.isEmpty
        return (arrivedTask || arrivedPeople) ? .caughtUp : .nothingYet
    }

    /// Whether turning off `unreadOnly` would reveal read Tasks or read People/Request entries.
    static func hidesRead(_ tasks: [TaskSummary], people: InboxPeopleData, marks: InboxMarks,
                          filter: TaskListFilter, unreadOnly: Bool) -> Bool {
        unreadOnly && !entries(tasks, people: people, marks: marks, filter: filter).isEmpty
    }
}
