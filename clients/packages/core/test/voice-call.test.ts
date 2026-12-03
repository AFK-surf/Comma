import { CoreClient, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { VoiceCallValue } from "../src/contract.ts";
import type { VoiceCallSocketEvent, VoiceCallSocketOp } from "../src/host.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

// The desktop's call to the Router: a key for the call, Main's socket opened with it, `calling` until Salix answers
// `session.started`, then `connected` until the socket closes; the key is deleted when the call ends.

const keys = "/v1/comma/workspaces/wsp_1/voice-api-keys";
const created = {
  key_id: "gak_call",
  name: "Desktop call",
  prefix: "salix_vk_abcdef",
  status: "active",
  key: "salix_vk_secret",
  sessions_url: "wss://salix.example/v1/agent-groups/grp_1/voice/sessions",
};

function setup() {
  const host = new FakeHost();
  const ops: VoiceCallSocketOp[] = [];
  let listener: ((event: VoiceCallSocketEvent) => void) | null = null;
  host.voiceCall = {
    command: (op) => ops.push(op),
    listen: (next) => {
      listener = next;
    },
  };
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: "wsp_1", group_id: "grp_1", name: "Main" }],
  });
  host.api.on("POST", keys, () => json(201, created));
  host.api.on("DELETE", `${keys}/gak_call`, { deleted: true });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  let value: VoiceCallValue | undefined;
  const topic: Topic = { topic: "voiceCall" };
  client.subscribe(
    topic,
    (v) => {
      value = v as VoiceCallValue;
    },
    () => undefined
  );
  core.observeSession(signedIn());
  return {
    host,
    client,
    ops,
    time: host.time!,
    call: () => value,
    socket: (event: VoiceCallSocketEvent) => listener?.(event),
  };
}

/** A call that Salix answered, with a resume token. */
async function connected() {
  const t = setup();
  await t.time.pass(100);
  const started = t.client.call("voiceCall.start", { workspace: "wsp_1" });
  await t.time.pass(100);
  await started;
  t.socket({ kind: "open" });
  const frame = (message: Record<string, unknown>) =>
    t.socket({ kind: "message", text: JSON.stringify(message) });
  frame({ type: "session.started", call_id: "vc_1", resume_token: "tok_1" });
  await t.time.pass(100);
  return { ...t, frame };
}

