import SwiftUI
import CommaCore

/// The Inbox tab: Tasks that finished or need the member's review, pending invitations, incoming and sent Task
/// Requests, and People joined notices, merged chronologically by day as on the desktop. Read, unread and cleared
/// are this device's marks. Tapping the tab again pops back to the list or scrolls to the top.
struct InboxView: View {
    let store: CommaStore
    @Environment(InboxModel.self) private var inbox
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var filtersOpen = false
    @State private var confirmingClearAll = false
    @State private var undo: InboxUndo?
    @State private var renaming: TaskSummary?
    @State private var sharing: TaskSummary?
    @State private var invitation: PeopleCollaboration?
    @State private var selectedRequest: RequestRoute?
    @State private var directRequest: NSDictionary?

    private struct RequestRoute: Hashable, Identifiable {
        let id: String
        let incoming: Bool
    }

    var body: some View {
        let entries = inbox.entries(tasks: store.tasks)
        let sections = InboxProjection.sections(entries, calendar: .current)
        let taskRows = entries.compactMap { if case .task(let t) = $0 { return t }; return nil }
        let clearableExtras = entries.compactMap(\.clearableEntry)
        let actions = InboxActions(store: store, inbox: inbox) { undo = $0 }
        NavigationStack {
            ScrollViewReader { scroller in
                List {
                    // Day headers scroll with their rows: pinned plain-list headers have no surface of their own
                    // on iOS 26, so rows passing under one would show through it.
                    ForEach(sections) { section in
                        dayHeader(section.id).id(section.id)
                        ForEach(section.entries) { entry in
                            entryRow(entry, actions: actions)
                        }
                    }
                    footer
                }
                .listStyle(.plain)
                // Rows keep their own 44pt minimum, as on Home.
                .environment(\.defaultMinListRowHeight, 44)
                .scrollContentBackground(.hidden)
                .background(CommaTheme.bgPrimary)
                .animation(CommaMotion.settle(reduced: reduceMotion), value: inbox.filter)
                .animation(CommaMotion.settle(reduced: reduceMotion), value: inbox.unreadOnly)
                // Rows that arrive or leave by themselves (an archive, a refresh, Undo) settle rather than jump.
                .animation(CommaMotion.settle(reduced: reduceMotion), value: entries.map(\.id))
                // Centred in the page rather than placed as a row, so it stands where the rows would be.
                .overlay { if showsEmpty(entries) { empty } }
                .refreshable {
                    async let tasks: Void = store.refresh()
                    if let people = inbox.people {
                        async let refreshPeople: Void = people.refresh()
                        _ = await (tasks, refreshPeople)
                    } else {
                        await tasks
                    }
                }
                .task(whileShowing: .inbox, id: store.workspace?.id) {
                    await inbox.people?.refresh()
                }
                .task(whileShowing: .inbox, id: "\(store.workspace?.id ?? ""):\(store.pendingInboxRoute?.id ?? 0)") {
                    await openPendingInboxRoute()
                }
                .onChange(of: navigation.reselect[.inbox]) { _, _ in
                    if selectedRequest != nil {
                        selectedRequest = nil
                    } else if let first = sections.first?.id {
                        withAnimation(CommaMotion.spatialMove) { scroller.scrollTo(first, anchor: .top) }
                    }
                }
            }
            .pageTitle("Inbox")
            .toolbar { toolbar(tasks: taskRows, clearableExtras: clearableExtras, actions: actions) }
            .navigationDestination(item: $selectedRequest) { route in
                if let people = inbox.people, let raw = rawRequest(route, from: people) {
                    PhoneRequestDetail(model: people.requests, request: raw, incoming: route.incoming)
                }
            }
        }
        .sheet(isPresented: $filtersOpen) { filters }
        .sheet(item: $invitation) { item in
            if let people = inbox.people { InvitationSheet(store: store, model: people, item: item) }
        }
        .taskActionSheets(store: store, renaming: $renaming, sharing: $sharing)
        .inboxUndoToast($undo, perform: actions.undo)
    }

