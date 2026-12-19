import { schemaChecks } from "@comma/chat-contract";
import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import { parseConversationEvent } from "../src/chat/http.ts";
import type {
  ChatViewValue,
  RouterThreadMessagesValue,
  RouterThreadsValue,
} from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
  workOf,
} from "../src/testing/index.ts";

const BASE = "/v1/comma/groups/grp_1/conversations/cnv_1";
const EVENTS = `${BASE}/events`;
const THREADS = `${BASE}/threads`;

function makeMsg(
  id: string,
  seq: number,
  role: "user" | "assistant",
  text: string,
  extra: Record<string, unknown> = {}
) {
  return {
    message_id: id,
    seq,
    kind: "message",
    actor_type: role === "assistant" ? "agent" : "user",
    content: [{ type: "text", text }],
    created_at: 1_700_000_000_000 + seq * 1_000,
    ...extra,
  };
}

function makeSummary(
  rootId: string,
  rootSeq: number,
  overrides: Record<string, unknown> = {}
) {
  return {
    root_message_id: rootId,
    root_seq: rootSeq,
    root_preview: `Root ${rootId}`,
    root_actor_type: "user",
    root_platform_source: null,
    root_created_at: 1_700_000_000_000 + rootSeq * 1_000,
    reply_count: 1,
    last_reply_seq: rootSeq + 1,
    last_reply_message_id: `${rootId}_r1`,
    last_reply_at: 1_700_000_000_000 + (rootSeq + 1) * 1_000,
    last_reply_preview: `Reply to ${rootId}`,
    last_reply_actor_type: "agent",
    last_reply_platform_source: null,
    participants: [
      { actor_type: "user", user_id: "usr_1", author_name: "Zanwei" },
      { actor_type: "agent", agent_id: "agt_1", author_name: "Comma" },
    ],
    has_pending_card: false,
    unread: true,
    muted: false,
    read_seq: 0,
    ...overrides,
  };
}

function setup(surface = "win_main") {
  const host = new FakeHost();
  host.api.onStream(EVENTS).onStream("/v1/comma/groups/grp_1/conversations/events");
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host, surface), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn("user-1", { sessionId: "session-1" }));
  const values = new Map<string, unknown>();
  const watch = <T>(topic: Topic) => {
    const key = topicKey(topic);
    const stop = client.subscribe(
      topic,
      (v) => values.set(key, v),
      (e) => values.set(key, { error: e.code })
    );
    return {
      get: () => values.get(key) as T | undefined,
      stop,
    };
  };
  const sendEvent = (data: unknown, name: string) => {
    const open = host.api.open(EVENTS);
    if (!open) throw new Error(`No open SSE stream on ${EVENTS}`);
    open.named(name, data);
  };
  return {
    host,
    api: host.api,
    sendEvent,
    core,
    client,
    time: host.time!,
    watch,
  };
}