describe("a desktop call to the Router", () => {
  it("starts no call in a team workspace, nor in one the account does not have, before any request", async () => {
    const t = setup();
    t.host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { id: "wsp_1", group_id: "grp_1", name: "Main", kind: "standard" },
        {
          id: "wsp_team",
          group_id: "grp_team",
          name: "Team",
          kind: "team",
          org_name: "Acme",
        },
      ],
    });
    await t.time.pass(100);
    for (const [workspace, code] of [
      ["wsp_team", "forbidden"],
      ["wsp_gone", "not_found"],
    ] as const) {
      const started = expect(
        t.client.call("voiceCall.start", { workspace })
      ).rejects.toMatchObject({ code });
      await t.time.pass(100);
      await started;
      expect(t.call()).toMatchObject({ phase: "idle", workspace: null });
    }
    expect(t.host.api.requests.filter((r) => r.method === "POST")).toEqual([]);
    expect(t.ops).toEqual([]);
  });

  it("dials with a key of its own, talks once Salix answers, and deletes the key when hung up", async () => {
    const t = setup();
    await t.time.pass(100);
    expect(t.call()).toMatchObject({ available: true, phase: "idle" });

    const started = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await started;
    expect(t.call()).toMatchObject({ phase: "calling", workspace: "wsp_1" });
    // The key lasts an hour if the call is never hung up.
    const made = t.host.api.seen("POST", keys)[0]!.body as Record<string, unknown>;
    expect(made.name).toBe("Desktop call");
    expect(typeof made.expires_at).toBe("string");
    // Main opens the socket with the key; the key never reaches the topic.
    expect(t.ops).toEqual([
      { op: "open", url: created.sessions_url, key: "salix_vk_secret" },
    ]);
    expect(JSON.stringify(t.call())).not.toContain("salix_vk_secret");

    t.socket({ kind: "open" });
    expect(t.ops[1]).toEqual({
      op: "send",
      text: JSON.stringify({
        type: "session.start",
        audio_format: "pcm16_24k",
        client: "comma-desktop/1",
      }),
    });
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "session.started", call_id: "vc_1" }),
    });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({ phase: "connected" });
    expect(t.call()?.connectedAt).toEqual(expect.any(Number));

    const muted = t.client.call("voiceCall.setMuted", { muted: true });
    await t.time.pass(100);
    await muted;
    expect(t.call()?.muted).toBe(true);

    const ended = t.client.call("voiceCall.end", {});
    await t.time.pass(100);
    await ended;
    // Salix hears the hang-up before the socket closes: it ends the call instead of holding it for a resume.
    expect(t.ops.slice(-2)).toEqual([
      { op: "send", text: JSON.stringify({ type: "session.end" }) },
      { op: "close" },
    ]);
    expect(t.call()).toMatchObject({ phase: "idle", muted: false, connectedAt: null });
    expect(t.host.api.seen("DELETE", `${keys}/gak_call`)).toHaveLength(1);
  });

  it("ends when Salix closes the socket, and refuses a second call while one is up", async () => {
    const t = setup();
    await t.time.pass(100);
    const started = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await started;

    const again = expect(
      t.client.call("voiceCall.start", { workspace: "wsp_1" })
    ).rejects.toMatchObject({ code: "busy" });
    await t.time.pass(10);
    await again;

    t.socket({ kind: "closed", code: 4409, reason: "busy" });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({
      phase: "idle",
      lastEnd: { phase: "calling", reason: "busy" },
    });
    expect(t.host.api.seen("DELETE", `${keys}/gak_call`)).toHaveLength(1);
  });

  it("records billing_unavailable endings when dialing or mid-call, and clears them on dismiss, hangup, or next start", async () => {
    const t = setup();
    await t.time.pass(100);

    // Refused during dial before session.started.
    const dial = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await dial;
    t.socket({ kind: "closed", code: 1000, reason: "billing_unavailable" });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({
      phase: "idle",
      lastEnd: { phase: "calling", reason: "billing_unavailable" },
    });
    const firstId = t.call()?.lastEnd?.id;
    expect(firstId).toEqual(expect.any(Number));

    // UI acknowledgement clears lastEnd so remounts or other windows do not re-toast.
    const dismissed = t.client.call("voiceCall.dismissEnd", { id: firstId ?? -1 });
    await t.time.pass(100);
    await dismissed;
    expect(t.call()?.lastEnd).toBeNull();

    // Ended mid-call via session.ended frame.
    const second = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await second;
    t.socket({ kind: "open" });
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "session.started", call_id: "vc_2" }),
    });
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "session.ended", reason: "billing_unavailable" }),
    });
    t.socket({ kind: "closed", code: 1000, reason: "billing_unavailable" });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({
      phase: "idle",
      lastEnd: { phase: "connected", reason: "billing_unavailable" },
    });
    expect(t.call()?.lastEnd?.id).toBeGreaterThan(firstId ?? 0);

    // Hanging up while idle also clears any unacknowledged lastEnd.
    const cleared = t.client.call("voiceCall.end", {});
    await t.time.pass(100);
    await cleared;
    expect(t.call()?.lastEnd).toBeNull();
  });

  it("shows who the call speaks as, what the Router does, its work and the captions", async () => {
    const t = await connected();
    t.frame({
      type: "session.started",
      call_id: "vc_1",
      agent_name: "Bocchi",
      router_call: true,
    });
    expect(t.call()).toMatchObject({ agentName: null });
    t.frame({ type: "call.identity", agent_name: "Bocchi", router_call: true });
    t.frame({ type: "call.state", state: "thinking" });
    t.frame({ type: "call.state", state: "dancing" });
    t.frame({
      type: "delegation.updated",
      delegation_id: "del_1",
      status: "started",
      summary: "Checking today's calendar",
    });
    t.frame({
      type: "delegation.updated",
      delegation_id: "del_1",
      status: "progress",
      task_id: "tsk_1",
      task_title: "Fix the login timeout",
    });
    t.frame({ type: "transcript", role: "caller", text: "What's on ", final: false });
    t.frame({ type: "transcript", role: "caller", text: "What's on today?" });
    t.frame({ type: "transcript", role: "agent", text: "Let me look." });
    t.frame({ type: "transcript", role: "agent", text: " One meeting at ten." });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({
      agentName: "Bocchi",
      routerCall: true,
      callState: "thinking",
      delegations: [
        {
          id: "del_1",
          status: "progress",
          summary: "Checking today's calendar",
          taskId: "tsk_1",
          taskTitle: "Fix the login timeout",
        },
      ],
      transcripts: [
        { id: 1, role: "caller", text: "What's on today?", final: true },
        { id: 2, role: "agent", text: "Let me look. One meeting at ten.", final: true },
      ],
    });
    // The same state again changes nothing: the topic keeps its value.
    const before = t.call();
    t.frame({ type: "call.state", state: "thinking" });
    await t.time.pass(100);
    expect(t.call()).toBe(before);
  });

  it("resumes a dropped call with session.resume, keeping its start", async () => {
    const t = await connected();
    const connectedAt = t.call()?.connectedAt;
    // Salix lost the socket (no pong): it holds the call for a resume.
    t.socket({ kind: "closed", code: 4408, reason: "" });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({ phase: "reconnecting" });
    const opens = () => t.ops.filter((op) => op.op === "open").length;
    expect(opens()).toBe(1);
    // First reopen after 0.5 s; it fails too, and the next comes 1.5 s later.
    await t.time.pass(400);
    expect(opens()).toBe(2);
    t.socket({ kind: "closed", code: 1006, reason: "" });
    await t.time.pass(1_400);
    expect(opens()).toBe(2);
    await t.time.pass(100);
    expect(opens()).toBe(3);
    t.socket({ kind: "open" });
    expect(t.ops.at(-1)).toEqual({
      op: "send",
      text: JSON.stringify({
        type: "session.resume",
        resume_token: "tok_1",
        audio_format: "pcm16_24k",
        client: "comma-desktop/1",
      }),
    });
    t.frame({ type: "session.started", call_id: "vc_1", resumed: true });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({ phase: "connected", connectedAt });
    // The key lives on with the call.
    expect(t.host.api.seen("DELETE", `${keys}/gak_call`)).toHaveLength(0);
  });

  it("ends a dropped call when Salix no longer has it, or after 15 s", async () => {
    const gone = await connected();
    gone.socket({ kind: "closed", code: 1006, reason: "" });
    await gone.time.pass(500);
    gone.socket({ kind: "closed", code: 4404, reason: "voice session expired" });
    await gone.time.pass(100);
    expect(gone.call()).toMatchObject({
      phase: "idle",
      lastEnd: { phase: "connected", reason: "connection_lost" },
    });
    expect(gone.host.api.seen("DELETE", `${keys}/gak_call`)).toHaveLength(1);

    const late = await connected();
    late.socket({ kind: "closed", code: 1006, reason: "" });
    // Reopens that never answer: the call is given up 15 s after the drop.
    await late.time.pass(14_900);
    expect(late.call()).toMatchObject({ phase: "reconnecting" });
    expect(late.ops.filter((op) => op.op === "open").length).toBeLessThanOrEqual(10);
    await late.time.pass(200);
    expect(late.call()).toMatchObject({
      phase: "idle",
      lastEnd: { reason: "connection_lost" },
    });
  });

  it("does not resume a call Salix ended, with or without session.ended", async () => {
    for (const [said, code] of [
      [true, 4410],
      [false, 1000],
      [false, 4401],
    ] as const) {
      const t = await connected();
      if (said) t.frame({ type: "session.ended", reason: "max_duration" });
      t.socket({ kind: "closed", code, reason: "" });
      await t.time.pass(5_000);
      expect(t.call()).toMatchObject({ phase: "idle" });
      expect(t.ops.filter((op) => op.op === "open")).toHaveLength(1);
    }
  });

  it("keeps every running delegation and the newest eight finished ones", async () => {
    const t = await connected();
    t.frame({ type: "delegation.updated", delegation_id: "long", status: "started" });
    for (let i = 1; i <= 10; i++)
      t.frame({ type: "delegation.updated", delegation_id: `d${i}`, status: "done" });
    await t.time.pass(100);
    expect(t.call()?.delegations.map((d) => d.id)).toEqual([
      "long",
      "d3",
      "d4",
      "d5",
      "d6",
      "d7",
      "d8",
      "d9",
      "d10",
    ]);
  });

  it("ends a call Salix closed for silence or a missing start, but resumes one it lost the pong of", async () => {
    for (const [reason, resumes] of [
      ["idle_timeout", false],
      ["start_timeout", false],
      ["pong_timeout", true],
    ] as const) {
      const t = await connected();
      t.socket({ kind: "closed", code: 4408, reason });
      await t.time.pass(100);
      expect(t.call()).toMatchObject({ phase: resumes ? "reconnecting" : "idle" });
      await t.time.pass(5_000);
      expect(t.ops.filter((op) => op.op === "open").length > 1).toBe(resumes);
    }
  });

  it("sends the window's audio measures every 10 s and before a hang-up", async () => {
    const t = await connected();
    const metrics = () =>
      t.ops.filter((op) => op.op === "send" && op.text.includes("client.metrics"));
    const reported = t.client.call("voiceCall.reportAudio", {
      underruns: 2,
      bufferMs: 120,
      jitterMs: 17.6,
    });
    await t.time.pass(100);
    await reported;
    await t.time.pass(9_000);
    expect(metrics()).toHaveLength(0);
    await t.time.pass(1_000);
    expect(metrics()).toEqual([
      {
        op: "send",
        text: JSON.stringify({
          type: "client.metrics",
          underruns: 2,
          jitter_ms: 18,
          buffer_ms: 120,
        }),
      },
    ]);
    const ended = t.client.call("voiceCall.end", {});
    await t.time.pass(100);
    await ended;
    expect(metrics()).toHaveLength(2);
    expect(t.ops.at(-2)).toEqual({
      op: "send",
      text: JSON.stringify({ type: "session.end" }),
    });
    expect(t.ops.at(-1)).toEqual({ op: "close" });
  });

  it("goes back to idle when the key cannot be made", async () => {
    const t = setup();
    t.host.api.on("POST", keys, () => json(503, { error: "unavailable" }));
    await t.time.pass(100);
    const started = expect(
      t.client.call("voiceCall.start", { workspace: "wsp_1" })
    ).rejects.toBeDefined();
    await t.time.pass(100);
    await started;
    expect(t.call()).toMatchObject({ phase: "idle" });
    expect(t.ops).toEqual([]);
  });

  it("is unavailable without Main's socket (the web)", async () => {
    const host = new FakeHost();
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let value: VoiceCallValue | undefined;
    client.subscribe(
      { topic: "voiceCall" },
      (v) => {
        value = v as VoiceCallValue;
      },
      () => undefined
    );
    core.observeSession(signedIn());
    await host.time!.pass(100);
    expect(value).toMatchObject({ available: false, phase: "idle" });
    const started = expect(
      client.call("voiceCall.start", { workspace: "wsp_1" })
    ).rejects.toMatchObject({ code: "unavailable" });
    await host.time!.pass(10);
    await started;
  });
});
