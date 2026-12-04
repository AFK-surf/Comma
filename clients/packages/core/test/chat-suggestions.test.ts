import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { ChatSuggestion, ChatViewValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const base = "/v1/comma/groups/grp_1/conversations/cnv_1";
const events = `${base}/events`;
const feed = "/v1/comma/groups/grp_1/conversations/events";
const path = `${base}/suggestions`;
const viewArgs = {
  workspace: "wsp_1",
  group: "grp_1",
  conversation: "cnv_1",
  surface: "win_main",
} as const;
const viewTopic = {
  topic: "chatView",
  ...viewArgs,
} as const;

const suggestions = [
  { id: "sug_1", label: "Ship it", prompt: "Open a PR", rank: 1 },
  { id: "sug_2", label: "Add tests", prompt: "Add tests" },
];
const expectedSuggestions = [
  { id: "sug_1", label: "Ship it", prompt: "Open a PR" },
  { id: "sug_2", label: "Add tests", prompt: "Add tests" },
];
const turn = (message = "msg_1", locale = "en") => ({
  topic: "chatSuggestions",
  group: "grp_1",
  conversation: "cnv_1",
  message,
  locale,
});

const agentMessage = (seq: number, id = `msg_${seq}`, text = "Done.") => ({
  seq,
  message_id: id,
  kind: "message",
  actor_type: "agent",
  content: [{ type: "text", text }],
  created_at: seq,
});

const providerStatusEvent = (seq: number) => ({
  seq,
  message_id: `evt_${seq}`,
  kind: "app_event",
  actor_type: "system",
  content: [],
  metadata: { event_type: "provider.status" },
  created_at: seq,
});

const workerStoppedEvent = (seq: number) => ({
  seq,
  message_id: `watch_${seq}`,
  kind: "message",
  actor_type: "system",
  content: [{ type: "text", text: "Worker stopped." }],
  metadata: { message_type: "task_worker_stopped" },
  created_at: seq,
});

const taskPayload = (messages: unknown[], status = "active") => ({
  group_id: "grp_1",
  id: "cnv_1",
  kind: "agent_task",
  title: "Test Task",
  status,
  messages,
});

const userChatPayload = (messages: unknown[], status = "open") => ({
  group_id: "grp_1",
  id: "cnv_1",
  kind: "user_chat",
  title: "Home",
  status,
  messages,
});

const workerStatuses = (state: "active" | "stopped", updatedAt: number) => ({
  type: "task_participant_statuses",
  group_id: "grp_1",
  conversation_id: "cnv_1",
  bound_worker: {
    participant_id: "ptp_worker",
    actor_id: "actor_worker",
    name: "Worker",
  },
  participants: [
    {
      conversation_id: "cnv_1",
      participant_id: "ptp_worker",
      name: "Worker",
      actor_role: "worker",
      state,
      status: state === "active" ? "working" : "",
      updated_at: updatedAt,
    },
  ],
});

function setup(host = new FakeHost()) {
  const core = startTestCore(host, { coalesceMs: 0 });
  const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const stops: (() => void)[] = [];
  const watch = <T = ChatSuggestion[] | null | undefined>(topic: Topic) => {
    const k = topicKey(topic);
    stops.push(
      client.subscribe(
        topic,
        (v) => values.set(k, v),
        () => undefined
      )
    );
    return () => values.get(k) as T;
  };
  const closeAll = async () => {
    for (const stop of stops.splice(0)) stop();
    await host.time!.pass(10);
  };
  core.observeSession(signedIn());
  return { host, core, client, time: host.time!, api: host.api, watch, closeAll };
}

async function setupLiveTask(initialMessages = [agentMessage(1, "msg_1", "Done.")]) {
  const host = new FakeHost();
  host.api
    .on("GET", base, taskPayload(initialMessages, "active"))
    .onStream(events)
    .onStream(feed);
  const t = setup(host);
  let chatView: ChatViewValue | undefined;
  t.client.subscribe(
    viewTopic,
    (v) => (chatView = v as ChatViewValue),
    () => undefined
  );
  await t.time.pass(10);
  const feedStream = () => host.api.open(feed)!;
  const refresh = async (messages: unknown[], status = "active") => {
    host.api.on("GET", base, taskPayload(messages, status));
    await t.client.call("chatView.refresh", viewArgs);
    await t.time.pass(10);
  };
  return { ...t, feedStream, refresh, chatView: () => chatView };
}

async function setupLiveUserChat(
  initialMessages = [agentMessage(1, "msg_1", "Done.")]
) {
  const host = new FakeHost();
  host.api
    .on("GET", base, userChatPayload(initialMessages, "open"))
    .onStream(events)
    .onStream(feed);
  const t = setup(host);
  let chatView: ChatViewValue | undefined;
  t.client.subscribe(
    viewTopic,
    (v) => (chatView = v as ChatViewValue),
    () => undefined
  );
  await t.time.pass(10);
  const stream = host.api.open(events)!;
  stream.named("snapshot", {
    ...userChatPayload(initialMessages, "open"),
    conversation_id: "cnv_1",
    type: "snapshot",
  });
  await t.time.pass(10);
  return { ...t, stream, chatView: () => chatView };
}

describe("a settled turn's suggestions", () => {
  it("are asked once per turn and locale, and kept when the turn shows again", async () => {
    const t = setup();
    t.api.on("POST", path, { data: suggestions });
    const shown = t.watch(turn());
    await t.time.pass(10);
    expect(shown()).toEqual(expectedSuggestions);
    expect(t.api.seen("POST", path).map((request) => request.path)).toEqual([
      `${path}?locale=en&message_id=msg_1`,
    ]);

    // The same turn shown again costs no second model call.
    await t.closeAll();
    t.watch(turn());
    await t.time.pass(10);
    expect(t.api.seen("POST", path)).toHaveLength(1);

    // Another language or a newer turn is a new request.
    t.watch(turn("msg_1", "zh-CN"));
    t.watch(turn("msg_2"));
    await t.time.pass(10);
    expect(t.api.seen("POST", path).map((request) => request.path)).toEqual([
      `${path}?locale=en&message_id=msg_1`,
      `${path}?locale=zh-CN&message_id=msg_1`,
      `${path}?locale=en&message_id=msg_2`,
    ]);
  });

  it("are none while asked and none when the server fails", async () => {
    const t = setup();
    t.api.on("POST", path, json(503, { error: "unavailable" }));
    const shown = t.watch(turn());
    expect(shown()).toBeUndefined();
    await t.time.pass(10);
    expect(shown()).toEqual([]);
  });

  it("are asked again for another account", async () => {
    const t = setup();
    t.api.on("POST", path, { data: suggestions });
    t.watch(turn());
    await t.time.pass(10);
    t.core.observeSession(signedIn("user-2"));
    await t.time.pass(10);
    expect(t.api.seen("POST", path)).toHaveLength(2);
  });

  it("observes real Chat snapshots without breaking chatView refresh, treats wait_for as idle, and hides cached items while Worker is busy", async () => {
    // User chat: Router in structured wait_for (`waiting: true`) counts as idle.
    const home = await setupLiveUserChat();
    expect(home.chatView()?.state?.messages.map((m) => m.messageId)).toEqual(["msg_1"]);
    home.api.on("POST", path, {
      data: suggestions,
      status: "ready",
      target_message_id: "msg_1",
    });
    home.stream.named("participant_status", {
      type: "participant_status",
      conversation_id: "cnv_1",
      participant_id: "ptp_router",
      state: "active",
      status: "waiting",
      updated_at: 1,
      waiting: true,
    });
    await home.time.pass(10);
    const shownHome = home.watch(turn());
    await home.time.pass(10);
    expect(shownHome()).toEqual(expectedSuggestions);
    expect(home.api.seen("POST", path)).toHaveLength(1);

    // Task chat: active Worker hides warm cached suggestions without dropping cache;
    // returning to idle on the same tail restores them with zero extra POSTs.
    const task = await setupLiveTask();
    expect(task.chatView()?.state?.messages.map((m) => m.messageId)).toEqual(["msg_1"]);
    task.api.on("POST", path, {
      data: suggestions,
      status: "ready",
      target_message_id: "msg_1",
    });
    const shownTask = task.watch(turn());
    await task.time.pass(10);
    expect(shownTask()).toEqual(expectedSuggestions);
    expect(task.api.seen("POST", path)).toHaveLength(1);

    task.feedStream().named("task_participant_statuses", workerStatuses("active", 2));
    await task.time.pass(10);
    expect(shownTask()).toBeNull();
    expect(task.chatView()?.state?.participantStatuses?.[0]?.state).toBe("active");

    task.feedStream().named("task_participant_statuses", workerStatuses("stopped", 3));
    await task.time.pass(10);
    expect(shownTask()).toEqual(expectedSuggestions);
    expect(task.api.seen("POST", path)).toHaveLength(1);
  });

  it("revalidates across bookkeeping tail events with known_target_message_id and preserves cache on unchanged, while hiding barriers", async () => {
    const reply = agentMessage(1, "msg_1", "PR is ready.");
    const t = await setupLiveTask([reply]);
    t.api.on("POST", path, {
      data: suggestions,
      status: "ready",
      target_message_id: "msg_1",
    });
    const shown = t.watch(turn());
    await t.time.pass(10);
    expect(shown()).toEqual(expectedSuggestions);
    expect(t.api.seen("POST", path)).toHaveLength(1);

    // Bookkeeping tail advance (provider.status + ready_for_review) sends known_target_message_id.
    // Server confirms `unchanged` with zero model calls; client keeps exact cached suggestions.
    t.api.on("POST", path, {
      data: [],
      status: "unchanged",
      target_message_id: "msg_1",
    });
    const bookkeeping = providerStatusEvent(2);
    await t.refresh([reply, bookkeeping], "ready_for_review");
    expect(shown()).toEqual(expectedSuggestions);
    expect(t.api.seen("POST", path).map((r) => r.path)).toEqual([
      `${path}?locale=en&message_id=msg_1`,
      `${path}?locale=en&message_id=msg_1&known_target_message_id=msg_1`,
    ]);

    // Hide, a hidden watch barrier advances the raw tail seq, then reopen with same msg_1.
    await t.closeAll();
    t.api.on("POST", path, {
      data: [],
      status: "ready",
      target_message_id: null,
    });
    const watchBarrier = workerStoppedEvent(3);
    await t.refresh([reply, bookkeeping, watchBarrier], "ready_for_review");
    const second = t.watch(turn());
    await t.time.pass(10);
    expect(second()).toEqual([]);
    expect(t.api.seen("POST", path)).toHaveLength(3);
  });

  it("keeps an in-flight cold generation when bookkeeping events arrive and conditionally revalidates instead of regenerating", async () => {
    const reply = agentMessage(1, "msg_1", "Done.");
    const t = await setupLiveTask([reply]);
    let unconditionalCalls = 0;
    const releaseBody = t.api.holdBody("POST", path);
    t.api.on("POST", path, (request) => {
      const params = new URLSearchParams(request.path.split("?")[1] ?? "");
      if (params.get("known_target_message_id") === "msg_1") {
        return json(200, {
          data: [],
          status: "unchanged",
          target_message_id: "msg_1",
        });
      }
      unconditionalCalls += 1;
      return json(200, {
        data: suggestions,
        status: "ready",
        target_message_id: "msg_1",
      });
    });

    const shown = t.watch(turn());
    await t.time.pass(10);
    expect(unconditionalCalls).toBe(1);
    expect(shown()).toBeNull();

    // Two bookkeeping events arrive before the first response body reaches the client.
    const b1 = providerStatusEvent(2);
    const b2 = providerStatusEvent(3);
    await t.refresh([reply, b1], "active");
    await t.refresh([reply, b1, b2], "ready_for_review");
    expect(unconditionalCalls).toBe(1);
    expect(shown()).toBeNull();

    // Releasing the first body keeps it hidden until one conditional revalidation confirms unchanged.
    releaseBody();
    await t.time.pass(10);
    expect(unconditionalCalls).toBe(1);
    expect(shown()).toEqual(expectedSuggestions);
    expect(t.api.seen("POST", path).map((r) => r.path)).toEqual([
      `${path}?locale=en&message_id=msg_1`,
      `${path}?locale=en&message_id=msg_1&known_target_message_id=msg_1`,
    ]);
  });

  it("hides an in-flight cold generation when a hidden task_worker_stopped barrier lands before its body arrives", async () => {
    const reply = agentMessage(1, "msg_1", "Done.");
    const t = await setupLiveTask([reply]);
    let unconditionalCalls = 0;
    const releaseBody = t.api.holdBody("POST", path);
    t.api.on("POST", path, (request) => {
      const params = new URLSearchParams(request.path.split("?")[1] ?? "");
      if (params.get("known_target_message_id") === "msg_1") {
        return json(200, {
          data: [],
          status: "ready",
          target_message_id: null,
        });
      }
      unconditionalCalls += 1;
      return json(200, {
        data: suggestions,
        status: "ready",
        target_message_id: "msg_1",
      });
    });

    const shown = t.watch(turn());
    await t.time.pass(10);
    expect(unconditionalCalls).toBe(1);

    await t.refresh([reply, workerStoppedEvent(2)], "active");
    expect(shown()).toBeNull();

    releaseBody();
    await t.time.pass(10);
    expect(unconditionalCalls).toBe(1);
    expect(shown()).toEqual([]);
    expect(t.api.seen("POST", path).map((r) => r.path)).toEqual([
      `${path}?locale=en&message_id=msg_1`,
      `${path}?locale=en&message_id=msg_1&known_target_message_id=msg_1`,
    ]);
  });

  it("preserves recheck intent when tail advances while busy and revalidates once idle on that same tail", async () => {
    const reply = agentMessage(1, "msg_1", "Done.");
    const t = await setupLiveTask([reply]);
    t.api.on("POST", path, {
      data: suggestions,
      status: "ready",
      target_message_id: "msg_1",
    });
    const shown = t.watch(turn());
    await t.time.pass(10);
    expect(shown()).toEqual(expectedSuggestions);
    expect(t.api.seen("POST", path)).toHaveLength(1);

    // Worker turns busy, tail advances while busy (no wasted POST while busy).
    t.feedStream().named("task_participant_statuses", workerStatuses("active", 2));
    await t.time.pass(10);
    expect(shown()).toBeNull();

    await t.refresh([reply, providerStatusEvent(2)], "active");
    expect(shown()).toBeNull();
    expect(t.api.seen("POST", path)).toHaveLength(1);

    // Worker settles on the same new tail: triggers conditional revalidation and restores items.
    t.api.on("POST", path, {
      data: [],
      status: "unchanged",
      target_message_id: "msg_1",
    });
    t.feedStream().named("task_participant_statuses", workerStatuses("stopped", 3));
    await t.time.pass(10);
    expect(shown()).toEqual(expectedSuggestions);
    expect(t.api.seen("POST", path)).toHaveLength(2);
  });

  it("retries deferred responses in both event orders (deferred-then-idle and idle-before-deferred) without looping", async () => {
    // Order A: POST resolves `deferred` first, then busy -> idle triggers retry.
    const a = await setupLiveTask();
    a.api.on("POST", path, {
      data: [],
      status: "deferred",
      target_message_id: "msg_1",
    });
    const shownA = a.watch(turn());
    await a.time.pass(10);
    expect(shownA()).toBeNull();
    expect(a.api.seen("POST", path)).toHaveLength(1);

    a.api.on("POST", path, {
      data: suggestions,
      status: "ready",
      target_message_id: "msg_1",
    });
    a.feedStream().named("task_participant_statuses", workerStatuses("active", 2));
    await a.time.pass(10);
    a.feedStream().named("task_participant_statuses", workerStatuses("stopped", 3));
    await a.time.pass(10);
    expect(shownA()).toEqual(expectedSuggestions);
    expect(a.api.seen("POST", path)).toHaveLength(2);

    // Order B: idle transition arrives while POST #1 is still in flight, before `deferred` returns.
    const b = await setupLiveTask();
    const releaseFirst = b.api.hold("POST", path);
    let orderBCalls = 0;
    b.api.on("POST", path, () =>
      ++orderBCalls === 1
        ? json(200, {
            data: [],
            status: "deferred",
            target_message_id: "msg_1",
          })
        : json(200, {
            data: suggestions,
            status: "ready",
            target_message_id: "msg_1",
          })
    );
    const shownB = b.watch(turn());
    await b.time.pass(10);
    expect(b.api.seen("POST", path)).toHaveLength(1);

    // Worker transitions active -> stopped while POST #1 is still held in flight.
    b.feedStream().named("task_participant_statuses", workerStatuses("active", 2));
    await b.time.pass(10);
    b.feedStream().named("task_participant_statuses", workerStatuses("stopped", 3));
    await b.time.pass(10);
    expect(b.api.seen("POST", path)).toHaveLength(1);

    // Releasing POST #1 (`deferred`) triggers one immediate retry that resolves `ready`.
    releaseFirst();
    await b.time.pass(10);
    expect(shownB()).toEqual(expectedSuggestions);
    expect(b.api.seen("POST", path)).toHaveLength(2);

    // Re-publishing the same idle snapshot does not trigger extra retries.
    b.feedStream().named("task_participant_statuses", workerStatuses("stopped", 4));
    await b.time.pass(10);
    expect(b.api.seen("POST", path)).toHaveLength(2);
  });

  it("retries transient transport and model failures on next show, while permanently caching genuine empty ready", async () => {
    const t = setup();
    t.api.on("POST", path, json(503, { error: "unavailable" }));
    const first = t.watch(turn("msg_err"));
    await t.time.pass(10);
    expect(first()).toEqual([]);
    expect(t.api.seen("POST", path)).toHaveLength(1);

    // After recovery, reopening retries instead of staying stuck on [].
    await t.closeAll();
    t.api.on("POST", path, {
      data: [],
      status: "failed",
      target_message_id: "msg_err",
    });
    const second = t.watch(turn("msg_err"));
    await t.time.pass(10);
    expect(second()).toEqual([]);
    expect(t.api.seen("POST", path)).toHaveLength(2);

    await t.closeAll();
    t.api.on("POST", path, {
      data: suggestions,
      status: "ready",
      target_message_id: "msg_err",
    });
    const recovered = t.watch(turn("msg_err"));
    await t.time.pass(10);
    expect(recovered()).toEqual(expectedSuggestions);
    expect(t.api.seen("POST", path)).toHaveLength(3);

    // Genuine empty `ready` response stays permanently cached across hide and show.
    await t.closeAll();
    t.api.on("POST", path, {
      data: [],
      status: "ready",
      target_message_id: "msg_empty",
    });
    const empty1 = t.watch(turn("msg_empty"));
    await t.time.pass(10);
    expect(empty1()).toEqual([]);
    expect(t.api.seen("POST", path)).toHaveLength(4);

    await t.closeAll();
    const empty2 = t.watch(turn("msg_empty"));
    await t.time.pass(10);
    expect(empty2()).toEqual([]);
    expect(t.api.seen("POST", path)).toHaveLength(4);
  });
});
