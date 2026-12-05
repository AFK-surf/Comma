import Testing
import Foundation
import CommaCore
@testable import Comma

@Suite("Chat Task presentation")
struct ChatTaskPresentationTests {
    private func row(
        id: String,
        isUser: Bool = false,
        messageType: String? = nil,
        inlineIDs: [String] = [],
        refIDs: [String] = [],
        refGroups: [String: String] = [:],
        parts overrideParts: [ChatPart]? = nil,
        markdown: CoreJSON? = nil
    ) -> ChatRow {
        let parts = overrideParts ?? inlineIDs.map {
            ChatPart.task(conversationID: $0, title: "Task \($0)", section: "in_progress", unavailable: false)
        }
        let refs = refIDs.map {
            ChatRef(conversationID: $0, groupID: refGroups[$0], kind: "agent_task", title: "Task \($0)", status: "active")
        }
        let item = ChatItem(
            id: id,
            seq: 1,
            isUser: isUser,
            actorType: isUser ? "user" : "agent",
            actorID: nil,
            actorRole: isUser ? nil : "router",
            createdBy: nil,
            clientRequestID: nil,
            replyToMessageID: nil,
            threadRootMessageID: nil,
            createdAt: 1,
            text: "",
            command: nil,
            quotes: [],
            attachedTexts: [],
            files: [],
            parts: parts,
            attachments: [],
            refs: refs,
            brief: false,
            markdown: markdown,
            messageType: messageType
        )
        return ChatRow(
            id: id,
            relationshipID: id,
            content: .message(item),
            isUser: isUser,
            actorRole: isUser ? nil : .router,
            threadRoot: id
        )
    }

    @Test("1-2 new Tasks render as cards and 3+ Tasks render as list view")
    func cardsAndListThreshold() {
        let result = ChatTaskPresentations.compute(for: [
            row(id: "m1", inlineIDs: ["a"]),
            row(id: "m2", inlineIDs: ["b", "c"]),
            row(id: "m3", inlineIDs: ["d", "e", "f"]),
            row(id: "m4", inlineIDs: ["a"]),
        ])

        #expect(result["m1"]?.mode == .cards)
        #expect(result["m1"]?.tasks.map(\.conversationID) == ["a"])
        #expect(result["m2"]?.mode == .cards)
        #expect(result["m2"]?.tasks.map(\.conversationID) == ["b", "c"])
        #expect(result["m3"]?.mode == .list)
        #expect(result["m3"]?.tasks.map(\.conversationID) == ["d", "e", "f"])
        #expect(result["m4"] == nil)
    }

    @Test("Block-level agent_task refs always render, switching to list view at 3+")
    func blockRefsAlwaysRender() {
        let result = ChatTaskPresentations.compute(for: [
            row(id: "seed", inlineIDs: ["a", "b", "c"]),
            row(id: "listed", refIDs: ["a", "b", "c", "d"]),
            row(id: "pair", refIDs: ["a", "b"]),
        ])

        #expect(result["listed"]?.mode == .list)
        #expect(result["listed"]?.tasks.map(\.conversationID) == ["a", "b", "c", "d"])
        #expect(result["pair"]?.mode == .cards)
        #expect(result["pair"]?.tasks.map(\.conversationID) == ["a", "b"])
    }

    @Test("Mixed seen and unseen 3+ inline list keeps every Task in original order")
    func mixedSeenAndUnseenInlineListPreservesAll() {
        let result = ChatTaskPresentations.compute(for: [
            row(id: "pair", inlineIDs: ["t1", "t2"]),
            row(id: "mixed", inlineIDs: ["t1", "t2", "t3", "t4", "t5", "t6"]),
        ])

        #expect(result["pair"]?.mode == .cards)
        #expect(result["mixed"]?.mode == .list)
        #expect(result["mixed"]?.tasks.map(\.conversationID) == ["t1", "t2", "t3", "t4", "t5", "t6"])
    }

