import Foundation
@testable import Comma

/// A Router chat with threads, as the core gives it: two asks with Router replies (one with a member's follow-up
/// after another thread), a Router notice, an ask whose reply is streaming, and the Inbox's thread list. Synthetic
/// values only.
enum RouterThreadFixtures {
    nonisolated(unsafe) static var now = Date().timeIntervalSince1970 * 1000

    static func at(minutesAgo: Double) -> Double { now - minutesAgo * 60_000 }

    static func message(_ id: String, user: Bool, seq: Int, text: String, root: String? = nil, reply: String? = nil,
                        minutesAgo: Double, summary: [String: Any]? = nil) -> [String: Any] {
        var json: [String: Any] = ["messageId": id, "role": user ? "user" : "assistant", "actorType": user ? "user" : "agent",
                                   "text": text, "seq": seq, "createdAt": at(minutesAgo: minutesAgo)]
        if user { json["createdBy"] = "current"; json["display"] = ["body": text] }
        if let root { json["threadRootMessageId"] = root; json["replyToMessageId"] = reply ?? root }
        if let summary { json["threadSummary"] = summary }
        return json
    }

    static func summary(_ root: String, rootPreview: String, replies: Int, lastSeq: Int, last: String, preview: String,
                        minutesAgo: Double, unread: Bool, muted: Bool = false, user: Bool = true) -> [String: Any] {
        var participants: [[String: Any]] = [["actorType": "agent", "agentId": "agt_router", "authorName": "Comma"]]
        if user { participants.append(["actorType": "user", "userId": "phone-user", "authorName": "Lin"]) }
        return ["rootMessageId": root, "rootSeq": 1, "rootPreview": rootPreview, "rootActorType": "user",
                "replyCount": replies, "lastReplySeq": lastSeq, "lastReplyMessageId": last, "lastReplyAt": at(minutesAgo: minutesAgo),
                "lastReplyPreview": preview, "lastReplyActorType": "agent", "participants": participants,
                "hasPendingCard": false, "unread": unread, "muted": muted, "readSeq": unread ? 1 : lastSeq]
    }

    static let ask1 = "帮我看看这条部署命令能不能同时跑在三台构建机上"
    static let ask2 = "明早 9 点提醒我看 CI 报告"
    static let notice = "昨晚的 3 个 PR 都已合并，Staging 部署完成。"
    static let ask4 = "把这周的 release notes 整理一下"

    static var deploySummary: [String: Any] {
        summary("u1", rootPreview: ask1, replies: 6, lastSeq: 11, last: "a1f",
                preview: "好，开始按顺序执行，完成后在这里告诉你。", minutesAgo: 3, unread: true)
    }
    static var remindSummary: [String: Any] {
        summary("u2", rootPreview: ask2, replies: 1, lastSeq: 7, last: "a2", preview: "好的，明早 9:00 提醒你。",
                minutesAgo: 26, unread: false, user: false)
    }

    static var replies: [[String: Any]] {
        [message("a1", user: false, seq: 2, text: "可以，但三台机器需要用同一个 SSH 身份登录。", root: "u1", minutesAgo: 40),
         message("u1b", user: true, seq: 3, text: "它们现在用的是同一个吗？", root: "u1", reply: "a1", minutesAgo: 38),
         message("a1c", user: false, seq: 4, text: "我检查一下 `~/.ssh/config`。", root: "u1", reply: "u1b", minutesAgo: 37),
         message("a1d", user: false, seq: 5, text: "已确认三台机器可共用同一个身份，按 `build-1 → build-2 → build-3` 的顺序执行即可。",
                 root: "u1", reply: "a1c", minutesAgo: 35)]
    }

    static var tail: [[String: Any]] {
        [message("u1e", user: true, seq: 10, text: "那就按这个顺序跑吧", root: "u1", reply: "a1d", minutesAgo: 4),
         message("a1f", user: false, seq: 11, text: "好，开始按顺序执行，完成后在这里告诉你。", root: "u1", reply: "u1e", minutesAgo: 3)]
    }

