import SwiftUI

/// The Inbox's Threads: the Router chat's threads with replies, newest reply first, by day. A row opens its thread;
/// a swipe or long press marks it read or unread, or mutes it.
struct InboxThreadsList: View {
    let store: CommaStore
    let threads: RouterThreadsModel
    let open: (ChatThreadSummary) -> Void
    @Environment(InboxModel.self) private var inbox
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let items = threads.list.items
        let sections = Self.sections(items, calendar: .current)
        List {
            ForEach(sections, id: \.day) { section in
                InboxDayHeader(day: section.day)
                let ruled = InboxRowRule.shown(unread: section.items.map { $0.unread && !$0.muted })
                ForEach(Array(zip(section.items, ruled)), id: \.0.rootMessageID) { thread, ruled in
                    InboxThreadListRow(thread: thread, threads: threads) { open(thread) }
                        .inboxRowRule(ruled)
                }
            }
            if threads.list.hasMore || threads.list.status == .loading && !items.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
                    .task(id: items.count) { threads.loadMore() }
                    .commaListRow()
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 44)
        .scrollContentBackground(.hidden)
        .background(CommaTheme.bgPrimary)
        // Rows a change on another device moves settle rather than jump; loading is never animated.
        .animation(threads.list.status == .ready ? CommaMotion.settle(reduced: reduceMotion) : nil, value: items.map(\.rootMessageID))
        .overlay { empty(items) }
        .refreshable { await threads.refresh() }
        .accessibilityIdentifier("inboxThreads")
    }

    @ViewBuilder private func empty(_ items: [ChatThreadSummary]) -> some View {
        if items.isEmpty {
            switch threads.list.status {
            case .loading:
                ProgressView().controlSize(.regular)
            case .error:
                EmptyState(Text("Couldn’t load threads"), icon: "central-exclamation-triangle",
                           description: Text("Check your connection, then try again.")) {
                    Button("Try Again") { Task { await threads.refresh() } }
                }
            case .ready:
                EmptyState(Text(threads.unreadOnly ? "No unread threads" : "No threads yet"), icon: "central-chat-bubble-7",
                           description: Text("Replies to your messages in the Router chat gather here.")) {
                    if threads.unreadOnly { Button("Show all threads") { inbox.unreadOnly = false } }
                }
            }
        }
    }

    struct Section { let day: Date; let items: [ChatThreadSummary] }

    /// Threads by the day of their newest reply, in the order the core keeps them.
    static func sections(_ items: [ChatThreadSummary], calendar: Calendar) -> [Section] {
        var out: [Section] = []
        for item in items {
            let day = calendar.startOfDay(for: item.lastReplyDate)
            if let last = out.last, last.day == day {
                out[out.count - 1] = Section(day: day, items: last.items + [item])
            } else {
                out.append(Section(day: day, items: [item]))
            }
        }
        return out
    }
}

/// A thread's row in an Inbox list, with its swipes and long press: mark it read or unread, mute or unmute it.
struct InboxThreadListRow: View {
    let thread: ChatThreadSummary
    let threads: RouterThreadsModel
    let open: () -> Void

    var body: some View {
        InboxThreadRow(thread: thread, action: open)
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button { toggleRead() } label: {
                    Label { Text(thread.unread ? "Read" : "Unread") } icon: { SwipeIcon.image("inbox-mark-unread") }
                }
                .tint(CommaTheme.brandSolid)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button { threads.setMuted(thread, !thread.muted) } label: {
                    Label { Text(thread.muted ? "Unmute" : "Mute") } icon: {
                        SwipeIcon.image(thread.muted ? "icon-bell" : "central-bell-off")
                    }
                }
                .tint(CommaTheme.neutralAction)
            }
            .contextMenu {
                Button { toggleRead() } label: {
                    Label(thread.unread ? "Mark as read" : "Mark as unread", image: "inbox-mark-unread")
                }
                Button { threads.setMuted(thread, !thread.muted) } label: {
                    Label(thread.muted ? "Unmute thread" : "Mute thread", image: thread.muted ? "icon-bell" : "central-bell-off")
                }
            }
            .commaListRow(.inbox)
    }

    private func toggleRead() {
        if thread.unread { threads.markRead(thread) } else { threads.markUnread(thread) }
    }
}

/// One Router chat thread in the Inbox, as every Inbox row (`InboxItem.thread`): the mark of where it was asked from,
/// with no badge; the Task it started or its reply count over its newest reply, in the thread its first message
/// names. A muted thread never counts as unread.
struct InboxThreadRow: View {
    let thread: ChatThreadSummary
    let action: () -> Void

    var body: some View {
        let unread = thread.unread && !thread.muted
        Button(action: action) {
            InboxItemLabel(item: InboxItem.thread(thread))
        }
        .buttonStyle(InboxRowButtonStyle(unread: unread))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.spoken(thread, unread: unread)))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("inbox-thread-" + thread.rootMessageID)
    }
}

extension InboxThreadRow {
    /// A thread row's words: the newest reply, or the first message when no reply reads; and the
    /// thread it is in, named by its first message unless the words above already say it, then by the Router.
    struct Lines: Equatable {
        let main: String
        let source: InboxSource
        /// The newest reply waits on the member: the words say so.
        var waiting = false
    }

    static func lines(_ thread: ChatThreadSummary) -> Lines {
        let root = thread.rootLine
        let router = String(localized: "Router")
        if thread.hasPendingCard {
            return Lines(main: String(localized: "Waiting for you"),
                         source: InboxSource(kind: .thread, target: root ?? router), waiting: true)
        }
        if let reply = thread.lastReplyLine {
            return Lines(main: reply, source: InboxSource(kind: .thread, target: root ?? router))
        }
        return Lines(main: root ?? String(localized: "Message"), source: InboxSource(kind: .thread, target: router))
    }

    /// What VoiceOver reads: unread, the lines in the order they show, with muted.
    static func spoken(_ thread: ChatThreadSummary, unread: Bool) -> String {
        let lines = lines(thread)
        return ([unread ? String(localized: "Unread") : nil,
                 thread.muted ? String(localized: "Muted") : nil, lines.main, lines.source.spoken] as [String?])
            .compactMap { $0 }.joined(separator: InboxRow.accessibilitySeparator)
    }
}

/// Today, Yesterday, then the date; the year only when it is not this year's.
struct InboxDayHeader: View {
    let day: Date

    var body: some View {
        let calendar = Calendar.current
        let title = calendar.isDateInToday(day) ? String(localized: "Today")
            : calendar.isDateInYesterday(day) ? String(localized: "Yesterday")
            : calendar.isDate(day, equalTo: .now, toGranularity: .year)
                ? day.formatted(.dateTime.month(.abbreviated).day())
                : day.formatted(.dateTime.month(.abbreviated).day().year())
        // 16 + 8 around the 20pt line fills the 44pt row minimum, so the header sits where its padding puts it. It
        // starts in the rows' avatar column, under the pills.
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(CommaTheme.textQuaternary)
            .accessibilityAddTraits(.isHeader)
            .inboxColumn(.lead)
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .commaListRow()
    }
}
