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

/** The frame that tells Salix a cancelled delegation. */
const cancelledFrame = (delegationId: string, taskId: string) =>
  JSON.stringify({
    type: "call.task_cancelled",
    delegation_id: delegationId,
    task_id: taskId,
  });

/** The `session.start` frames sent. */
const startOf = (t: ReturnType<typeof setup>) =>
  t.ops.flatMap((op) =>
    op.op === "send" && op.text.includes('"session.start"')
      ? [JSON.parse(op.text) as Record<string, unknown>]
      : []
  );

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
          clientRequestId: null,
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
    t.frame({
      type: "session.started",
      call_id: "vc_1",
      resumed: true,
      audio_format: "pcm16_24k",
    });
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
    t.socket({ kind: "rtt", ms: 42 });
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
          rtt_ms: 42,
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

  it("asks Salix for a text-only channel, and never reports its end as a dropped call", async () => {
    // An ordinary call says nothing of it.
    const voice = await connected();
    expect(startOf(voice)).toHaveLength(1);
    expect(startOf(voice)[0]).not.toHaveProperty("text_only");

    // Text-only: asked at the start, and every way it ends leaves no lastEnd.
    for (const end of ["unavailable", "dropped"] as const) {
      const t = setup();
      await t.time.pass(100);
      const started = t.client.call("voiceCall.start", {
        workspace: "wsp_1",
        initialMode: "cua",
        deviceId: "dev_mac.1",
      });
      await t.time.pass(100);
      await started;
      t.socket({ kind: "open" });
      expect(startOf(t)).toEqual([expect.objectContaining({ text_only: true })]);
      t.socket({
        kind: "message",
        text: JSON.stringify({
          type: "session.started",
          call_id: "vc_1",
          resume_token: "tok_1",
        }),
      });
      await t.time.pass(100);
      if (end === "unavailable") {
        t.socket({ kind: "closed", code: 4503, reason: "unavailable" });
      } else {
        // Lost, and never resumed within the 15 s.
        t.socket({ kind: "closed", code: 1006, reason: "" });
        await t.time.pass(100);
        expect(t.call()?.phase).toBe("reconnecting");
        await t.time.pass(16_000);
      }
      await t.time.pass(100);
      expect(t.call()).toMatchObject({ phase: "idle", lastEnd: null });
    }
  });

  it("starts a text-only computer-use call, asks for cua once Salix answers, and sends requests once it is the Router's", async () => {
    const t = setup();
    await t.time.pass(100);
    const started = t.client.call("voiceCall.start", {
      workspace: "wsp_1",
      initialMode: "cua",
      deviceId: "dev_mac.1",
    });
    await t.time.pass(100);
    const { generation } = (await started) as { generation: number };
    expect(t.call()).toMatchObject({ phase: "calling", generation, textOnly: true });
    // Main keeps a text-only socket alive itself: the window's audio stays off.
    expect(t.ops[0]).toEqual({
      op: "open",
      url: created.sessions_url,
      key: "salix_vk_secret",
      textOnly: true,
    });

    let sent = false;
    const command = t.client
      .call("voiceCall.sendCommand", {
        text: "打开日历",
        deviceId: "dev_mac.1",
        id: "req_1",
        generation,
      })
      .then(() => {
        sent = true;
      });
    t.socket({ kind: "open" });
    // Salix answers before it says whose call it is: the mode goes, the request waits.
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "session.started", call_id: "vc_1" }),
    });
    await t.time.pass(100);
    expect(sent).toBe(false);
    expect(t.ops.at(-1)).toEqual({
      op: "send",
      text: JSON.stringify({ type: "call.mode", mode: "cua", device_id: "dev_mac.1" }),
    });
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "call.identity", router_call: true }),
    });
    await t.time.pass(100);
    await command;
    expect(sent).toBe(true);
    expect(t.ops.at(-1)).toEqual({
      op: "send",
      text: JSON.stringify({
        type: "call.command",
        text: "打开日历",
        device_id: "dev_mac.1",
        client_request_id: "req_1",
      }),
    });
    // Salix names the request on its delegation's updates.
    t.socket({
      kind: "message",
      text: JSON.stringify({
        type: "delegation.updated",
        delegation_id: "cmd_1",
        status: "started",
        client_request_id: "req_1",
      }),
    });
    await t.time.pass(100);
    expect(t.call()?.delegations.at(-1)).toMatchObject({
      id: "cmd_1",
      clientRequestId: "req_1",
    });

    // The mode is Salix's to say.
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "call.mode", mode: "cua", device_id: "dev_mac.1" }),
    });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({ callMode: "cua", callDeviceId: "dev_mac.1" });

    // Connected as the Router, a request goes at once; one for another call does not.
    const next = t.client.call("voiceCall.sendCommand", { text: "Close it" });
    const stale = expect(
      t.client.call("voiceCall.sendCommand", {
        text: "Close it",
        generation: generation + 1,
      })
    ).rejects.toMatchObject({ code: "gone" });
    await t.time.pass(10);
    await Promise.all([next, stale]);
    expect(t.ops.at(-1)).toEqual({
      op: "send",
      text: JSON.stringify({ type: "call.command", text: "Close it" }),
    });

    // A hang-up for another call (its number, a voice call, another Workspace) leaves this one up.
    for (const other of [
      { generation: generation + 1 },
      { generation, textOnly: false },
      { generation, textOnly: true, workspace: "wsp_2" },
    ])
      await t.client.call("voiceCall.end", other);
    expect(t.call()?.phase).toBe("connected");
    const ended = t.client.call("voiceCall.end", {
      generation,
      textOnly: true,
      workspace: "wsp_1",
    });
    await t.time.pass(100);
    await ended;
    expect(t.call()).toMatchObject({
      phase: "idle",
      generation: null,
      textOnly: false,
      callMode: "voice",
      callDeviceId: null,
    });
  });

  it("refuses bad requests and modes before sending anything", async () => {
    const t = await connected();
    const before = t.ops.length;
    for (const params of [
      { text: "" },
      { text: "   " },
      { text: "x".repeat(4_097) },
      // 1,366 three-byte characters are 4,098 bytes.
      { text: "日".repeat(1_366) },
      { text: "go", deviceId: "dev 1" },
      { text: "go", deviceId: "d".repeat(129) },
      { text: "go", id: "not an id" },
    ]) {
      const refused = expect(
        t.client.call("voiceCall.sendCommand", params)
      ).rejects.toMatchObject({ code: "invalid_params" });
      await t.time.pass(10);
      await refused;
    }
    const badMode = expect(
      t.client.call("voiceCall.setMode", { mode: "screen" } as never)
    ).rejects.toMatchObject({ code: "invalid_params" });
    await t.time.pass(10);
    await badMode;
    expect(t.ops).toHaveLength(before);
  });

  it("holds at most 8 requests for the call, and gives back one withdrawn", async () => {
    const t = setup();
    await t.time.pass(100);
    const started = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await started;
    const waiting = Array.from({ length: 8 }, (_, i) =>
      t.client.call("voiceCall.sendCommand", { text: `go ${i}`, id: `req_${i}` })
    );
    void Promise.allSettled(waiting);
    await t.time.pass(10);
    const ninth = expect(
      t.client.call("voiceCall.sendCommand", { text: "go 8" })
    ).rejects.toMatchObject({ code: "busy" });
    await t.time.pass(10);
    await ninth;

    // Another call's request is not this call's to give back.
    expect(
      await t.client.call("voiceCall.withdrawCommand", { id: "req_3", generation: 999 })
    ).toBe(false);
    const withdrawn = await t.client.call("voiceCall.withdrawCommand", { id: "req_3" });
    expect(withdrawn).toBe(true);
    await expect(waiting[3]).rejects.toMatchObject({ code: "cancelled" });
    expect(await t.client.call("voiceCall.withdrawCommand", { id: "req_3" })).toBe(
      false
    );

    t.socket({ kind: "open" });
    t.socket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_1",
        router_call: true,
      }),
    });
    await t.time.pass(100);
    await Promise.all(waiting.filter((_, i) => i !== 3));
    const commands = t.ops.flatMap((op) =>
      op.op === "send" && op.text.includes("call.command")
        ? [(JSON.parse(op.text) as { text: string }).text]
        : []
    );
    expect(commands).toEqual(["go 0", "go 1", "go 2", "go 4", "go 5", "go 6", "go 7"]);
  });

  it("tells Salix a cancelled delegation, again on a resume before waiting requests, until it ended", async () => {
    const idle = setup();
    await idle.time.pass(100);
    // No call: nothing is sent and nothing fails.
    expect(
      await idle.client.call("voiceCall.taskCancelled", {
        delegationId: "cmd_1",
        taskId: "cnv_1",
      })
    ).toBeNull();
    for (const params of [
      { delegationId: "cmd_1", taskId: "" },
      { delegationId: "cmd_1", taskId: "x".repeat(257) },
      { delegationId: "   ", taskId: "cnv_1" },
      { delegationId: 7, taskId: "cnv_1" },
      { taskId: "cnv_1" },
    ]) {
      const bad = expect(
        idle.client.call("voiceCall.taskCancelled", params as never)
      ).rejects.toMatchObject({ code: "invalid_params" });
      await idle.time.pass(10);
      await bad;
    }
    expect(idle.ops.some((op) => op.op === "send")).toBe(false);

    const t = await connected();
    t.frame({ type: "call.identity", router_call: true });
    await t.time.pass(100);
    const generation = t.call()!.generation!;
    const told = () =>
      t.ops.flatMap((op) =>
        op.op === "send" && op.text.includes("call.task_cancelled") ? [op.text] : []
      );
    // Another call's: nothing.
    await t.client.call("voiceCall.taskCancelled", {
      delegationId: "cmd_1",
      taskId: "cnv_1",
      generation: generation + 1,
    });
    expect(told()).toEqual([]);
    await t.client.call("voiceCall.taskCancelled", {
      delegationId: "cmd_1",
      taskId: "cnv_1",
      generation,
    });
    expect(told()).toEqual([cancelledFrame("cmd_1", "cnv_1")]);

    // Dropped: one more cancel and a request wait; the resume frees both places before the request takes one.
    t.socket({ kind: "closed", code: 1006, reason: "" });
    await t.time.pass(100);
    expect(t.call()?.phase).toBe("reconnecting");
    await t.client.call("voiceCall.taskCancelled", {
      delegationId: "cmd_2",
      taskId: "cnv_2",
      generation,
    });
    const command = t.client.call("voiceCall.sendCommand", { text: "go on" });
    await t.time.pass(500);
    t.socket({ kind: "open" });
    t.frame({
      type: "session.started",
      call_id: "vc_1",
      resumed: true,
      audio_format: "pcm16_24k",
    });
    await t.time.pass(100);
    await command;
    const sent = () => t.ops.flatMap((op) => (op.op === "send" ? [op.text] : []));
    expect(sent().slice(-3)).toEqual([
      cancelledFrame("cmd_1", "cnv_1"),
      cancelledFrame("cmd_2", "cnv_2"),
      JSON.stringify({ type: "call.command", text: "go on" }),
    ]);

    // Salix says cmd_1 ended: the next resume tells only cmd_2.
    t.frame({
      type: "delegation.updated",
      delegation_id: "cmd_1",
      status: "done",
      task_id: "cnv_1",
    });
    await t.time.pass(100);
    t.socket({ kind: "closed", code: 1006, reason: "" });
    await t.time.pass(600);
    t.socket({ kind: "open" });
    t.frame({
      type: "session.started",
      call_id: "vc_1",
      resumed: true,
      audio_format: "pcm16_24k",
    });
    await t.time.pass(100);
    expect(sent().at(-1)).toEqual(cancelledFrame("cmd_2", "cnv_2"));
    expect(
      sent().filter((text) => text === cancelledFrame("cmd_1", "cnv_1"))
    ).toHaveLength(2);

    // A new call tells nothing of the last one.
    await t.client.call("voiceCall.end", {});
    await t.time.pass(100);
    const next = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await next;
    const before = told().length;
    t.socket({ kind: "open" });
    t.frame({ type: "session.started", call_id: "vc_2", router_call: true });
    await t.time.pass(100);
    expect(told()).toHaveLength(before);
  });

  it("fails what waited for a call that never came, so the next call sends none of it", async () => {
    const t = setup();
    await t.time.pass(100);
    const idle = expect(
      t.client.call("voiceCall.sendCommand", { text: "go" })
    ).rejects.toMatchObject({ code: "unavailable" });
    await t.time.pass(10);
    await idle;

    // The key for workspace A cannot be made: what waited for A fails with it.
    let failKey = true;
    t.host.api.on("POST", keys, () =>
      failKey ? json(503, { error: "unavailable" }) : json(201, created)
    );
    const dialA = expect(
      t.client.call("voiceCall.start", { workspace: "wsp_1" })
    ).rejects.toBeDefined();
    const forA = expect(
      t.client.call("voiceCall.sendCommand", { text: "for A" })
    ).rejects.toMatchObject({ code: "unavailable" });
    await t.time.pass(100);
    await dialA;
    await forA;
    expect(t.call()?.phase).toBe("idle");

    failKey = false;
    const dialB = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await dialB;
    t.socket({ kind: "open" });
    t.socket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_2",
        router_call: true,
      }),
    });
    await t.time.pass(100);
    expect(t.ops.some((op) => op.op === "send" && op.text.includes("for A"))).toBe(
      false
    );

    // A call that does not speak as the Router refuses what waited.
    await t.client.call("voiceCall.end", {});
    const dialC = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await dialC;
    const refused = expect(
      t.client.call("voiceCall.sendCommand", { text: "go" })
    ).rejects.toMatchObject({ code: "forbidden" });
    await t.time.pass(10);
    t.socket({ kind: "open" });
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "session.started", call_id: "vc_3" }),
    });
    t.socket({
      kind: "message",
      text: JSON.stringify({ type: "call.identity", router_call: false }),
    });
    await t.time.pass(100);
    await refused;
    expect(
      t.ops.some((op) => op.op === "send" && op.text.includes("call.command"))
    ).toBe(false);
  });

  it("follows the mode Salix replays on a resume, and sends a mode asked while it resumed", async () => {
    const t = await connected();
    t.frame({ type: "call.identity", router_call: true });
    t.frame({ type: "call.mode", mode: "cua" });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({ callMode: "cua", callDeviceId: null });

    t.socket({ kind: "closed", code: 1006, reason: "" });
    await t.time.pass(100);
    expect(t.call()?.phase).toBe("reconnecting");
    const asked = t.client.call("voiceCall.setMode", {
      mode: "cua",
      deviceId: "dev_2",
    });
    const command = t.client.call("voiceCall.sendCommand", { text: "keep going" });
    await t.time.pass(10);
    await asked;

    await t.time.pass(500);
    t.socket({ kind: "open" });
    t.frame({
      type: "session.started",
      call_id: "vc_1",
      resume_token: "tok_2",
      resumed: true,
      audio_format: "pcm16_24k",
    });
    t.frame({ type: "call.mode", mode: "voice" });
    await t.time.pass(100);
    await command;
    expect(t.call()).toMatchObject({ phase: "connected", callMode: "voice" });
    const sent = t.ops.filter((op) => op.op === "send").slice(-3);
    expect(sent.map((op) => (op as { text: string }).text)).toEqual([
      expect.stringContaining('"type":"session.resume"'),
      JSON.stringify({ type: "call.mode", mode: "cua", device_id: "dev_2" }),
      JSON.stringify({ type: "call.command", text: "keep going" }),
    ]);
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
    expect(
      await client.call("voiceCall.taskCancelled", {
        delegationId: "cmd_1",
        taskId: "cnv_1",
      })
    ).toBeNull();
  });

  it("preempts opposite-kind calls silently across same and different workspaces, while keeping same-kind busy", async () => {
    const t = setup();
    t.host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { id: "wsp_1", group_id: "grp_1", name: "Main", kind: "standard" },
        { id: "wsp_2", group_id: "grp_2", name: "Side", kind: "standard" },
      ],
    });
    t.host.api.on("POST", "/v1/comma/workspaces/wsp_2/voice-api-keys", {
      key_id: "vk_2",
      name: "Desktop call",
      prefix: "vk_",
      status: "active",
      key: "secret_2",
      sessions_url: "wss://salix.example/v2",
    });
    t.host.api.on("DELETE", "/v1/comma/workspaces/wsp_2/voice-api-keys/vk_2", {
      deleted: true,
    });
    await t.time.pass(100);
    // 1. QCC text-only call active in wsp_1 -> normal voice call in wsp_2 silently preempts it.
    const cuaReq = t.client.call("voiceCall.start", {
      workspace: "wsp_1",
      initialMode: "cua",
      deviceId: "dev_1",
    });
    await t.time.pass(100);
    const cua = (await cuaReq) as { generation: number };
    t.socket({ kind: "open" });
    t.socket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_cua",
        router_call: true,
      }),
    });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({
      phase: "connected",
      textOnly: true,
      generation: cua.generation,
      workspace: "wsp_1",
    });

    // Same-kind (textOnly -> textOnly) still rejects with busy.
    const sameKind = expect(
      t.client.call("voiceCall.start", { workspace: "wsp_1", initialMode: "cua" })
    ).rejects.toMatchObject({ code: "busy" });
    await t.time.pass(10);
    await sameKind;

    // Opposite-kind (textOnly -> voice, cross-workspace) silently hangs up QCC with no lastEnd and starts voice.
    const voiceReq = t.client.call("voiceCall.start", { workspace: "wsp_2" });
    await t.time.pass(100);
    const voice = (await voiceReq) as { generation: number };
    expect(voice.generation).toBeGreaterThan(cua.generation);
    expect(t.call()).toMatchObject({
      phase: "calling",
      textOnly: false,
      generation: voice.generation,
      workspace: "wsp_2",
      lastEnd: null,
    });
    expect(t.ops).toContainEqual({ op: "close" });

    // Connect voice call, then preempt with QCC in wsp_1.
    t.socket({ kind: "open" });
    t.socket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_voice",
        router_call: true,
      }),
    });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({
      phase: "connected",
      textOnly: false,
      generation: voice.generation,
    });

    const cua2Req = t.client.call("voiceCall.start", {
      workspace: "wsp_1",
      initialMode: "cua",
      deviceId: "dev_1",
    });
    await t.time.pass(100);
    const cua2 = (await cua2Req) as { generation: number };
    expect(cua2.generation).toBeGreaterThan(voice.generation);
    expect(t.call()).toMatchObject({
      phase: "calling",
      textOnly: true,
      generation: cua2.generation,
      workspace: "wsp_1",
      lastEnd: null,
    });
  });

  it("sends local_device_id on session.start and session.resume and decodes bounded call.file frames", async () => {
    const t = setup();
    await t.time.pass(100);
    await t.client.call("chat.clientDevices", {
      devices: { wsp_1: "dev_mac.1" },
    });
    const started = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await started;
    t.socket({ kind: "open" });
    const startFrame = JSON.parse(
      (t.ops.findLast((o) => o.op === "send") as { text: string }).text
    );
    expect(startFrame).toMatchObject({
      type: "session.start",
      local_device_id: "dev_mac.1",
    });

    const frame = (m: Record<string, unknown>) =>
      t.socket({ kind: "message", text: JSON.stringify(m) });
    frame({ type: "session.started", call_id: "vc_f", resume_token: "rt_f" });
    await t.time.pass(100);

    // Valid, duplicate, invalid, and >8 cap on call.file.
    frame({
      type: "call.file",
      id: "vf_bad_path",
      device_id: "dev_mac.1",
      path: "relative/file.zip",
    });
    frame({
      type: "call.file",
      id: "vf_bad_ctl",
      device_id: "dev_mac.1",
      path: "/Users/lin/a\nb.zip",
    });
    frame({
      type: "call.file",
      id: "vf_bad_dev",
      device_id: "bad id",
      path: "/Users/lin/a.zip",
    });
    for (let i = 1; i <= 9; i++) {
      frame({
        type: "call.file",
        id: `vf_${i}`,
        device_id: "dev_mac.1",
        path: i === 1 ? "~/Desktop/Zip archive.zip" : `/Users/lin/f${i}.zip`,
        label: i === 1 ? "Archive" : undefined,
      });
    }
    frame({
      type: "call.file",
      id: "vf_9",
      device_id: "dev_mac.1",
      path: "/Users/lin/dup.zip",
    });
    await t.time.pass(100);
    expect(t.call()?.files).toHaveLength(8);
    expect(t.call()?.files?.[0]?.id).toBe("vf_2");
    expect(t.call()?.files?.[7]).toEqual({
      id: "vf_9",
      deviceId: "dev_mac.1",
      path: "/Users/lin/f9.zip",
    });

    // Drop & reconnect -> session.resume carries local_device_id.
    t.socket({ kind: "closed", code: 1006, reason: "" });
    await t.time.pass(600);
    t.socket({ kind: "open" });
    const resumeFrame = JSON.parse(
      (t.ops.findLast((o) => o.op === "send") as { text: string }).text
    );
    expect(resumeFrame).toMatchObject({
      type: "session.resume",
      resume_token: "rt_f",
      local_device_id: "dev_mac.1",
    });

    // session.ended clears files.
    frame({ type: "session.ended", reason: "completed" });
    await t.time.pass(100);
    expect(t.call()?.files).toEqual([]);
  });

  it("includes active_app on call.command when valid and omits blank or oversized values", async () => {
    const t = await connected();
    t.frame({ type: "call.identity", router_call: true });
    await t.time.pass(10);

    const p1 = t.client.call("voiceCall.sendCommand", {
      text: "Reply to Bob",
      id: "req-app-1",
      activeApp: "  Slack  ",
    });
    await t.time.pass(10);
    await p1;
    const first = JSON.parse(
      (t.ops.findLast((o) => o.op === "send") as { text: string }).text
    );
    expect(first).toEqual({
      type: "call.command",
      text: "Reply to Bob",
      client_request_id: "req-app-1",
      active_app: "Slack",
    });

    const p2 = t.client.call("voiceCall.sendCommand", {
      text: "Long app",
      id: "req-app-2",
      activeApp: "a".repeat(129),
    });
    await t.time.pass(10);
    await p2;
    const second = JSON.parse(
      (t.ops.findLast((o) => o.op === "send") as { text: string }).text
    );
    expect(second).toEqual({
      type: "call.command",
      text: "Long app",
      client_request_id: "req-app-2",
    });

    const p3 = t.client.call("voiceCall.sendCommand", {
      text: "Blank app",
      id: "req-app-3",
      activeApp: "   ",
    });
    await t.time.pass(10);
    await p3;
    const third = JSON.parse(
      (t.ops.findLast((o) => o.op === "send") as { text: string }).text
    );
    expect(third).toEqual({
      type: "call.command",
      text: "Blank app",
      client_request_id: "req-app-3",
    });
  });

  it("refuses a team workspace text-only start without hanging up an active personal voice call", async () => {
    const t = setup();
    t.host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { id: "wsp_1", group_id: "grp_1", name: "Personal", kind: "standard" },
        { id: "wsp_team", group_id: "grp_team", name: "Team", kind: "team" },
      ],
    });
    await t.time.pass(100);
    const first = t.client.call("voiceCall.start", { workspace: "wsp_1" });
    await t.time.pass(100);
    await first;
    t.socket({ kind: "open" });
    t.socket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_personal",
        resume_token: "tok_p",
      }),
    });
    await t.time.pass(100);
    expect(t.call()).toMatchObject({
      phase: "connected",
      workspace: "wsp_1",
      callId: "vc_personal",
      textOnly: false,
    });
    const opsBefore = t.ops.length;

    const refused = expect(
      t.client.call("voiceCall.start", { workspace: "wsp_team", initialMode: "cua" })
    ).rejects.toMatchObject({ code: "forbidden" });
    await t.time.pass(100);
    await refused;

    // Personal call stayed connected and no session.end or close was sent.
    expect(t.call()).toMatchObject({
      phase: "connected",
      workspace: "wsp_1",
      callId: "vc_personal",
      textOnly: false,
    });
    expect(t.ops.slice(opsBefore)).toEqual([]);
  });

  it("moves a delegation to the tail when it finishes so 8 newer finished delegations do not evict it", async () => {
    const t = await connected();
    t.frame({
      type: "delegation.updated",
      delegation_id: "del_A",
      status: "started",
      client_request_id: "req_A",
    });
    for (let i = 1; i <= 8; i++) {
      t.frame({
        type: "delegation.updated",
        delegation_id: `del_${i}`,
        status: "done",
        client_request_id: `req_${i}`,
      });
    }
    await t.time.pass(50);
    expect(t.call()?.delegations.map((d) => d.id)).toEqual([
      "del_A",
      "del_1",
      "del_2",
      "del_3",
      "del_4",
      "del_5",
      "del_6",
      "del_7",
      "del_8",
    ]);

    // A finishes last: it moves to the tail and stays in the newest 8, evicting del_1 instead of del_A.
    t.frame({
      type: "delegation.updated",
      delegation_id: "del_A",
      status: "done",
      client_request_id: "req_A",
    });
    await t.time.pass(50);
    expect(t.call()?.delegations.map((d) => d.id)).toEqual([
      "del_2",
      "del_3",
      "del_4",
      "del_5",
      "del_6",
      "del_7",
      "del_8",
      "del_A",
    ]);
    expect(t.call()?.delegations.at(-1)).toMatchObject({ id: "del_A", status: "done" });
  });

  it("rejects call.command when the JSON-escaped frame exceeds 16,384 UTF-8 bytes without closing the socket", async () => {
    const t = await connected();
    t.frame({ type: "call.identity", router_call: true });
    await t.time.pass(10);
    const opsBefore = t.ops.length;

    // 3,000 NUL chars = 3,000 raw UTF-8 bytes (under 4,096) but 18,000+ bytes after JSON escaping.
    const rejected = expect(
      t.client.call("voiceCall.sendCommand", { text: `${"\u0000".repeat(3_000)}a` })
    ).rejects.toMatchObject({ code: "invalid_params" });
    await t.time.pass(10);
    await rejected;

    expect(t.call()?.phase).toBe("connected");
    expect(t.ops.slice(opsBefore)).toEqual([]);

    const ok = t.client.call("voiceCall.sendCommand", { text: "still works" });
    await t.time.pass(10);
    await ok;
    expect(t.ops.at(-1)).toEqual({
      op: "send",
      text: JSON.stringify({ type: "call.command", text: "still works" }),
    });
  });

  it("rejects malformed session.started on resume and records error frame reasons while keeping 4408/4410 resumable", async () => {
    const t = await connected();
    t.frame({ type: "call.identity", router_call: true });
    await t.time.pass(10);

    // An error frame followed by a recoverable 4410 close still enters reconnecting.
    t.frame({ type: "error", code: "slow_reader", message: "reader lagged" });
    t.socket({ kind: "closed", code: 4410, reason: "slow_reader" });
    await t.time.pass(100);
    expect(t.call()?.phase).toBe("reconnecting");

    const waiting = expect(
      t.client.call("voiceCall.sendCommand", { text: "queued during resume" })
    ).rejects.toMatchObject({ code: "unavailable" });
    await t.time.pass(500);
    t.socket({ kind: "open" });
    const sentBefore = t.ops.filter((o) => o.op === "send").length;
    // Wrong audio_format on resume must fail the call without flushing waiting commands.
    t.frame({
      type: "session.started",
      call_id: "vc_1",
      resumed: true,
      audio_format: "opus_48k",
      resume_token: "tok_bad",
    });
    await t.time.pass(100);
    await waiting;
    expect(t.call()).toMatchObject({
      phase: "idle",
      lastEnd: { phase: "connected", reason: "connection_lost" },
    });
    expect(t.ops.filter((o) => o.op === "send").length).toBe(sentBefore);
  });

  it("backfills call.local_device when local_device_id becomes ready after session.started", async () => {
    const t = await connected();
    const opsBefore = t.ops.length;
    await t.client.call("chat.clientDevices", { devices: { wsp_1: "dev_late_1" } });
    await t.time.pass(10);
    const after = t.ops.slice(opsBefore).filter((o) => o.op === "send");
    expect(after).toEqual([
      {
        op: "send",
        text: JSON.stringify({
          type: "call.local_device",
          local_device_id: "dev_late_1",
        }),
      },
    ]);
    // Duplicate update with the same device id does not resend.
    const sentAfter = t.ops.length;
    await t.client.call("chat.clientDevices", { devices: { wsp_1: "dev_late_1" } });
    await t.time.pass(10);
    expect(t.ops.slice(sentAfter)).toEqual([]);
  });

  it("preserves closeReason billing_unavailable over an earlier error frame with numeric code", async () => {
    const t = await connected();
    t.frame({ type: "error", code: 4502, message: "Not enough credits" });
    t.socket({ kind: "closed", code: 4503, reason: "billing_unavailable" });
    await t.time.pass(50);
    expect(t.call()).toMatchObject({
      phase: "idle",
      lastEnd: { phase: "connected", reason: "billing_unavailable" },
    });
  });
});
