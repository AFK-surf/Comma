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

function makeQuestionBlock(prompt: string, independent?: boolean) {
  return {
    type: "question",
    prompt,
    choices: [
      { id: "c1", label: "Yes", recommended: true },
      { id: "c2", label: "No" },
    ],
    multi_select: false,
    allow_other: true,
    ...(independent ? { independent: true } : {}),
  };
}

function questionStateOf(
  msgs: NonNullable<ChatViewValue["state"]>["messages"],
  id: string
) {
  return msgs.find((m) => m.messageId === id)?.parts?.find((p) => p.kind === "question")
    ?.state;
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

    // Server sends non-contiguous root seqs on ready main scope.
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root1, root10, root20],
        threads_indexed: true,
        applied_scope: "main",
      },
      "snapshot"
    );
    await t.time.pass(150);

    // P1-1: coverage bridged as a single contiguous range [1, 20] -> 0 spurious fillGaps GET /messages!
    expect(view.get()?.state?.history?.ranges).toEqual([[1, 20]]);
    expect(t.api.seen("GET", `${BASE}/messages`)).toEqual([]);

    // P1-2: degraded applied_scope="all" with a reply mixed in still folds the reply in main scope.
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
    await t.time.pass(50);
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

  it("PR2: maintains QuestionCard lifecycle in scope=main (sending/failed/retry/SSE/snapshot/loadOlder/independent) and evaluates questionStates in RouterThreadMessages", async () => {
    const t = setup();

    const qOlder = makeMsg("m_q_older", 1, "assistant", "", {
      agent_id: "agt_1",
      thread_root_message_id: "m_q_older",
      content: [makeQuestionBlock("Older question?")],
    });
    const ansOlder = makeMsg("m_ans_older", 2, "user", "Yes", {
      reply_to_message_id: "m_q_older",
      thread_root_message_id: "m_q_older",
      client_request_id: "question-answer:m_q_older",
      content: [
        { type: "text", text: "Yes" },
        {
          type: "question_answer",
          question_message_id: "m_q_older",
          choice_ids: ["c1"],
        },
      ],
    });
    const qIndep = makeMsg("m_q_indep", 5, "assistant", "", {
      agent_id: "agt_1",
      thread_root_message_id: "m_q_indep",
      content: [makeQuestionBlock("Station sync card?", true)],
    });
    const ansIndep = makeMsg("m_ans_indep", 6, "user", "", {
      reply_to_message_id: "m_q_indep",
      thread_root_message_id: "m_q_indep",
      client_request_id: "sf-card-sync:m_q_indep",
      content: [
        {
          type: "question_answer",
          question_message_id: "m_q_indep",
          choice_ids: ["c1"],
        },
      ],
    });
    const qLive = makeMsg("m_q_live", 10, "assistant", "", {
      agent_id: "agt_1",
      thread_root_message_id: "m_q_live",
      content: [makeQuestionBlock("Deploy now?")],
    });

    let postAttempt = 0;
    let resolvePost: ((res: ReturnType<typeof json>) => void) | undefined;

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [qIndep, qLive],
    });
    t.api.on("GET", `${BASE}/messages`, (req) => {
      const url = new URL(req.path, "https://api.comma.test");
      if (url.searchParams.get("before") === "5") {
        return json(200, {
          data: [qOlder],
          question_answers: [ansOlder],
          covered: { first: 1, last: 1 },
          bounds: { first: 1, last: 10 },
          has_older: false,
          has_newer: true,
          threads_indexed: true,
          applied_scope: "main",
        });
      }
      return json(200, {
        data: [qIndep, qLive],
        question_answers: [ansIndep],
        covered: { first: 5, last: 10 },
        bounds: { first: 1, last: 10 },
        has_older: true,
        has_newer: false,
        threads_indexed: true,
        applied_scope: "main",
      });
    });
    t.api.on("POST", `${BASE}/messages`, () => {
      postAttempt += 1;
      if (postAttempt === 1) {
        return new Promise((resolve) => {
          resolvePost = resolve;
        });
      }
      const committedAns = makeMsg("m_ans_live", 11, "user", "Yes", {
        reply_to_message_id: "m_q_live",
        thread_root_message_id: "m_q_live",
        client_request_id: "question-answer:m_q_live",
        content: [
          { type: "text", text: "Yes" },
          {
            type: "question_answer",
            question_message_id: "m_q_live",
            choice_ids: ["c1"],
          },
        ],
      });
      return json(202, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        messages: [qIndep, qLive, committedAns],
      });
    });
    t.api.on("GET", `${BASE}/threads/m_q_indep/messages`, () =>
      json(200, {
        root: qIndep,
        thread_summary: null,
        data: [
          ansIndep,
          makeMsg("m_visible_reply", 7, "user", "Normal follow-up", {
            reply_to_message_id: "m_q_indep",
            thread_root_message_id: "m_q_indep",
          }),
        ],
        covered: { first: 5, last: 7 },
        has_older: false,
        has_newer: false,
      })
    );

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [qIndep, qLive],
        question_answers: [ansIndep],
        threads_indexed: true,
        applied_scope: "main",
      },
      "snapshot"
    );
    await t.time.pass(50);

    // 1. Snapshot sidecar question_answers closes independent card without showing answer bubble in main
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "m_q_indep",
      "m_q_live",
    ]);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_indep")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_live")).toEqual({
      status: "open",
    });

    // 2. Answering qLive enters sending (no loose bubble), then fails -> failed, then retries -> answered
    const answerPromise = t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q_live",
      choiceIds: ["c1"],
      skipped: false,
    });
    await t.time.pass(20);
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "m_q_indep",
      "m_q_live",
    ]);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_live")).toEqual({
      status: "sending",
      choiceIds: ["c1"],
    });

    // Fail the first attempt
    resolvePost!(json(500, { error: "temporary_error" }));
    await answerPromise.catch(() => undefined);
    await t.time.pass(20);
    expect(
      questionStateOf(view.get()?.state?.messages ?? [], "m_q_live")
    ).toMatchObject({
      status: "failed",
      choiceIds: ["c1"],
    });

    // Retry succeeds -> transitions to answered without rendering answer bubble in main
    await t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q_live",
      choiceIds: ["c1"],
      skipped: false,
    });
    await t.time.pass(50);
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "m_q_indep",
      "m_q_live",
    ]);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_live")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // 3. loadOlder brings in m_q_older with question_answers sidecar -> immediately answered
    await t.client.call("chatView.older", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
    });
    await t.time.pass(50);
    expect(view.get()?.state?.messages.map((m) => m.messageId)).toEqual([
      "m_q_older",
      "m_q_indep",
      "m_q_live",
    ]);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_older")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // 4. RouterThreadMessages runs createQuestionStates: root QuestionCard is answered, silent sf-card-sync is hidden, normal reply stays visible
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_q_indep",
    });
    await t.time.pass(100);
    const snap1 = detail.get();
    expect(snap1?.root?.parts?.find((p) => p.kind === "question")?.state).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(snap1?.messages.map((m) => m.messageId)).toEqual(["m_visible_reply"]);

    detail.stop();
    view.stop();
  });

  it("PR2 R2: handles live SSE folded answer, 409 after_seq question_answers recovery, 520-reply eviction guard, long-thread root sidecar, and answering a question inside a thread", async () => {
    const t = setup();
    const qIndep = makeMsg("m_q_indep", 1, "assistant", "Independent?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_indep",
      content: [makeQuestionBlock("Independent?", true)],
    });
    const ansIndep = makeMsg("m_ans_indep", 2, "user", "Yes", {
      reply_to_message_id: "m_q_indep",
      thread_root_message_id: "m_q_indep",
      client_request_id: "question-answer:m_q_indep",
      content: [
        { type: "text", text: "Yes" },
        {
          type: "question_answer",
          question_message_id: "m_q_indep",
          choice_ids: ["c1"],
        },
      ],
    });
    const qSse = makeMsg("m_q_sse", 3, "assistant", "Live SSE?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_sse",
      content: [makeQuestionBlock("Live SSE?")],
    });
    const qConflict = makeMsg("m_q_conflict", 4, "assistant", "Conflict?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_conflict",
      content: [makeQuestionBlock("Conflict?")],
    });
    const qInThread = makeMsg("m_q_in_thread", 60, "assistant", "In-thread card?", {
      agent_id: "agt_router",
      reply_to_message_id: "m_q_indep",
      thread_root_message_id: "m_q_indep",
      content: [makeQuestionBlock("In-thread card?")],
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [qIndep, qSse, qConflict],
    });
    t.api.on("GET", `${BASE}/messages`, (req) => {
      const url = new URL(req.path, "https://api.comma.test");
      if (url.searchParams.get("after")) {
        return json(200, {
          data: [],
          covered: { first: 620, last: 700 },
          bounds: { first: 1, last: 701 },
          has_older: false,
          has_newer: false,
          threads_indexed: true,
          applied_scope: "main",
        });
      }
      return json(200, {
        data: [qIndep, qSse, qConflict],
        question_answers: [ansIndep],
        covered: { first: 1, last: 4 },
        bounds: { first: 1, last: 4 },
        has_older: false,
        has_newer: false,
        threads_indexed: true,
        applied_scope: "main",
      });
    });
    // Long thread (>50 replies): ansIndep is NOT in `data`, arrives via `question_answers` sidecar; also includes qInThread.
    t.api.on("GET", `${BASE}/threads/m_q_indep/messages`, () =>
      json(200, {
        root: qIndep,
        thread_summary: makeSummary("m_q_indep", 1, {
          reply_count: 55,
          last_reply_seq: 60,
          last_reply_message_id: "m_q_in_thread",
        }),
        data: [qInThread],
        question_answers: [ansIndep],
        covered: { first: 60, last: 60 },
        has_older: true,
        has_newer: false,
      })
    );

    let threadPostAttempt = 0;
    let resolveThreadPost: ((res: ReturnType<typeof json>) => void) | undefined;
    t.api.on("POST", `${BASE}/messages`, (req) => {
      const body = req.body as { client_request_id?: string };
      if (body.client_request_id === "question-answer:m_q_conflict") {
        return json(409, { error: "conflict" });
      }
      threadPostAttempt += 1;
      if (threadPostAttempt === 1) {
        return new Promise((resolve) => {
          resolveThreadPost = resolve;
        });
      }
      const committed = makeMsg("m_ans_in_thread", 701, "user", "Yes", {
        reply_to_message_id: "m_q_in_thread",
        thread_root_message_id: "m_q_indep",
        client_request_id: "question-answer:m_q_in_thread",
        content: [
          { type: "text", text: "Yes" },
          {
            type: "question_answer",
            question_message_id: "m_q_in_thread",
            choice_ids: ["c1"],
          },
        ],
      });
      return json(202, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        messages: [committed],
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
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [qIndep, qSse, qConflict],
        question_answers: [ansIndep],
        threads_indexed: true,
        applied_scope: "main",
      },
      "snapshot"
    );
    await t.time.pass(50);

    // 1. P2 #3: Independent live SSE `event: message` folds qSse in scope="main"
    t.sendEvent(
      {
        type: "message",
        conversation_id: "cnv_1",
        message: makeMsg("m_ans_sse", 5, "user", "Yes", {
          reply_to_message_id: "m_q_sse",
          thread_root_message_id: "m_q_sse",
          client_request_id: "question-answer:m_q_sse",
          content: [
            { type: "text", text: "Yes" },
            {
              type: "question_answer",
              question_message_id: "m_q_sse",
              choice_ids: ["c1"],
            },
          ],
        }),
      },
      "message"
    );
    await t.time.pass(50);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_sse")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // 2. P1 #6: 520 unrelated trusted question-answer replies actually trigger >512 eviction without evicting on-screen independent card answer
    for (let i = 0; i < 520; i += 1) {
      t.sendEvent(
        {
          type: "message",
          conversation_id: "cnv_1",
          message: makeMsg(`m_unrel_${i}`, 100 + i, "user", `Answer ${i}`, {
            reply_to_message_id: `m_off_root_${i}`,
            thread_root_message_id: `m_off_root_${i}`,
            content: [
              { type: "text", text: `Answer ${i}` },
              {
                type: "question_answer",
                question_message_id: `m_off_root_${i}`,
                choice_ids: ["c1"],
              },
            ],
          }),
        },
        "message"
      );
    }
    await t.time.pass(50);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_indep")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // 3. P1 #2: 409 conflict reconnect carries exact after_seq=619 & open_question_ids and reconciles pending with later-seq answer
    const streamBefore = t.api.open(EVENTS);
    await expect(
      t.client.call("chatView.answerQuestion", {
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        surface: "win_main",
        questionMessageId: "m_q_conflict",
        choiceIds: ["c1"],
        skipped: false,
      })
    ).rejects.toThrow();
    await t.time.pass(100);
    const streamAfter = t.api.open(EVENTS);
    expect(streamAfter).toBeDefined();
    expect(streamAfter).not.toBe(streamBefore);
    const reconnectUrl = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(Number(reconnectUrl.searchParams.get("after_seq"))).toBe(619);
    expect(reconnectUrl.searchParams.get("open_question_ids")?.split(",")).toContain(
      "m_q_conflict"
    );
    streamAfter!.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 619,
      messages: [],
      question_answers: [
        makeMsg("m_ans_conflict", 700, "user", "No", {
          reply_to_message_id: "m_q_conflict",
          thread_root_message_id: "m_q_conflict",
          client_request_id: "question-answer:m_q_conflict",
          content: [
            { type: "text", text: "No" },
            {
              type: "question_answer",
              question_message_id: "m_q_conflict",
              choice_ids: ["c2"],
            },
          ],
        }),
      ],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);
    expect(view.get()?.state?.pending).toEqual([]);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_conflict")).toEqual({
      status: "answered",
      choiceIds: ["c2"],
    });

    // 4. P1 #4: Long thread root QuestionCard is answered on initial open via sidecar question_answers
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_q_indep",
    });
    await t.time.pass(100);
    expect(
      detail.get()?.root?.parts?.find((p) => p.kind === "question")?.state
    ).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(questionStateOf(detail.get()?.messages ?? [], "m_q_in_thread")).toEqual({
      status: "open",
    });

    // 5. P1 #5: Answering a QuestionCard inside a thread via chatView.answerQuestion sends POST and drives sending -> failed -> retry -> answered
    const inThreadPromise = t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q_in_thread",
      choiceIds: ["c1"],
      skipped: false,
    });
    await t.time.pass(20);
    expect(questionStateOf(detail.get()?.messages ?? [], "m_q_in_thread")).toEqual({
      status: "sending",
      choiceIds: ["c1"],
    });

    resolveThreadPost!(json(500, { error: "temporary_error" }));
    await inThreadPromise.catch(() => undefined);
    await t.time.pass(20);
    expect(
      questionStateOf(detail.get()?.messages ?? [], "m_q_in_thread")
    ).toMatchObject({
      status: "failed",
      choiceIds: ["c1"],
    });

    await t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q_in_thread",
      choiceIds: ["c1"],
      skipped: false,
    });
    await t.time.pass(20);
    // P1 #3: Immediately answered from POST response BEFORE SSE arrives (never flashes back to open)
    expect(questionStateOf(detail.get()?.messages ?? [], "m_q_in_thread")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    // Late SSE message arrives for the same thread reply -> deduped cleanly
    t.api.open(EVENTS)!.named("message", {
      type: "message",
      conversation_id: "cnv_1",
      message: makeMsg("m_ans_in_thread", 701, "user", "Yes", {
        reply_to_message_id: "m_q_in_thread",
        thread_root_message_id: "m_q_indep",
        client_request_id: "question-answer:m_q_in_thread",
        content: [
          { type: "text", text: "Yes" },
          {
            type: "question_answer",
            question_message_id: "m_q_in_thread",
            choice_ids: ["c1"],
          },
        ],
      }),
    });
    await t.time.pass(50);
    expect(questionStateOf(detail.get()?.messages ?? [], "m_q_in_thread")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(
      (detail.get()?.messages ?? []).filter((m) => m.messageId === "m_ans_in_thread")
    ).toHaveLength(1);

    detail.stop();
    view.stop();
  });

  it("PR2 R4: scope=all thread answerQuestion updates detail immediately on POST before SSE and dedupes late SSE", async () => {
    const t = setup();
    const root = makeMsg("m_root", 1, "user", "Thread root", {
      thread_root_message_id: "m_root",
    });
    const qInThread = makeMsg("m_q_all", 2, "assistant", "Approve in scope=all?", {
      agent_id: "agt_router",
      reply_to_message_id: "m_root",
      thread_root_message_id: "m_root",
      content: [makeQuestionBlock("Approve in scope=all?")],
    });
    const committed = makeMsg("m_ans_all", 3, "user", "Yes", {
      reply_to_message_id: "m_q_all",
      thread_root_message_id: "m_root",
      client_request_id: "question-answer:m_q_all",
      content: [
        { type: "text", text: "Yes" },
        {
          type: "question_answer",
          question_message_id: "m_q_all",
          choice_ids: ["c1"],
        },
      ],
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root, qInThread],
    });
    t.api.on("GET", `${BASE}/threads/m_root/messages`, () =>
      json(200, {
        root,
        thread_summary: makeSummary("m_root", 1, {
          reply_count: 1,
          last_reply_seq: 2,
          last_reply_message_id: "m_q_all",
        }),
        data: [qInThread],
        covered: { first: 2, last: 2 },
        has_older: false,
        has_newer: false,
      })
    );
    t.api.on("POST", `${BASE}/messages`, () =>
      json(202, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        messages: [root, qInThread, committed],
      })
    );

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "all",
    });
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_root",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root, qInThread],
      },
      "snapshot"
    );
    await t.time.pass(50);

    await t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q_all",
      choiceIds: ["c1"],
      skipped: false,
    });
    await t.time.pass(20);
    // Answered immediately on POST before SSE arrives (never flashes back to open).
    expect(questionStateOf(detail.get()?.messages ?? [], "m_q_all")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // Late SSE message arrives for the same reply -> deduped by messageId.
    t.api.open(EVENTS)!.named("message", {
      type: "message",
      conversation_id: "cnv_1",
      message: committed,
    });
    await t.time.pass(50);
    expect(
      (detail.get()?.messages ?? []).filter((m) => m.messageId === "m_ans_all")
    ).toHaveLength(1);
    detail.stop();
    view.stop();
  });

  it("PR2 R4: scope=main reconnect passes open_question_ids and drops closed cards on the subsequent reconnect", async () => {
    const t = setup();
    const qOpen = makeMsg("m_q_reconn", 1, "assistant", "Reconnect card?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_reconn",
      content: [makeQuestionBlock("Reconnect card?")],
    });
    const ansReconn = makeMsg("m_ans_reconn", 2, "user", "Yes", {
      reply_to_message_id: "m_q_reconn",
      thread_root_message_id: "m_q_reconn",
      client_request_id: "question-answer:m_q_reconn",
      content: [
        { type: "text", text: "Yes" },
        {
          type: "question_answer",
          question_message_id: "m_q_reconn",
          choice_ids: ["c1"],
        },
      ],
    });
    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [qOpen],
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(100);
    const s1 = t.api.open(EVENTS)!;
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [qOpen],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);

    // Close stream #1 -> reconnect #2 must carry after_seq=1 and open_question_ids=m_q_reconn.
    s1.end();
    await t.time.pass(10_000);
    const req2Url = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(req2Url.searchParams.get("after_seq")).toBe("1");
    expect(req2Url.searchParams.get("open_question_ids")).toBe("m_q_reconn");

    // Reconnect #2 returns empty messages + question_answers closing m_q_reconn.
    const s2 = t.api.open(EVENTS)!;
    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 1,
      messages: [],
      question_answers: [ansReconn],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_reconn")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // Close stream #2 -> reconnect #3 must NOT carry open_question_ids (card is now closed).
    s2.end();
    await t.time.pass(10_000);
    const req3Url = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(req3Url.searchParams.get("open_question_ids")).toBeNull();
    view.stop();
  });

  it("PR2 R5: aligns thread detail R -> Q -> reply-to-R (open) -> reply-to-Q (replied), upgrades replied -> answered on reconnect, and prioritizes pending card #1 across 205 open independent cards", async () => {
    const t = setup();
    // 1. P1 #1: R -> Q -> user direct reply to R keeps Q open; direct reply to Q closes Q as replied.
    const root = makeMsg("m_r_align", 1, "user", "Root prompt", {
      thread_root_message_id: "m_r_align",
    });
    const qInThread = makeMsg("m_q_align", 2, "assistant", "Pick one?", {
      agent_id: "agt_router",
      reply_to_message_id: "m_r_align",
      thread_root_message_id: "m_r_align",
      content: [makeQuestionBlock("Pick one?")],
    });
    const replyToRoot = makeMsg("m_u_root", 3, "user", "Comment on root", {
      reply_to_message_id: "m_r_align",
      thread_root_message_id: "m_r_align",
    });
    const replyToQ = makeMsg("m_u_q", 4, "user", "Do option B", {
      reply_to_message_id: "m_q_align",
      thread_root_message_id: "m_r_align",
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [root],
    });
    t.api.on("GET", `${BASE}/threads/m_r_align/messages`, () =>
      json(200, {
        root,
        thread_summary: makeSummary("m_r_align", 1, {
          reply_count: 2,
          last_reply_seq: 3,
          last_reply_message_id: "m_u_root",
        }),
        data: [qInThread, replyToRoot],
        covered: { first: 2, last: 3 },
        has_older: false,
        has_newer: false,
      })
    );

    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_r_align",
    });
    await t.time.pass(100);
    t.sendEvent(
      {
        type: "snapshot",
        group_id: "grp_1",
        conversation_id: "cnv_1",
        status: "completed",
        messages: [root],
      },
      "snapshot"
    );
    await t.time.pass(50);
    expect(questionStateOf(detail.get()?.messages ?? [], "m_q_align")).toEqual({
      status: "open",
    });

    t.api.open(EVENTS)!.named("message", {
      type: "message",
      conversation_id: "cnv_1",
      message: replyToQ,
    });
    await t.time.pass(50);
    expect(questionStateOf(detail.get()?.messages ?? [], "m_q_align")).toEqual({
      status: "replied",
    });
    detail.stop();

    // 2. P1 #4a: replied card stays in open_question_ids on reconnect and upgrades to answered.
    const qUpgrade = makeMsg("m_q_upgrade", 10, "assistant", "Upgrade me?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_upgrade",
      content: [makeQuestionBlock("Upgrade me?")],
    });
    const directReply = makeMsg("m_dir_upgrade", 11, "user", "Wait a second", {
      reply_to_message_id: "m_q_upgrade",
      thread_root_message_id: "m_q_upgrade",
    });
    const explicitAns = makeMsg("m_exp_upgrade", 12, "user", "Yes", {
      reply_to_message_id: "m_q_upgrade",
      thread_root_message_id: "m_q_upgrade",
      client_request_id: "question-answer:m_q_upgrade",
      content: [
        { type: "text", text: "Yes" },
        {
          type: "question_answer",
          question_message_id: "m_q_upgrade",
          choice_ids: ["c1"],
        },
      ],
    });

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(100);
    const s1 = t.api.open(EVENTS)!;
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [qUpgrade],
      question_answers: [directReply],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_upgrade")).toEqual({
      status: "replied",
    });

    s1.end();
    await t.time.pass(10_000);
    const reqUpgradeUrl = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(reqUpgradeUrl.searchParams.get("open_question_ids")).toBe("m_q_upgrade");

    const s2 = t.api.open(EVENTS)!;
    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 10,
      messages: [],
      question_answers: [explicitAns],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_upgrade")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // 3. P1 #4b: 205 open independent cards with pending on card #1 -> pending #1 is ALWAYS first and never truncated.
    const cards205 = Array.from({ length: 205 }, (_, i) =>
      makeMsg(`m_q_batch_${i}`, 100 + i, "assistant", `Card ${i}`, {
        agent_id: "agt_router",
        thread_root_message_id: `m_q_batch_${i}`,
        content: [makeQuestionBlock(`Card ${i}`, true)],
      })
    );
    t.api.on("POST", `${BASE}/messages`, () => json(500, { error: "offline" }));
    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: cards205,
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);

    await t.client
      .call("chatView.answerQuestion", {
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        surface: "win_main",
        questionMessageId: "m_q_batch_0",
        choiceIds: ["c1"],
        skipped: false,
      })
      .catch(() => undefined);
    await t.time.pass(50);

    s2.end();
    await t.time.pass(10_000);
    const batch1Url = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    const batch1Ids = batch1Url.searchParams.get("open_question_ids")!.split(",");
    expect(batch1Ids).toHaveLength(200);
    expect(batch1Ids[0]).toBe("m_q_batch_0");

    // Next reconnect rotates remaining open cards while STILL keeping pending m_q_batch_0 first!
    const s3 = t.api.open(EVENTS)!;
    s3.end();
    await t.time.pass(10_000);
    const batch2Url = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    const batch2Ids = batch2Url.searchParams.get("open_question_ids")!.split(",");
    expect(batch2Ids).toHaveLength(200);
    expect(batch2Ids[0]).toBe("m_q_batch_0");
    expect(batch2Ids).toContain("m_q_batch_204");
    view.stop();
  });

  it("PR2 R6: long-thread dual-answer preserves earliest sidecar A(c1) over tail B(c2) before/after loadOlder, and rotates >200 pending questionAnswers across reconnects", async () => {
    const t = setup();

    // 1. P1 #2: Tail page has later B(c2) + sidecar first answer A(c1) -> shows c1 immediately and keeps c1 after loadOlder brings A.
    const rootQ = makeMsg("m_q_dual", 1, "assistant", "Pick first?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_dual",
      content: [makeQuestionBlock("Pick first?")],
    });
    const ansA = makeMsg("m_ans_a", 2, "user", "First", {
      reply_to_message_id: "m_q_dual",
      thread_root_message_id: "m_q_dual",
      client_request_id: "custom-first-ans",
      content: [
        { type: "text", text: "First" },
        {
          type: "question_answer",
          question_message_id: "m_q_dual",
          choice_ids: ["c1"],
        },
      ],
    });
    const ansB = makeMsg("m_ans_b", 58, "user", "Second", {
      reply_to_message_id: "m_q_dual",
      thread_root_message_id: "m_q_dual",
      client_request_id: "question-answer:m_q_dual",
      content: [
        { type: "text", text: "Second" },
        {
          type: "question_answer",
          question_message_id: "m_q_dual",
          choice_ids: ["c2"],
        },
      ],
    });

    t.api.on("GET", `${BASE}/threads/m_q_dual/messages`, (req) => {
      const url = new URL(req.path, "https://api.comma.test");
      if (url.searchParams.has("before")) {
        return json(200, {
          root: rootQ,
          thread_summary: makeSummary("m_q_dual", 1, {
            reply_count: 57,
            last_reply_seq: 58,
            last_reply_message_id: "m_ans_b",
          }),
          data: [ansA],
          covered: { first: 2, last: 57 },
          has_older: false,
          has_newer: true,
        });
      }
      return json(200, {
        root: rootQ,
        thread_summary: makeSummary("m_q_dual", 1, {
          reply_count: 57,
          last_reply_seq: 58,
          last_reply_message_id: "m_ans_b",
        }),
        data: [ansB],
        question_answers: [ansA],
        covered: { first: 58, last: 58 },
        has_older: true,
        has_newer: false,
      });
    });

    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_q_dual",
    });
    await t.time.pass(100);
    expect(
      questionStateOf(detail.get()?.root ? [detail.get()!.root!] : [], "m_q_dual")
    ).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    await t.client.call("routerThreads.loadOlder", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_q_dual",
    });
    await t.time.pass(100);
    expect(
      questionStateOf(detail.get()?.root ? [detail.get()!.root!] : [], "m_q_dual")
    ).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    detail.stop();

    // 2. P2 #2: 205 pending questionAnswers + 5 ordinary open cards share 160/40 quota across reconnects without starving either group.
    const cards205 = Array.from({ length: 205 }, (_, i) =>
      makeMsg(`m_p_${i}`, 200 + i, "assistant", `Pending ${i}`, {
        agent_id: "agt_router",
        thread_root_message_id: `m_p_${i}`,
        content: [makeQuestionBlock(`Pending ${i}`, true)],
      })
    );
    const ordinary5 = Array.from({ length: 5 }, (_, i) =>
      makeMsg(`m_ord_${i}`, 500 + i, "assistant", `Ordinary ${i}`, {
        agent_id: "agt_router",
        thread_root_message_id: `m_ord_${i}`,
        content: [makeQuestionBlock(`Ordinary ${i}`, true)],
      })
    );
    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [],
    });
    t.api.on("GET", `${BASE}/messages`, () =>
      json(200, {
        data: [],
        covered: { first: 200, last: 504 },
        has_older: false,
        has_newer: false,
        applied_scope: "main",
        threads_indexed: true,
      })
    );
    t.api.on("POST", `${BASE}/messages`, () => json(500, { error: "offline" }));

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(100);
    const s1 = t.api.open(EVENTS)!;
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [...cards205, ...ordinary5],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);

    for (let i = 0; i < 205; i += 1) {
      await t.client
        .call("chatView.answerQuestion", {
          workspace: "wsp_1",
          group: "grp_1",
          conversation: "cnv_1",
          surface: "win_main",
          questionMessageId: `m_p_${i}`,
          choiceIds: ["c1"],
          skipped: false,
        })
        .catch(() => undefined);
    }
    await t.time.pass(50);

    s1.end();
    await t.time.pass(10_000);
    const p1Ids = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    ).searchParams
      .get("open_question_ids")!
      .split(",");
    expect(p1Ids.length).toBeLessThanOrEqual(200);
    expect(p1Ids.filter((id) => id.startsWith("m_p_"))).toHaveLength(160);
    for (let i = 0; i < 5; i += 1) {
      expect(p1Ids).toContain(`m_ord_${i}`);
    }

    const s2 = t.api.open(EVENTS)!;
    s2.end();
    await t.time.pass(10_000);
    const p2Ids = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    ).searchParams
      .get("open_question_ids")!
      .split(",");
    expect(p2Ids.length).toBeLessThanOrEqual(200);
    expect(p2Ids.filter((id) => id.startsWith("m_p_"))).toHaveLength(160);

    const union = new Set([...p1Ids, ...p2Ids]);
    for (let i = 0; i < 205; i += 1) {
      expect(union.has(`m_p_${i}`)).toBe(true);
    }
    for (let i = 0; i < 5; i += 1) {
      expect(union.has(`m_ord_${i}`)).toBe(true);
    }
    view.stop();
  });

  it("PR2 R8: P1-2 degraded snapshot does not poison qDeciders or bridge gap; P2-1 503 question_state_indexing auto-retries on ready snapshot", async () => {
    const t = setup();

    const rootQ = makeMsg("m_q_deg", 1, "assistant", "Pick one?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_deg",
      content: [makeQuestionBlock("Pick one?")],
    });
    const ansA = makeMsg("m_ans_a_deg", 2, "user", "First", {
      reply_to_message_id: "m_q_deg",
      thread_root_message_id: "m_q_deg",
      client_request_id: "custom-a",
      content: [
        { type: "text", text: "First" },
        {
          type: "question_answer",
          question_message_id: "m_q_deg",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    });
    const ansB = makeMsg("m_ans_b_deg", 30, "user", "Second", {
      reply_to_message_id: "m_q_deg",
      thread_root_message_id: "m_q_deg",
      client_request_id: "question-answer:m_q_deg",
      content: [
        { type: "text", text: "Second" },
        {
          type: "question_answer",
          question_message_id: "m_q_deg",
          choice_ids: ["c2"],
          skipped: false,
        },
      ],
    });

    // 1. P1-2: Start with Q(seq 1) in main scope, then receive a degraded snapshot (applied_scope: "all", threads_indexed: false)
    // carrying only the late tail answer B(c2). Q MUST NOT lock to c2 and coverage MUST NOT bridge [1..30].
    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [rootQ],
    });
    t.api.on("GET", `${BASE}/messages`, () =>
      json(503, { error: "question_state_indexing" })
    );
    let threadCalls = 0;
    t.api.on("GET", `${BASE}/threads/m_q_deg/messages`, () => {
      threadCalls += 1;
      if (threadCalls === 1) {
        return json(503, { error: "question_state_indexing" });
      }
      return json(200, {
        root: rootQ,
        data: [ansB],
        question_answers: [ansA],
        has_older: true,
        has_newer: false,
        covered: { first: 30, last: 30 },
        bounds: { head_seq: 1, tail_seq: 30 },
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
    await t.time.pass(100);

    const s1 = t.api.open(EVENTS)!;
    // First seed Q(seq 1)
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [rootQ],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);
    // Reconnect and get degraded snapshot with only late B(c2)
    s1.end();
    await t.time.pass(10_000);
    const s2 = t.api.open(EVENTS)!;
    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 1,
      messages: [ansB],
      threads_indexed: false,
      applied_scope: "all",
    });
    await t.time.pass(50);

    // Q MUST remain open (never poisoned by late B(c2)) and coverage MUST NOT bridge [1..30]
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_deg")).toEqual({
      status: "open",
    });
    expect(view.get()?.state?.history?.ranges).toEqual([
      [1, 1],
      [30, 30],
    ]);

    // P2-1: Open thread detail while indexing -> hits 503 question_state_indexing -> error state awaiting ready snapshot
    const detail = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_q_deg",
    });
    await t.time.pass(50);
    expect(threadCalls).toBe(1);
    expect(detail.get()?.status).toBe("error");

    // Now watermark catches up -> reconnect sends open_question_ids=m_q_deg and receives ready snapshot with A(c1)
    s2.end();
    await t.time.pass(10_000);
    const readyReqUrl = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(readyReqUrl.searchParams.get("open_question_ids")).toBe("m_q_deg");

    const s3 = t.api.open(EVENTS)!;
    s3.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 30,
      messages: [],
      question_answers: [ansA],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);

    // Main timeline resolves to authoritative first answer c1!
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_deg")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    // P2-1: Thread detail automatically retried after ready snapshot and loaded c1!
    expect(threadCalls).toBe(2);
    expect(detail.get()?.status).toBe("ready");
    expect(
      questionStateOf(detail.get()?.root ? [detail.get()!.root!] : [], "m_q_deg")
    ).toEqual({ status: "answered", choiceIds: ["c1"] });

    detail.stop();
    view.stop();
  });

  it("PR2 R9: P1-2 POST truncated tail never poisons qDeciders or bridges gap; P2-1 scope=all auto-retries 503 on threads_indexed=true", async () => {
    const t = setup();

    const rootQ = makeMsg("m_q_r9", 1, "assistant", "Pick R9?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q_r9",
      content: [{ ...makeQuestionBlock("Pick R9?"), independent: true }],
    });
    const ansA = makeMsg("m_ans_a_r9", 2, "user", "First", {
      reply_to_message_id: "m_q_r9",
      thread_root_message_id: "m_q_r9",
      client_request_id: "custom-a-r9",
      content: [
        { type: "text", text: "First" },
        {
          type: "question_answer",
          question_message_id: "m_q_r9",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    });
    const ansB = makeMsg("m_ans_b_r9", 30, "user", "Second", {
      reply_to_message_id: "m_q_r9",
      thread_root_message_id: "m_q_r9",
      client_request_id: "question-answer:m_q_r9",
      content: [
        { type: "text", text: "Second" },
        {
          type: "question_answer",
          question_message_id: "m_q_r9",
          choice_ids: ["c2"],
          skipped: false,
        },
      ],
    });
    const ordinary31 = makeMsg("m_ord_31", 31, "user", "hello", {
      thread_root_message_id: "m_ord_31",
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [rootQ],
    });
    t.api.on("POST", `${BASE}/messages`, () =>
      json(200, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        // Truncated tail from POST omits A2(c1) and contains late B30(c2) + ordinary31!
        messages: [ansB, ordinary31],
      })
    );

    const view = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      scope: "main",
    });
    await t.time.pass(100);

    const s1 = t.api.open(EVENTS)!;
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [rootQ],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);

    // Degraded snapshot arrives first
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 1,
      messages: [ansB],
      threads_indexed: false,
      applied_scope: "all",
    });
    await t.time.pass(30);

    // Send an ordinary message whose POST response returns truncated tail [ansB, ordinary31]
    await t.client.call("chatView.send", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      text: "hello",
    });
    await t.time.pass(50);

    // Q MUST remain open (never poisoned by ansB from POST!) and coverage MUST NOT bridge [1..31]
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_r9")).toEqual({
      status: "open",
    });
    expect(view.get()?.state?.history?.ranges).toEqual([[30, 31]]);

    // Ready reconnect sends open_question_ids=m_q_r9 and converges to authoritative first answer c1!
    s1.end();
    await t.time.pass(10_000);
    const readyReqUrl = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(readyReqUrl.searchParams.get("open_question_ids")).toBe("m_q_r9");
    const s2 = t.api.open(EVENTS)!;
    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 31,
      messages: [],
      question_answers: [ansA],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(50);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q_r9")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    view.stop();

    // P2-1: Explicit scope="all" view opens thread -> 503 -> receives threads_indexed:true, applied_scope:"all" -> auto-retries!
    let allThreadCalls = 0;
    t.api.on("GET", `${BASE}/threads/m_q_r9/messages`, () => {
      allThreadCalls += 1;
      if (allThreadCalls === 1) {
        return json(503, { error: "question_state_indexing" });
      }
      return json(200, {
        root: rootQ,
        data: [ansB],
        question_answers: [ansA],
        has_older: true,
        has_newer: false,
        covered: { first: 30, last: 30 },
        bounds: { head_seq: 1, tail_seq: 30 },
      });
    });

    const viewAll = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_all",
      scope: "all",
    });
    const detailAll = t.watch<RouterThreadMessagesValue>({
      topic: "routerThreadMessages",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      rootMessageId: "m_q_r9",
    });
    await t.time.pass(100);
    expect(allThreadCalls).toBe(1);
    expect(detailAll.get()?.status).toBe("error");

    const sAll = t.api.open(EVENTS)!;
    sAll.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [rootQ, ansB],
      threads_indexed: true,
      applied_scope: "all",
    });
    await t.time.pass(50);
    expect(allThreadCalls).toBe(2);
    expect(detailAll.get()?.status).toBe("ready");

    detailAll.stop();
    viewAll.stop();
  });

  it("PR2 R10: P1-1 degraded own answer/skip never bounces (POST-first & SSE-first); P1-2 gapped live reply stays unverified until sidecar", async () => {
    const t = setup();

    const q1 = makeMsg("m_q1_r10", 1, "assistant", "Q1?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q1_r10",
      content: [{ ...makeQuestionBlock("Q1?"), independent: true }],
    });
    const q2 = makeMsg("m_q2_r10", 2, "assistant", "Q2?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q2_r10",
      content: [{ ...makeQuestionBlock("Q2?"), independent: true }],
    });
    const authQ1 = makeMsg("m_auth_q1", 3, "user", "First c1", {
      reply_to_message_id: "m_q1_r10",
      thread_root_message_id: "m_q1_r10",
      client_request_id: "custom-first-q1",
      content: [
        { type: "text", text: "First c1" },
        {
          type: "question_answer",
          question_message_id: "m_q1_r10",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [q1, q2],
    });

    let skipPostResolve: ((res: ReturnType<typeof json>) => void) | undefined;
    let skipReqId = "";
    t.api.on("POST", `${BASE}/messages`, (req) => {
      const body = req.body as {
        client_request_id: string;
        question_answer?: { question_message_id?: string };
      };
      const targetId =
        body.question_answer?.question_message_id ??
        body.client_request_id.replace(/^question-answer:/, "");
      if (targetId === "m_q1_r10") {
        // Path 1: POST resolves immediately BEFORE SSE
        const ownAns = makeMsg("m_own_q1", 10, "user", "c2", {
          reply_to_message_id: "m_q1_r10",
          thread_root_message_id: "m_q1_r10",
          client_request_id: body.client_request_id,
          content: [
            { type: "text", text: "c2" },
            {
              type: "question_answer",
              question_message_id: "m_q1_r10",
              choice_ids: ["c2"],
              skipped: false,
            },
          ],
        });
        return json(200, {
          group_id: "grp_1",
          id: "cnv_1",
          kind: "user_chat",
          title: "Router",
          status: "completed",
          messages: [q1, q2, ownAns],
        });
      }
      // Path 2: SSE arrives BEFORE POST resolves (skip on Q2)
      skipReqId = body.client_request_id;
      return new Promise<ReturnType<typeof json>>((resolve) => {
        skipPostResolve = resolve;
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
    await t.time.pass(100);

    const s1 = t.api.open(EVENTS)!;
    // Degraded snapshot (threads_indexed: false, applied_scope: "all")
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [q1, q2],
      threads_indexed: false,
      applied_scope: "all",
    });
    await t.time.pass(30);

    // 1. Degraded own answer (POST-before-SSE): must immediately show answered(c2), NEVER bounce to open!
    await t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q1_r10",
      choiceIds: ["c2"],
      skipped: false,
    });
    await t.time.pass(30);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q1_r10")).toEqual({
      status: "answered",
      choiceIds: ["c2"],
    });

    // 2. Degraded own skip (SSE-before-POST): fire call, emit live SSE first, then resolve POST
    const skipPromise = t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q2_r10",
      choiceIds: [],
      skipped: true,
    });
    await t.time.pass(20);
    expect(skipReqId).not.toBe("");
    const ownSkip = makeMsg("m_own_q2", 11, "user", "", {
      reply_to_message_id: "m_q2_r10",
      thread_root_message_id: "m_q2_r10",
      client_request_id: skipReqId,
      content: [
        {
          type: "question_answer",
          question_message_id: "m_q2_r10",
          choice_ids: [],
          skipped: true,
        },
      ],
    });
    s1.named("message", {
      type: "message",
      conversation_id: "cnv_1",
      message: ownSkip,
    });
    await t.time.pass(20);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q2_r10")).toEqual({
      status: "skipped",
    });
    skipPostResolve!(
      json(200, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        messages: [q1, q2, ownSkip],
      })
    );
    await skipPromise;
    await t.time.pass(20);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q2_r10")).toEqual({
      status: "skipped",
    });

    // Reconnect when ready: BOTH m_q1_r10 and m_q2_r10 MUST still be in open_question_ids!
    s1.end();
    await t.time.pass(10_000);
    const reqUrl = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    const openIds = (reqUrl.searchParams.get("open_question_ids") ?? "").split(",");
    expect(openIds).toContain("m_q1_r10");
    expect(openIds).toContain("m_q2_r10");

    const s2 = t.api.open(EVENTS)!;
    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 11,
      messages: [],
      question_answers: [authQ1, ownSkip],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);
    // Q1 converges to authoritative earlier c1, Q2 confirms skipped!
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q1_r10")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q2_r10")).toEqual({
      status: "skipped",
    });

    // 3. P1-2: Gapped live reply B(c2) on ready scope=main shows c2 immediately but stays unverified until sidecar A(c1)
    const q3 = makeMsg("m_q3_r10", 12, "assistant", "Q3?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q3_r10",
      content: [{ ...makeQuestionBlock("Q3?"), independent: true }],
    });
    const ans3A = makeMsg("m_a3_13", 13, "user", "First 3", {
      reply_to_message_id: "m_q3_r10",
      thread_root_message_id: "m_q3_r10",
      client_request_id: "custom-a3",
      content: [
        { type: "text", text: "First 3" },
        {
          type: "question_answer",
          question_message_id: "m_q3_r10",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    });
    const ans3B = makeMsg("m_b3_15", 15, "user", "Late 3", {
      reply_to_message_id: "m_q3_r10",
      thread_root_message_id: "m_q3_r10",
      client_request_id: "question-answer:m_q3_r10",
      content: [
        { type: "text", text: "Late 3" },
        {
          type: "question_answer",
          question_message_id: "m_q3_r10",
          choice_ids: ["c2"],
          skipped: false,
        },
      ],
    });
    s2.named("message", { type: "message", conversation_id: "cnv_1", message: q3 });
    await t.time.pass(20);
    // Skip seq 13..14 and emit gapped live B(seq 15, c2)
    s2.named("message", { type: "message", conversation_id: "cnv_1", message: ans3B });
    await t.time.pass(20);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q3_r10")).toEqual({
      status: "answered",
      choiceIds: ["c2"],
    });

    // Reconnect MUST still send open_question_ids=m_q3_r10 (and NOT already-verified m_q1_r10/m_q2_r10)!
    s2.end();
    await t.time.pass(10_000);
    const req3 = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(req3.searchParams.get("open_question_ids")).toBe("m_q3_r10");

    const s3 = t.api.open(EVENTS)!;
    s3.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 15,
      messages: [],
      question_answers: [ans3A],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q3_r10")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    view.stop();
  });

  it("PR2 R11: P1 stale losing direct sidecar D2 never clears unverified B4; same-ID authoritative sidecar clears uqd", async () => {
    const t = setup();

    const q1 = makeMsg("m_q1_r11", 1, "assistant", "Q1?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q1_r11",
      content: [{ ...makeQuestionBlock("Q1?"), independent: true }],
    });
    const d2 = makeMsg("m_d2_r11", 2, "user", "just chatting", {
      reply_to_message_id: "m_q1_r11",
      thread_root_message_id: "m_q1_r11",
      content: [{ type: "text", text: "just chatting" }],
    });
    const a3 = makeMsg("m_a3_r11", 3, "user", "First c1", {
      reply_to_message_id: "m_q1_r11",
      thread_root_message_id: "m_q1_r11",
      client_request_id: "custom-a3-r11",
      content: [
        { type: "text", text: "First c1" },
        {
          type: "question_answer",
          question_message_id: "m_q1_r11",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    });
    const q2 = makeMsg("m_q2_r11", 5, "assistant", "Q2?", {
      agent_id: "agt_router",
      thread_root_message_id: "m_q2_r11",
      content: [{ ...makeQuestionBlock("Q2?"), independent: true }],
    });

    t.api.on("GET", BASE, {
      group_id: "grp_1",
      id: "cnv_1",
      kind: "user_chat",
      title: "Router",
      status: "completed",
      messages: [q1],
    });

    let b6Msg: ReturnType<typeof makeMsg> | undefined;
    t.api.on("POST", `${BASE}/messages`, (req) => {
      const body = req.body as {
        client_request_id: string;
        question_answer?: { question_message_id?: string };
      };
      const targetId =
        body.question_answer?.question_message_id ??
        body.client_request_id.replace(/^question-answer:/, "");
      if (targetId === "m_q1_r11") {
        const b4 = makeMsg("m_b4_r11", 4, "user", "Second c2", {
          reply_to_message_id: "m_q1_r11",
          thread_root_message_id: "m_q1_r11",
          client_request_id: body.client_request_id,
          content: [
            { type: "text", text: "Second c2" },
            {
              type: "question_answer",
              question_message_id: "m_q1_r11",
              choice_ids: ["c2"],
              skipped: false,
            },
          ],
        });
        return json(200, {
          group_id: "grp_1",
          id: "cnv_1",
          kind: "user_chat",
          title: "Router",
          status: "completed",
          messages: [q1, d2, a3, b4],
        });
      }
      b6Msg = makeMsg("m_b6_r11", 6, "user", "Only c2", {
        reply_to_message_id: "m_q2_r11",
        thread_root_message_id: "m_q2_r11",
        client_request_id: body.client_request_id,
        content: [
          { type: "text", text: "Only c2" },
          {
            type: "question_answer",
            question_message_id: "m_q2_r11",
            choice_ids: ["c2"],
            skipped: false,
          },
        ],
      });
      return json(200, {
        group_id: "grp_1",
        id: "cnv_1",
        kind: "user_chat",
        title: "Router",
        status: "completed",
        messages: [q1, q2, b6Msg],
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
    await t.time.pass(100);

    const s1 = t.api.open(EVENTS)!;
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      messages: [q1],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);

    // 1. Submit B4(c2) on Q1 -> recorded as unverified, coverage advances to 4
    await t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q1_r11",
      choiceIds: ["c2"],
      skipped: false,
    });
    await t.time.pass(30);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q1_r11")).toEqual({
      status: "answered",
      choiceIds: ["c2"],
    });

    // Late stale sidecar with plain direct reply D2 loses to explicit B4 and MUST NOT clear B4's unverified flag
    s1.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 1,
      messages: [],
      question_answers: [d2],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q1_r11")).toEqual({
      status: "answered",
      choiceIds: ["c2"],
    });

    // Reconnect MUST send after_seq=4 AND still include open_question_ids=m_q1_r11
    s1.end();
    await t.time.pass(10_000);
    const req1 = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(Number(req1.searchParams.get("after_seq"))).toBe(4);
    expect(req1.searchParams.get("open_question_ids")).toBe("m_q1_r11");

    // Authoritative sidecar A3(c1) converges Q1 to c1 and delivers Q2(seq 5)
    const s2 = t.api.open(EVENTS)!;
    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 4,
      messages: [q2],
      question_answers: [a3],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);
    expect(questionStateOf(view.get()?.state?.messages ?? [], "m_q1_r11")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });

    // 2. Same-ID confirmation: submit B6(c2) on Q2, receive authoritative sidecar [B6(c2)], next reconnect omits open_question_ids
    await t.client.call("chatView.answerQuestion", {
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
      questionMessageId: "m_q2_r11",
      choiceIds: ["c2"],
      skipped: false,
    });
    await t.time.pass(30);
    expect(b6Msg).toBeDefined();

    s2.named("snapshot", {
      type: "snapshot",
      group_id: "grp_1",
      conversation_id: "cnv_1",
      status: "completed",
      after_seq: 6,
      messages: [],
      question_answers: [b6Msg!],
      threads_indexed: true,
      applied_scope: "main",
    });
    await t.time.pass(30);

    s2.end();
    await t.time.pass(10_000);
    const req2 = new URL(
      t.api.seen("GET", EVENTS).at(-1)!.path,
      "https://api.comma.test"
    );
    expect(req2.searchParams.get("open_question_ids")).toBeNull();
    view.stop();
  });
});
