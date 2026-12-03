import SwiftUI
import Observation
import CommaCore

/// The Inbox on this device for the signed-in account: the read, unread and cleared marks (the core's `marks`), the
/// filter, Unread only, and the active workspace's People/Request items (`taskRequests` and `collaborations`).
/// `providingInbox(store:)` owns it for the shell; the Inbox tab and the tab bar's unread dot read it from the
/// environment.
@MainActor @Observable
final class InboxModel {
    private(set) var marks = InboxMarks()
    private(set) var people: PeopleModel?
    var filter = InboxProjection.defaultFilter
    var unreadOnly = false
    @ObservationIgnored private var core: (any CoreAPI)?
    @ObservationIgnored private var watching: [Task<Void, Never>] = []
    @ObservationIgnored private var account: String?

    /// Follows `store`'s account's marks, with the default filter.
    func load(account next: String?, store: CommaStore) {
        guard next != account else { return }
        account = next
        for task in watching { task.cancel() }
        watching = []
        marks = InboxMarks()
        people = nil
        clearFilters()
        guard next != nil else { core = nil; return }
        core = store.core
        for kind in ["taskReviewSeen", "inboxUnread", "inboxDeleted"] {
            let updates = store.core.subscribe(["topic": "marks", "kind": kind]) { value -> [String: Double] in
                var out: [String: Double] = [:]
                for case let (id as String, revision as NSNumber) in ((value as? NSDictionary)?.object("marks") ?? [:]) {
                    out[id] = revision.doubleValue
                }
                return out
            }
            watching.append(Task { [weak self] in
                for await value in updates {
                    guard let self, case .value(let read) = value else { continue }
                    switch kind {
                    case "taskReviewSeen": if self.marks.seen != read { self.marks.seen = read }
                    case "inboxUnread": if self.marks.unread != read { self.marks.unread = read }
                    default: if self.marks.cleared != read { self.marks.cleared = read }
                    }
                }
            })
        }
    }

    /// Returns the shared `PeopleModel` for `workspace`, creating one if needed, so `InboxView`, the tab bar's
    /// unread dot and `PeopleTabView` share a single subscription to `taskRequests` and `collaborations`.
    func sharedPeople(store: CommaStore, workspace: Workspace) -> PeopleModel {
        if let current = people, current.workspace.id == workspace.id, current.scope.current {
            return current
        }
        let created = PeopleModel(store: store, workspace: workspace)
        people = created
        return created
    }

    /// Follows `taskRequests` and `collaborations` for the active workspace so both the Inbox tab and the tab bar's
    /// unread dot stay current across all tabs.
    func followPeople(store: CommaStore) async {
        guard let workspace = store.workspace else { people = nil; return }
        await sharedPeople(store: store, workspace: workspace).follow()
    }

    // MARK: Reading