    @Test("Bare inline-task bullet lists are stripped when rendered in list view")
    func stripsBareInlineTaskBulletList() {
        let parts: [ChatPart] = [
            .markdown("最近更新的 3 个任务："),
            .task(conversationID: "t1", title: "One", section: "done", unavailable: false),
            .task(conversationID: "t2", title: "Two", section: "done", unavailable: false),
            .task(conversationID: "t3", title: "Three", section: "done", unavailable: false),
        ]
        let tree: NSArray = [
            ["p", ["最近更新的 3 个任务："]],
            ["list", [
                ["li", [["comma-inline", ["key": "element-1"]]]],
                ["li", [["comma-inline", ["key": "element-2"]]]],
                ["li", [["comma-inline", ["key": "element-3"]]]],
            ]],
        ]
        let stripped = ChatTaskPresentations.stripRedundantInlineTaskLists(
            tree: tree,
            parts: parts,
            listedIDs: ["t1", "t2", "t3"]
        )
        #expect(stripped.count == 1)

        let pairTree: NSArray = [
            ["p", ["已创建 2 个任务："]],
            ["list", [
                ["li", [["comma-inline", ["key": "element-1"]]]],
                ["li", [["comma-inline", ["key": "element-2"]]]],
            ]],
        ]
        let strippedPair = ChatTaskPresentations.stripRedundantInlineTaskLists(
            tree: pairTree,
            parts: parts,
            listedIDs: ["t1", "t2"]
        )
        #expect(strippedPair.count == 1)
    }

    @Test("Repeated 2-item pure bullet list still produces cards while prose mentions stay inline")
    func repeatedPureTwoItemListProducesCards() {
        let bulletParts: [ChatPart] = [
            .markdown("最近的两个任务："),
            .task(conversationID: "a", title: "Alpha", section: "done", unavailable: false),
            .task(conversationID: "b", title: "Beta", section: "in_progress", unavailable: false),
        ]
        let bulletTree = CoreJSON(value: [
            ["p", ["最近的两个任务："]],
            ["list", [
                ["li", [["comma-inline", ["key": "element-1"]]]],
                ["li", [["comma-inline", ["key": "element-2"]]]],
            ]],
        ] as NSArray)
        let proseTree = CoreJSON(value: [
            ["p", ["Compared ", ["comma-inline", ["key": "element-1"]], " with ", ["comma-inline", ["key": "element-2"]]]],
        ] as NSArray)

        let result = ChatTaskPresentations.compute(for: [
            row(id: "first", refIDs: ["a", "b"]),
            row(id: "repeat-list", parts: bulletParts, markdown: bulletTree),
            row(id: "repeat-prose", parts: bulletParts, markdown: proseTree),
        ])

        #expect(result["first"]?.mode == .cards)
        #expect(result["repeat-list"]?.mode == .cards)
        #expect(result["repeat-list"]?.tasks.map(\.conversationID) == ["a", "b"])
        #expect(result["repeat-prose"] == nil)
    }

