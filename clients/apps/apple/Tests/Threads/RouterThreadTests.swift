import Foundation
import SwiftUI
import UIKit
import XCTest
import CommaCore
@testable import Comma

/// Router chat threads on the phone: the core's thread values read into the chat, the Router chat folded or not by
/// the Router setting (a Task never), the thread page's calls and read state, the Inbox's two lists, and Workspace
/// isolation.
@MainActor final class RouterThreadTests: XCTestCase {
    // MARK: Fixtures

    nonisolated static func summary(_ root: String, replies: Int = 3, lastSeq: Int = 9, last: String = "r3", unread: Bool = true,
                        muted: Bool = false, readSeq: Int = 4, preview: String = "已确认三台机器可共用同一个身份",
                        at: Double = 1_797_575_633_000) -> [String: Any] {
        ["rootMessageId": root, "rootSeq": 1, "rootPreview": "你看一下这个命令", "replyCount": replies, "lastReplySeq": lastSeq,
         "lastReplyMessageId": last, "lastReplyAt": at, "lastReplyPreview": preview, "lastReplyActorType": "agent",
         "participants": [["actorType": "agent", "agentId": "agt_1", "authorName": "Comma"],
                          ["actorType": "user", "userId": "u1", "authorName": "Lin"]],
         "hasPendingCard": false, "unread": unread, "muted": muted, "readSeq": readSeq]
    }

    nonisolated static func message(_ id: String, user: Bool, seq: Int, root: String? = nil, text: String? = nil,
                        summary: [String: Any]? = nil) -> [String: Any] {
        var json: [String: Any] = ["messageId": id, "role": user ? "user" : "assistant", "actorType": user ? "user" : "agent",
                                   "text": text ?? id, "seq": seq, "createdBy": user ? "current" : NSNull()]
        if !user { json.removeValue(forKey: "createdBy") }
        if let root { json["threadRootMessageId"] = root; json["replyToMessageId"] = root }
        if let summary { json["threadSummary"] = summary }
        return json
    }