    /// Snapshot of waiting invitations, incoming/sent Task Requests and joined People for projection.
    var peopleData: InboxPeopleData {
        guard let people else { return .empty }
        let reviewable = people.requests.rows("incoming") + people.requests.rows("received").filter {
            guard $0.string("status") != "pending",
                  let status = $0.object("cft")?.object("reply")?.string("status") else { return false }
            return status == "pending_review" || status == "publishing" || status == "publish_uncertain"
        }
        let incoming: [InboxIncomingRequest] = reviewable.compactMap { raw in
            guard let id = raw.string("id"), !id.isEmpty else { return nil }
            let sender = raw.object("sender")
            let senderName = raw.object("cft")?.string("org_name") ?? sender?.string("name") ?? sender?.string("email") ?? ""
            let title = raw.text("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
            return InboxIncomingRequest(
                id: id,
                title: (title?.isEmpty == false ? title! : String(localized: "Task request")),
                senderID: sender?.string("id"),
                senderName: senderName,
                createdAt: Date(timeIntervalSince1970: raw.double("created_at") ?? 0)
            )
        }
        let invitations: [InboxCollaborationInvite] = people.collaborations.filter(\.invited).map { item in
            InboxCollaborationInvite(
                id: item.id,
                title: item.title,
                hostID: item.hostID,
                hostName: item.hostName,
                invitedAt: item.invitedAt ?? Date(timeIntervalSince1970: 0)
            )
        }
        let sent: [InboxSentRequest] = people.requests.rows("sent").compactMap { raw in
            guard let id = raw.string("id"), !id.isEmpty else { return nil }
            let status = raw.string("status") ?? "pending"
            guard status != "withdrawn" else { return nil }
            let workspace = raw.object("workspace")
            let owner = workspace?.object("owner")
            let recipient = owner?.string("name") ?? owner?.string("email") ?? workspace?.string("name") ?? ""
            let title = raw.text("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let at = raw.double("task_updated_at") ?? raw.double("decided_at") ?? raw.double("created_at") ?? 0
            return InboxSentRequest(
                id: id,
                title: (title?.isEmpty == false ? title! : String(localized: "Task request")),
                recipientName: recipient,
                status: status,
                taskStatus: raw.string("task_status"),
                updatedAt: Date(timeIntervalSince1970: at)
            )
        }
        let joined: [InboxPeopleJoined] = people.requests.rows("grants").compactMap { raw in
            guard raw.string("status") == "active",
                  raw.bool("from_invite"),
                  let id = raw.string("id"), !id.isEmpty,
                  let grantee = raw.object("grantee"),
                  let granteeID = grantee.string("id"), !granteeID.isEmpty,
                  let acceptedAt = raw.double("accepted_at") else { return nil }
            let name = grantee.string("name") ?? grantee.string("email") ?? ""
            guard !name.isEmpty else { return nil }
            return InboxPeopleJoined(
                id: id,
                granteeID: granteeID,
                granteeName: name,
                acceptedAt: Date(timeIntervalSince1970: acceptedAt)
            )
        }
        return InboxPeopleData(incoming: incoming, invitations: invitations, sent: sent, joined: joined)
    }

    /// The Task rows the filter and Unread only let through, newest first.
    func rows(tasks: [TaskSummary]) -> [TaskSummary] {
        InboxProjection.rows(tasks, marks: marks, filter: filter, unreadOnly: unreadOnly)
    }

    /// Merged Tasks and People/Request entries, newest first.
    func entries(tasks: [TaskSummary]) -> [InboxEntry] {
        InboxProjection.entries(tasks, people: peopleData, marks: marks, filter: filter, unreadOnly: unreadOnly)
    }

    /// The rows before any filter, which the filter sheet counts.
    func listed(tasks: [TaskSummary]) -> [TaskSummary] { InboxProjection.listed(tasks, marks: marks) }

    /// The tab bar's dot: an unread Task, pending incoming request, or pending collaboration invitation waits.
    func hasUnread(tasks: [TaskSummary]) -> Bool {
        InboxProjection.hasUnread(tasks, people: peopleData, marks: marks)
    }

    func isUnread(_ task: TaskSummary) -> Bool { marks.isUnread(task) }

    func emptyState(tasks: [TaskSummary]) -> InboxEmptyState {
        InboxProjection.emptyState(tasks, people: peopleData, marks: marks, filter: filter)
    }

    /// Unread only is what empties the list: the filter alone would show read rows.
    func hidesRead(tasks: [TaskSummary]) -> Bool {
        InboxProjection.hidesRead(tasks, people: peopleData, marks: marks, filter: filter, unreadOnly: unreadOnly)
    }

    /// How many filters differ from the default Inbox, shown on the filter button.
    var appliedCount: Int {
        [filter.statuses != InboxProjection.defaultFilter.statuses, filter.schedules != nil, filter.origins != nil, unreadOnly]
            .filter { $0 }.count
    }

    func clearFilters() {
        filter = InboxProjection.defaultFilter
        unreadOnly = false
    }

    // MARK: Changes

    /// The member is viewing the Task at its current revision.
    func markSeen(_ task: TaskSummary) { mark("taskReviewSeen", [task]) }

    /// Clears the dot without opening the rows: drops their unread marks and records them as seen.
    func markRead(_ tasks: [TaskSummary]) {
        unmark("inboxUnread", tasks)
        mark("taskReviewSeen", tasks)
    }

    /// Keeps the dot on these rows until they are read.
    func markUnread(_ tasks: [TaskSummary]) { mark("inboxUnread", tasks) }

    /// Hides Task rows until they update again. Nothing on the server changes.
    func clear(_ tasks: [TaskSummary]) { mark("inboxDeleted", tasks) }

    /// Shows Task rows `clear` hid, for Undo.
    func undoClear(_ tasks: [TaskSummary]) { unmark("inboxDeleted", tasks) }

    /// Hides non-task entries (`task-request-sent:<id>`, `people-joined:<grantId>`) until they update again.
    func clearEntries(_ entries: [InboxClearedEntry]) {
        guard let core, !entries.isEmpty else { return }
        for entry in entries {
            if (marks.cleared[entry.id] ?? -.infinity) < entry.revision {
                marks.cleared[entry.id] = entry.revision
            }
        }
        let payload = entries.map { [$0.id, $0.revision] as [Any] }
        Task { _ = try? await core.call("marks.mark", ["kind": "inboxDeleted", "entries": payload]) }
    }

    /// Shows non-task entries `clearEntries` hid, for Undo.
    func undoClearEntries(_ entries: [InboxClearedEntry]) {
        guard let core, !entries.isEmpty else { return }
        for entry in entries { marks.cleared.removeValue(forKey: entry.id) }
        let ids = entries.map(\.id)
        Task { _ = try? await core.call("marks.unmark", ["kind": "inboxDeleted", "ids": ids]) }
    }

    private func mark(_ kind: String, _ tasks: [TaskSummary]) {
        guard let core, !tasks.isEmpty else { return }
        let entries = tasks.map { [$0.id, InboxMarks.revision(of: $0)] as [Any] }
        Task { _ = try? await core.call("marks.mark", ["kind": kind, "entries": entries]) }
    }

    private func unmark(_ kind: String, _ tasks: [TaskSummary]) {
        guard let core, !tasks.isEmpty else { return }
        let ids = tasks.map(\.id)
        Task { _ = try? await core.call("marks.unmark", ["kind": kind, "ids": ids]) }
    }
}

extension View {
    /// Gives the tabs and the tab bar one `InboxModel`, kept on the signed-in account's Workspace. Viewing a
    /// Task, from any tab or a notification, reads it. Apply once inside the app card, beside `AppNavigation`.
    func providingInbox(store: CommaStore) -> some View { modifier(InboxProvider(store: store)) }
}

private struct InboxProvider: ViewModifier {
    let store: CommaStore
    @State private var inbox = InboxModel()

    /// The open Task and its revision: opening another Task or a newer revision records it as seen.
    private struct Viewing: Equatable {
        let id: String
        let revision: Double?
    }

    private struct PeopleKey: Equatable {
        let account: String?
        let workspace: String?
        let boundary: Int
    }

    func body(content: Content) -> some View {
        let open = store.task?.summary
        content
            .environment(inbox)
            .onChange(of: store.session?.user.id, initial: true) { _, account in inbox.load(account: account, store: store) }
            .task(id: PeopleKey(account: store.session?.user.id, workspace: store.workspace?.id, boundary: store.boundaryToken)) {
                await inbox.followPeople(store: store)
            }
            .onChange(of: open.map { Viewing(id: $0.id, revision: $0.updatedAt) }, initial: true) { _, _ in
                if let open { inbox.markSeen(open) }
            }
    }
}