    private func rawRequest(_ route: RequestRoute, from people: PeopleModel) -> NSDictionary? {
        if route.incoming {
            return people.requests.rows("incoming").first { $0.string("id") == route.id }
                ?? people.requests.rows("received").first { $0.string("id") == route.id }
                ?? (directRequest?.string("id") == route.id ? directRequest : nil)
        }
        return people.requests.rows("sent").first { $0.string("id") == route.id }
    }

    private func openPendingInboxRoute() async {
        guard let pending = store.pendingInboxRoute, let workspace = store.workspace else { return }
        let people = inbox.sharedPeople(store: store, workspace: workspace)
        await people.refresh()
        guard !Task.isCancelled, store.workspace?.id == workspace.id else { return }
        switch pending.target {
        case .taskRequest(let id):
            let route = RequestRoute(id: id, incoming: true)
            directRequest = nil
            do {
                if rawRequest(route, from: people) == nil {
                    let request = try await people.requests.getIncoming(id)
                    guard !Task.isCancelled, store.workspace?.id == workspace.id,
                          store.pendingInboxRoute?.id == pending.id else { return }
                    directRequest = request
                }
                if rawRequest(route, from: people) != nil { selectedRequest = route }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, store.pendingInboxRoute?.id == pending.id else { return }
                store.showError(error.localizedDescription)
            }
        case .collaborationInvite(let id):
            if let collab = people.collaborations.first(where: { $0.id == id && $0.invited }) {
                invitation = collab
            }
        }
        store.consumePendingInboxRoute(id: pending.id)
    }

    @ViewBuilder private func entryRow(_ entry: InboxEntry, actions: InboxActions) -> some View {
        switch entry {
        case .task(let task):
            row(task, actions: actions)
        case .incomingRequest(let req):
            incomingRequestRow(req)
        case .collaborationInvite(let invite):
            collaborationInviteRow(invite)
        case .sentRequest(let req):
            sentRequestRow(req, actions: actions)
        case .peopleJoined(let joined):
            peopleJoinedRow(joined, actions: actions)
        }
    }

    private func row(_ task: TaskSummary, actions: InboxActions) -> some View {
        let unread = inbox.isUnread(task)
        return InboxRow(task: task, unread: unread, pinned: store.pinnedTaskIDs.contains(task.id)) { actions.open(task) }
            .inboxRowActions(task, unread: unread, actions: actions, rename: { renaming = task }, share: { sharing = task })
            .commaListRow(.task)
    }