describe("Router Chat Threads — shared core engine", () => {
  it("switches chatView scope main <-> all without losing composer draft or view lease", async () => {
    const t = setup();
    const root1 = makeMsg("m_root1", 1, "user", "Root question", {
      thread_root_message_id: "m_root1",
      thread_summary: makeSummary("m_root1", 1, { root_preview: undefined }),
    });
    const reply1 = makeMsg("m_reply1", 2, "assistant", "Thread answer", {
      reply_to_message_id: "m_root1",
      thread_root_message_id: "m_root1",
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1, reply1],
    });

    const viewMain = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(100);

    // First SSE stream must request scope=main.
    const firstStreamReq = t.api.seen("GET", EVENTS)[0]!;
    expect(
      new URL(firstStreamReq.path, "https://api.comma.test").searchParams.get("scope")
    ).toBe("main");

    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1],
        unread_thread_count: 1,
        threads_indexed: true,
        applied_scope: "main",
      },
      "snapshot"
    );
    await t.time.pass(100);

    expect(viewMain.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "m_root1",
    ]);
    expect(viewMain.get()?.state?.unreadThreadCount).toBe(1);
    expect(viewMain.get()?.state?.appliedScope).toBe("main");
    expect(viewMain.get()?.state?.messages[0]?.threadSummary?.replyCount).toBe(1);

    // Type a composer draft before switching scope.
    await t.client.call("chatView.setDraft", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      draft: "Unsent composer note",
    });
    await t.time.pass(50);
    expect(viewMain.get()?.state?.draft).toBe("Unsent composer note");

    // Subscribe to scope=all BEFORE unsubscribing scope=main (same order as React/kernel switch).
    const viewAll = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "all",
    });
    viewMain.stop();
    await t.time.pass(100);

    // Draft must survive scope switch and the new view must remain active.
    expect(viewAll.get()?.state?.draft).toBe("Unsent composer note");
    const streamReqs = t.api.seen("GET", EVENTS);
    expect(
      new URL(
        streamReqs[streamReqs.length - 1]!.path,
        "https://api.comma.test"
      ).searchParams.get("scope")
    ).toBe("all");

    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1, reply1],
        unread_thread_count: 1,
        threads_indexed: true,
        applied_scope: "all",
      },
      "snapshot"
    );
    await t.time.pass(100);

    expect(viewAll.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "m_root1",
      "m_reply1",
    ]);
    expect(viewAll.get()?.state?.draft).toBe("Unsent composer note");
  });

  it("never folds replies on agent_task and refuses routerThreads calls on agent_task", async () => {
    const t = setup();
    const taskBase = "/v1/comma/groups/grp_1/conversations/tsk_1";
    const taskMsg1 = makeMsg("tm_1", 1, "user", "Do the work", {
      thread_root_message_id: "tm_1",
    });
    const taskMsg2 = makeMsg("tm_2", 2, "assistant", "Done", {
      reply_to_message_id: "tm_1",
      thread_root_message_id: "tm_1",
    });
    t.api.onStream("/v1/comma/groups/grp_1/conversations/events");
    t.api.on("GET", taskBase, {
      group_id: "grp_1",
      id: "tsk_1",
      kind: "agent_task",
      title: "Collab Task",
      status: "in_progress",
      messages: [taskMsg1, taskMsg2],
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "tsk_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(150);

    // Both messages remain visible on agent_task even if scope=main was passed.
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "tm_1",
      "tm_2",
    ]);
    // Calling routerThreads.refresh on an agent_task must fail closed without hitting /threads.
    await expect(
      t.client.call("routerThreads.refresh", {
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "tsk_1",
      })
    ).rejects.toMatchObject({ code: "invalid_params" });
    expect(t.api.seen("GET", `${taskBase}/threads`)).toEqual([]);
  });

  it("handles SSE event: message in O(1) without reconnecting and suppresses paired conversation_invalidated", async () => {
    const t = setup();
    const root1 = makeMsg("m_root1", 1, "user", "Root 1", {
      thread_root_message_id: "m_root1",
      thread_summary: makeSummary("m_root1", 1, {
        reply_count: 1,
        last_reply_seq: 2,
        last_reply_message_id: "m_r1",
      }),
    });
    const reply1 = makeMsg("m_r1", 2, "assistant", "First reply", {
      reply_to_message_id: "m_root1",
      thread_root_message_id: "m_root1",
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1],
    });
    t.api.on("GET", THREADS, {
      data: [makeSummary("m_root1", 1)],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 1,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    t.api.on("GET", `${THREADS}/m_root1/messages`, {
      root: root1,
      thread_summary: makeSummary("m_root1", 1),
      data: [reply1],
      covered: { first: 1, last: 2 },
      has_older: false,
      has_newer: false,
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    const list = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
    });
    await t.time.pass(100);

    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1],
        unread_thread_count: 1,
        threads_indexed: true,
        applied_scope: "main",
      },
      "snapshot"
    );
    await t.time.pass(100);

    const streamCountBefore = t.api.seen("GET", EVENTS).length;
    const threadsFetchBefore = t.api.seen("GET", THREADS).length;
    const detailFetchBefore = t.api.seen("GET", `${THREADS}/m_root1/messages`).length;

    // Live SSE event: message for a new thread reply + paired conversation_invalidated.
    const reply2 = makeMsg("m_r2", 3, "assistant", "Second reply", {
      reply_to_message_id: "m_r1",
      thread_root_message_id: "m_root1",
    });
    const updatedSummary = makeSummary("m_root1", 1, {
      root_preview: undefined,
      reply_count: 2,
      last_reply_seq: 3,
      last_reply_message_id: "m_r2",
      last_reply_at: 1_700_000_003_000,
      last_reply_preview: "Second reply",
    });

    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: reply2,
        thread_summary: updatedSummary,
      },
      "message"
    );
    t.sendEvent(
      { type: "conversation_invalidated", conversation_id: "cnv_1" },
      "conversation_invalidated"
    );
    await t.time.pass(150);

    // Zero HTTP reconnects, zero list/detail refetches!
    expect(t.api.seen("GET", EVENTS).length).toBe(streamCountBefore);
    expect(t.api.seen("GET", THREADS).length).toBe(threadsFetchBefore);
    expect(t.api.seen("GET", `${THREADS}/m_root1/messages`).length).toBe(
      detailFetchBefore
    );

    // Main timeline stays folded (still only root1) with updated replyCount=2.
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual(["m_root1"]);
    expect(view.get()?.state?.messages[0]?.threadSummary?.replyCount).toBe(2);

    // Thread list updated O(1) while preserving rootPreview from the initial list fetch.
    expect(list.get()?.items[0]?.replyCount).toBe(2);
    expect(list.get()?.items[0]?.rootPreview).toBe("Root m_root1");

    // Thread detail appended reply2 incrementally.
    expect(detail.get()?.messages.map((m) => m.messageId)).toEqual(["m_r1", "m_r2"]);
    expect(detail.get()?.summary?.replyCount).toBe(2);

    // An UNPAIRED conversation_invalidated must still trigger a stream reconnect.
    t.sendEvent(
      { type: "conversation_invalidated", conversation_id: "cnv_1" },
      "conversation_invalidated"
    );
    await t.time.pass(100);
    expect(t.api.seen("GET", EVENTS).length).toBe(streamCountBefore + 1);
  });

  it("keeps message_draft_delta with thread_root_message_id on zero-Zod fast path and routes draft only to matching thread", async () => {
    // 1. Verify zero-Zod fast path directly.
    let zodChecks = 0;
    const prevWatch = schemaChecks.watch;
    schemaChecks.watch = () => {
      zodChecks += 1;
    };
    try {
      const parsed = parseConversationEvent({
        type: "message_draft_delta",
        conversation_id: "cnv_1",
        draft_id: "dft_1",
        response_key: "resp_1",
        revision: 2,
        text: "Hello world",
        delta: " world",
        source_message_ids: ["m_root1"],
        thread_root_message_id: "m_root1",
      });
      expect(parsed.thread_root_message_id).toBe("m_root1");
      expect(zodChecks).toBe(0);
    } finally {
      schemaChecks.watch = prevWatch;
    }

    // 2. Verify live draft routing to matching thread only.
    const t = setup();
    const root1 = makeMsg("m_root1", 1, "user", "Root 1", {
      thread_root_message_id: "m_root1",
    });
    const root2 = makeMsg("m_root2", 2, "user", "Root 2", {
      thread_root_message_id: "m_root2",
    });
    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1, root2],
    });
    t.api.on("GET", `${THREADS}/m_root1/messages`, {
      root: root1,
      thread_summary: makeSummary("m_root1", 1),
      data: [],
      covered: { first: 1, last: 1 },
      has_older: false,
      has_newer: false,
    });
    t.api.on("GET", `${THREADS}/m_root2/messages`, {
      root: root2,
      thread_summary: makeSummary("m_root2", 2),
      data: [],
      covered: { first: 2, last: 2 },
      has_older: false,
      has_newer: false,
    });

    t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    const detail1 = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
    });
    const detail2 = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root2",
    });
    await t.time.pass(100);

    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1, root2],
      },
      "snapshot"
    );
    await t.time.pass(50);

    t.sendEvent(
      {
        type: "message_draft_started",
        conversation_id: "cnv_1",
        draft_id: "dft_1",
        response_key: "resp_1",
        revision: 1,
        text: "Thinking",
        source_message_ids: ["m_root1"],
        thread_root_message_id: "m_root1",
      },
      "message_draft_started"
    );
    t.sendEvent(
      {
        type: "message_draft_delta",
        conversation_id: "cnv_1",
        draft_id: "dft_1",
        response_key: "resp_1",
        revision: 2,
        text: "Thinking fast",
        delta: " fast",
        source_message_ids: ["m_root1"],
        thread_root_message_id: "m_root1",
      },
      "message_draft_delta"
    );
    await t.time.pass(100);

    expect(detail1.get()?.assistantDraft?.text).toBe("Thinking fast");
    expect(detail1.get()?.assistantDraft?.threadRootMessageId).toBe("m_root1");
    expect(detail2.get()?.assistantDraft).toBeUndefined();
  });

  it("enforces 16-item LRU cache, 0ms cached hit, and bounded neighbor prefetch with cancellation", async () => {
    const t = setup();
    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [],
    });
    for (let i = 1; i <= 18; i++) {
      const rootId = `m_t${i}`;
      const root = makeMsg(rootId, i, "user", `Root ${i}`, {
        thread_root_message_id: rootId,
      });
      t.api.on("GET", `${THREADS}/${rootId}/messages`, {
        root,
        thread_summary: makeSummary(rootId, i),
        data: [],
        covered: { first: i, last: i },
        has_older: false,
        has_newer: false,
      });
    }

    // Keep SSE live so epoch-aware SWR knows cached items are fresh (0 extra HTTP on M/K).
    const keepList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    t.api.on("GET", THREADS, {
      data: [],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 0,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    await t.time.pass(50);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [],
      },
      "snapshot"
    );
    await t.time.pass(50);

    // Open and close 18 threads sequentially: threads 1 and 2 must be evicted (LRU bound = 16).
    for (let i = 1; i <= 18; i++) {
      const sub = t.watch<RouterThreadMessagesValue>({
        topic: "routerThreadMessages",
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        rootMessageId: `m_t${i}`,
      });
      await t.time.pass(50);
      expect(sub.get()?.status).toBe("ready");
      sub.stop();
      await t.time.pass(10);
    }

    // Thread 18 (MRU) hits cache synchronously with 0 new HTTP requests.
    const hitsBefore18 = t.api.seen("GET", `${THREADS}/m_t18/messages`).length;
    const sub18 = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_t18",
    });
    await t.time.pass(10);
    expect(sub18.get()?.status).toBe("ready");
    expect(t.api.seen("GET", `${THREADS}/m_t18/messages`).length).toBe(hitsBefore18);
    sub18.stop();

    // Thread 1 (evicted) must re-fetch.
    const hitsBefore1 = t.api.seen("GET", `${THREADS}/m_t1/messages`).length;
    const sub1 = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_t1",
    });
    await t.time.pass(50);
    expect(sub1.get()?.status).toBe("ready");
    expect(t.api.seen("GET", `${THREADS}/m_t1/messages`).length).toBe(hitsBefore1 + 1);
    sub1.stop();

    // Prefetch caps at 2 and skips already-cached items.
    const extraIds = ["m_p1", "m_p2", "m_p3", "m_p4"];
    for (const id of extraIds) {
      const root = makeMsg(id, 100, "user", `Prefetch ${id}`);
      t.api.on("GET", `${THREADS}/${id}/messages`, {
        root,
        thread_summary: makeSummary(id, 100),
        data: [],
        covered: { first: 100, last: 100 },
        has_older: false,
        has_newer: false,
      });
    }
    await t.client.call("routerThreads.prefetch", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageIds: extraIds,
    });
    await t.time.pass(50);
    expect(t.api.seen("GET", `${THREADS}/m_p1/messages`).length).toBe(1);
    expect(t.api.seen("GET", `${THREADS}/m_p2/messages`).length).toBe(1);
    expect(t.api.seen("GET", `${THREADS}/m_p3/messages`).length).toBe(0);
    expect(t.api.seen("GET", `${THREADS}/m_p4/messages`).length).toBe(0);

    // Calling prefetch again for already-cached m_p1/m_p2 issues 0 requests.
    await t.client.call("routerThreads.prefetch", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageIds: ["m_p1", "m_p2"],
    });
    await t.time.pass(50);
    expect(t.api.seen("GET", `${THREADS}/m_p1/messages`).length).toBe(1);
    expect(t.api.seen("GET", `${THREADS}/m_p2/messages`).length).toBe(1);
    keepList.stop();
  });

  it("handles per-thread drafts, sending, markRead dedupe, setMuted, markAllRead, and notifications.readRouter(scope)", async () => {
    const t = setup();
    const root1 = makeMsg("m_root1", 1, "user", "Root 1", {
      thread_root_message_id: "m_root1",
      thread_summary: makeSummary("m_root1", 1, { unread: true }),
    });
    const reply1 = makeMsg("m_r1", 2, "assistant", "First reply", {
      reply_to_message_id: "m_root1",
      thread_root_message_id: "m_root1",
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1],
    });
    t.api.on("GET", THREADS, {
      data: [makeSummary("m_root1", 1, { unread: true })],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 1,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    t.api.on("GET", `${THREADS}/m_root1/messages`, {
      root: root1,
      thread_summary: makeSummary("m_root1", 1, { unread: true }),
      data: [reply1],
      covered: { first: 1, last: 2 },
      has_older: false,
      has_newer: false,
    });
    t.api.on("POST", `${BASE}/messages`, (req) => {
      const body = req.body as {
        client_request_id: string;
        reply_to_message_id?: string;
      };
      return json(200, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        accepted_message_id: "m_r2",
        messages: [
          makeMsg("m_r2", 3, "user", "Follow up", {
            client_request_id: body.client_request_id,
            reply_to_message_id: body.reply_to_message_id,
            thread_root_message_id: "m_root1",
          }),
        ],
      });
    });
    t.api.on("POST", `${THREADS}/m_root1/read`, (req) => {
      const body = req.body as { read_seq?: number; unread?: boolean };
      return json(200, {
        root_message_id: "m_root1",
        read_seq: body.unread ? 0 : (body.read_seq ?? 2),
        unread: body.unread === true,
        muted: false,
        unread_thread_count: body.unread ? 1 : 0,
      });
    });
    t.api.on("PUT", `${THREADS}/m_root1/mute`, (req) => {
      const body = req.body as { muted: boolean };
      return json(200, {
        root_message_id: "m_root1",
        read_seq: 2,
        unread: false,
        muted: body.muted,
        unread_thread_count: 0,
      });
    });
    t.api.on("POST", `${THREADS}/read-all`, {
      threads_read_all_seq: 10,
      unread_thread_count: 0,
    });
    t.api.on("POST", "/v1/comma/groups/grp_1/router-notifications/read", {
      conversation_id: "cnv_1",
      unread_count: 0,
      latest_message_id: "m_root1",
      latest_seq: 1,
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    const list = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1],
        unread_thread_count: 1,
        applied_scope: "main",
      },
      "snapshot"
    );
    await t.time.pass(50);

    // Set draft & send inside thread.
    await t.client.call("routerThreads.setDraft", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
      draft: "Follow up",
    });
    await t.time.pass(20);
    expect(detail.get()?.draft).toBe("Follow up");

    const sent = await t.client.call("routerThreads.send", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
    });
    await t.time.pass(50);
    expect(sent).toEqual({ messageId: "m_r2" });
    expect(detail.get()?.draft).toBe("");
    expect(
      (
        t.api.seen("POST", `${BASE}/messages`)[0]!.body as {
          reply_to_message_id?: string;
        }
      ).reply_to_message_id
    ).toBe("m_r1");

    // Mark read + monotonic dedupe.
    const readRes = await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
      readSeq: 3,
    });
    await t.time.pass(50);
    expect(readRes).toMatchObject({ unread: false, unreadThreadCount: 0 });
    expect(list.get()?.items[0]?.unread).toBe(false);
    expect(view.get()?.state?.messages[0]?.threadSummary?.unread).toBe(false);
    expect(view.get()?.state?.unreadThreadCount).toBe(0);

    // Calling markRead again with <= readSeq is deduplicated (0 extra HTTP calls).
    const readCallsBefore = t.api.seen("POST", `${THREADS}/m_root1/read`).length;
    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
      readSeq: 3,
    });
    expect(t.api.seen("POST", `${THREADS}/m_root1/read`).length).toBe(readCallsBefore);

    // Mark explicitly unread, then mute, then markAllRead.
    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
      unread: true,
    });
    await t.time.pass(50);
    expect(list.get()?.items[0]?.unread).toBe(true);

    await t.client.call("routerThreads.setMuted", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
      muted: true,
    });
    await t.time.pass(50);
    expect(list.get()?.items[0]?.muted).toBe(true);

    const readAllRes = await t.client.call("routerThreads.markAllRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      upToSeq: 10,
    });
    expect(readAllRes).toEqual({ threadsReadAllSeq: 10, unreadThreadCount: 0 });

    // notifications.readRouter forwards optional scope and rejects invalid values.
    await t.client.call("notifications.readRouter", {
      group: "grp_1",
      messageId: "m_root1",
      scope: "main",
    });
    expect(
      t.api.seen("POST", "/v1/comma/groups/grp_1/router-notifications/read")[0]!.body
    ).toEqual({ message_id: "m_root1", scope: "main" });

    await expect(
      t.client.call("notifications.readRouter", {
        group: "grp_1",
        messageId: "m_root1",
        scope: "invalid" as "main",
      })
    ).rejects.toMatchObject({ code: "invalid_params" });
  });

  it("isolates Team vs Personal workspaces and clears caches/drafts on account switch", async () => {
    const t = setup();
    const teamThreads = "/v1/comma/groups/grp_team/conversations/cnv_team/threads";
    t.api.on("GET", THREADS, (req) =>
      json(
        200,
        req.lease?.sessionId === "session-2"
          ? {
              data: [makeSummary("m_user2_personal", 1)],
              next_cursor: null,
              has_more: false,
              unread_thread_count: 0,
              threads_read_all_seq: 1,
              threads_indexed: true,
            }
          : {
              data: [makeSummary("m_personal", 1)],
              next_cursor: null,
              has_more: false,
              unread_thread_count: 1,
              threads_read_all_seq: 0,
              threads_indexed: true,
            }
      )
    );
    t.api.on("GET", teamThreads, (req) =>
      json(
        200,
        req.lease?.sessionId === "session-2"
          ? {
              data: [],
              next_cursor: null,
              has_more: false,
              unread_thread_count: 0,
              threads_read_all_seq: 0,
              threads_indexed: true,
            }
          : {
              data: [makeSummary("m_team", 1)],
              next_cursor: null,
              has_more: false,
              unread_thread_count: 3,
              threads_read_all_seq: 0,
              threads_indexed: true,
            }
      )
    );

    const personalList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_personal",
      group: "grp_1",
      conversation: "cnv_1",
    });
    const teamList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_team",
      group: "grp_team",
      conversation: "cnv_team",
    });
    await t.time.pass(100);

    expect(personalList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_personal",
    ]);
    expect(personalList.get()?.unreadThreadCount).toBe(1);
    expect(teamList.get()?.items.map((i) => i.rootMessageId)).toEqual(["m_team"]);
    expect(teamList.get()?.unreadThreadCount).toBe(3);

    // Save a draft under user-1, then switch to user-2: draft must be wiped.
    await t.client.call("routerThreads.setDraft", {
      workspace: "wsp_personal",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_personal",
      draft: "Secret user-1 draft",
    });
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_personal",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_personal",
    });
    t.api.on("GET", `${THREADS}/m_personal/messages`, {
      root: makeMsg("m_personal", 1, "user", "Personal"),
      thread_summary: makeSummary("m_personal", 1),
      data: [],
      covered: { first: 1, last: 1 },
      has_older: false,
      has_newer: false,
    });
    await t.time.pass(50);
    expect(detail.get()?.draft).toBe("Secret user-1 draft");

    t.core.observeSession(signedIn("user-2", { sessionId: "session-2" }));
    await t.time.pass(100);
    expect(detail.get()?.draft).toBe("");
  });

  it("P0-1: releases chatView cleanly via topicKey and preserves remaining scope when newer subscription stops first", async () => {
    const t = setup();
    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [],
    });

    const viewMain = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(50);

    // Overlapping subscription on the same surface with scope="all".
    const viewAll = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "all",
    });
    await t.time.pass(50);
    const streamsAfterAll = t.api.seen("GET", EVENTS);
    expect(
      new URL(
        streamsAfterAll[streamsAfterAll.length - 1]!.path,
        "https://api.comma.test"
      ).searchParams.get("scope")
    ).toBe("all");

    // Stop the NEWER scope="all" first: viewMain must stay retained and switch back to scope="main".
    viewAll.stop();
    await t.time.pass(100);
    expect(viewMain.get()?.lease).not.toBeNull();
    const streamsAfterFallback = t.api.seen("GET", EVENTS);
    expect(
      new URL(
        streamsAfterFallback[streamsAfterFallback.length - 1]!.path,
        "https://api.comma.test"
      ).searchParams.get("scope")
    ).toBe("main");

    // Stop the last view and switch account: must NOT re-retain under user-2.
    viewMain.stop();
    await t.time.pass(35_000);
    const streamsBeforeSwitch = t.api.seen("GET", EVENTS).length;
    t.core.observeSession(signedIn("user-2", { sessionId: "session-2" }));
    await t.time.pass(100);
    expect(t.api.seen("GET", EVENTS).length).toBe(streamsBeforeSwitch);
  });

  it("P1-1, P1-2, P1-3: bridges non-contiguous root seqs in scope=main without spurious fillGaps, keeps folding on applied_scope=all, and never attaches root summary onto replies", async () => {
    const t = setup();
    const root1 = makeMsg("m_r1", 1, "user", "Root 1", {
      thread_root_message_id: "m_r1",
      thread_summary: makeSummary("m_r1", 1),
    });
    const root10 = makeMsg("m_r10", 10, "user", "Root 10", {
      thread_root_message_id: "m_r10",
    });
    const root20 = makeMsg("m_r20", 20, "user", "Root 20", {
      thread_root_message_id: "m_r20",
    });
    // Degraded reply message that also carries root's thread_summary on wire (P1-2 + P1-3).
    const leakedReply = makeMsg("m_reply2", 2, "assistant", "Should stay folded", {
      reply_to_message_id: "m_r1",
      thread_root_message_id: "m_r1",
      thread_summary: makeSummary("m_r1", 1),
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1, leakedReply, root10, root20],
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(50);

    // Server sends non-contiguous root seqs AND degraded applied_scope="all" with a reply mixed in.
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1, leakedReply, root10, root20],
        threads_indexed: false,
        applied_scope: "all",
      },
      "snapshot"
    );
    await t.time.pass(150);

    // P1-1: coverage bridged as a single contiguous range [1, 20] -> 0 spurious fillGaps GET /messages!
    expect(view.get()?.state?.history?.ranges).toEqual([[1, 20]]);
    expect(t.api.seen("GET", `${BASE}/messages`)).toEqual([]);
    // P1-2: reply is still folded despite applied_scope="all".
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "m_r1",
      "m_r10",
      "m_r20",
    ]);

    // Switch to scope=all: leakedReply appears, and P1-3 ensures it does NOT inherit root1's threadSummary.
    const viewAll = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "all",
    });
    view.stop();
    await t.time.pass(50);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1, leakedReply],
        applied_scope: "all",
      },
      "snapshot"
    );
    await t.time.pass(50);
    const replyInAll = viewAll
      .get()
      ?.state?.messages.find((m) => m.messageId === "m_reply2");
    expect(replyInAll).toBeDefined();
    expect(replyInAll?.threadSummary).toBeUndefined();
  });

  it("P1-6: keeps SSE alive when only routerThreads is mounted (Inbox-only) and catches up incrementally on reconnect without overwriting oldestSeq", async () => {
    const t = setup();
    const root1 = makeMsg("m_root1", 1, "user", "Root 1", {
      thread_root_message_id: "m_root1",
    });
    const reply2 = makeMsg("m_r2", 2, "assistant", "Reply 2", {
      reply_to_message_id: "m_root1",
      thread_root_message_id: "m_root1",
    });
    const reply3 = makeMsg("m_r3", 3, "assistant", "Missed while offline", {
      reply_to_message_id: "m_r2",
      thread_root_message_id: "m_root1",
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1],
    });
    t.api.on("GET", THREADS, {
      data: [makeSummary("m_root1", 1, { reply_count: 1, last_reply_seq: 2 })],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 1,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    t.api.on("GET", `${THREADS}/m_root1/messages`, (req) => {
      const url = new URL(req.path, "https://api.comma.test");
      if (url.searchParams.get("after") === "2") {
        return json(200, {
          root: root1,
          thread_summary: makeSummary("m_root1", 1, {
            reply_count: 2,
            last_reply_seq: 3,
            last_reply_message_id: "m_r3",
          }),
          data: [reply3],
          covered: { first: 3, last: 3 },
          has_older: false,
          has_newer: false,
        });
      }
      return json(200, {
        root: root1,
        thread_summary: makeSummary("m_root1", 1, {
          reply_count: 1,
          last_reply_seq: 2,
        }),
        data: [reply2],
        covered: { first: 2, last: 2 },
        has_older: true,
        has_newer: false,
      });
    });

    // NO chatView mounted: subscribe ONLY to routerThreadMessages (Inbox Threads view).
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
    });
    await t.time.pass(100);

    // Background keepalive SSE stream must have opened with scope=main!
    const streamReqs = t.api.seen("GET", EVENTS);
    expect(streamReqs.length).toBeGreaterThanOrEqual(1);
    expect(
      new URL(streamReqs[0]!.path, "https://api.comma.test").searchParams.get("scope")
    ).toBe("main");
    expect(detail.get()?.hasOlder).toBe(true);
    expect(detail.get()?.messages.map((m) => m.messageId)).toEqual(["m_r2"]);

    // Simulate reconnect snapshot -> triggers incremental catchUp (?after=2) preserving hasOlder=true.
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1],
        unread_thread_count: 1,
      },
      "snapshot"
    );
    await t.time.pass(100);

    expect(detail.get()?.messages.map((m) => m.messageId)).toEqual(["m_r2", "m_r3"]);
    expect(detail.get()?.hasOlder).toBe(true);
    detail.stop();
  });

  it("P1-7 & P1-8 & P1-9: hides thread pending from folded main chat, rolls back summary on send failure, tolerates string SSE error message, and retries markRead after failure", async () => {
    const t = setup();
    const root1 = makeMsg("m_root1", 1, "user", "Root 1", {
      thread_root_message_id: "m_root1",
      thread_summary: makeSummary("m_root1", 1, {
        reply_count: 1,
        unread: false,
      }),
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1],
    });
    t.api.on("GET", THREADS, {
      data: [makeSummary("m_root1", 1, { reply_count: 1, unread: false })],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 0,
      threads_read_all_seq: 2,
      threads_indexed: true,
    });
    t.api.on("GET", `${THREADS}/m_root1/messages`, {
      root: root1,
      thread_summary: makeSummary("m_root1", 1, { reply_count: 1, unread: false }),
      data: [],
      covered: { first: 1, last: 1 },
      has_older: false,
      has_newer: false,
    });
    t.api.on("POST", `${BASE}/messages`, json(500, { error: "boom" }));

    let readAttempts = 0;
    t.api.on("POST", `${THREADS}/m_root1/read`, () => {
      readAttempts += 1;
      if (readAttempts === 1) return json(500, { error: "transient" });
      return json(200, {
        root_message_id: "m_root1",
        read_seq: 5,
        unread: false,
        muted: false,
        unread_thread_count: 0,
      });
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1],
        unread_thread_count: 0,
      },
      "snapshot"
    );
    await t.time.pass(50);

    // P1-8: SSE error frame with string `message` must parse cleanly without crashing stream.
    expect(() =>
      parseConversationEvent({ type: "error", message: "transient notice" })
    ).not.toThrow();

    // P1-8: live reply flipping unread false->true increments unreadThreadCount without explicit count field.
    const reply2 = makeMsg("m_r2", 2, "assistant", "New reply", {
      reply_to_message_id: "m_root1",
      thread_root_message_id: "m_root1",
    });
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: reply2,
        thread_summary: makeSummary("m_root1", 1, {
          reply_count: 2,
          last_reply_seq: 2,
          last_reply_message_id: "m_r2",
          unread: true,
        }),
      },
      "message"
    );
    await t.time.pass(50);
    expect(view.get()?.state?.unreadThreadCount).toBe(1);

    // P1-7: failing thread send must NOT leak pending bubble into main chat AND must roll back replyCount.
    await expect(
      t.client.call("routerThreads.send", {
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        rootMessageId: "m_root1",
        text: "Will fail",
      })
    ).rejects.toThrow();
    await t.time.pass(50);
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual(["m_root1"]);
    expect(detail.get()?.summary?.replyCount).toBe(2);
    expect(detail.get()?.pending).toEqual([]);

    // P1-9: failed markRead must NOT advance dedupe watermark; retry with same readSeq must hit server.
    await expect(
      t.client.call("routerThreads.markRead", {
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        rootMessageId: "m_root1",
        readSeq: 5,
      })
    ).rejects.toThrow();
    const retryRes = await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
      readSeq: 5,
    });
    expect(retryRes).toMatchObject({ readSeq: 5, unread: false, unreadThreadCount: 0 });
    expect(readAttempts).toBe(2);
  });

  it("P1-4 & P1-5: discards stale in-flight loadOlder after scope switch and seeds scope=main from persisted cache without leaking all-scope replies", async () => {
    const host = new FakeHost();
    host.api.onStream(EVENTS).onStream("/v1/comma/groups/grp_1/conversations/events");
    const root1 = makeMsg("m_r1", 1, "user", "Root 1", {
      thread_root_message_id: "m_r1",
    });
    const reply2 = makeMsg("m_reply2", 2, "assistant", "Reply 2", {
      reply_to_message_id: "m_r1",
      thread_root_message_id: "m_r1",
    });
    const root10 = makeMsg("m_r10", 10, "user", "Root 10", {
      thread_root_message_id: "m_r10",
    });
    host.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1, reply2, root10],
    });

    // Session 1: persist under scope="all" with a draft.
    const core1 = startTestCore(host);
    const client1 = new CoreClient(inProcessOpener(core1, host, "win_main"), {
      schedule: () => undefined,
    });
    core1.observeSession(signedIn("user-1", { sessionId: "session-1" }));
    const values1 = new Map<string, unknown>();
    const stop1 = client1.subscribe(
      {
        topic: "chatView",
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        surface: "win_main",
        scope: "all",
      },
      (v) => values1.set("v", v),
      () => undefined
    );
    await host.time!.pass(50);
    host.api.open(EVENTS)!.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [root1, reply2, root10],
    });
    await host.time!.pass(50);
    await client1.call("chatView.setDraft", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      draft: "Keep my draft",
    });
    await host.time!.pass(1_500);
    stop1();
    client1.close();
    core1.close();

    // Session 2: cold start under scope="main" must NOT flash all-scope reply2, but MUST keep draft!
    const core2 = startTestCore(host);
    const client2 = new CoreClient(inProcessOpener(core2, host, "win_main"), {
      schedule: () => undefined,
    });
    core2.observeSession(signedIn("user-1", { sessionId: "session-2" }));
    let latest: ChatViewValue | undefined;
    const stop2 = client2.subscribe(
      {
        topic: "chatView",
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        surface: "win_main",
        scope: "main",
      },
      (v) => {
        latest = v as ChatViewValue;
      },
      () => undefined
    );
    await host.time!.pass(50);
    expect(latest?.state?.draft).toBe("Keep my draft");
    // Must not contain reply2 from the old all-scope persisted cache.
    expect(latest?.state?.messages.some((m) => m.messageId === "m_reply2")).toBe(false);
    stop2();
    client2.close();
    core2.close();
  });

  it("R2: does not inflate unreadThreadCount for off-window replyCount > 1 threads, increments on brand-new replyCount === 1, survives concurrent loadMore, and keeps background feed alive after account switch", async () => {
    const t = setup();
    const rootInView = makeMsg("m_in_view", 10, "user", "In view root", {
      thread_root_message_id: "m_in_view",
    });
    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [rootInView],
    });
    t.api.on("GET", THREADS, (req) => {
      const url = new URL(req.path, "https://api.comma.test");
      const cursor = url.searchParams.get("cursor");
      if (cursor === "cur_page2") {
        return json(200, {
          data: [makeSummary("m_page2", 5, { unread: false })],
          next_cursor: null,
          has_more: false,
          unread_thread_count: 1,
          threads_read_all_seq: 0,
          threads_indexed: true,
        });
      }
      return json(200, {
        data: [
          makeSummary("m_page1", 10, {
            unread: true,
            last_reply_at: 1_700_000_010_000,
          }),
        ],
        next_cursor: "cur_page2",
        has_more: true,
        unread_thread_count: 1,
        threads_read_all_seq: 0,
        threads_indexed: true,
      });
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    const list = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [rootInView],
        unread_thread_count: 1,
      },
      "snapshot"
    );
    await t.time.pass(50);

    // (a) Off-window older thread (replyCount > 1) receiving consecutive replies MUST NOT inflate unreadThreadCount.
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_old_r4", 11, "assistant", "Older thread reply 4", {
          reply_to_message_id: "m_off_window",
          thread_root_message_id: "m_off_window",
        }),
        thread_summary: makeSummary("m_off_window", 1, {
          reply_count: 4,
          last_reply_seq: 11,
          last_reply_message_id: "m_old_r4",
          unread: true,
        }),
      },
      "message"
    );
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_old_r5", 12, "assistant", "Older thread reply 5", {
          reply_to_message_id: "m_old_r4",
          thread_root_message_id: "m_off_window",
        }),
        thread_summary: makeSummary("m_off_window", 1, {
          reply_count: 5,
          last_reply_seq: 12,
          last_reply_message_id: "m_old_r5",
          unread: true,
        }),
      },
      "message"
    );
    await t.time.pass(50);
    expect(view.get()?.state?.unreadThreadCount).toBe(1);
    expect(list.get()?.unreadThreadCount).toBe(1);

    // Brand-new thread receiving its first unread reply (replyCount === 1) MUST increment unreadThreadCount by 1.
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_brand_new_r1", 13, "assistant", "First reply", {
          reply_to_message_id: "m_brand_new",
          thread_root_message_id: "m_brand_new",
        }),
        thread_summary: makeSummary("m_brand_new", 9, {
          reply_count: 1,
          last_reply_seq: 13,
          last_reply_message_id: "m_brand_new_r1",
          unread: true,
        }),
      },
      "message"
    );
    await t.time.pass(50);
    expect(view.get()?.state?.unreadThreadCount).toBe(2);
    expect(list.get()?.unreadThreadCount).toBe(2);

    // (b) Concurrent double-click of loadMore must still load page 2 and reset loadingMore to false.
    const load1 = t.client.call("routerThreads.loadMore", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    const load2 = t.client.call("routerThreads.loadMore", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    await t.time.pass(100);
    await Promise.all([load1, load2]);
    expect(list.get()?.loadingMore).toBe(false);
    expect(list.get()?.hasMore).toBe(false);
    expect(list.get()?.items.some((i) => i.rootMessageId === "m_page2")).toBe(true);

    // (c) Stop chatView so only routerThreads keeps SSE alive, then switch account -> background feed stays online under user-2.
    view.stop();
    await t.time.pass(50);
    const streamsBeforeAccountSwitch = t.api.seen("GET", EVENTS).length;
    t.core.observeSession(signedIn("user-2", { sessionId: "session-2" }));
    await t.time.pass(100);
    expect(t.api.seen("GET", EVENTS).length).toBeGreaterThan(
      streamsBeforeAccountSwitch
    );
    list.stop();
  });

  it("keeps native Comma threads in platform='comma' list across SSE replies, markRead, and setMuted, and excludes external-platform roots", async () => {
    const t = setup();
    const commaRoot = makeMsg("m_comma_root", 1, "user", "Native Comma root", {
      thread_root_message_id: "m_comma_root",
    });
    const commaSummary = makeSummary("m_comma_root", 1, {
      root_platform_source: null,
      last_reply_platform_source: null,
      reply_count: 1,
      last_reply_seq: 2,
      unread: true,
      muted: false,
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [commaRoot],
    });
    t.api.on("GET", THREADS, {
      data: [commaSummary],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 1,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    t.api.on("POST", `${THREADS}/m_comma_root/read`, {
      root_message_id: "m_comma_root",
      read_seq: 3,
      unread: false,
      muted: false,
      unread_thread_count: 0,
    });
    t.api.on("PUT", `${THREADS}/m_comma_root/mute`, (req) => {
      const body = req.body as { muted: boolean };
      return json(200, {
        root_message_id: "m_comma_root",
        read_seq: 3,
        unread: false,
        muted: body.muted,
        unread_thread_count: 0,
      });
    });

    const commaList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      platform: "comma",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [commaRoot],
        unread_thread_count: 1,
      },
      "snapshot"
    );
    await t.time.pass(50);

    expect(commaList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_comma_root",
    ]);
    expect(commaList.get()?.items[0]?.rootPlatformSource).toBeUndefined();

    // 1. Live SSE reply on the native Comma thread must NOT evict it from platform="comma".
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_comma_r2", 3, "assistant", "Comma reply 2", {
          reply_to_message_id: "m_comma_root",
          thread_root_message_id: "m_comma_root",
        }),
        thread_summary: makeSummary("m_comma_root", 1, {
          root_platform_source: null,
          last_reply_platform_source: null,
          reply_count: 2,
          last_reply_seq: 3,
          last_reply_message_id: "m_comma_r2",
          last_reply_at: 1_700_000_003_000,
          unread: true,
        }),
      },
      "message"
    );
    await t.time.pass(50);
    expect(commaList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_comma_root",
    ]);
    expect(commaList.get()?.items[0]?.replyCount).toBe(2);

    // 2. markRead must NOT evict the native Comma thread from platform="comma".
    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_comma_root",
      readSeq: 3,
    });
    await t.time.pass(50);
    expect(commaList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_comma_root",
    ]);
    expect(commaList.get()?.items[0]?.unread).toBe(false);

    // 3. setMuted must NOT evict the native Comma thread from platform="comma" (includeMuted defaults to true).
    await t.client.call("routerThreads.setMuted", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_comma_root",
      muted: true,
    });
    await t.time.pass(50);
    expect(commaList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_comma_root",
    ]);
    expect(commaList.get()?.items[0]?.muted).toBe(true);

    // 4. An external-platform root (Slack) with Comma participants/replies must NOT enter platform="comma".
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_slack_r2", 4, "assistant", "Comma reply on Slack thread", {
          reply_to_message_id: "m_slack_root",
          thread_root_message_id: "m_slack_root",
        }),
        thread_summary: makeSummary("m_slack_root", 2, {
          root_platform_source: "slack",
          last_reply_platform_source: "comma",
          participants: [
            {
              actor_type: "user",
              user_id: "usr_1",
              author_name: "Zanwei",
              platform_source: "comma",
            },
            { actor_type: "agent", agent_id: "agt_1", author_name: "Comma" },
          ],
          reply_count: 2,
          last_reply_seq: 4,
          last_reply_message_id: "m_slack_r2",
          last_reply_at: 1_700_000_004_000,
        }),
      },
      "message"
    );
    await t.time.pass(50);
    expect(commaList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_comma_root",
    ]);
    commaList.stop();
  });

  it("matches external platform filters strictly by rootPlatformSource (case-insensitive) without leaking reply or participant platforms", async () => {
    const t = setup();
    const slackRoot = makeMsg("m_slack_root", 1, "user", "Slack root", {
      thread_root_message_id: "m_slack_root",
    });
    const slackSummary = makeSummary("m_slack_root", 1, {
      root_platform_source: "slack",
      last_reply_platform_source: null,
      reply_count: 1,
      last_reply_seq: 2,
      unread: true,
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [slackRoot],
    });
    t.api.on("GET", THREADS, {
      data: [slackSummary],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 1,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    t.api.on("POST", `${THREADS}/m_slack_root/read`, {
      root_message_id: "m_slack_root",
      read_seq: 3,
      unread: false,
      muted: false,
      unread_thread_count: 0,
    });

    const slackLower = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      platform: "slack",
    });
    const slackMixed = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      platform: "Slack",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [slackRoot],
        unread_thread_count: 1,
      },
      "snapshot"
    );
    await t.time.pass(50);

    // HTTP query sends lowercased platform even when topic uses mixed-case "Slack".
    const threadReqs = t.api.seen("GET", THREADS);
    expect(
      threadReqs.every(
        (r) =>
          new URL(r.path, "https://api.comma.test").searchParams.get("platform") ===
          "slack"
      )
    ).toBe(true);

    // Native Comma root with a Slack reply & Slack participant must NOT enter slack/Slack lists.
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_comma_slack_r", 3, "user", "Slack reply on Comma root", {
          reply_to_message_id: "m_comma_root",
          thread_root_message_id: "m_comma_root",
        }),
        thread_summary: makeSummary("m_comma_root", 2, {
          root_platform_source: null,
          last_reply_platform_source: "slack",
          participants: [
            {
              actor_type: "user",
              user_id: "usr_slack",
              author_name: "Slack User",
              platform_source: "slack",
            },
          ],
          reply_count: 1,
          last_reply_seq: 3,
          last_reply_message_id: "m_comma_slack_r",
          last_reply_at: 1_700_000_003_000,
        }),
      },
      "message"
    );
    // Telegram root with a Slack reply & Slack participant must NOT enter slack/Slack lists.
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_tg_slack_r", 4, "user", "Slack reply on Telegram root", {
          reply_to_message_id: "m_tg_root",
          thread_root_message_id: "m_tg_root",
        }),
        thread_summary: makeSummary("m_tg_root", 3, {
          root_platform_source: "telegram",
          last_reply_platform_source: "slack",
          participants: [
            {
              actor_type: "user",
              user_id: "usr_slack",
              author_name: "Slack User",
              platform_source: "slack",
            },
          ],
          reply_count: 1,
          last_reply_seq: 4,
          last_reply_message_id: "m_tg_slack_r",
          last_reply_at: 1_700_000_004_000,
        }),
      },
      "message"
    );
    // Slack root receiving a new reply + markRead stays in both "slack" and "Slack" lists.
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_slack_r2", 5, "assistant", "Agent reply on Slack root", {
          reply_to_message_id: "m_slack_root",
          thread_root_message_id: "m_slack_root",
        }),
        thread_summary: makeSummary("m_slack_root", 1, {
          root_platform_source: "slack",
          last_reply_platform_source: null,
          reply_count: 2,
          last_reply_seq: 5,
          last_reply_message_id: "m_slack_r2",
          last_reply_at: 1_700_000_005_000,
        }),
      },
      "message"
    );
    await t.time.pass(50);

    expect(slackLower.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_slack_root",
    ]);
    expect(slackLower.get()?.items[0]?.replyCount).toBe(2);
    expect(slackMixed.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_slack_root",
    ]);
    expect(slackMixed.get()?.items[0]?.replyCount).toBe(2);

    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_slack_root",
      readSeq: 5,
    });
    await t.time.pass(50);
    expect(slackMixed.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_slack_root",
    ]);
    expect(slackMixed.get()?.items[0]?.unread).toBe(false);

    slackLower.stop();
    slackMixed.stop();
  });

  it("updates a 55-thread list in O(1) work on a single SSE reply with zero remade summaries", async () => {
    const t = setup();
    const count = 55;
    const summaries = Array.from({ length: count }, (_, idx) => {
      const n = count - idx;
      return makeSummary(`m_t${n}`, n * 2, {
        reply_count: 1,
        last_reply_seq: n * 2 + 1,
        last_reply_at: 1_700_000_000_000 + n * 1_000,
        unread: false,
      });
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [],
    });
    t.api.on("GET", THREADS, {
      data: summaries,
      next_cursor: null,
      has_more: false,
      unread_thread_count: 0,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });

    const list = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [],
        unread_thread_count: 0,
      },
      "snapshot"
    );
    await t.time.pass(50);
    expect(list.get()?.items.length).toBe(count);

    const beforeById = new Map(
      list.get()!.items.map((item) => [item.rootMessageId, item])
    );

    // Measure incremental core work when 1 SSE reply updates m_t25 and moves it to top.
    const work = await workOf(t.core).during(async () => {
      t.sendEvent(
        {
          type: "message",
          conversation_id: "cnv_1",
          message: makeMsg("m_t25_r2", 500, "assistant", "Fresh reply on t25", {
            reply_to_message_id: "m_t25",
            thread_root_message_id: "m_t25",
          }),
          thread_summary: makeSummary("m_t25", 50, {
            reply_count: 2,
            last_reply_seq: 500,
            last_reply_message_id: "m_t25_r2",
            last_reply_at: 1_700_001_000_000,
            last_reply_preview: "Fresh reply on t25",
            unread: true,
          }),
        },
        "message"
      );
      await t.time.pass(100);
    });

    const afterItems = list.get()!.items;
    expect(afterItems.length).toBe(count);
    expect(afterItems[0]?.rootMessageId).toBe("m_t25");
    expect(afterItems[0]?.replyCount).toBe(2);

    // All 54 untouched summaries must keep exact object identity.
    let keptIdentical = 0;
    for (const item of afterItems) {
      if (item.rootMessageId === "m_t25") continue;
      if (beforeById.get(item.rootMessageId) === item) keptIdentical += 1;
    }
    expect(keptIdentical).toBe(count - 1);

    const topicWork = work.topic("routerThreads");
    expect(topicWork.emissions).toBe(1);
    expect(topicWork.rebuiltItems).toBe(0);
    expect(topicWork.remadeLists.size).toBe(0);
    expect(topicWork.remadeIn.size).toBe(0);
    expect(topicWork.rebuilt).toBeLessThanOrEqual(2);
    expect(work.waste()).toEqual([]);

    list.stop();
  });

  it("drops failed optimistic pending send so resending the same text leaves only one committed reply and no ghost pending row", async () => {
    const t = setup();
    const root1 = makeMsg("m_root1", 1, "user", "Root 1", {
      thread_root_message_id: "m_root1",
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root1],
    });
    t.api.on("GET", THREADS, {
      data: [makeSummary("m_root1", 1, { reply_count: 0, unread: false })],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 0,
      threads_read_all_seq: 1,
      threads_indexed: true,
    });
    t.api.on("GET", `${THREADS}/m_root1/messages`, {
      root: root1,
      thread_summary: makeSummary("m_root1", 1, { reply_count: 0, unread: false }),
      data: [],
      covered: { first: 1, last: 1 },
      has_older: false,
      has_newer: false,
    });

    let sendAttempts = 0;
    let secondClientRequestId = "";
    t.api.on("POST", `${BASE}/messages`, (req) => {
      sendAttempts += 1;
      const body = req.body as {
        client_request_id: string;
        reply_to_message_id?: string;
        text?: string;
      };
      if (sendAttempts === 1) {
        return json(500, { error: "transient failure" });
      }
      secondClientRequestId = body.client_request_id;
      return json(200, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        accepted_message_id: "m_r1",
        messages: [
          makeMsg("m_r1", 2, "user", body.text ?? "Retry me", {
            client_request_id: body.client_request_id,
            reply_to_message_id: body.reply_to_message_id,
            thread_root_message_id: "m_root1",
          }),
        ],
      });
    });

    const list = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1],
        unread_thread_count: 0,
      },
      "snapshot"
    );
    await t.time.pass(50);

    // 1. First send fails: must reject, drop optimistic pending row, and roll back replyCount.
    await expect(
      t.client.call("routerThreads.send", {
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        rootMessageId: "m_root1",
        text: "Retry me",
      })
    ).rejects.toThrow();
    await t.time.pass(50);

    expect(detail.get()?.pending).toEqual([]);
    expect(detail.get()?.messages).toEqual([]);
    expect(detail.get()?.summary?.replyCount).toBe(0);
    expect(list.get()?.items[0]?.replyCount).toBe(0);

    // 2. User resends the same text: succeeds and SSE echoes committed message with zero ghost rows.
    const resendRes = await t.client.call("routerThreads.send", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root1",
      text: "Retry me",
    });
    expect(resendRes).toEqual({ messageId: "m_r1" });
    expect(sendAttempts).toBe(2);

    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_r1", 2, "user", "Retry me", {
          client_request_id: secondClientRequestId,
          reply_to_message_id: "m_root1",
          thread_root_message_id: "m_root1",
        }),
        thread_summary: makeSummary("m_root1", 1, {
          reply_count: 1,
          last_reply_seq: 2,
          last_reply_message_id: "m_r1",
          last_reply_preview: "Retry me",
          unread: false,
        }),
      },
      "message"
    );
    await t.time.pass(50);

    expect(detail.get()?.messages.map((m) => m.messageId)).toEqual(["m_r1"]);
    expect(detail.get()?.pending).toEqual([]);
    expect(detail.get()?.summary?.replyCount).toBe(1);

    detail.stop();
    list.stop();
  });

  it("reinserts threads in canonical order when markRead(unread) or setMuted(false) makes them match a filtered list again", async () => {
    const t = setup();
    const rootNew = makeMsg("m_root_new", 1, "user", "Root New", {
      thread_root_message_id: "m_root_new",
    });
    const rootMidB = makeMsg("m_root_mid_b", 2, "user", "Root Mid B", {
      thread_root_message_id: "m_root_mid_b",
    });
    const rootMidA = makeMsg("m_root_mid_a", 3, "user", "Root Mid A", {
      thread_root_message_id: "m_root_mid_a",
    });
    const rootOld = makeMsg("m_root_old", 4, "user", "Root Old", {
      thread_root_message_id: "m_root_old",
    });

    const summaryNew = makeSummary("m_root_new", 1, {
      last_reply_at: 1_700_000_030_000,
      unread: true,
      muted: false,
    });
    const summaryMidB = makeSummary("m_root_mid_b", 2, {
      last_reply_at: 1_700_000_020_000,
      last_reply_seq: 5,
      unread: true,
      muted: false,
    });
    const summaryMidA = makeSummary("m_root_mid_a", 3, {
      last_reply_at: 1_700_000_020_000,
      last_reply_seq: 4,
      unread: true,
      muted: false,
    });
    const summaryOld = makeSummary("m_root_old", 4, {
      last_reply_at: 1_700_000_010_000,
      unread: true,
      muted: false,
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [rootNew, rootMidB, rootMidA, rootOld],
    });
    t.api.on("GET", THREADS, {
      data: [summaryNew, summaryMidB, summaryMidA, summaryOld],
      next_cursor: null,
      has_more: false,
      unread_thread_count: 4,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    t.api.on("GET", `${THREADS}/m_root_mid_b/messages`, {
      root: rootMidB,
      thread_summary: summaryMidB,
      data: [],
      covered: { first: 2, last: 5 },
      has_older: false,
      has_newer: false,
    });

    t.api.on("POST", `${THREADS}/m_root_mid_b/read`, (req) => {
      const body = req.body as { read_seq?: number; unread?: boolean };
      const isUnread = body.unread === true;
      return json(200, {
        root_message_id: "m_root_mid_b",
        read_seq: isUnread ? 0 : (body.read_seq ?? 5),
        unread: isUnread,
        muted: false,
        unread_thread_count: isUnread ? 4 : 3,
      });
    });
    t.api.on("PUT", `${THREADS}/m_root_mid_a/mute`, (req) => {
      const body = req.body as { muted: boolean };
      return json(200, {
        root_message_id: "m_root_mid_a",
        read_seq: 0,
        unread: true,
        muted: body.muted,
        unread_thread_count: 4,
      });
    });

    const allList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
    });
    const unreadList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      unreadOnly: "true",
    });
    const unmutedList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      includeMuted: "false",
    });
    const detailMidB = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_mid_b",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [rootNew, rootMidB, rootMidA, rootOld],
        unread_thread_count: 4,
      },
      "snapshot"
    );
    await t.time.pass(50);

    expect(unreadList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_mid_b",
      "m_root_mid_a",
      "m_root_old",
    ]);

    // 1. Mark read removes m_root_mid_b from unreadOnly list; markUnread must reinsert it in canonical
    //    (lastReplyAt DESC, rootMessageId DESC) order via detail.summary.
    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_mid_b",
      readSeq: 5,
    });
    await t.time.pass(50);
    expect(unreadList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_mid_a",
      "m_root_old",
    ]);
    expect(unreadList.get()?.unreadThreadCount).toBe(3);

    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_mid_b",
      unread: true,
    });
    await t.time.pass(50);
    expect(unreadList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_mid_b",
      "m_root_mid_a",
      "m_root_old",
    ]);
    expect(
      unreadList.get()?.items.find((i) => i.rootMessageId === "m_root_mid_b")?.unread
    ).toBe(true);
    expect(unreadList.get()?.unreadThreadCount).toBe(4);

    // 2. Mute removes m_root_mid_a (no open detail) from includeMuted=false list; unmute must reinsert it
    //    in canonical order via sibling list fallback (allList).
    await t.client.call("routerThreads.setMuted", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_mid_a",
      muted: true,
    });
    await t.time.pass(50);
    expect(unmutedList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_mid_b",
      "m_root_old",
    ]);

    await t.client.call("routerThreads.setMuted", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_mid_a",
      muted: false,
    });
    await t.time.pass(50);
    expect(unmutedList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_mid_b",
      "m_root_mid_a",
      "m_root_old",
    ]);
    expect(
      unmutedList.get()?.items.find((i) => i.rootMessageId === "m_root_mid_a")?.muted
    ).toBe(false);

    detailMidB.stop();
    unmutedList.stop();
    unreadList.stop();
    allList.stop();
  });

  it("respects keyset pagination boundary when reinserting newly matching threads into a paginated unreadOnly list", async () => {
    const t = setup();
    const rootNew = makeMsg("m_root_new", 1, "user", "Root New", {
      thread_root_message_id: "m_root_new",
    });
    const rootBetween = makeMsg("m_root_between", 2, "user", "Root Between", {
      thread_root_message_id: "m_root_between",
    });
    const rootTail = makeMsg("m_root_tail", 3, "user", "Root Tail", {
      thread_root_message_id: "m_root_tail",
    });
    const rootOlder = makeMsg("m_root_older", 4, "user", "Root Older", {
      thread_root_message_id: "m_root_older",
    });

    const summaryNew = makeSummary("m_root_new", 1, {
      last_reply_at: 1_700_000_030_000,
      unread: true,
    });
    const summaryBetween = makeSummary("m_root_between", 2, {
      last_reply_at: 1_700_000_025_000,
      unread: false,
      read_seq: 3,
    });
    const summaryTail = makeSummary("m_root_tail", 3, {
      last_reply_at: 1_700_000_020_000,
      unread: true,
    });
    const summaryOlder = makeSummary("m_root_older", 4, {
      last_reply_at: 1_700_000_010_000,
      unread: false,
      read_seq: 5,
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [rootNew, rootBetween, rootTail, rootOlder],
    });
    t.api.on("GET", THREADS, {
      data: [summaryNew, summaryTail],
      next_cursor: "cur_page_2",
      has_more: true,
      unread_thread_count: 3,
      threads_read_all_seq: 0,
      threads_indexed: true,
    });
    t.api.on("GET", `${THREADS}/m_root_older/messages`, {
      root: rootOlder,
      thread_summary: summaryOlder,
      data: [],
      covered: { first: 4, last: 5 },
      has_older: false,
      has_newer: false,
    });
    t.api.on("GET", `${THREADS}/m_root_between/messages`, {
      root: rootBetween,
      thread_summary: summaryBetween,
      data: [],
      covered: { first: 2, last: 3 },
      has_older: false,
      has_newer: false,
    });
    t.api.on("POST", `${THREADS}/m_root_older/read`, {
      root_message_id: "m_root_older",
      read_seq: 0,
      unread: true,
      muted: false,
      unread_thread_count: 4,
    });
    t.api.on("POST", `${THREADS}/m_root_between/read`, {
      root_message_id: "m_root_between",
      read_seq: 0,
      unread: true,
      muted: false,
      unread_thread_count: 5,
    });

    const unreadList = t.watch<RouterThreadsValue>({
      topic: "routerThreads",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      unreadOnly: "true",
    });
    const detailOlder = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_older",
    });
    const detailBetween = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_between",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [rootNew, rootBetween, rootTail, rootOlder],
        unread_thread_count: 3,
      },
      "snapshot"
    );
    await t.time.pass(50);

    expect(unreadList.get()?.hasMore).toBe(true);
    expect(unreadList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_tail",
    ]);

    // 1. Thread older than the loaded page tail must NOT be appended past the keyset page window.
    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_older",
      unread: true,
    });
    await t.time.pass(50);
    expect(unreadList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_tail",
    ]);
    expect(unreadList.get()?.unreadThreadCount).toBe(4);

    // 2. Thread newer than the loaded page tail IS within the loaded window and must be inserted in order.
    await t.client.call("routerThreads.markRead", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root_between",
      unread: true,
    });
    await t.time.pass(50);
    expect(unreadList.get()?.items.map((i) => i.rootMessageId)).toEqual([
      "m_root_new",
      "m_root_between",
      "m_root_tail",
    ]);
    expect(unreadList.get()?.unreadThreadCount).toBe(5);

    detailBetween.stop();
    detailOlder.stop();
    unreadList.stop();
  });
});