    private func timeline(_ messages: [[String: Any]], draft: [String: Any]? = nil) -> [ChatEntry] {
        var state: [String: Any] = ["status": "ready", "serverMessages": messages]
        if let draft { state["assistantDraft"] = draft }
        let value = try! JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: ["revision": 1, "state": state]))
        return ChatViewReader().read(value).timeline
    }

    private func items(_ entries: [ChatEntry]) -> [ChatItem] {
        entries.compactMap { if case .message(_, let item) = $0 { item } else { nil } }
    }

    /// Waits up to two seconds for `condition`, which reads the fake core rather than observable state.
    private func eventually(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    // MARK: Values

    /// A root's summary reads with its replies, writers and read state; a root without replies carries none.
    func testRootMessageCarriesItsThreadSummary() throws {
        let read = items(timeline([
            Self.message("q1", user: true, seq: 1, summary: Self.summary("q1")),
            Self.message("q2", user: true, seq: 2, summary: Self.summary("q2", replies: 0)),
        ]))
        let summary = try XCTUnwrap(read[0].threadSummary)
        XCTAssertEqual(summary.replyCount, 3)
        XCTAssertEqual(summary.lastReplyMessageID, "r3")
        XCTAssertEqual(summary.participants.map(\.isAgent), [true, false])
        XCTAssertEqual(summary.participants.last?.name, "Lin")
        XCTAssertTrue(summary.unread)
        XCTAssertEqual(summary.lastReplyDate.timeIntervalSince1970, 1_797_575_633, accuracy: 0.001)
        XCTAssertNil(read[1].threadSummary)

        let list = RouterThreadsList.read(["status": "ready", "items": [Self.summary("q1"), ["rootMessageId": "broken"]],
                                           "hasMore": true, "unreadThreadCount": 2] as NSDictionary)
        XCTAssertEqual(list.items.map(\.rootMessageID), ["q1"], "A summary without its newest reply is left out")
        XCTAssertEqual(list.unreadThreadCount, 2)
        XCTAssertTrue(list.hasMore)
    }

    // MARK: Folding

    /// Folded, a root with replies carries its thread bar, and the Router's reply streams into that bar rather than
    /// as a row that would vanish into the thread once committed. Inline, the reply streams as a row.
    func testFoldedRouterChatShowsTheThreadBarAndStreamsIntoIt() throws {
        let draft: [String: Any] = ["draftId": "d1", "responseKey": "k1", "sourceMessageIds": ["q2"], "text": "正在核对",
                                    "status": "streaming", "threadRootMessageId": "q2"]
        let entries = timeline([Self.message("q1", user: true, seq: 1, summary: Self.summary("q1")),
                                Self.message("q2", user: true, seq: 2)], draft: draft)
        let folded = ChatTranscriptModel.rows(timeline: entries, isTask: false, foldsThreads: true)
        XCTAssertEqual(folded.map(\.id), ["q1", "q2"])
        XCTAssertEqual(folded[0].threadBar?.replyCount, 3)
        XCTAssertNil(folded[0].threadBar?.streaming)
        XCTAssertEqual(folded[1].threadBar, ThreadBarState(rootID: "q2", summary: nil, streaming: "正在核对"))

        let inline = ChatTranscriptModel.rows(timeline: entries, isTask: false, foldsThreads: false)
        XCTAssertEqual(inline.count, 3, "Inline, the reply streams as its own row")
        XCTAssertTrue(inline.allSatisfy { $0.threadBar == nil })
    }

    /// Folded, the Router's status while it replies into a thread shows on that thread's bar alone: no thinking
    /// bubble stands under the chat for a reply that is not coming there. With no thread reply under way it shows.
    func testFoldedThreadReplyLeavesNoThinkingBubbleUnderTheChat() throws {
        let draft: [String: Any] = ["draftId": "d1", "responseKey": "k1", "sourceMessageIds": ["q2"], "text": "",
                                    "status": "streaming", "threadRootMessageId": "q2"]
        let messages = [Self.message("q1", user: true, seq: 1), Self.message("q2", user: true, seq: 2)]
        let folded = ChatTranscriptModel.rows(timeline: timeline(messages, draft: draft), isTask: false,
                                              activity: "Thinking…", foldsThreads: true)
        XCTAssertEqual(folded.map(\.id), ["q1", "q2"], "No bubble under the chat")
        XCTAssertNotNil(folded[1].threadBar?.streaming)
        let idle = ChatTranscriptModel.rows(timeline: timeline(messages), isTask: false, activity: "Thinking…",
                                            foldsThreads: true)
        XCTAssertEqual(idle.last?.activityLabel, "Thinking…", "A reply coming to the chat itself still shows")
    }

    /// A Task, a Task together's included, never folds: its replies stream as rows and no bar shows.
    func testTaskNeverFoldsItsReplies() {
        let draft: [String: Any] = ["draftId": "d1", "responseKey": "k1", "sourceMessageIds": ["q1"], "text": "Working",
                                    "status": "streaming", "threadRootMessageId": "q1"]
        let rows = ChatTranscriptModel.rows(timeline: timeline([Self.message("q1", user: true, seq: 1, summary: Self.summary("q1"))],
                                                              draft: draft),
                                            isTask: true, foldsThreads: true)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.threadBar == nil })
    }

    /// Inline in the Router chat, a member's reply whose line another thread would cross quotes what it answers in
    /// a pill that opens its thread. It was left with no line and no quote, cut off from the thread it belongs to.
    /// A Task keeps its member replies as they were.
    func testCrossThreadMemberReplyQuotesItsTargetInRouterChat() {
        let messages = [
            Self.message("q1", user: true, seq: 1, text: "Deploy the fix"),
            Self.message("q2", user: true, seq: 2, text: "Another ask"),
            Self.message("a2", user: false, seq: 3, root: "q2"),
            Self.message("a1", user: false, seq: 4, root: "q1", text: "Deployed"),
            Self.message("a2b", user: false, seq: 5, root: "q2"),
            Self.message("u1", user: true, seq: 6, root: "q1", text: "Roll it back"),
        ]
        let router = ChatTranscriptModel.rows(timeline: timeline(messages), isTask: false)
        let reply = router.first { $0.id == "u1" }?.reply
        XCTAssertEqual(reply?.presentation, .preview)
        XCTAssertEqual(reply?.threadRootID, "q1")
        XCTAssertEqual(reply?.targetText, "Deploy the fix")
        let task = ChatTranscriptModel.rows(timeline: timeline(messages), isTask: true)
        XCTAssertNil(task.first { $0.id == "u1" }?.reply)
        // With Router chat threads off there is no thread to open: the reply goes back to having no pill.
        let off = ChatTranscriptModel.rows(timeline: timeline(messages), isTask: false, threads: false)
        XCTAssertNil(off.first { $0.id == "u1" }?.reply)
        // The pill stands on its own: no connector runs to it.
        let lines = ChatTranscriptView.connectors(rows: router, showsIdentity: { _ in false }, rects: [
            ChatAnchorID(row: "u1", part: .preview): CGRect(x: 200, y: 400, width: 120, height: 28),
            ChatAnchorID(row: "u1", part: .content): CGRect(x: 200, y: 432, width: 120, height: 40),
        ])
        XCTAssertFalse(lines.contains { $0.id.hasSuffix("u1") || $0.id == "line:q1" })
    }

    // MARK: Scope

    /// The Router chat asks for its main timeline, or every message once the Router setting shows replies inline;
    /// the setting is kept, switching re-reads only the timeline, and the chat's read follows it. A Task's chat never
    /// names a scope.
    func testRouterSettingSwitchesScopeAndReadButNeverATask() async throws {
        let harness = try StoreHarness(routerThreads: true)
        harness.core.on("notifications.readRouter") { _ in ["conversationId": "router", "unreadCount": 0] }
        await harness.start()
        let store = harness.store
        try await eventually { harness.core.topics("chatView").contains { $0["conversation"] as? String == "router" } }
        XCTAssertFalse(store.router.showsThreadRepliesInMain)
        XCTAssertEqual(harness.core.topics("chatView").first { $0["conversation"] as? String == "router" }?["scope"] as? String, "main")
        _ = try await store.readRouter(group: "g1", messageID: "m1")
        XCTAssertEqual(harness.core.calls("notifications.readRouter").last?["scope"] as? String, "main")

        let requests = harness.core.topics("agentRequests").count
        store.router.showsThreadRepliesInMain = true
        // The new timeline is followed before the old one is let go, so the core never drops the conversation; the
        // Agent's requests keep their one watch.
        let routerScopes = harness.core.topics("chatView").filter { $0["conversation"] as? String == "router" }
            .compactMap { $0["scope"] as? String }
        XCTAssertEqual(Set(routerScopes), ["main", "all"])
        XCTAssertEqual(harness.core.topics("agentRequests").count, requests)
        // The folded timeline is let go.
        try await eventually { harness.core.topics("chatView").filter { $0["conversation"] as? String == "router" }.count == 1 }
        XCTAssertTrue(store.workspacePreferences.bool(forKey: RouterChatModel.threadRepliesKey))
        _ = try await store.readRouter(group: "g1", messageID: "m1")
        XCTAssertEqual(harness.core.calls("notifications.readRouter").last?["scope"] as? String, "all")

        await store.openTask(id: "t1", group: "g1")
        try await eventually { harness.core.topics("chatView").contains { $0["conversation"] as? String == "t1" } }
        XCTAssertNil(harness.core.topics("chatView").first { $0["conversation"] as? String == "t1" }?["scope"])
        store.router.showsThreadRepliesInMain = false
        try await eventually { harness.core.topics("chatView").contains { $0["scope"] as? String == "main" } }
        XCTAssertNil(harness.core.topics("chatView").first { $0["conversation"] as? String == "t1" }?["scope"])
    }

    // MARK: Thread page

    /// The page follows its thread, sends into it with the composer's words, and reads it once up to its newest reply
    /// while on screen; marked unread there, it stays unread until a newer reply comes.
    func testThreadPageSendsAndReadsMonotonically() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let route = RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router", rootID: "q1")
        harness.core.serve("routerThreadMessages") { _ in Self.detail(lastSeq: 9, unread: true) }
        let model = RouterThreadModel(route: route, store: harness.store)
        model.open(); defer { model.close() }
        await until { model.detail.status == .ready }
        XCTAssertEqual(model.detail.root?.id, "q1")
        XCTAssertEqual(model.detail.replies.map(\.id), ["r1", "r2", "r3"], "The root is not a reply")
        XCTAssertTrue(harness.core.calls("routerThreads.markRead").isEmpty, "Nothing is read before the page shows")

        model.setViewing(true)
        let read = await harness.core.first("routerThreads.markRead")
        XCTAssertEqual(read["readSeq"] as? Int, 9)
        XCTAssertEqual(read["rootMessageId"] as? String, "q1")
        harness.core.publish("routerThreadMessages", Self.detail(lastSeq: 9, unread: true))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.core.calls("routerThreads.markRead").count, 1, "The same reply is read once")

        model.markUnread()
        _ = await harness.core.first("routerThreads.markRead") { $0["unread"] as? Bool == true }
        await until { model.heldUnread }
        harness.core.publish("routerThreadMessages", Self.detail(lastSeq: 9, unread: true))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.core.calls("routerThreads.markRead").count, 2, "Marked unread, it is not read again")
        harness.core.publish("routerThreadMessages", Self.detail(lastSeq: 11, unread: true))
        let newer = await harness.core.first("routerThreads.markRead") { $0["readSeq"] as? Int == 11 }
        XCTAssertEqual(newer["readSeq"] as? Int, 11)

        model.draftText = "  shorter please "
        XCTAssertTrue(model.canSend)
        model.send()
        let sent = await harness.core.first("routerThreads.send")
        XCTAssertEqual(sent["text"] as? String, "shorter please")
        XCTAssertEqual(sent["rootMessageId"] as? String, "q1")
        XCTAssertEqual(sent["conversation"] as? String, "router")
        XCTAssertNotNil(sent["clientRequestId"] as? String)
        XCTAssertEqual(model.draftText, "")

        model.setMuted(true)
        let muted = await harness.core.first("routerThreads.setMuted")
        XCTAssertEqual(muted["muted"] as? Bool, true)
    }

    /// A read the server did not take is tried again with the thread's next value; it was marked sent and never retried.
    /// Reading or muting threads has the Router's unread count and the app's badge read again once the call is done,
    /// from the thread page and from the Inbox; marking one unread or unmuting does not.
    func testReadingThreadsRefreshesTheUnreadCountAndBadge() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let refreshes = Counter()
        harness.store.router.onVisibilityChanged = { _ = refreshes.next() }
        harness.core.on("routerThreads.markRead") { _ in ["rootMessageId": "q1", "readSeq": 9, "unread": false] }
        harness.core.on("routerThreads.setMuted") { _ in ["rootMessageId": "q1", "muted": true] }
        harness.core.on("routerThreads.markAllRead") { _ in ["unreadThreadCount": 0] }
        harness.core.serve("routerThreads") { _ in ["status": "ready", "items": [Self.summary("q1")], "unreadThreadCount": 1] }
        let threads = RouterThreadsModel()
        threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        await until { !threads.list.items.isEmpty }
        let thread = try XCTUnwrap(threads.list.items.first)
        let before = refreshes.count

        threads.markUnread(thread)
        threads.setMuted(thread, false)
        _ = await harness.core.first("routerThreads.setMuted")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(refreshes.count, before, "Unread again or unmuted: nothing more to clear")

        threads.markRead(thread)
        try await eventually { refreshes.count == before + 1 }
        threads.setMuted(thread, true)
        try await eventually { refreshes.count == before + 2 }
        threads.markAllRead()
        try await eventually { refreshes.count == before + 3 }

        // From the thread page: reading what it shows, then muting it.
        harness.core.serve("routerThreadMessages") { _ in Self.detail(lastSeq: 9, unread: true) }
        let model = RouterThreadModel(route: RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router",
                                                               rootID: "q1"), store: harness.store)
        model.open(); defer { model.close() }
        await until { model.detail.status == .ready }
        model.setViewing(true)
        try await eventually { refreshes.count == before + 4 }
        model.setMuted(true)
        try await eventually { refreshes.count == before + 5 }
    }

    /// A thread opened to write its first reply has nothing to read: the page sends no read for it.
    func testThreadWithNoReplyIsNotMarkedRead() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.serve("routerThreadMessages") { _ in
            ["status": "ready", "root": Self.message("q1", user: true, seq: 1, text: "你看一下这个"),
             "messages": [Self.message("q1", user: true, seq: 1)], "pending": [], "hasOlder": false,
             "loadingOlder": false, "draft": ""]
        }
        let model = RouterThreadModel(route: RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router",
                                                               rootID: "q1"), store: harness.store)
        model.open(); defer { model.close() }
        await until { model.detail.status == .ready }
        model.setViewing(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(harness.core.calls("routerThreads.markRead").isEmpty)
    }

    /// Tapping the Inbox tab again steps back one thing at a time: an open request, then an open thread, and only
    /// then the list's top.
    func testInboxTabStepsBackOneThingAtATime() {
        XCTAssertEqual(InboxReselect(requestOpen: true, threadOpen: true), .closeRequest)
        XCTAssertEqual(InboxReselect(requestOpen: false, threadOpen: true), .closeThread)
        XCTAssertEqual(InboxReselect(requestOpen: false, threadOpen: false), .scrollToTop)
    }

    func testFailedReadIsTriedAgain() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let failures = Counter()
        harness.core.on("routerThreads.markRead") { _ in
            if failures.next() == 0 { throw CoreError(code: "network", message: "offline") }
            return ["rootMessageId": "q1", "readSeq": 9, "unread": false, "muted": false, "unreadThreadCount": 0]
        }
        harness.core.serve("routerThreadMessages") { _ in Self.detail(lastSeq: 9, unread: true) }
        let model = RouterThreadModel(route: RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router",
                                                               rootID: "q1"), store: harness.store)
        model.open(); defer { model.close() }
        await until { model.detail.status == .ready }
        model.setViewing(true)
        _ = await harness.core.first("routerThreads.markRead")
        try await Task.sleep(for: .milliseconds(50))
        harness.core.publish("routerThreadMessages", Self.detail(lastSeq: 9, unread: true))
        try await eventually { harness.core.calls("routerThreads.markRead").count == 2 }
        XCTAssertEqual(harness.core.calls("routerThreads.markRead").last?["readSeq"] as? Int, 9)
    }

    /// Signing out with a thread open never shows the Router chat on the way: it stays hidden throughout.
    func testResetWithAThreadOpenNeverShowsTheChat() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let router = harness.store.router
        router.setSurfaceVisible(true)
        router.openThread("q1")
        XCTAssertFalse(router.isVisible)
        var seen: [Bool] = []
        router.onVisibilityChanged = { [weak router] in seen.append(router?.isVisible ?? false) }
        router.reset()
        XCTAssertFalse(seen.contains(true))
        XCTAssertFalse(router.isVisible)
        XCTAssertTrue(router.threadPath.isEmpty)
    }

    /// Showing thread replies in the main chat reads the reply in view again, now under `all`, so the thread replies
    /// before it that the folded chat left unread are read too; the same reply under the same scope is read once.
    func testShowingThreadRepliesReadsTheShownReplyAgainUnderAll() async throws {
        let harness = try StoreHarness(routerThreads: true)
        RouterThreadFixtures.configure(harness.core)
        harness.core.on("notifications.routerUnread") { _ in ["conversationId": "router", "unreadCount": 2] }
        await harness.start()
        let router = harness.store.router
        try await eventually { router.pane?.messages.contains { $0.id == "a3" } == true }
        let delegate = PhoneAppDelegate()
        delegate.attach(store: harness.store)
        router.setSurfaceVisible(true)
        router.messageVisibilityChanged(id: "a3", visible: true)
        delegate.foreground()
        func reads() -> [String] {
            harness.core.calls("notifications.readRouter").map { "\($0["messageId"] as? String ?? ""):\($0["scope"] as? String ?? "")" }
        }
        try await eventually { reads() == ["a3:main"] }
        await delegate.settleBadge()

        router.showsThreadRepliesInMain = true
        try await eventually { reads() == ["a3:main", "a3:all"] }
        await delegate.settleBadge()
        delegate.synchronizeBadge()
        await delegate.settleBadge()
        XCTAssertEqual(reads(), ["a3:main", "a3:all"], "The same reply under the same scope is read once")
        delegate.background()
    }

    // MARK: Debug flag

    /// Router chat threads are off by default: the chat asks for every message and folds none, no thread page opens,
    /// the Inbox follows no threads, and a reply notification opens the chat itself without looking for its thread.
    func testRouterThreadsAreOffByDefault() async throws {
        let harness = try StoreHarness()
        harness.core.on("notifications.routerUnread") { _ in ["conversationId": "router", "unreadCount": 1] }
        harness.core.on("notifications.readRouter") { _ in ["conversationId": "router", "unreadCount": 0] }
        harness.core.serve("routerThreads") { _ in ["status": "ready", "items": [Self.summary("q1", last: "r3")]] }
        await harness.start()
        let router = harness.store.router
        XCTAssertFalse(router.routerThreadsEnabled)
        XCTAssertEqual(router.threadScope, .all)
        try await eventually { harness.core.topics("chatView").contains { $0["conversation"] as? String == "router" } }
        XCTAssertEqual(harness.core.topics("chatView").first { $0["conversation"] as? String == "router" }?["scope"] as? String, "all")
        let pane = try XCTUnwrap(router.pane)
        XCTAssertFalse(pane.foldsThreads)
        // A root with replies carries no thread bar; its replies are rows of the chat.
        let rows = ChatTranscriptModel.rows(timeline: timeline([Self.message("q1", user: true, seq: 1, summary: Self.summary("q1"))]),
                                            isTask: false, foldsThreads: pane.foldsThreads)
        XCTAssertNil(rows.first?.threadBar)
        router.openThread("q1")
        XCTAssertTrue(router.threadPath.isEmpty, "No thread page")

        // The Inbox follows no threads.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Color.clear.providingInbox(store: harness.store))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(harness.core.topics("routerThreads").isEmpty)

        // A reply's notification opens the Router chat, and looks for no thread.
        let delegate = PhoneAppDelegate()
        delegate.attach(store: harness.store)
        delegate.foreground()
        defer { delegate.background() }
        let session = try XCTUnwrap(harness.store.session?.id)
        let route = try XCTUnwrap(NativeNotificationRoute([
            "type": "router_message", "session_id": session, "workspace_id": "w1", "group_id": "g1",
            "conversation_id": "router", "message_id": "r3",
        ] as [AnyHashable: Any]))
        // The Workspace the payload names is listed, so the tap opens at once.
        if let workspace = harness.store.workspace { harness.store.workspaces = [workspace] }
        let reveals = router.revealRequest
        await delegate.receiveTap(route)
        XCTAssertGreaterThan(router.revealRequest, reveals, "The Router chat opens")
        XCTAssertTrue(router.threadPath.isEmpty)
        XCTAssertTrue(harness.core.calls("routerThreads.refresh").isEmpty)
        XCTAssertTrue(harness.core.topics("routerThreads").isEmpty)
    }

    /// Turning threads off while they are on closes the open thread page at once, asks the chat for every message
    /// again and reads the reply in view under `all`, and lets the Inbox's threads go.
    func testTurningRouterThreadsOffClosesThemAtOnce() async throws {
        let harness = try StoreHarness(routerThreads: true)
        RouterThreadFixtures.configure(harness.core)
        harness.core.on("notifications.routerUnread") { _ in ["conversationId": "router", "unreadCount": 2] }
        await harness.start()
        let router = harness.store.router
        XCTAssertEqual(router.threadScope, .main)
        try await eventually { router.pane?.messages.contains { $0.id == "a3" } == true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Color.clear.providingInbox(store: harness.store))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await eventually { !harness.core.topics("routerThreads").isEmpty }
        let delegate = PhoneAppDelegate()
        delegate.attach(store: harness.store)
        router.setSurfaceVisible(true)
        router.messageVisibilityChanged(id: "a3", visible: true)
        delegate.foreground()
        defer { delegate.background() }
        router.openThread("u1")
        XCTAssertFalse(router.threadPath.isEmpty)

        router.routerThreadsEnabled = false
        XCTAssertTrue(router.threadPath.isEmpty, "The thread page closes at once")
        XCTAssertEqual(router.threadScope, .all)
        XCTAssertFalse(harness.store.workspacePreferences.bool(forKey: DebugFeatureFlags.routerThreadsKey))
        try await eventually {
            harness.core.topics("chatView").filter { $0["conversation"] as? String == "router" }
                .compactMap { $0["scope"] as? String } == ["all"]
        }
        try await eventually {
            harness.core.calls("notifications.readRouter").contains { $0["messageId"] as? String == "a3" && $0["scope"] as? String == "all" }
        }
        try await eventually { harness.core.topics("routerThreads").isEmpty }
    }

    /// A refused send gives the words back to the composer.
    func testRefusedThreadSendKeepsTheWords() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.on("routerThreads.send") { _ in throw CoreError(code: "network", message: "offline") }
        harness.core.serve("routerThreadMessages") { _ in Self.detail(lastSeq: 9, unread: false) }
        let model = RouterThreadModel(route: RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router",
                                                               rootID: "q1"), store: harness.store)
        model.open(); defer { model.close() }
        await until { model.detail.status == .ready }
        model.draftText = "retry me"
        model.send()
        await until { model.draftText == "retry me" }
    }

    nonisolated static func detail(lastSeq: Int, unread: Bool) -> [String: Any] {
        ["status": "ready", "root": message("q1", user: true, seq: 1, text: "你看一下这个"),
         "summary": summary("q1", replies: 3, lastSeq: lastSeq, unread: unread),
         "messages": [message("q1", user: true, seq: 1), message("r1", user: false, seq: 2, root: "q1"),
                      message("r2", user: true, seq: 5, root: "q1"), message("r3", user: false, seq: lastSeq, root: "q1")],
         "pending": [], "hasOlder": false, "loadingOlder": false, "draft": ""]
    }

    /// A request the Router asked for in a thread shows its card on the thread page, under the reply to the message
    /// that asked: folded away from the Router chat, the page is the only place to approve it. Requests of the chat's
    /// other messages stay off the page.
    func testThreadPageShowsTheRequestsItsMessagesAskedFor() async throws {
        let harness = try StoreHarness(routerThreads: true)
        harness.core.serve("agentRequests") { _ in
            @Sendable func request(_ id: String, _ source: String?, _ reason: String) -> [String: Any] {
                var json: [String: Any] = ["id": id, "type": "oauth_authorization", "status": "pending", "createdAt": 1,
                    "oauth": ["provider": "github", "reason": reason, "authorizationUrl": "https://github.com/login/oauth/authorize?state=s"]]
                if let source { json["sourceMessageId"] = source }
                return json
            }
            return
            ["requests": [request("cap-thread", "r2", "Thread asks for GitHub."),
                          request("cap-waiting", "r4", "Thread waits on GitHub."),
                          request("cap-main", "m9", "Main chat asks for GitHub."),
                          request("cap-unsourced", nil, "Nobody's message asks for GitHub.")]]
        }
        harness.core.serve("routerThreadMessages") { _ in
            // The person's newest reply, which the Router has not answered yet.
            var detail = Self.detail(lastSeq: 10, unread: false)
            detail["messages"] = (detail["messages"] as? [[String: Any]] ?? []) + [Self.message("r4", user: true, seq: 10, root: "q1")]
            return detail
        }
        await harness.start()
        await until { harness.store.router.pane?.requests.count == 4 }

        let route = RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router", rootID: "q1")
        let model = RouterThreadModel(route: route, store: harness.store)
        model.open(); defer { model.close() }
        await until { model.detail.status == .ready }
        let placement = RouterThreadView.requestPlacement(pane: RouterThreadView.requestPane(store: harness.store, route: route),
                                                          detail: model.detail)
        XCTAssertEqual(placement.byMessage.mapValues { $0.map(\.id) }, ["r3": ["cap-thread"]])
        XCTAssertEqual(placement.waiting.map(\.id), ["cap-waiting"], "The request whose reply has not come waits at the end")
        XCTAssertFalse((placement.byMessage.values.flatMap { $0 } + placement.waiting).contains { $0.sourceMessageID == nil },
                       "A request no message asked for is the Router chat's, not a thread's")

        // Another Workspace's thread, or another group's, never shows this chat's cards.
        let other = RouterThreadRoute(workspaceID: "w2", groupID: "g2", conversationID: "router-2", rootID: "q1")
        XCTAssertNil(RouterThreadView.requestPane(store: harness.store, route: other))
        let otherGroup = RouterThreadRoute(workspaceID: "w1", groupID: "g2", conversationID: "router", rootID: "q1")
        XCTAssertNil(RouterThreadView.requestPane(store: harness.store, route: otherGroup))
    }

    /// With threads folded, a thread's request is the thread page's: one from a folded root does not hang under the
    /// chat's next unrelated reply, and a pending one from a reply the chat does not show does not wait at its end.
    /// With replies inline, the chat places them as before.
    func testFoldedRouterChatLeavesAThreadsRequestsToItsPage() throws {
        let shown = items(timeline([Self.message("m0", user: true, seq: 1), Self.message("a0", user: false, seq: 2),
                                    Self.message("q1", user: true, seq: 3, summary: Self.summary("q1")),
                                    Self.message("a1", user: false, seq: 8), Self.message("m3", user: true, seq: 10)]))
        XCTAssertNotNil(shown[2].threadSummary)
        func request(_ id: String, _ source: String?) -> AgentRequest {
            AgentRequest(id: id, status: .pending, outcome: nil, createdAt: 1, sourceMessageID: source,
                         provider: "github", reason: "An app keeps its code in GitHub.")
        }
        let requests = [request("cap-m0", "m0"), request("cap-root", "q1"), request("cap-reply", "r2"),
                        request("cap-m3", "m3"), request("cap-none", nil)]
        let folded = AgentRequestPlacement(requests: requests, messages: shown, foldsThreads: true)
        XCTAssertEqual(folded.byMessage.mapValues { $0.map(\.id) }, ["a0": ["cap-m0"]])
        XCTAssertEqual(folded.waiting.map(\.id), ["cap-m3", "cap-none"])
        let inline = AgentRequestPlacement(requests: requests, messages: shown)
        XCTAssertEqual(inline.byMessage.mapValues { $0.map(\.id) }, ["a0": ["cap-m0"], "a1": ["cap-root"]])
    }

    /// Another thread put in place of the open one, at the same depth, is a new page: it follows the new thread, not
    /// the one before it.
    func testSwappingTheOpenThreadFollowsTheNewOne() async throws {
        let harness = try StoreHarness(routerThreads: true)
        harness.core.serve("routerThreadMessages") { _ in Self.detail(lastSeq: 9, unread: false) }
        await harness.start()
        let store = harness.store
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RouterLayerContent(store: store, navigation: AppNavigation(routerOpen: true)))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func roots() -> [String] {
            harness.core.topics("routerThreadMessages").compactMap { $0["rootMessageId"] as? String }
        }
        store.router.openThread("q1")
        try await eventually { roots() == ["q1"] }
        let route = try XCTUnwrap(store.router.threadPath.first)
        store.router.threadPath = [RouterThreadRoute(workspaceID: route.workspaceID, groupID: route.groupID,
                                                     conversationID: route.conversationID, rootID: "q2")]
        try await eventually { roots() == ["q2"] }
        XCTAssertEqual(roots(), ["q2"], "The page follows the new thread, and only it")
    }

    /// The thread bar's hit area reaches below its line, so the next row starts past it; the bar never takes more
    /// width than its row gives, at the largest text size on the narrowest phone.
    func testThreadBarKeepsItsTapAreaAndWidthToItsRow() throws {
        let rows = ChatTranscriptModel.rows(timeline: timeline([
            Self.message("q1", user: true, seq: 1, summary: Self.summary("q1")), Self.message("q2", user: true, seq: 10),
        ]), isTask: false, foldsThreads: true)
        XCTAssertNotNil(rows.first?.threadBar)
        XCTAssertGreaterThanOrEqual(ThreadReplyBar.spacingAfter + ThreadReplyBar.roomBelow, ThreadReplyBar.slackBelow)
        XCTAssertGreaterThanOrEqual(ChatTranscriptView.spacing(before: rows[1], after: rows[0], isTask: false),
                                    ThreadReplyBar.spacingAfter, "The next row starts below the bar's tap area")
        let harness = try StoreHarness(routerThreads: true)

        var bar = try XCTUnwrap(rows.first?.threadBar)
        bar.streaming = "Drafting"
        let width: CGFloat = 320 - 32 - 42
        let host = UIHostingController(rootView: ThreadReplyBar(store: harness.store, state: bar) {}
            .environment(\.dynamicTypeSize, .accessibility5))
        let size = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        XCTAssertLessThanOrEqual(size.width, width + 0.5, "The bar cuts its age rather than running past its row")
    }

    /// An unread thread's line ends with Unread instead of its age; a read or muted one shows the age; a question
    /// waiting keeps its words beside Unread, and a streaming reply shows only that it is on its way.
    func testThreadBarMarksUnreadInPlaceOfTheAge() throws {
        func bar(_ summary: [String: Any], streaming: String? = nil) throws -> ThreadReplyBar {
            let rows = ChatTranscriptModel.rows(timeline: timeline([Self.message("q1", user: true, seq: 1, summary: summary)]),
                                                isTask: false, foldsThreads: true)
            var state = try XCTUnwrap(rows.first?.threadBar)
            state.streaming = streaming
            return ThreadReplyBar(store: harness.store, state: state) {}
        }
        let harness = try StoreHarness(routerThreads: true)
        let at: Double = 1_797_575_633_000
        let unread = try bar(Self.summary("q1", unread: true, at: at))
        XCTAssertTrue(unread.marksUnread)
        XCTAssertEqual(unread.trail, .none)
        let read = try bar(Self.summary("q1", unread: false, at: at))
        XCTAssertFalse(read.marksUnread)
        XCTAssertEqual(read.trail, .age(Date(timeIntervalSince1970: at / 1000)))
        let muted = try bar(Self.summary("q1", unread: true, muted: true, at: at))
        XCTAssertFalse(muted.marksUnread)
        XCTAssertEqual(muted.trail, .age(Date(timeIntervalSince1970: at / 1000)))
        var asking = Self.summary("q1", unread: true, at: at)
        asking["hasPendingCard"] = true
        let waiting = try bar(asking)
        XCTAssertTrue(waiting.marksUnread)
        XCTAssertEqual(waiting.trail, .waiting)
        let streaming = try bar(Self.summary("q1", unread: true, at: at), streaming: "Drafting")
        XCTAssertFalse(streaming.marksUnread)
        XCTAssertEqual(streaming.trail, .replying)
    }

    /// A Router chat has only the Router and the user, so its thread line shows no faces; a chat with more people
    /// can still lead the line with who wrote.
    func testRouterThreadBarShowsNoFacesUnlessAskedTo() throws {
        let rows = ChatTranscriptModel.rows(timeline: timeline([
            Self.message("q1", user: true, seq: 1, summary: Self.summary("q1")),
        ]), isTask: false, foldsThreads: true)
        let bar = try XCTUnwrap(rows.first?.threadBar)
        XCTAssertFalse(bar.summary?.participants.isEmpty ?? true)
        let harness = try StoreHarness(routerThreads: true)
        func width(_ view: ThreadReplyBar) -> CGFloat {
            UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1000, height: 1000)).width
        }
        let plain = width(ThreadReplyBar(store: harness.store, state: bar) {})
        let faces = width(ThreadReplyBar(store: harness.store, state: bar, showParticipants: true) {})
        XCTAssertGreaterThanOrEqual(faces - plain, 16, "Only the line asked to show faces leads with them")
    }

    // MARK: Navigation and isolation

    /// Opening a thread pushes it over the Router chat, which stops counting as seen; a new Workspace pops it.
    func testThreadPushObscuresTheChatAndAWorkspaceSwitchPopsIt() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let router = harness.store.router
        router.setSurfaceVisible(true)
        XCTAssertTrue(router.isVisible)
        router.openThread("q1")
        XCTAssertEqual(router.threadPath.map(\.rootID), ["q1"])
        XCTAssertEqual(router.threadPath.first?.groupID, "g1")
        XCTAssertFalse(router.isVisible, "Under a pushed thread the chat's replies are not seen")
        router.openThread("q1")
        XCTAssertEqual(router.threadPath.count, 1)

        let other = ConversationPane(kind: .router, workspace: Workspace(id: "w2", groupID: "g2", name: "Team"),
                                     conversationID: "router-2", store: harness.store)
        router.install(other)
        XCTAssertTrue(router.threadPath.isEmpty)
        XCTAssertTrue(router.isVisible)

        router.openThread("q9")
        router.showInChat("q9")
        XCTAssertTrue(router.threadPath.isEmpty)
        XCTAssertEqual(router.contextRequest?.id, "q9")
    }

    /// A thread opened from the Inbox goes back to its root in the Router chat, which opens; a thread of a Workspace
    /// no longer shown goes nowhere.
    func testShowInChatFromTheInboxOpensTheRouterChatAtTheRoot() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let navigation = AppNavigation(tab: .inbox)
        harness.store.showThreadInChat(RouterThreadRoute(workspaceID: "w9", groupID: "g9", conversationID: "router", rootID: "q1"),
                                       navigation: navigation)
        XCTAssertFalse(navigation.routerOpen)
        XCTAssertNil(harness.store.router.contextRequest)
        harness.store.showThreadInChat(RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router", rootID: "q1"),
                                       navigation: navigation)
        XCTAssertTrue(navigation.routerOpen)
        XCTAssertEqual(harness.store.router.contextRequest?.id, "q1")
        XCTAssertTrue(harness.store.router.threadPath.isEmpty)
    }

    /// The Inbox's Threads follow the active Workspace's Router chat only: another Workspace's list replaces them at
    /// once, with Unread Only off, and every row action names that chat.
    func testThreadsListFollowsOneWorkspace() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.serve("routerThreads") { topic in
            ["status": "ready", "items": [Self.summary(topic["workspace"] as? String == "w1" ? "q1" : "z1")],
             "hasMore": false, "unreadThreadCount": 1]
        }
        let threads = RouterThreadsModel()
        threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        await until { threads.list.items.first?.rootMessageID == "q1" }
        XCTAssertTrue(threads.hasUnread)
        threads.unreadOnly = true
        try await eventually { harness.core.topics("routerThreads").contains { $0["unreadOnly"] as? String == "true" } }

        threads.follow(.init(workspaceID: "w2", groupID: "g2", conversationID: "router-2"), store: harness.store)
        await until { threads.list.items.first?.rootMessageID == "z1" }
        XCTAssertFalse(threads.unreadOnly)
        try await eventually { harness.core.topics("routerThreads").map { $0["workspace"] as? String } == ["w2"] }

        let thread = try XCTUnwrap(threads.list.items.first)
        threads.markRead(thread)
        let read = await harness.core.first("routerThreads.markRead")
        XCTAssertEqual(read["group"] as? String, "g2")
        XCTAssertEqual(read["readSeq"] as? Int, thread.lastReplySeq)
        threads.setMuted(thread, true)
        let muted = await harness.core.first("routerThreads.setMuted")
        XCTAssertEqual(muted["conversation"] as? String, "router-2")
        threads.markAllRead()
        _ = await harness.core.first("routerThreads.markAllRead")
        XCTAssertEqual(threads.route("z1"), RouterThreadRoute(workspaceID: "w2", groupID: "g2", conversationID: "router-2", rootID: "z1"))
    }

    /// The tab bar's Inbox dot lights for an unread Router thread with no unread task, and goes out when the threads
    /// are read or the account signs out.
    func testInboxTabDotCountsUnreadThreads() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        // The first Workspace has an unread thread, the second has only read ones.
        harness.core.serve("routerThreads") { topic in
            let unread = topic["workspace"] as? String == "w1"
            return ["status": "ready", "items": [Self.summary("q1", unread: unread)], "hasMore": false,
                    "unreadThreadCount": unread ? 1 : 0]
        }
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        XCTAssertFalse(inbox.tabUnread(tasks: []))
        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        await until { inbox.threads.list.status == .ready }
        XCTAssertTrue(inbox.tabUnread(tasks: []), "An unread thread lights the Inbox tab")

        inbox.threads.follow(.init(workspaceID: "w2", groupID: "g2", conversationID: "router-2"), store: harness.store)
        await until { inbox.threads.chat?.workspaceID == "w2" && inbox.threads.list.status == .ready }
        XCTAssertFalse(inbox.tabUnread(tasks: []), "Another Workspace's read threads leave the dot out")

        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        try await eventually { inbox.threads.chat?.workspaceID == "w1" && inbox.threads.list.status == .ready }
        XCTAssertTrue(inbox.tabUnread(tasks: []))
        inbox.load(account: nil, store: harness.store)
        XCTAssertFalse(inbox.tabUnread(tasks: []), "Signing out clears the dot")
    }

    /// The Inbox opens on All: Tasks and threads by time in one day, which Tasks and Threads split. A filter on what
    /// only Tasks have hides the threads; a Platform filter keeps the threads whose root came from it.
    func testInboxAllMergesTasksAndThreadsByTime() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let base: Double = 1_797_575_633
        harness.core.serve("routerThreads") { _ in
            var slack = Self.summary("q1", at: (base - 60) * 1000)
            slack["rootPlatformSource"] = "slack"
            return ["status": "ready", "items": [slack, Self.summary("q2", unread: false, at: (base - 600) * 1000)],
                    "hasMore": false, "unreadThreadCount": 1]
        }
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        XCTAssertEqual(inbox.category, .all)
        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        await until { inbox.threads.list.status == .ready }
        let tasks: [TaskSummary] = [.withStatus("t1", "ready_for_review", updatedAt: base),
                                    .withStatus("t2", "completed", updatedAt: base - 300)]

        let all = inbox.feed(tasks: tasks, category: .all)
        XCTAssertEqual(all.map(\.id), ["task:t1", "thread:q1", "task:t2", "thread:q2"])
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(InboxFeedItem.days(all, calendar: utc).map(\.items.count), [4], "One day holds both kinds")
        XCTAssertEqual(inbox.feed(tasks: tasks, category: .tasks).map(\.id), ["task:t1", "task:t2"])
        XCTAssertEqual(inbox.feed(tasks: tasks, category: .threads).map(\.id), ["thread:q1", "thread:q2"])

        inbox.filter = TaskListFilter(statuses: [.needsReview])
        XCTAssertEqual(inbox.feed(tasks: tasks, category: .all).map(\.id), ["task:t1"])
        inbox.filter = TaskListFilter(origins: ["slack"])
        XCTAssertEqual(inbox.feed(tasks: tasks, category: .all).map(\.id), ["thread:q1"])
    }

    /// All waits on the threads' first page rather than calling itself empty, but only while a Router chat is followed.
    func testAllWaitsForTheFirstPageOfThreads() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        XCTAssertFalse(inbox.allThreadsLoading, "No Router chat, nothing to wait for")
        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        XCTAssertEqual(inbox.threads.list.status, .loading)
        XCTAssertTrue(inbox.allThreadsLoading)
        inbox.category = .tasks
        XCTAssertFalse(inbox.allThreadsLoading)
    }

    /// A filter on what only Tasks have hides All's threads, so All neither reads more of them nor waits on them;
    /// a Platform filter keeps them.
    func testTaskOnlyFilterStopsAllReadingThreads() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.serve("routerThreads") { _ in
            ["status": "ready", "items": [Self.summary("q1")], "hasMore": true, "unreadThreadCount": 1]
        }
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        await until { inbox.threads.list.status == .ready }
        XCTAssertTrue(inbox.allThreadsHaveMore)
        for filter in [TaskListFilter(statuses: [.done]), TaskListFilter(schedules: [TaskListFilter.scheduled])] {
            inbox.filter = filter
            XCTAssertFalse(inbox.showsThreadsInAll)
            XCTAssertFalse(inbox.allThreadsHaveMore, "\(filter)")
        }
        inbox.filter = TaskListFilter(origins: ["slack"])
        XCTAssertTrue(inbox.showsThreadsInAll)
        XCTAssertTrue(inbox.allThreadsHaveMore)
    }

    /// A Workspace with only Router threads: a filter that hides them offers Clear Filters, and Unread only with
    /// every thread read offers to show read rows, rather than saying nothing arrived.
    func testAllEmptyStateCountsRouterThreads() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.serve("routerThreads") { topic in
            let unreadOnly = topic["unreadOnly"] as? String == "true"
            return ["status": "ready", "items": unreadOnly ? [] : [Self.summary("q1", unread: false)], "hasMore": false,
                    "unreadThreadCount": 0]
        }
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        await until { inbox.threads.list.status == .ready }
        XCTAssertEqual(inbox.allEmptyState(tasks: []), .caughtUp)

        inbox.filter = TaskListFilter(statuses: [.done])
        XCTAssertEqual(inbox.allEmptyState(tasks: []), .filtered(hidden: 1))
        inbox.filter = TaskListFilter(origins: ["slack"])
        XCTAssertEqual(inbox.allEmptyState(tasks: []), .filtered(hidden: 1))

        inbox.clearFilters()
        inbox.unreadOnly = true
        try await eventually { harness.core.topics("routerThreads").contains { $0["unreadOnly"] as? String == "true" } }
        await until { inbox.threads.list.status == .ready && inbox.threads.list.items.isEmpty }
        XCTAssertEqual(inbox.allEmptyState(tasks: []), .caughtUp)
        XCTAssertTrue(inbox.allHidesRead(tasks: []))
    }

    /// Unread only is one switch for Tasks and threads, and leaves the tab bar's dot to every unread row.
    func testUnreadOnlyNarrowsTasksAndThreadsTogether() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.serve("routerThreads") { _ in
            ["status": "ready", "items": [Self.summary("q1")], "hasMore": false, "unreadThreadCount": 1]
        }
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store,
                             unreadOnly: inbox.unreadOnly)
        await until { inbox.threads.list.status == .ready }

        inbox.unreadOnly = true
        XCTAssertTrue(inbox.threads.unreadOnly)
        try await eventually { harness.core.topics("routerThreads").contains { $0["unreadOnly"] as? String == "true" } }
        await until { inbox.threads.list.status == .ready }
        XCTAssertTrue(inbox.tabUnread(tasks: []), "The tab bar's dot counts every unread thread")

        // Another Workspace's threads keep the switch.
        inbox.threads.follow(.init(workspaceID: "w2", groupID: "g2", conversationID: "router-2"), store: harness.store,
                             unreadOnly: inbox.unreadOnly)
        XCTAssertTrue(inbox.threads.unreadOnly)
        inbox.unreadOnly = false
        XCTAssertFalse(inbox.threads.unreadOnly)
    }

    /// In All, Mark All as Read reads the Tasks shown and every Router thread.
    func testMarkAllAsReadInAllReadsTasksAndThreads() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.serve("routerThreads") { _ in
            ["status": "ready", "items": [Self.summary("q1")], "hasMore": false, "unreadThreadCount": 1]
        }
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        inbox.threads.follow(.init(workspaceID: "w1", groupID: "g1", conversationID: "router"), store: harness.store)
        await until { inbox.threads.list.status == .ready }

        inbox.markAllRead(tasks: [.withStatus("t1", "ready_for_review", updatedAt: 1_797_575_633)])
        try await eventually { !harness.core.calls("routerThreads.markAllRead").isEmpty }
        XCTAssertEqual(harness.core.calls("routerThreads.markAllRead").first?["conversation"] as? String, "router")
        let seen = harness.core.calls("marks.mark").first { $0["kind"] as? String == "taskReviewSeen" }
        XCTAssertEqual((seen?["entries"] as? [[Any]])?.first?.first as? String, "t1")
    }

    // MARK: Inbox row context

    /// A Task carries the thread it came from and a member's newest words, from the core's list and from the
    /// server's summary alike; blank values read as none.
    func testTaskAndThreadDecodeTheirContext() throws {
        let listed = TaskSummary.listed("t1", title: "整理 release notes", status: "active", section: "in_progress", updatedAt: 1,
                                        extra: ["originThreadPreview": "  把这周的 release notes 整理一下 ",
                                                "originThreadRootMessageId": "m1",
                                                "latestCollabMessage": ["userId": "u2", "userName": "Lin", "text": " 我来补测试 "]])
        XCTAssertEqual(listed.originThreadPreview, "把这周的 release notes 整理一下")
        XCTAssertEqual(listed.originThreadRootMessageID, "m1")
        XCTAssertEqual(listed.latestCollabMessage, CollabLatestMessage(userID: "u2", userName: "Lin", text: "我来补测试"))
        let summary = try XCTUnwrap(TaskSummary(summary: [
            "id": "t2", "group_id": "g1", "title": "T", "origin_thread_preview": "Root", "origin_thread_root_message_id": "m2",
            "latest_collab_message": ["user_id": "u3", "user_name": "Ada", "text": "Done"],
        ] as NSDictionary))
        XCTAssertEqual(summary.originThreadPreview, "Root")
        XCTAssertEqual(summary.originThreadRootMessageID, "m2")
        XCTAssertEqual(summary.latestCollabMessage, CollabLatestMessage(userID: "u3", userName: "Ada", text: "Done"))
        // What the Worker said last, under either spelling of its key.
        XCTAssertEqual(TaskSummary.listed("t4", extra: ["latestAgentText": " Sent two reminders. "]).latestAgentText,
                       "Sent two reminders.")
        XCTAssertEqual(TaskSummary(summary: ["id": "t5", "group_id": "g1", "title": "T", "latest_agent_text": "Done"]
                                   as NSDictionary)?.latestAgentText, "Done")
        let blank = TaskSummary.listed("t3", title: "T", status: "active", section: "in_progress", updatedAt: 1,
                                       extra: ["originThreadPreview": "  ", "latestCollabMessage": ["userId": "u2", "text": " "]])
        XCTAssertNil(blank.originThreadPreview)
        XCTAssertNil(blank.latestCollabMessage)

        var json = Self.summary("q1")
        json["taskTitle"] = " 修复 build-2 的 SSH 配置 "
        json["taskConversationId"] = "t9"
        let thread = try XCTUnwrap(ChatThreadSummary(json as NSDictionary))
        XCTAssertEqual(thread.taskTitle, "修复 build-2 的 SSH 配置")
        XCTAssertEqual(thread.taskConversationID, "t9")
        var snake = Self.summary("q2")
        snake["task_title"] = "Deploy"
        snake["task_conversation_id"] = "t8"
        XCTAssertEqual(ChatThreadSummary(snake as NSDictionary)?.taskTitle, "Deploy")
        XCTAssertEqual(ChatThreadSummary(snake as NSDictionary)?.taskConversationID, "t8")
        XCTAssertNil(ChatThreadSummary(Self.summary("q3") as NSDictionary)?.taskTitle)
    }

    /// A member's words in a Collaborative Task lead its row, with who wrote small above (you, their name, a People
    /// name, or someone; a blank name is none) and the Task under it; a Task from a Router thread reads as any other.
    func testInboxTaskRowSaysWhoWroteOrWhereItCameFrom() throws {
        func task(_ extra: [String: Any], title: String = "Release notes") -> TaskSummary {
            .listed("t1", title: title, status: "active", section: "in_progress", updatedAt: 1, extra: extra)
        }
        let names = ["u4": "Grace", "u7": "   "]
        func context(_ extra: [String: Any], title: String = "Release notes") -> InboxRowContext? {
            InboxRowContext.of(task(extra, title: title), selfID: "me") { names[$0] }
        }
        let origin: [String: Any] = ["originThreadPreview": "Sort out this week's\nrelease notes"]
        XCTAssertNil(context([:]))
        XCTAssertNil(context(origin), "The thread a Task came from adds no line")

        func said(_ message: [String: Any], title: String = "Release notes") -> InboxRowContext? {
            context(origin.merging(["latestCollabMessage": message] as [String: Any]) { $1 }, title: title)
        }
        XCTAssertEqual(said(["userId": "me", "userName": "Me", "text": "Pushed\n  the fix"]),
                       .collab(speaker: "You", text: "Pushed the fix", place: "Release notes"))
        XCTAssertEqual(said(["userId": "u2", "userName": "Lin", "text": "Looks good"])?.overline, "Lin")
        XCTAssertEqual(said(["userId": "u4", "text": "On it"])?.overline, "Grace")
        XCTAssertEqual(said(["userId": "u7", "text": "?"])?.overline, "Someone", "A blank People name is no name")
        XCTAssertEqual(said(["userId": "u5", "text": "?"])?.overline, "Someone")
        XCTAssertEqual(said(["userId": "me", "text": "Done"], title: "  ")?.source, InboxSource(kind: .task, target: "Task"))
        let collab = try XCTUnwrap(said(["userId": "u2", "userName": "Lin", "text": "Looks good"]))
        XCTAssertEqual(collab.text, "Looks good")
        XCTAssertEqual(collab.source.spoken, "In Release notes")

        XCTAssertEqual(InboxRow.spoken(task: task([:]), context: collab, unread: true), "Unread, Lin, Looks good, In Release notes")
        XCTAssertEqual(InboxRow.spoken(task: task(origin), context: context(origin), unread: false), "Release notes, In progress")
        XCTAssertEqual(InboxRow.spoken(task: task([:]), context: nil, unread: false), "Release notes, In progress")
    }

    /// Every Inbox row takes the desktop's shape: who it is from with what happened on their corner, then its lines.
    func testInboxRowsTakeTheDesktopShape() throws {
        func task(_ extra: [String: Any], status: String = "active") -> TaskSummary {
            TaskSummary.withStatus("t1", status, updatedAt: 1, extra: extra.merging(["title": "Invoice reminders"]) { $1 })
        }
        func item(_ task: TaskSummary, unread: Bool = false) -> InboxItem {
            InboxItem.task(task, unread: unread, pinned: false,
                           context: InboxRowContext.of(task, selfID: "me") { $0 == "u-lin" ? "Lin Chen" : nil },
                           own: ("me", "Sam Rivera")) { $0 == "u-lin" ? ("Lin Chen", nil) : nil }
        }
        // Plain: the title over what the Worker said last, or where the Task stands; Comma's mark with its status.
        let plain = item(task(["latestAgentText": "Sent two reminders."]))
        XCTAssertEqual(plain.avatar, .origin(nil))
        XCTAssertEqual(plain.badge, .status(.inProgress))
        XCTAssertNil(plain.eyebrow)
        XCTAssertEqual(plain.title, "Invoice reminders")
        XCTAssertEqual(plain.subtitle, "Sent two reminders.")
        XCTAssertNil(plain.footer)
        XCTAssertEqual(item(task([:], status: "completed")).subtitle, String(localized: TaskBucket.done.label))
        XCTAssertEqual(item(task([:], status: "completed")).badge, InboxBadge(icon: "central-circle-check-fill", tone: .success, shape: .round))
        // Asked from Slack: Slack's mark. Asked for by a person: their face.
        XCTAssertEqual(item(task(["origin": "slack"])).avatar, .origin("slack"))
        XCTAssertEqual(item(task(["origin": "task_request", "requestedBy": ["name": "Ada"]] as [String: Any])).avatar,
                       .person(name: "Ada", source: nil))

        // Made in a Router thread: two lines as any other, with no line naming the thread under its title.
        let thread: [String: Any] = ["originThreadPreview": "Can the three build machines share one identity?"]
        let made = item(task(thread.merging(["latestAgentText": "Rotated keys on build-01."] as [String: Any]) { $1 },
                             status: "ready_for_review"),
                        unread: true)
        XCTAssertNil(made.eyebrow)
        XCTAssertNil(made.footer)
        XCTAssertEqual(made.title, "Invoice reminders")
        XCTAssertEqual(made.subtitle, "Rotated keys on build-01.")
        XCTAssertEqual(made.badge, InboxBadge(icon: "central-exclamation-circle-fill", tone: .warning, shape: .round))
        XCTAssertEqual(item(task(thread, status: "ready_for_review")).subtitle, String(localized: TaskBucket.needsReview.label))

        // Together: who spoke, with their face (the member's own name for their own words) and the people badge.
        let lin = item(task(["latestCollabMessage": ["userId": "u-lin", "text": "Thursday?"]] as [String: Any]))
        XCTAssertEqual(lin.avatar, .person(name: "Lin Chen", source: nil))
        XCTAssertEqual(lin.badge, .together)
        XCTAssertEqual(lin.eyebrow, "Lin Chen")
        XCTAssertTrue(lin.layered)
        XCTAssertEqual(lin.title, "Thursday?")
        let mine = item(task(["latestCollabMessage": ["userId": "me", "text": "Done"]] as [String: Any]))
        XCTAssertEqual(mine.avatar, .person(name: "Sam Rivera", source: nil))
        XCTAssertEqual(mine.eyebrow, "You")

        // A thread: where it was asked from, no badge, two lines: its newest reply over the thread it is in, with no
        // reply count.
        var json = Self.summary("q1", unread: true)
        json["rootPlatformSource"] = "slack"
        let row = InboxItem.thread(try XCTUnwrap(ChatThreadSummary(json as NSDictionary)))
        XCTAssertEqual(row.avatar, .origin("slack"))
        XCTAssertNil(row.badge)
        XCTAssertNil(row.eyebrow)
        XCTAssertFalse(row.layered)
        XCTAssertEqual(row.title, "已确认三台机器可共用同一个身份")
        XCTAssertEqual(row.footer, InboxSource(kind: .thread, target: "你看一下这个命令"))
        XCTAssertFalse(InboxRow.spoken(row).contains("replies"))
    }

    /// The badge sits in a hole cut from the avatar: between them the row's own background shows, with no ring painted.
    func testInboxBadgeSitsInAHoleCutFromTheAvatar() throws {
        func alpha(_ view: some View, at point: CGPoint) throws -> UInt8 {
            let renderer = ImageRenderer(content: view.frame(width: 48, height: 48, alignment: .topLeading))
            renderer.scale = 3
            renderer.isOpaque = false
            let image = try XCTUnwrap(renderer.cgImage)
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: -point.x * 3, y: -(CGFloat(image.height) - point.y * 3 - 1), width: CGFloat(image.width),
                                           height: CGFloat(image.height)))
            return pixel[3]
        }
        let avatar = InboxAvatarView(avatar: .origin(nil), badge: .status(.done))
        // Between the badge (8pt round its centre at 29, 29) and the hole's edge (10pt), towards the avatar's centre.
        let gap = CGPoint(x: 29 - 9 * 0.7071, y: 29 - 9 * 0.7071)
        XCTAssertEqual(try alpha(avatar, at: gap), 0, "The hole shows what is behind the row")
        XCTAssertEqual(try alpha(avatar, at: CGPoint(x: 10, y: 16)), 255, "The avatar itself is solid")
        XCTAssertEqual(try alpha(avatar, at: CGPoint(x: 29, y: 29)), 255, "The badge fills the hole's middle")
        XCTAssertEqual(try alpha(InboxAvatarView(avatar: .origin(nil), badge: nil), at: gap), 255, "No badge, no hole")
        let running = InboxAvatarView(avatar: .origin(nil), badge: .status(.inProgress, spins: false))
        XCTAssertEqual(try alpha(running, at: CGPoint(x: 29, y: 29)), 0, "A loader has no ground")

        // Right to left, the badge and its hole stand together on the mirrored corner: the layout mirrors both.
        let mirrored = avatar.environment(\.layoutDirection, .rightToLeft)
        XCTAssertEqual(try alpha(mirrored, at: CGPoint(x: 32 - gap.x, y: gap.y)), 0, "The hole follows the badge")
        XCTAssertEqual(try alpha(mirrored, at: CGPoint(x: 32 - 29, y: 29)), 255, "The badge fills the mirrored hole")
        XCTAssertEqual(try alpha(mirrored, at: gap), 255, "No hole left behind on the other corner")
    }

    /// A thread row: its reply count small above, even when it started a Task; the newest reply as its words; and the
    /// thread it is in under them, named by its first message or, when that is the words, by the Router, so no line
    /// repeats another. VoiceOver reads the lines in order.
    func testInboxThreadRowLeadsWithItsReply() throws {
        func thread(_ task: String?, reply: String? = "好的") throws -> ChatThreadSummary {
            var json = Self.summary("q1", unread: false)
            json["rootPreview"] = "把这周的 release notes 整理一下"
            json["lastReplyPreview"] = reply
            if let task { json["taskTitle"] = task }
            return try XCTUnwrap(ChatThreadSummary(json as NSDictionary))
        }
        let root = InboxSource(kind: .thread, target: "把这周的 release notes 整理一下")
        XCTAssertEqual(InboxThreadRow.lines(try thread("整理 release notes")), .init(main: "好的", source: root))
        XCTAssertEqual(InboxThreadRow.lines(try thread(nil)), .init(main: "好的", source: root))
        XCTAssertEqual(InboxThreadRow.lines(try thread(nil, reply: nil)),
                       .init(main: "把这周的 release notes 整理一下", source: InboxSource(kind: .thread, target: "Router")))
        XCTAssertEqual(InboxThreadRow.spoken(try thread("整理 release notes"), unread: true),
                       "Unread, 好的, Thread in 把这周的 release notes 整理一下")
        XCTAssertEqual(InboxSource(kind: .thread, target: "Router").label, "Thread in Router")
        XCTAssertEqual(InboxSource(kind: .thread, target: "Router").spoken, "Thread in Router")
        XCTAssertEqual(InboxSource(kind: .task, target: "Release").label, "In Release")
        XCTAssertEqual(InboxSource(kind: .task, target: "Release").spoken, "In Release")
        // The Task it started and the reply count stay off the row: the reply, then the thread it is in.
        let started = InboxItem.thread(try thread("整理 release notes"))
        XCTAssertNil(started.eyebrow)
        XCTAssertEqual(started.footer, root)

        // A reply that waits on the member says so, and the thread is still named by its first message.
        var asking = Self.summary("q1", unread: true)
        asking["rootPreview"] = "把这周的 release notes 整理一下"
        asking["lastReplyPreview"] = nil
        asking["hasPendingCard"] = true
        let waiting = try XCTUnwrap(ChatThreadSummary(asking as NSDictionary))
        XCTAssertEqual(InboxThreadRow.lines(waiting), .init(main: "Waiting for you", source: root, waiting: true))
        XCTAssertEqual(InboxThreadRow.spoken(waiting, unread: true),
                       "Unread, Waiting for you, Thread in 把这周的 release notes 整理一下")
    }

    /// At the largest text size on the narrowest phone, a row's small top line keeps to the row: the age and counts
    /// drop under it rather than push it out.
    func testInboxRowTopLineKeepsToTheRowAtAccessibilitySizes() throws {
        var json = Self.summary("q1", replies: 128)
        json["taskTitle"] = "核对三台构建机的部署命令并整理回滚步骤"
        json["muted"] = true
        let thread = try XCTUnwrap(ChatThreadSummary(json as NSDictionary))
        let task = TaskSummary.listed("t1", title: "迁移 CI 到新构建机", status: "active", section: "in_progress",
                                      updatedAt: 1, extra: ["loop": ["kind": "scheduled", "runs": true]])
        let collab = InboxRowContext.collab(speaker: "Someone with a long name", text: "Done", place: "迁移 CI")
        let width: CGFloat = 320
        func measured(_ view: some View) -> CGFloat {
            UIHostingController(rootView: view.environment(\.dynamicTypeSize, .accessibility5))
                .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).width
        }
        XCTAssertLessThanOrEqual(measured(InboxThreadRow(thread: thread) {}), width + 0.5)
        XCTAssertLessThanOrEqual(measured(InboxRow(task: task, unread: true, pinned: true, context: collab) {}), width + 0.5)
    }

    /// Every Inbox row, read or unread, a Task's or a thread's, stands its glyph and its words in the same columns, and
    /// the day headers start in the glyphs' column; Task rows elsewhere keep their own.
    func testInboxRowsShareTheirColumnsReadOrUnread() async throws {
        func thread(_ id: String, unread: Bool) throws -> ChatThreadSummary {
            var json = Self.summary(id, unread: unread)
            json["taskTitle"] = "整理 release notes"
            return try XCTUnwrap(ChatThreadSummary(json as NSDictionary))
        }
        let task = TaskSummary.listed("t1", title: "迁移 CI 到新构建机", status: "active", section: "in_progress", updatedAt: 1)
        let collab = InboxRowContext.collab(speaker: "Lin", text: "Done", place: "迁移 CI")
        let fromThread = TaskSummary.listed("t2", title: "整理 release notes", status: "active", section: "in_progress",
                                            updatedAt: 1, extra: ["originThreadPreview": "把这周的 release notes 整理一下"])
        let rows: [(String, AnyView)] = [
            ("unread thread", AnyView(InboxThreadRow(thread: try thread("q1", unread: true)) {})),
            ("read thread", AnyView(InboxThreadRow(thread: try thread("q2", unread: false)) {})),
            ("unread Task", AnyView(InboxRow(task: task, unread: true, pinned: false) {})),
            ("read Task", AnyView(InboxRow(task: task, unread: false, pinned: false) {})),
            ("unread collab", AnyView(InboxRow(task: task, unread: true, pinned: false, context: collab) {})),
            ("read collab", AnyView(InboxRow(task: task, unread: false, pinned: false, context: collab) {})),
            ("read from a thread", AnyView(InboxRow(task: fromThread, unread: false, pinned: true) {})),
            ("unread request", AnyView(InboxItemLabel(item: InboxItem(
                avatar: .person(name: "Lin", source: nil), badge: .request(settled: false), unread: true,
                title: "Review the venue", subtitle: "From Lin", date: .now)))),
            ("read join", AnyView(InboxItemLabel(item: InboxItem(
                avatar: .person(name: "Sam", source: nil), badge: .joined, unread: false,
                title: "Sam joined your People", date: .now)))),
        ]
        let header = try await columns(of: InboxDayHeader(day: .now))
        for (name, row) in rows {
            // The List places each Inbox row by its inset.
            let edges = ListRowInset.inbox.edges
            let found = try await columns(of: row.padding(.leading, edges.leading).padding(.trailing, edges.trailing))
            let lead = try XCTUnwrap(found[.lead], name)
            XCTAssertEqual(lead.minX, 16, accuracy: 0.5, name)
            XCTAssertEqual(lead.width, 32, accuracy: 0.5, name + ": the 32pt face or mark")
            XCTAssertEqual(try XCTUnwrap(found[.text]?.minX), 60, accuracy: 0.5, name)
            // Unread, the dot stands at the start of the message, level with it, and the message follows; read, the
            // message starts where every line does.
            let title = try XCTUnwrap(found[.title], name)
            // Every row's time ends 16pt from the screen's edge. A row of two lines centres its avatar and ends its
            // second line with the time; a row of three hangs its avatar from the top, its time on the first line.
            let time = try XCTUnwrap(found[.time], name)
            XCTAssertEqual(time.maxX, 390 - 16, accuracy: 0.5, name)
            let text = try XCTUnwrap(found[.text], name)
            if name.contains("collab") {
                XCTAssertEqual(lead.minY, text.minY + 2, accuracy: 0.5, name)
                XCTAssertLessThan(time.maxY, title.minY, name)
            } else if !name.contains("join") {
                XCTAssertEqual(lead.midY, text.midY, accuracy: 0.5, name + ": the avatar is centred on two lines")
                XCTAssertGreaterThan(time.minY, title.maxY, name + ": the time ends the second line")
            }
            if name.hasPrefix("unread") {
                let dot = try XCTUnwrap(found[.dot], name)
                XCTAssertEqual(dot.minX, 60, accuracy: 0.5, name)
                XCTAssertEqual(dot.width, AttentionDot.size, accuracy: 0.1, name)
                XCTAssertEqual(dot.midY, title.midY, accuracy: 0.5, name + ": the dot is level with the message")
                XCTAssertEqual(title.minX, 60 + AttentionDot.size + 6, accuracy: 0.5, name)
            } else {
                XCTAssertNil(found[.dot], name)
                XCTAssertEqual(title.minX, 60, accuracy: 0.5, name)
            }
        }
        XCTAssertEqual(try XCTUnwrap(header[.lead]?.minX), 16, accuracy: 0.5, "day header, level with the avatars")

        // A row another row of its day follows has a faint rule under it, from the words to the row's margin; the
        // day's last row has none.
        let edges = ListRowInset.inbox.edges
        func ruled(_ shown: Bool) async throws -> CGRect? {
            try await columns(of: InboxRow(task: task, unread: true, pinned: false) {}.inboxRowRule(shown)
                .padding(.leading, edges.leading).padding(.trailing, edges.trailing))[.rule]
        }
        let ruledRow = try await ruled(true)
        let rule = try XCTUnwrap(ruledRow)
        XCTAssertEqual(rule.minX, 60, accuracy: 0.5)
        XCTAssertEqual(rule.maxX, 390 - 16, accuracy: 0.5)
        // Half a point, laid on the screen's pixels: one 3x pixel.
        XCTAssertGreaterThan(rule.height, 0)
        XCTAssertLessThanOrEqual(rule.height, 0.5)
        let last = try await ruled(false)
        XCTAssertNil(last)

        // Outside the Inbox a Task row has no unread room and keeps its 10pt margin.
        let plain = try await columns(of: TaskRowLabel(task: task, pinned: false))
        XCTAssertEqual(try XCTUnwrap(plain[.lead]?.minX), 10, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(plain[.lead]?.width), 18, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(plain[.text]?.minX), 38, accuracy: 0.5)
    }

    /// A row with the unread dot counts as unread: a Task by the Inbox's marks, a request while it waits on the
    /// member, an invitation always; a sent request, a join and a muted thread never.
    func testInboxRowsSayWhetherTheyAreUnread() throws {
        let at = Date(timeIntervalSince1970: 1_000)
        let task = TaskSummary.listed("t1", title: "迁移 CI", status: "active", section: "in_progress", updatedAt: 1)
        func thread(unread: Bool, muted: Bool) throws -> InboxFeedItem {
            var json = Self.summary("q1", unread: unread)
            json["muted"] = muted
            return .thread(try XCTUnwrap(ChatThreadSummary(json as NSDictionary)))
        }
        let request = InboxIncomingRequest(id: "req-1", title: "Review", senderID: "lin", senderName: "Lin", createdAt: at)
        func unread(_ item: InboxFeedItem, task taskUnread: Bool = false, waiting: Bool = false) -> Bool {
            item.isUnread(task: { _ in taskUnread }, incoming: { _ in waiting })
        }
        XCTAssertTrue(unread(.entry(.task(task)), task: true))
        XCTAssertFalse(unread(.entry(.task(task)), task: false))
        XCTAssertTrue(unread(try thread(unread: true, muted: false)))
        XCTAssertFalse(unread(try thread(unread: true, muted: true)), "A muted thread never counts")
        XCTAssertFalse(unread(try thread(unread: false, muted: false)))
        XCTAssertTrue(unread(.entry(.incomingRequest(request)), waiting: true))
        XCTAssertFalse(unread(.entry(.incomingRequest(request)), waiting: false))
        XCTAssertTrue(unread(.entry(.collaborationInvite(InboxCollaborationInvite(
            id: "i1", title: "Pick dinner", hostID: "lin", hostName: "Lin", invitedAt: at)))))
        XCTAssertFalse(unread(.entry(.sentRequest(InboxSentRequest(
            id: "s1", title: "Book train", recipientName: "Lin", status: "accepted", taskStatus: nil, updatedAt: at)))))
        XCTAssertFalse(unread(.entry(.peopleJoined(InboxPeopleJoined(
            id: "g1", granteeID: "sam", granteeName: "Sam", acceptedAt: at)))))
    }

    /// An unread row stands on its own soft surface, read rows on the page, and no row is ever drawn faded; the
    /// badge's hole on an unread row shows that surface.
    func testUnreadInboxRowsStandOnTheirOwnSurface() throws {
        let task = TaskSummary.withStatus("t1", "completed", updatedAt: 1, extra: ["title": "迁移 CI 到新构建机"])
        let collab = InboxRowContext.collab(speaker: "Lin", text: "Done", place: "迁移 CI")
        /// The row drawn on nothing, in light: its pixels, top-left first, 3 to a point.
        func drawn(_ view: some View) throws -> (pixel: (CGPoint) -> [UInt8], maxAlpha: UInt8) {
            let renderer = ImageRenderer(content: view.frame(width: 390).environment(\.colorScheme, .light))
            renderer.scale = 3
            renderer.isOpaque = false
            let image = try XCTUnwrap(renderer.cgImage)
            let width = image.width, height = image.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let maxAlpha = stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }.max() ?? 0
            return ({ point in
                let offset = (Int(point.y * 3) * width + Int(point.x * 3)) * 4
                return Array(pixels[offset..<offset + 4])
            }, maxAlpha)
        }
        let surface: [UInt8] = [0xF5, 0xF5, 0xF5, 0xFF]
        // Above the words, inside the row's 10pt top padding.
        let margin = CGPoint(x: 120, y: 4)
        let unread = try drawn(InboxRow(task: task, unread: true, pinned: false, context: collab) {})
        XCTAssertEqual(unread.pixel(margin), surface, "An unread row stands on its surface")
        let read = try drawn(InboxRow(task: task, unread: false, pinned: false, context: collab) {})
        XCTAssertEqual(read.pixel(margin)[3], 0, "A read row stands on the page")
        XCTAssertEqual(read.maxAlpha, 255, "A read row is drawn whole")
        let thread = try XCTUnwrap(ChatThreadSummary(Self.summary("q1", unread: false) as NSDictionary))
        XCTAssertEqual(try drawn(InboxThreadRow(thread: thread) {}).maxAlpha, 255)

        // The badge's hole, between the badge and the avatar (a three-line row: the avatar 12pt in and 12pt down).
        let hole = CGPoint(x: 12 + 29 - 9 * 0.7071, y: 12 + 29 - 9 * 0.7071)
        XCTAssertEqual(unread.pixel(hole), surface, "The hole shows the unread surface, with no ring of the page's colour")
        XCTAssertEqual(read.pixel(hole)[3], 0, "On a read row it shows the page")
    }

    /// Comma's own mark is drawn in the page's colour on a disc in the ink's: dark on light, light on dark; an app's
    /// mark stays white on its brand colour.
    func testCommaMarkTurnsWithTheAppearance() throws {
        func pixel(_ view: some View, _ scheme: ColorScheme, at point: CGPoint) throws -> [UInt8] {
            let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
            renderer.scale = 3
            renderer.isOpaque = false
            let image = try XCTUnwrap(renderer.cgImage)
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: -point.x * 3, y: -(CGFloat(image.height) - point.y * 3 - 1),
                                           width: CGFloat(image.width), height: CGFloat(image.height)))
            return pixel
        }
        let comma = InboxOriginAvatar(origin: nil)
        // The disc's rim, outside the mark; the mark's body, left of its centre.
        let rim = CGPoint(x: 16, y: 2), mark = CGPoint(x: 11, y: 14)
        XCTAssertEqual(try pixel(comma, .light, at: rim), [0x1A, 0x1B, 0x1E, 0xFF], "Light: a dark disc")
        XCTAssertEqual(try pixel(comma, .light, at: mark), [0xFF, 0xFF, 0xFF, 0xFF], "Light: a white mark")
        XCTAssertEqual(try pixel(comma, .dark, at: rim), [0xFF, 0xFF, 0xFF, 0xFF], "Dark: a white disc")
        XCTAssertEqual(try pixel(comma, .dark, at: mark), [0x0F, 0x0F, 0x10, 0xFF], "Dark: a dark mark")
        XCTAssertEqual(try pixel(InboxOriginAvatar(origin: "slack"), .dark, at: rim), [0x4A, 0x15, 0x4B, 0xFF],
                       "An app keeps its colour")
        // iMessage uses the full-bleed glossy Messages logo (vertical green gradient), not a flat #34C759 disc.
        let imessage = InboxOriginAvatar(origin: "imessage")
        let imTop = try pixel(imessage, .light, at: CGPoint(x: 16, y: 2))
        let imBottom = try pixel(imessage, .light, at: CGPoint(x: 16, y: 30))
        XCTAssertGreaterThan(Int(imTop[1]) - Int(imBottom[1]), 20,
                             "iMessage avatar should render the gradient Messages logo (top=\(imTop), bottom=\(imBottom))")
    }

    /// The rule under a row is drawn only between two read rows of a day: an unread row's surface sets it apart.
    func testInboxRulesRunOnlyBetweenReadRows() {
        XCTAssertEqual(InboxRowRule.shown(unread: [false, false, true, false, false, false]),
                       [true, false, false, true, true, false])
        XCTAssertEqual(InboxRowRule.shown(unread: [true, true]), [false, false])
        XCTAssertEqual(InboxRowRule.shown(unread: [false]), [false], "Never under a day's last row")
        XCTAssertEqual(InboxRowRule.shown(unread: []), [])
    }

    /// Where a view's marked Inbox columns stand on a 390pt screen: the leftmost of each.
    private func columns(of view: some View) async throws -> [InboxColumn: CGRect] {
        let found = FoundColumns()
        let probed = view.frame(width: 390, alignment: .leading)
            .overlayPreferenceValue(InboxColumnKey.self) { anchors in
                GeometryReader { proxy in
                    Color.clear.onAppear {
                        for (column, marks) in anchors {
                            found.columns[column] = marks.map { proxy[$0] }.min { $0.minX < $1.minX }
                        }
                    }
                }
            }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        window.rootViewController = UIHostingController(rootView: probed)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        // A view with no marks reports none: give it a moment rather than wait for one.
        let deadline = Date.now.addingTimeInterval(1)
        while found.columns.isEmpty && Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return found.columns
    }

    /// A request opened from a notification leaves Threads for All, closing the thread open over it.
    func testRequestDeepLinkSelectsTasksAndRequests() async throws {
        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        let inbox = InboxModel()
        inbox.load(account: "phone-user", store: harness.store)
        inbox.category = .threads
        let host = UIHostingController(rootView: InboxView(store: harness.store)
            .environment(inbox).environment(AppNavigation(tab: .inbox)))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(inbox.category, .threads)
        // A thread is open over the list: the request still comes forward instead of being swallowed under it.
        inbox.openThread = RouterThreadRoute(workspaceID: "w1", groupID: "g1", conversationID: "router", rootID: "q1")
        try await Task.sleep(for: .milliseconds(100))
        harness.store.revealInbox(.taskRequest(id: "req-1"))
        await until { inbox.category == .all && inbox.openThread == nil }
    }

    // MARK: Notifications

    /// A tapped reply opens its thread: the payload's root when it names one, else the thread whose newest reply it
    /// is; a root message opens none.
    func testNotificationFindsTheThreadOfAReply() async throws {
        let payload: [AnyHashable: Any] = ["type": "router_message", "session_id": "s", "workspace_id": "w1", "group_id": "g1",
                                           "conversation_id": "router", "message_id": "r3", "thread_root_message_id": "q1"]
        XCTAssertEqual(NativeNotificationRoute(payload)?.threadRootID, "q1")
        var root = payload; root["thread_root_message_id"] = "r3"
        XCTAssertNil(NativeNotificationRoute(root)?.threadRootID)

        let harness = try StoreHarness(routerThreads: true)
        await harness.start()
        harness.core.serve("routerThreads") { _ in ["status": "ready", "items": [Self.summary("q7", last: "r77")]] }
        let found = await harness.store.routerThreadRoot(of: "r77", hint: nil)
        XCTAssertEqual(found, "q7")
        let hinted = await harness.store.routerThreadRoot(of: "r77", hint: "q1")
        XCTAssertEqual(hinted, "q1")
        let none = await harness.store.routerThreadRoot(of: "m-root", hint: nil)
        XCTAssertNil(none)
    }
}

/// Counts calls from any thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
    var count: Int { lock.withLock { value } }
}

/// The Inbox columns a probed view reported.
@MainActor private final class FoundColumns { var columns: [InboxColumn: CGRect] = [:] }
