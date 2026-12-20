import SwiftUI
import CommaCore

/// The Inbox tab: non-archived Tasks, pending invitations, incoming and sent Task Requests, People joined notices
/// and the Router chat's threads, merged chronologically by day in All, or split into Tasks and Threads. Read, unread and cleared are this device's marks.
/// Tapping the tab again pops back to the list or scrolls to the top.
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
    @Namespace private var categorySelection

    private struct RequestRoute: Hashable, Identifiable {
        let id: String
        let incoming: Bool
    }

    var body: some View {
        let entries = inbox.entries(tasks: store.tasks)
        let taskRows = entries.compactMap { if case .task(let t) = $0 { return t }; return nil }
        let clearableExtras = entries.compactMap(\.clearableEntry)
        let actions = InboxActions(store: store, inbox: inbox) { undo = $0 }
        NavigationStack {
            Group {
                switch inbox.category {
                case .all, .tasks: feedList(inbox.feed(tasks: store.tasks, category: inbox.category), actions: actions)
                case .threads:
                    InboxThreadsList(store: store, threads: inbox.threads) { thread in
                        inbox.openThread = inbox.threads.route(thread.rootMessageID)
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { categoryBar }
            .pageTitle("Inbox")
            .toolbar {
                if inbox.category == .threads {
                    threadsToolbar
                } else {
                    toolbar(tasks: taskRows, clearableExtras: clearableExtras, actions: actions)
                }
            }
            .navigationDestination(item: $selectedRequest) { route in
                if let people = inbox.people, let raw = rawRequest(route, from: people) {
                    PhoneRequestDetail(model: people.requests, request: raw, incoming: route.incoming)
                }
            }
            .navigationDestination(item: Bindable(inbox).openThread) { route in
                RouterThreadView(store: store, route: route) {
                    inbox.openThread = nil
                    store.showThreadInChat(route, navigation: navigation)
                }
                // Another thread in its place is a new page, with its own model and watch.
                .id(route)
            }
        }
        // A request or invitation opened from a notification is in All and Tasks: Threads gives way to All.
        .onChange(of: store.pendingInboxRoute?.id, initial: true) { _, id in
            guard id != nil else { return }
            inbox.openThread = nil
            if inbox.category == .threads { inbox.category = .all }
        }
        // Threads: tapping the tab again closes the thread open over the list. All and Tasks answer it in their list.
        .onChange(of: navigation.reselect[.inbox]) { _, _ in
            if inbox.category == .threads { inbox.openThread = nil }
        }
        .sheet(isPresented: $filtersOpen) { filters }
        .sheet(item: $invitation) { item in
            if let people = inbox.people { InvitationSheet(store: store, model: people, item: item) }
        }
        .taskActionSheets(store: store, renaming: $renaming, sharing: $sharing)
        .inboxUndoToast($undo, perform: actions.undo)
    }

    /// All or Tasks: Tasks, invitations, requests and joins, with the Router threads in All, by day.
    private func feedList(_ items: [InboxFeedItem], actions: InboxActions) -> some View {
        let sections = InboxFeedItem.days(items, calendar: .current)
        return ScrollViewReader { scroller in
            List {
                // Day headers scroll with their rows: pinned plain-list headers have no surface of their own
                // on iOS 26, so rows passing under one would show through it.
                ForEach(sections) { section in
                    InboxDayHeader(day: section.id).id(section.id)
                    let ruled = InboxRowRule.shown(unread: section.items.map(isUnread))
                    ForEach(Array(zip(section.items, ruled)), id: \.0.id) { item, ruled in
                        Group {
                            switch item {
                            case .entry(let entry): entryRow(entry, actions: actions)
                            case .thread(let thread):
                                InboxThreadListRow(thread: thread, threads: inbox.threads) {
                                    inbox.openThread = inbox.threads.route(thread.rootMessageID)
                                }
                            }
                        }
                        .inboxRowRule(ruled)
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
            .animation(CommaMotion.settle(reduced: reduceMotion), value: items.map(\.id))
            // Centred in the page rather than placed as a row, so it stands where the rows would be.
            .overlay { if showsEmpty(items) { empty } }
            .refreshable {
                async let tasks: Void = store.refresh()
                async let threads: Void = inbox.category == .all ? inbox.threads.refresh() : ()
                if let people = inbox.people {
                    async let refreshPeople: Void = people.refresh()
                    _ = await (tasks, threads, refreshPeople)
                } else {
                    _ = await (tasks, threads)
                }
            }
            .task(whileShowing: .inbox, id: store.workspace?.id) {
                await inbox.people?.refresh()
            }
            .task(whileShowing: .inbox, id: "\(store.workspace?.id ?? ""):\(store.pendingInboxRoute?.id ?? 0)") {
                await openPendingInboxRoute()
            }
            .onChange(of: navigation.reselect[.inbox]) { _, _ in
                switch InboxReselect(requestOpen: selectedRequest != nil, threadOpen: inbox.openThread != nil) {
                case .closeRequest: selectedRequest = nil
                case .closeThread: inbox.openThread = nil
                case .scrollToTop:
                    if let first = sections.first?.id {
                        withAnimation(CommaMotion.spatialMove) { scroller.scrollTo(first, anchor: .top) }
                    }
                }
            }
        }
    }

    // MARK: Categories

    /// All, Tasks and Threads on pills under the title, the list shown on a filled one; then Unread only and the
    /// filter. A pill shows a dot while its list holds something unread the list shown leaves out.
    private var categoryBar: some View {
        HStack(spacing: 6) {
            // With Router chat threads off there is one list: no pills, only Unread only and the filter.
            if store.router.routerThreadsEnabled {
                categoryButton(.all, title: Text("All"), id: "inboxCategoryAll")
                categoryButton(.tasks, title: Text("Tasks"), id: "inboxCategoryTasks")
                categoryButton(.threads, title: Text("Threads"), id: "inboxCategoryThreads")
            }
            Spacer(minLength: 8)
            unreadOnlyButton
            // Threads have no filter; its place stays so Unread only does not move.
            filterButton
                .opacity(inbox.category == .threads ? 0 : 1)
                .disabled(inbox.category == .threads)
                .accessibilityHidden(inbox.category == .threads)
        }
        // The pills start where the rows' avatars and the day headers do.
        .padding(.horizontal, 16)
        .background(CommaTheme.bgPrimary)
        .animation(CommaMotion.spatialMove, value: inbox.category)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inboxCategories")
    }

    /// Whether `category`'s pill shows its dot: Tasks and Threads each point at the other's unread rows; All holds
    /// every row, so no pill points away from it.
    private func showsDot(_ category: InboxModel.Category) -> Bool {
        guard inbox.category != .all, category != inbox.category else { return false }
        switch category {
        case .all: return false
        case .tasks: return inbox.hasUnread(tasks: store.tasks)
        case .threads: return inbox.threadsUnread
        }
    }

    private func categoryButton(_ category: InboxModel.Category, title: Text, id: String) -> some View {
        let selected = inbox.category == category
        let dot = showsDot(category)
        return Button {
            inbox.category = category
        } label: {
            HStack(spacing: 6) {
                title.font(.subheadline.weight(.medium)).lineLimit(1)
                    .foregroundStyle(selected ? CommaTheme.textPrimary : CommaTheme.textSecondary)
                if dot { AttentionDot() }
            }
            .padding(.horizontal, 14).frame(minHeight: 32)
            .background {
                if selected {
                    Capsule().fill(CommaTheme.bgTertiary).matchedGeometryEffect(id: "category", in: categorySelection)
                } else {
                    Capsule().strokeBorder(CommaTheme.borderPrimary, lineWidth: 1)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(scale: 0.97))
        .sensoryFeedback(.selection, trigger: selected)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(dot ? Text("Unread") : Text(verbatim: ""))
        .accessibilityIdentifier(id)
    }

    /// Unread only, for every list; on, it sits on a filled circle like the pill shown.
    private var unreadOnlyButton: some View {
        let on = inbox.unreadOnly
        return Button {
            withAnimation(CommaMotion.settle(reduced: reduceMotion)) { inbox.unreadOnly.toggle() }
        } label: {
            CentralIcon("inbox-mark-unread")
                .foregroundStyle(on ? CommaTheme.textPrimary : CommaTheme.textSecondary)
                .frame(width: 36, height: 36)
                .background { if on { Circle().fill(CommaTheme.bgTertiary) } }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(scale: 0.94))
        .sensoryFeedback(.selection, trigger: on)
        .accessibilityLabel("Unread only")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("inboxUnreadToggle")
    }

    /// The filter, with how many filters differ from the default Inbox.
    private var filterButton: some View {
        let count = inbox.appliedCount
        return Button { filtersOpen = true } label: {
            HStack(spacing: 4) {
                CentralIcon("icon-filter")
                if count > 0 { Text(count, format: .number).font(.subheadline.weight(.medium).monospacedDigit()) }
            }
            .foregroundStyle(count > 0 ? CommaTheme.textPrimary : CommaTheme.textSecondary)
            .padding(.horizontal, count > 0 ? 10 : 0)
            .frame(minWidth: 36, minHeight: 36)
            .background { if count > 0 { Capsule().fill(CommaTheme.bgTertiary) } }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(scale: 0.94))
        .accessibilityLabel("Filters")
        .accessibilityValue(count > 0 ? Text("\(count) applied") : Text(verbatim: ""))
        .accessibilityIdentifier("openInboxFilters")
    }

    /// Threads: Mark All as Read.
    @ToolbarContentBuilder private var threadsToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { inbox.threads.markAllRead() } label: { Label("Mark all as read", image: "inbox-mark-unread") }
                    .disabled(!inbox.threads.hasUnread)
            } label: {
                CentralIcon("inbox-actions").foregroundStyle(CommaTheme.textPrimary)
            }
            .accessibilityLabel("Thread actions")
            .accessibilityIdentifier("inboxThreadActions")
        }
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
        let context = InboxRowContext.of(task, selfID: store.session?.user.id) { inbox.people?.face($0)?.name }
        let user = store.session?.user
        return InboxRow(task: task, unread: unread, pinned: store.pinnedTaskIDs.contains(task.id), context: context,
                        store: store, own: (user?.id, user?.name ?? user?.email), face: { inbox.people?.face($0) }) {
            actions.open(task)
        }
            .inboxRowActions(task, unread: unread, actions: actions, rename: { renaming = task }, share: { sharing = task })
            .commaListRow(.inbox)
    }

    private func isUnread(_ item: InboxFeedItem) -> Bool {
        item.isUnread(task: inbox.isUnread, incoming: incomingNeedsAttention)
    }

    /// An incoming request waits on the member while it is pending, or while its reply waits for review or may not
    /// have been published.
    private func incomingNeedsAttention(_ req: InboxIncomingRequest) -> Bool {
        let requests = inbox.people?.requests
        if requests?.rows("incoming").contains(where: { $0.string("id") == req.id }) == true { return true }
        let reply = requests?.rows("received").first { $0.string("id") == req.id }?
            .object("cft")?.object("reply")?.string("status")
        return reply == "pending_review" || reply == "publish_uncertain"
    }

    private func incomingRequestRow(_ req: InboxIncomingRequest) -> some View {
        let pendingRequest = inbox.people?.requests.rows("incoming").first { $0.string("id") == req.id }
        let request = pendingRequest ?? inbox.people?.requests.rows("received").first { $0.string("id") == req.id }
        let senderAvatar = request?.object("sender")?.object("avatar")
            ?? req.senderID.flatMap { inbox.people?.person($0)?.avatar }
        let pending = pendingRequest != nil
        let needsAttention = incomingNeedsAttention(req)
        return Button {
            selectedRequest = RequestRoute(id: req.id, incoming: true)
        } label: {
            InboxItemLabel(item: InboxItem(
                avatar: .person(name: req.senderName.isEmpty ? req.title : req.senderName, source: senderAvatar),
                badge: .request(settled: false), unread: needsAttention, title: req.title,
                subtitle: req.senderName.isEmpty ? nil : String(localized: "From \(req.senderName)"), date: req.createdAt),
                store: store)
        }
        .buttonStyle(InboxRowButtonStyle(unread: needsAttention))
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
        .commaListRow(.inbox)
    }

    private func collaborationInviteRow(_ invite: InboxCollaborationInvite) -> some View {
        let collab = inbox.people?.collaborations.first { $0.id == invite.id }
        let avatar = collab?.host?.object("avatar") ?? invite.hostID.flatMap { inbox.people?.person($0)?.avatar }
        return Button {
            if let collab { invitation = collab }
        } label: {
            InboxItemLabel(item: InboxItem(
                avatar: .person(name: invite.hostName, source: avatar), badge: .together, unread: true,
                title: invite.title, subtitle: String(localized: "\(invite.hostName) invited you to collaborate"),
                date: invite.invitedAt),
                store: store)
        }
        .buttonStyle(InboxRowButtonStyle(unread: true))
        .accessibilityLabel(Text("Unread") + Text(verbatim: ", " + invite.title))
        .accessibilityIdentifier("inbox-invitation-" + invite.id)
        .commaListRow(.inbox)
    }

    private func sentRequestRow(_ req: InboxSentRequest, actions: InboxActions) -> some View {
        let taskBucket = req.taskStatus.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : TaskBucket(status: trimmed)
        }
        // Settled without a Task: declined or expired.
        let quiet = req.status == "declined" || req.status == "expired"
        let clearEntry = InboxClearedEntry(id: req.entryID, revision: req.revision)
        return Button {
            selectedRequest = RequestRoute(id: req.id, incoming: false)
        } label: {
            InboxItemLabel(item: InboxItem(
                avatar: .person(name: req.recipientName, source: nil),
                badge: req.status == "accepted" && taskBucket != nil ? .status(taskBucket!) : .request(settled: quiet),
                unread: false, title: req.title,
                subtitle: req.status == "declined" ? String(localized: "Declined")
                    : req.status == "expired" ? String(localized: "Expired")
                    : req.recipientName.isEmpty ? nil : String(localized: "To \(req.recipientName)"),
                date: req.updatedAt),
                store: store)
        }
        .buttonStyle(InboxRowButtonStyle(unread: false))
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
        .commaListRow(.inbox)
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
            InboxItemLabel(item: InboxItem(
                avatar: .person(name: joined.granteeName, source: avatar), badge: .joined, unread: false,
                title: String(localized: "\(joined.granteeName) joined your People"), date: joined.acceptedAt),
                store: store)
        }
        .buttonStyle(InboxRowButtonStyle(unread: false))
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
        .commaListRow(.inbox)
    }

    private func declineRequest(_ id: String) {
        guard let people = inbox.people else { return }
        Task { _ = await people.scope.perform("taskRequests.decline", ["request": id]) }
    }

    private func withdrawRequest(_ id: String) {
        guard let people = inbox.people else { return }
        Task { _ = await people.scope.perform("taskRequests.withdraw", ["request": id]) }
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
        if isLoading || threadsHaveMore || inbox.allThreadsLoading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
                .task(whileShowing: .inbox, id: store.tasks.count) {
                    if store.hasMoreTasks { await store.loadMoreTasks() }
                }
                // All reads the threads' next page beside the Tasks'.
                .task(whileShowing: .inbox, id: inbox.threads.list.items.count) {
                    if threadsHaveMore { inbox.threads.loadMore() }
                }
                .commaListRow()
        }
    }

    private var threadsHaveMore: Bool { inbox.allThreadsHaveMore }

    private var isLoading: Bool { store.hasMoreTasks || !store.tasksLoaded }

    private func showsEmpty(_ items: [InboxFeedItem]) -> Bool {
        items.isEmpty && !isLoading && !threadsHaveMore && !inbox.allThreadsLoading && inbox.people?.requests.hasMoreIncoming != true
    }

    /// Why there are no rows, and the way out: a list that could not be read says so, with the way to read it again.
    @ViewBuilder private var empty: some View {
        if store.taskListFailed, store.tasks.isEmpty {
            TaskListFailedState(store: store).transition(.opacity)
        } else {
            emptyInbox
        }
    }

    private var emptyInbox: some View {
        let all = inbox.category == .all
        return InboxEmptyView(state: all ? inbox.allEmptyState(tasks: store.tasks) : inbox.emptyState(tasks: store.tasks),
                              hidesRead: all ? inbox.allHidesRead(tasks: store.tasks) : inbox.hidesRead(tasks: store.tasks),
                              notifications: store.taskNotifications,
                              clearFilters: { withAnimation(CommaMotion.settle(reduced: reduceMotion)) { inbox.clearFilters() } })
            .transition(.opacity)
    }

    /// The actions on every row shown; in All, Mark All as Read takes in the threads too.
    @ToolbarContentBuilder
    private func toolbar(tasks: [TaskSummary], clearableExtras: [InboxClearedEntry],
                         actions: InboxActions) -> some ToolbarContent {
        let readTasks = tasks.filter { !inbox.isUnread($0) }
        let hasClearableRead = !readTasks.isEmpty || !clearableExtras.isEmpty
        let hasClearableAll = !tasks.isEmpty || !clearableExtras.isEmpty
        let all = inbox.category == .all
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Button {
                    if all { inbox.markAllRead(tasks: tasks) } else { inbox.markRead(tasks) }
                } label: { Label("Mark all as read", image: "inbox-mark-unread") }
                    .disabled(readTasks.count == tasks.count && !(all && inbox.threadsUnread))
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

    /// Status, Loops and Platform. Changes apply to the list behind as they are made.
    private var filters: some View {
        @Bindable var inbox = inbox
        return TaskFilterSheet(filter: $inbox.filter, fields: [.status, .schedule, .platform],
                               tasks: inbox.listed(tasks: store.tasks), labelCatalog: nil)
    }

}

/// What tapping the Inbox tab again does in All or Tasks: one step back each time. It closes what is open over the
/// list first (a request, a thread), and only a tap with nothing open scrolls the list to its top.
enum InboxReselect: Equatable {
    case closeRequest, closeThread, scrollToTop

    init(requestOpen: Bool, threadOpen: Bool) {
        self = requestOpen ? .closeRequest : threadOpen ? .closeThread : .scrollToTop
    }
}