    private func incomingRequestRow(_ req: InboxIncomingRequest) -> some View {
        let pendingRequest = inbox.people?.requests.rows("incoming").first { $0.string("id") == req.id }
        let request = pendingRequest ?? inbox.people?.requests.rows("received").first { $0.string("id") == req.id }
        let senderAvatar = request?.object("sender")?.object("avatar")
            ?? req.senderID.flatMap { inbox.people?.person($0)?.avatar }
        let pending = pendingRequest != nil
        let reply = request?.object("cft")?.object("reply")?.string("status")
        let needsAttention = pending || reply == "pending_review" || reply == "publish_uncertain"
        return Button {
            selectedRequest = RequestRoute(id: req.id, incoming: true)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                if needsAttention { AttentionDot().frame(width: 8) }
                PersonAvatar(store: store, name: req.senderName.isEmpty ? req.title : req.senderName, source: senderAvatar, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: req.title).font(.body).foregroundStyle(CommaTheme.textPrimary).lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !req.senderName.isEmpty {
                        Text("From \(req.senderName)").font(.footnote)
                            .foregroundStyle(CommaTheme.textTertiary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                compactAge(req.createdAt)
            }
            .padding(10).frame(minHeight: 44)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(TaskRowButtonStyle())
        .accessibilityLabel(needsAttention ? Text("Unread") + Text(verbatim: ", " + req.title) : Text(verbatim: req.title))
        .accessibilityIdentifier("inbox-request-" + req.id)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if pending {
                Button(role: .destructive) {
                    declineRequest(req.id)
                } label: {
                    Label("Decline", systemImage: "xmark")
                }
            }
        }
        .contextMenu {
            if pending {
                Button(role: .destructive) {
                    declineRequest(req.id)
                } label: {
                    Label { Text("Decline") } icon: { MenuIcon.destructive("icon-close") }
                }
            }
        }
        .commaListRow(.task)
    }

    private func collaborationInviteRow(_ invite: InboxCollaborationInvite) -> some View {
        let collab = inbox.people?.collaborations.first { $0.id == invite.id }
        let avatar = collab?.host?.object("avatar") ?? invite.hostID.flatMap { inbox.people?.person($0)?.avatar }
        return Button {
            if let collab { invitation = collab }
        } label: {
            HStack(alignment: .center, spacing: 10) {
                AttentionDot().frame(width: 8)
                PersonAvatar(store: store, name: invite.hostName, source: avatar, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: invite.title).font(.body).foregroundStyle(CommaTheme.textPrimary).lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text("\(invite.hostName) invited you to collaborate").font(.footnote)
                        .foregroundStyle(CommaTheme.textTertiary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                compactAge(invite.invitedAt)
            }
            .padding(10).frame(minHeight: 44)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(TaskRowButtonStyle())
        .accessibilityLabel(Text("Unread") + Text(verbatim: ", " + invite.title))
        .accessibilityIdentifier("inbox-invitation-" + invite.id)
        .commaListRow(.task)
    }

    private func sentRequestRow(_ req: InboxSentRequest, actions: InboxActions) -> some View {
        let taskBucket = req.taskStatus.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : TaskBucket(status: trimmed)
        }
        let bucket = requestBucket(req.status, task: taskBucket)
        let quiet = !["pending", "accepted"].contains(req.status)
        let clearEntry = InboxClearedEntry(id: req.entryID, revision: req.revision)
        return Button {
            selectedRequest = RequestRoute(id: req.id, incoming: false)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                sentRequestIcon(status: req.status, bucket: bucket, quiet: quiet)
                    .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: req.title).font(.body).foregroundStyle(CommaTheme.textPrimary).lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !req.recipientName.isEmpty {
                        Text("To \(req.recipientName)").font(.footnote)
                            .foregroundStyle(CommaTheme.textTertiary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if req.status == "declined" {
                    Text("Declined").font(.footnote).foregroundStyle(CommaTheme.textTertiary)
                } else if req.status == "expired" {
                    Text("Expired").font(.footnote).foregroundStyle(CommaTheme.textTertiary)
                } else {
                    compactAge(req.updatedAt)
                }
            }
            .padding(10).frame(minHeight: 44)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(TaskRowButtonStyle())
        .accessibilityIdentifier("inbox-sent-request-" + req.id)
        .swipeActions(edge: .trailing, allowsFullSwipe: !req.isPending) {
            if req.isPending {
                Button(role: .destructive) {
                    withdrawRequest(req.id)
                } label: {
                    Label("Withdraw request", systemImage: "xmark")
                }
            } else {
                ClearSwipe { actions.clear([], entries: [clearEntry]) }
            }
        }
        .contextMenu {
            if req.isPending {
                Button(role: .destructive) {
                    withdrawRequest(req.id)
                } label: {
                    Label { Text("Withdraw request") } icon: { MenuIcon.destructive("icon-close") }
                }
            } else {
                Button {
                    actions.clear([], entries: [clearEntry])
                } label: {
                    Label("Clear", image: "inbox-clear")
                }
            }
        }
        .commaListRow(.task)
    }

    @ViewBuilder private func sentRequestIcon(status: String, bucket: TaskBucket?, quiet: Bool) -> some View {
        if status == "accepted", let bucket {
            TaskStatusIcon(bucket: bucket, size: 18)
        } else {
            Image(bucket?.iconName ?? TaskBucket.neutralIconName)
                .renderingMode(.template).resizable().interpolation(.high)
                .frame(width: 18, height: 18)
                .foregroundStyle(status == "pending" ? TaskBucket.needsReview.tint : (quiet ? CommaTheme.sidebarIcon : (bucket?.tint ?? CommaTheme.sidebarIcon)))
                .accessibilityHidden(true)
        }
    }

    private func peopleJoinedRow(_ joined: InboxPeopleJoined, actions: InboxActions) -> some View {
        let avatar = inbox.people?.requests.rows("grants")
            .first { $0.string("id") == joined.id }?.object("grantee")?.object("avatar")
            ?? inbox.people?.person(joined.granteeID)?.avatar
        let clearEntry = InboxClearedEntry(id: joined.entryID, revision: joined.revision)
        return Button {
            navigation.peoplePath = [joined.granteeID]
            navigation.tab = .people
        } label: {
            HStack(alignment: .center, spacing: 10) {
                PersonAvatar(store: store, name: joined.granteeName, source: avatar, size: 28)
                Text("\(joined.granteeName) joined your People")
                    .font(.body).foregroundStyle(CommaTheme.textPrimary).lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                compactAge(joined.acceptedAt)
            }
            .padding(10).frame(minHeight: 44)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(TaskRowButtonStyle())
        .accessibilityIdentifier("inbox-joined-" + joined.id)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            ClearSwipe { actions.clear([], entries: [clearEntry]) }
        }
        .contextMenu {
            Button {
                actions.clear([], entries: [clearEntry])
            } label: {
                Label("Clear", image: "inbox-clear")
            }
        }
        .commaListRow(.task)
    }

    private func compactAge(_ date: Date) -> some View {
        TimelineView(.everyMinute) { context in
            Text(InboxRow.age(of: date, now: context.date))
                .font(.footnote.monospacedDigit()).foregroundStyle(CommaTheme.textTertiary)
        }
    }

    private func declineRequest(_ id: String) {
        guard let people = inbox.people else { return }
        Task { _ = await people.scope.perform("taskRequests.decline", ["request": id]) }
    }

    private func withdrawRequest(_ id: String) {
        guard let people = inbox.people else { return }
        Task { _ = await people.scope.perform("taskRequests.withdraw", ["request": id], workspaceParameter: false) }
    }

    /// Today, Yesterday, then the date; the year only when it is not this year's.
    private func dayHeader(_ day: Date) -> some View {
        let calendar = Calendar.current
        let title = calendar.isDateInToday(day) ? String(localized: "Today")
            : calendar.isDateInYesterday(day) ? String(localized: "Yesterday")
            : calendar.isDate(day, equalTo: .now, toGranularity: .year)
                ? day.formatted(.dateTime.month(.abbreviated).day())
                : day.formatted(.dateTime.month(.abbreviated).day().year())
        // 16 + 8 around the 20pt line fills the 44pt row minimum, so the header sits where its padding puts it.
        return Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(CommaTheme.textQuaternary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .commaListRow()
    }

    /// While more Tasks exist it reads the next page; a page can hold no Inbox rows, so it keeps reading for
    /// as long as it shows on the Inbox on screen.
    @ViewBuilder private var footer: some View {
        if let requests = inbox.people?.requests, requests.hasMoreIncoming {
            Button("Load more requests") {
                Task {
                    await requests.moreIncoming()
                    if let error = requests.scope.error { store.showError(error) }
                }
            }
            .disabled(requests.scope.busy)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .commaListRow()
        }
        if isLoading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
                .task(whileShowing: .inbox, id: store.tasks.count) {
                    if store.hasMoreTasks { await store.loadMoreTasks() }
                }
                .commaListRow()
        }
    }

    private var isLoading: Bool { store.hasMoreTasks || !store.tasksLoaded }

    private func showsEmpty(_ entries: [InboxEntry]) -> Bool { entries.isEmpty && !isLoading && inbox.people?.requests.hasMoreIncoming != true }

    /// Why there are no rows, and the way out: a list that could not be read says so, with the way to read it again.
    @ViewBuilder private var empty: some View {
        if store.taskListFailed, store.tasks.isEmpty {
            TaskListFailedState(store: store).transition(.opacity)
        } else {
            emptyInbox
        }
    }

    private var emptyInbox: some View {
        InboxEmptyView(state: inbox.emptyState(tasks: store.tasks), hidesRead: inbox.hidesRead(tasks: store.tasks),
                       notifications: store.taskNotifications,
                       clearFilters: { withAnimation(CommaMotion.settle(reduced: reduceMotion)) { inbox.clearFilters() } })
            .transition(.opacity)
    }

    /// The filter with how many filters differ from the default Inbox, and the actions on every row shown.
    @ToolbarContentBuilder
    private func toolbar(tasks: [TaskSummary], clearableExtras: [InboxClearedEntry],
                         actions: InboxActions) -> some ToolbarContent {
        let readTasks = tasks.filter { !inbox.isUnread($0) }
        let hasClearableRead = !readTasks.isEmpty || !clearableExtras.isEmpty
        let hasClearableAll = !tasks.isEmpty || !clearableExtras.isEmpty
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { filtersOpen = true } label: {
                HStack(spacing: 4) {
                    CentralIcon("icon-filter")
                    if inbox.appliedCount > 0 { Text(inbox.appliedCount, format: .number).font(.body.monospacedDigit()) }
                }
                .foregroundStyle(CommaTheme.textPrimary)
            }
            .accessibilityLabel("Filters")
            .accessibilityValue(inbox.appliedCount > 0 ? Text("\(inbox.appliedCount) applied") : Text(verbatim: ""))
            .accessibilityIdentifier("openInboxFilters")
            Menu {
                Button { inbox.markRead(tasks) } label: { Label("Mark all as read", image: "inbox-mark-unread") }
                    .disabled(readTasks.count == tasks.count)
                Button { actions.clear(readTasks, entries: clearableExtras) } label: { Label("Clear read", image: "inbox-clear") }
                    .disabled(!hasClearableRead)
                Button(role: .destructive) { confirmingClearAll = true } label: {
                    Label { Text("Clear all") } icon: { MenuIcon.destructive("inbox-clear", enabled: hasClearableAll) }
                }
                .disabled(!hasClearableAll)
            } label: {
                CentralIcon("inbox-actions").foregroundStyle(CommaTheme.textPrimary)
            }
            .accessibilityLabel("Inbox actions")
            .accessibilityIdentifier("inboxActions")
            // Anchored to the button that asked, so its popover points at it rather than at the page.
            .confirmationDialog("Clear all notifications?", isPresented: $confirmingClearAll, titleVisibility: .visible) {
                Button("Clear all", role: .destructive) { actions.clear(tasks, entries: clearableExtras) }
            } message: {
                Text("They come back when their tasks update.")
            }
        }
        .verticalBarPreferred()
    }

    /// Status, Loops and Platform, with Unread only above them. Changes apply to the list behind as they are made.
    private var filters: some View {
        @Bindable var inbox = inbox
        return TaskFilterSheet(filter: $inbox.filter, fields: [.status, .schedule, .platform],
                               tasks: inbox.listed(tasks: store.tasks), labelCatalog: nil) {
            // Drawn like the sheet's option rows: the checkbox, the glyph, then the name.
            Button { inbox.unreadOnly.toggle() } label: {
                HStack(spacing: 0) {
                    FilterCheckbox(on: inbox.unreadOnly)
                    CentralIcon("inbox-mark-unread", size: 18, relativeTo: .body)
                        .foregroundStyle(CommaTheme.textSecondary).padding(.leading, 12)
                    Text("Unread only").font(.body).foregroundStyle(CommaTheme.textPrimary)
                        .multilineTextAlignment(.leading).padding(.leading, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .surfaceRowFrame(vertical: 6)
            }
            .buttonStyle(SurfaceRowButtonStyle())
            .sensoryFeedback(.selection, trigger: inbox.unreadOnly)
            .accessibilityAddTraits(inbox.unreadOnly ? .isSelected : [])
            .accessibilityIdentifier("inboxUnreadOnly")
        }
    }
}