    @Test("Transcript summary requests group referenced Tasks by target Group for batch subscription")
    @MainActor
    func transcriptSummaryRequestsGroupByTargetGroup() {
        var r = row(id: "m1", refIDs: ["t1", "t2", "t3"], refGroups: ["t3": "grp_collab"])
        r.taskPresentation = ChatTaskPresentations.compute(for: [r])["m1"]

        let requests = ChatTranscriptView.taskSummaryRequests(for: [r], defaultGroupID: "grp_home")
        #expect(requests == [
            ChatTranscriptView.TaskSummaryGroupRequest(groupID: "grp_collab", ids: ["t3"]),
            ChatTranscriptView.TaskSummaryGroupRequest(groupID: "grp_home", ids: ["t1", "t2"]),
        ])
    }

    @Test("Compact list row avatar distinguishes collaborators, task requesters, and self")
    func listAvatarDistinguishesIdentities() throws {
        let collab = try #require(TaskSummary(summary: [
            "id": "t_collab",
            "group_id": "grp_collab",
            "title": "Collab Task",
            "status": "active",
            "together": ["usr_host", "usr_peer"],
            "together_count": 2,
        ] as NSDictionary))
        let requested = try #require(TaskSummary(summary: [
            "id": "t_req",
            "group_id": "grp_home",
            "title": "Requested Task",
            "status": "active",
            "origin": "task_request",
            "requested_by": "Lin Chen",
            "requested_by_avatar": [
                "workspace": "ws_1",
                "request": "req_1",
                "revision": "rev_1",
            ],
        ] as NSDictionary))
        let personal = try #require(TaskSummary(summary: [
            "id": "t_own",
            "group_id": "grp_home",
            "title": "Own Task",
            "status": "active",
        ] as NSDictionary))

        #expect(ChatTaskPresentations.resolvedAvatarKind(summary: collab, hasStore: true)
            == .collaborators(ids: ["usr_host", "usr_peer"], total: 2))
        #expect(ChatTaskPresentations.resolvedAvatarKind(summary: requested, hasStore: true)
            == .requester(name: "Lin Chen", avatar: requested.requestedByAvatar))
        #expect(requested.requestedByAvatar?.fileSource["source"] as? String == "sender-avatar")
        #expect(ChatTaskPresentations.resolvedAvatarKind(summary: personal, hasStore: true) == .selfUser)
        #expect(ChatTaskPresentations.resolvedAvatarKind(summary: personal, hasStore: false) == .none)
    }

    @Test("Resolved TaskSummary picks the fresher update across list unloaded, stale list, and newer list")
    @MainActor
    func preferFresherTaskSummaryMatchesCoreFreshnessRule() throws {
        let olderListed = try #require(TaskSummary([
            "conversationId": "t1",
            "groupId": "grp_home",
            "title": "Older List Title",
            "status": "active",
            "statusBucket": "in_progress",
            "updatedAt": 1_790_000_000_000.0,
            "archiveVersion": 1_790_000_000,
        ] as NSDictionary))
        let fresherSummary = try #require(TaskSummary(summary: [
            "id": "t1",
            "group_id": "grp_home",
            "title": "Fresher Summary Title",
            "status": "completed",
            "status_bucket": "done",
            "updated_at": 1_790_000_060,
        ] as NSDictionary))
        let newerListed = try #require(TaskSummary([
            "conversationId": "t1",
            "groupId": "grp_home",
            "title": "Newer List Title",
            "status": "ready_for_review",
            "statusBucket": "needs_review",
            "updatedAt": 1_790_000_120_000.0,
            "archiveVersion": 1_790_000_120,
        ] as NSDictionary))
        let equalListed = try #require(TaskSummary([
            "conversationId": "t1",
            "groupId": "grp_home",
            "title": "Equal List Title",
            "status": "completed",
            "statusBucket": "done",
            "updatedAt": 1_790_000_060_000.0,
            "archiveVersion": 1_790_000_060,
        ] as NSDictionary))
        let olderListedNoVersion = try #require(TaskSummary([
            "conversationId": "t1",
            "groupId": "grp_home",
            "title": "No Version Older List",
            "status": "active",
            "statusBucket": "in_progress",
            "updatedAt": 1_790_000_000_000.0,
        ] as NSDictionary))

        // 1. List not loaded yet: falls back to subscribed summary.
        #expect(ChatTranscriptView.preferFresherTaskSummary(listed: nil, summary: fresherSummary)?.title == "Fresher Summary Title")
        // 2. List is stale compared to subscribed summary: newer summary wins (including ms vs seconds).
        let staleResult = ChatTranscriptView.preferFresherTaskSummary(listed: olderListed, summary: fresherSummary)
        #expect(staleResult?.bucket == .done)
        #expect(staleResult?.title == "Fresher Summary Title")
        #expect(ChatTranscriptView.preferFresherTaskSummary(listed: olderListedNoVersion, summary: fresherSummary)?.bucket == .done)
        // 3. List is newer or equal: list item wins.
        #expect(ChatTranscriptView.preferFresherTaskSummary(listed: newerListed, summary: fresherSummary)?.title == "Newer List Title")
        #expect(ChatTranscriptView.preferFresherTaskSummary(listed: equalListed, summary: fresherSummary)?.title == "Equal List Title")
    }
}