    /// The Router chat's messages: roots only (`main`), or every message (`all`).
    static func chat(scope: String?) -> [String: Any] {
        let u1 = message("u1", user: true, seq: 1, text: ask1, minutesAgo: 42, summary: deploySummary)
        let u2 = message("u2", user: true, seq: 6, text: ask2, minutesAgo: 27, summary: remindSummary)
        let a2 = message("a2", user: false, seq: 7, text: "好的，明早 9:00 提醒你。", root: "u2", minutesAgo: 26)
        let a3 = message("a3", user: false, seq: 8, text: notice, minutesAgo: 20)
        let u4 = message("u4", user: true, seq: 9, text: ask4, minutesAgo: 1)
        let messages = scope == "main" ? [u1, u2, a3, u4] : [u1] + replies + [u2, a2, a3, u4] + tail
        let draft: [String: Any] = ["draftId": "d4", "responseKey": "k4", "sourceMessageIds": ["u4"],
                                    "text": "正在汇总本周合并的 12 个 PR，按功能、修复和性能分组…", "status": "streaming",
                                    "threadRootMessageId": "u4"]
        return ["revision": 3, "state": [
            "status": "ready", "loaded": true, "connection": "live", "draft": "",
            "conversation": ["id": "router", "kind": "user_chat"],
            "serverMessages": messages, "assistantDraft": draft,
            "reply": ["coming": true, "streaming": true],
            "unreadThreadCount": 1, "appliedScope": scope ?? "all",
        ]]
    }

    static var thread: [String: Any] {
        ["status": "ready", "root": message("u1", user: true, seq: 1, text: ask1, minutesAgo: 42),
         "summary": deploySummary, "messages": replies + tail, "pending": [],
         "hasOlder": false, "loadingOlder": false, "draft": ""]
    }

    static var threads: [String: Any] {
        ["status": "ready", "hasMore": false, "unreadThreadCount": 1, "threadsIndexed": true, "items": [
            // Asked here, unread; one that waits on the member; one asked from Slack that started a Task; a muted one.
            deploySummary,
            summary("u5", rootPreview: "晨报：今天 3 个会议，下午 2 点前要回两封邮件", replies: 2, lastSeq: 14, last: "a5",
                    preview: "要把下午的评审挪到明天吗？", minutesAgo: 26, unread: true)
                .merging(["hasPendingCard": true] as [String: Any]) { $1 },
            summary("u6", rootPreview: "把周五的会议纪要整理成周报", replies: 3, lastSeq: 18, last: "a6",
                    preview: "已根据周五的会议纪要起草周报。", minutesAgo: 48, unread: false)
                .merging(["taskTitle": "周五会议周报", "taskConversationId": "t6", "rootPlatformSource": "slack"] as [String: Any]) { $1 },
            remindSummary.merging(["muted": true, "lastReplyAt": at(minutesAgo: 180)] as [String: Any]) { $1 },
            summary("u0", rootPreview: "周报模板改成中英双语，标题保持英文", replies: 2, lastSeq: 0, last: "a0",
                    preview: "模板已更新，下周起按新格式生成。", minutesAgo: 60 * 26, unread: false, muted: true),
        ]]
    }

    /// Tasks in the list: one a Router thread started that its Worker answered, one a member last wrote in, and one plain.
    @MainActor static func listTasks(_ store: CommaStore) {
        store.tasks = [.listed("t1", title: "整理本周 release notes", status: "ready_for_review", section: "needs_review",
                               updatedAt: at(minutesAgo: 12), group: "g1",
                               extra: ["originThreadPreview": "把这周的 release notes 整理一下", "originThreadRootMessageId": "u4",
                                       "latestAgentText": "草稿已按功能、修复和性能分好组，等你过目。"]),
                       .listed("t3", title: "迁移 CI 到新构建机", updatedAt: at(minutesAgo: 8), group: "g1",
                               extra: ["latestCollabMessage": ["userId": "u-lin", "userName": "Lin",
                                                               "text": "我这边的分支已经合进去了，可以开始跑回归。"]]),
                       .listed("t2", title: "修复 build-2 的 SSH 配置", updatedAt: at(minutesAgo: 50), group: "g1",
                               extra: ["latestAgentText": "已更新 build-2 的 SSH 配置，正在验证登录。"])]
        store.tasksLoaded = true
    }

    /// Serves the chat, its threads and the Router settings on `core`.
    static func configure(_ core: FakeCore) {
        core.serve("chatView") { topic in
            topic["conversation"] as? String == "router" ? chat(scope: topic["scope"] as? String) : nil
        }
        core.serve("routerThreadMessages") { _ in thread }
        core.serve("routerThreads") { _ in threads }
        core.serve("router") { _ in ["name": "Comma", "reply_style": "chat"] }
        core.on("router.refresh") { _ in ["name": "Comma", "reply_style": "chat"] }
        core.on("notifications.readRouter") { _ in ["conversationId": "router", "unreadCount": 0] }
    }
}
