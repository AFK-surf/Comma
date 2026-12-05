import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, expectTypeOf, it } from "vitest";
import type { ChatApi } from "../../src/chat/api.ts";
import { resolveTaskRef, type TaskRef } from "../../src/task-ref.ts";
import { base64, fromBase64 } from "../../src/record.ts";
import {
  FakeHost,
  inProcessOpener,
  signedIn,
  startTestCore,
} from "../../src/testing/index.ts";
import { comparable, replay } from "../../src/testing/replay.ts";

const path = "/v1/comma/groups/grp_1/conversations/cnv_1";
const session = { audience: "https://api.comma.test", sessionId: "session-user-1" };
const ask = { session, groupId: "grp_1", conversationId: "cnv_1" };
const conversation = (messages: unknown[], extra: Record<string, unknown> = {}) => ({
  group_id: "grp_1",
  id: "cnv_1",
  kind: "agent_task",
  status: "active",
  title: "Prepared Task",
  updated_at: 2,
  messages,
  ...extra,
});
const message = (id: string, text: string) => ({
  message_id: id,
  kind: "message",
  actor_type: "agent",
  content: [{ type: "text", text }],
});

function setup() {
  const host = new FakeHost();
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  return { core, client, time: host.time!, api: host.api };
}

describe("a conversation read ahead of its opening", () => {
  it("is its last 24 messages, as a window shows them, read once for each ask", async () => {
    const t = setup();
    t.api.on("GET", path, conversation([message("m1", "Ready before navigation")]));
    const read = t.client.call("chat.prepare", ask);
    await t.time.pass(100);
    expect(await read).toMatchObject({
      conversation: { id: "cnv_1", title: "Prepared Task", messages: [] },
      messages: [{ messageId: "m1", text: "Ready before navigation" }],
    });
    expect(t.api.requests.map((r) => r.path)).toContain(`${path}?message_limit=24`);
    await t.time.pass(60_000, 1_000);
    expect(t.api.seen("GET", path)).toHaveLength(1);
  });

  it("uses the isolated Group for a member's Task and keeps a Home read scoped to Home", async () => {
    const t = setup();
    const isolatedGroup = "grp_isolated";
    const ref = resolveTaskRef({ ...ask, groupId: isolatedGroup }, ask.groupId);
    expectTypeOf<Parameters<ChatApi["sendMessage"]>[0]>().toEqualTypeOf<TaskRef>();
    expectTypeOf<{ conversationId: string }>().not.toMatchTypeOf<TaskRef>();
    t.api.on("GET", "/v1/comma/collaborations", {
      data: [
        {
          id: "invite",
          status: "active",
          title: "Shared Task",
          task: {
            id: ref.conversationId,
            group_id: isolatedGroup,
            workspace_id: "wsp_host",
          },
          host: null,
          members: [],
          invited_at: null,
        },
      ],
    });
    const memberPath = `/v1/comma/collaborations/${isolatedGroup}/cnv_1`;
    t.api.on("GET", memberPath, conversation([], { group_id: isolatedGroup }));
    t.api.on("GET", path, conversation([]));

    try {
      const shared = t.client.call("chat.prepare", { session, ...ref });
      await t.time.pass(100);
      expect(await shared).toMatchObject({ conversation: { group_id: isolatedGroup } });
      const home = t.client.call("chat.prepare", ask);
      await t.time.pass(100);
      expect(await home).toMatchObject({ conversation: { group_id: ask.groupId } });
      expect(t.api.seen("GET", memberPath)).toHaveLength(1);
      expect(t.api.seen("GET", path)).toHaveLength(1);
      expect(t.api.seen("GET", "/v1/comma/collaborations/grp_1/cnv_1")).toHaveLength(0);
    } finally {
      t.client.close();
      await t.core.close();
    }
  });

  it("is nothing when its last messages are all private delivery records", async () => {
    const t = setup();
    t.api.on(
      "GET",
      path,
      conversation(
        [
          {
            message_id: "msg_delivery",
            kind: "app_event",
            actor_type: "system",
            content: [],
            metadata: { event_type: "provider.status" },
          },
        ],
        { message_count: 100 }
      )
    );
    const read = t.client.call("chat.prepare", ask);
    await t.time.pass(100);
    expect(await read).toBeNull();
  });

  it("is refused to a window of a session the core is no longer on", async () => {
    const t = setup();
    t.api.on("GET", path, conversation([]));
    // Expected before the time passes, so the refusal is never unhandled.
    const stale = expect(
      t.client.call("chat.prepare", {
        ...ask,
        session: { ...session, sessionId: "obsolete" },
      })
    ).rejects.toMatchObject({ code: "session_changed" });
    await t.time.pass(100);
    await stale;
    expect(t.api.seen("GET", path)).toHaveLength(0);
  });

  it("reads locally persisted snapshots through chat.peekKept without hitting the network, while keeping chat.prepare server-backed", async () => {
    const t = setup();
    const otherPath = "/v1/comma/groups/grp_1/conversations/cnv_2";
    t.api
      .onStream(`${path}/events`)
      .onStream("/v1/comma/groups/grp_1/conversations/events");
    t.api.on("GET", path, conversation([message("m1", "Persisted reply")]));
    t.api.on("GET", otherPath, conversation([]));

    // Populate ChatStore by opening cnv_1 once and letting the 1s persist flush settle.
    const unsub = t.client.subscribe(
      {
        topic: "chatView",
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_1",
        surface: "win_1",
      },
      () => undefined,
      () => undefined
    );
    await t.time.pass(1_500);
    unsub();
    await t.time.pass(100);
    const readsAfterPersist = t.api.seen("GET", path).length;
    expect(readsAfterPersist).toBeGreaterThan(0);

    // Local peek answers from ChatStore with zero network calls, deduplicates targets, and skips unkept ids.
    const peeked = t.client.call("chat.peekKept", {
      session,
      targets: [
        { groupId: "grp_1", conversationId: "cnv_1" },
        { groupId: "grp_1", conversationId: "cnv_1" },
        { groupId: "grp_1", conversationId: "cnv_2" },
      ],
    });
    await t.time.pass(50);
    expect(await peeked).toMatchObject([
      {
        conversation: { id: "cnv_1", title: "Prepared Task", messages: [] },
        messages: [{ messageId: "m1", text: "Persisted reply" }],
      },
    ]);
    expect(t.api.seen("GET", path)).toHaveLength(readsAfterPersist);
    expect(t.api.seen("GET", otherPath)).toHaveLength(0);

    // chat.prepare keeps its server-backed contract even when cnv_1 is locally persisted:
    // if the server tail is all private delivery records, chat.prepare still returns null.
    t.api.on(
      "GET",
      path,
      conversation(
        Array.from({ length: 24 }, (_, i) => ({
          message_id: `msg_status_${i}`,
          kind: "app_event",
          actor_type: "system",
          content: [],
          metadata: { event_type: "provider.status" },
        })),
        { message_count: 25 }
      )
    );
    const prepared = t.client.call("chat.prepare", ask);
    await t.time.pass(100);
    expect(await prepared).toBeNull();
    expect(t.api.seen("GET", path).length).toBeGreaterThan(readsAfterPersist);

    // Stale sessions and >6 targets are refused.
    const stale = expect(
      t.client.call("chat.peekKept", {
        session: { ...session, sessionId: "obsolete" },
        targets: [{ groupId: "grp_1", conversationId: "cnv_1" }],
      })
    ).rejects.toMatchObject({ code: "session_changed" });
    const tooMany = expect(
      t.client.call("chat.peekKept", {
        session,
        targets: Array.from({ length: 7 }, (_, i) => ({
          groupId: "grp_1",
          conversationId: `cnv_${i}`,
        })),
      })
    ).rejects.toMatchObject({ code: "invalid_params" });
    await t.time.pass(100);
    await stale;
    await tooMany;

    t.client.close();
    await t.core.close();
  });
});

describe("a conversation read ahead of its opening, recorded", () => {
  it("plays again to the same outputs, at the same times", async () => {
    const t = setup();
    t.api.on("GET", path, conversation([message("m1", "Roadmap")]));
    const read = t.client.call("chat.prepare", ask);
    await t.time.pass(100);
    await read;

    const recorded = t.core.recorder!;
    const again = await replay(recorded, { until: t.time.now() });
    expect(comparable(again.outputs)).toEqual(comparable(recorded.outputs));

    const told = structuredClone(recorded.inputs);
    const answer = told.find(
      (input) => input.kind === "response" && input.request.path.startsWith(path)
    )!;
    if (answer.kind !== "response") throw new Error("no response");
    const body = new TextDecoder().decode(fromBase64(answer.body));
    answer.body = base64(
      new TextEncoder().encode(body.replaceAll("Roadmap", "Rollout"))
    );
    const changed = await replay(
      { inputs: told, outputs: recorded.outputs },
      { until: t.time.now() }
    );
    expect(comparable(changed.outputs)).not.toEqual(comparable(recorded.outputs));
  });
});
