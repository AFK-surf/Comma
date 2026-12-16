import { EventEmitter } from "node:events";
import { readFileSync } from "node:fs";
import { afterEach, expect, it, vi } from "vitest";
import type { QuickCuaCommand } from "../../quick-chat-host/messages";
import { LiveControlClient, liveControlUrl } from "../live-control-client";
import { ManualMainClock } from "../test-clock";

const fixture = new URL(
  "../../../../../../systems/station/test/fixtures/live-control-v1.json",
  import.meta.url
);
const { client, server } = JSON.parse(readFileSync(fixture, "utf8"));
const workspace = "example";
const sessions_url = "wss://example.com/v1/agent-groups/example/voice/sessions";
const key = "salix_vk_example";
const created = { key, key_id: "key-1", sessions_url };
const device = client.start.device_id;

class Socket extends EventEmitter {
  static OPEN = 1;
  readyState = Socket.OPEN;
  sent: unknown[] = [];
  close = vi.fn();
  constructor(...args: unknown[]) {
    super();
    connected(this, ...args);
  }
  send(data: string) {
    this.sent.push(JSON.parse(data));
  }
  receive(frame: object) {
    this.emit("message", Buffer.from(JSON.stringify(frame)), false);
  }
}
const connected = vi.fn<(socket: Socket, ...args: unknown[]) => void>();
vi.mock("ws", () => ({
  get WebSocket() {
    return Socket;
  },
}));
const log = vi.hoisted(() => vi.fn());
vi.mock("electron-log/main", () => ({ default: { warn: log, error: log, info: log } }));

afterEach(() => {
  vi.unstubAllEnvs();
  expect(JSON.stringify(log.mock.calls)).not.toContain("salix_vk_");
});

function setup(
  options: Partial<ConstructorParameters<typeof LiveControlClient>[0]> = {},
  checkVoice = true
) {
  const clock = new ManualMainClock();
  const told: QuickCuaCommand[] = [];
  const call = vi.fn(
    async (method: string, _params: object): Promise<unknown> =>
      method === "voice.createKey" ? created : null
  );
  const canVoice = vi.fn(() => true);
  const deviceId = vi.fn<() => string | undefined>(() => device);
  const live = new LiveControlClient({
    clock,
    call,
    workspace: () => workspace,
    ...(checkVoice ? { canVoice } : {}),
    deviceId,
    tell: (command) => told.push(command),
    ...options,
  });
  const advance = (ms: number) => clock.advanceTo(clock.now() + ms);
  const submit = () =>
    live.submit(client.command.command_id, client.command.text, workspace, "Example");
  const status = () => told.filter((m) => m.type === "cuaStatus").at(-1);
  async function connectedSocket() {
    await advance(0);
    const socket = connected.mock.calls.at(-1)![0];
    socket.emit("open");
    return socket;
  }
  async function open() {
    live.listen(7, workspace);
    return connectedSocket();
  }
  return {
    live,
    clock,
    call,
    told,
    canVoice,
    deviceId,
    advance,
    submit,
    status,
    open,
    connectedSocket,
  };
}

it("logs session timing and outcomes without commands, screen content or credentials", async () => {
  log.mockClear();
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  const metrics = {
    step: 1,
    model: "gpt-6.1-terra",
    coord_space: "normalized_1000",
    fallback: true,
    speculated: true,
    frame_source: "prefetch",
    observe_ms: 0,
    ttft_ms: 3,
    model_ms: 9,
    act_ms: 21,
    elapsed_ms: 32,
  };
  socket.receive({
    ...server.step,
    ...metrics,
    action: { type: "type", text: "private-input", url: "https://example.com" },
    receipt: {
      outcome: "posted",
      elapsed_ms: 7,
      reason: "private-receipt",
      next_frame: { jpeg_base64: "private-screen" },
    },
  });
  socket.receive(server.say);
  socket.receive(server.done);
  t.submit();
  socket.receive(server.handoff);
  t.submit();
  const next = await t.connectedSocket();
  next.receive(server.started);
  next.receive(server.error);
  next.receive({ type: "error", code: key });
  next.emit("error", new Error(sessions_url));

  const lines = log.mock.calls.map(([line]) => String(line));
  expect(lines.map((line) => line.split(" ")[0])).toEqual([
    "live_control.started",
    "live_control.step",
    "live_control.done",
    "live_control.handoff",
    "live_control.started",
    "live_control.error",
    "live_control.error",
    "live_control.error",
  ]);
  const records = lines.map((line) => JSON.parse(line.slice(line.indexOf(" ") + 1)));
  for (const record of records)
    expect(record.session_id).toBe(server.started.session_id);
  expect(records[1]).toMatchObject({
    ...metrics,
    action_type: "type",
    outcome: "posted",
    mac_act_ms: 7,
    reason: "other",
  });
  expect(records[2].steps).toBe(1);
  expect(records[5].code).toBe("permission_denied");
  expect(records[6].code).toBe("other");
  expect(records[7].code).toBe("transport_error");
  expect(JSON.stringify(log.mock.calls)).not.toMatch(
    /private-|Finished|Review Example|Click Example|example\.com|salix_vk_/
  );
});

it("omits unsafe session IDs and logs local steps without a receipt", async () => {
  log.mockClear();
  const t = setup();
  const socket = await t.open();
  socket.receive({ ...server.started, session_id: key });
  t.submit();
  for (const type of ["wait", "zoom"]) {
    socket.receive({ ...server.step, action: { type }, receipt: null, act_ms: null });
    const line = String(log.mock.calls.at(-1)?.[0]);
    expect(line).toContain(`"action_type":"${type}"`);
    expect(line).toContain('"act_ms":null');
    expect(line).not.toMatch(/mac_act_ms|outcome|reason/);
  }
  expect(JSON.stringify(log.mock.calls)).not.toMatch(/session_id|salix_vk_/);
  t.live.close();
});

it("closes the socket and revokes the key if the logger throws during disconnect", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  log.mockImplementationOnce(() => {
    throw new Error("Log unavailable");
  });
  socket.emit("error", new Error("Disconnected"));
  expect(socket.close).toHaveBeenCalledOnce();
  expect(t.call).toHaveBeenLastCalledWith("voice.deleteKey", {
    workspace,
    key: created.key_id,
  });
  expect(t.clock.nextDue()).toBeUndefined();
});

it("only derives a sibling socket for a voice session URL", () => {
  expect(liveControlUrl(sessions_url)?.href).toBe(
    "wss://example.com/v1/agent-groups/example/live-control/sessions"
  );
  for (const host of ["localhost", "127.0.0.1", "[::1]"]) {
    const base = `ws://${host}:8080/v1/agent-groups/example`;
    expect(liveControlUrl(base + "/voice/sessions")?.href).toBe(
      base + "/live-control/sessions"
    );
  }
  for (const url of [
    "invalid",
    "wss://example.com/voice/sessions",
    "wss://example.com/v1/agent-groups//voice/sessions",
    sessions_url.replace("wss:", "https:"),
    sessions_url.replace("wss:", "ws:"),
    sessions_url.replace("//", "//example@"),
    sessions_url.replace("//", "//:example@"),
    sessions_url + "/other",
    sessions_url + "#example",
    sessions_url + "?example",
  ])
    expect(liveControlUrl(url)).toBeNull();
});

it("prefetches only for an idle, connected listening without a UI result", async () => {
  const t = setup();
  const socket = await t.open();
  t.live.warm(workspace);
  expect(socket.sent).toHaveLength(1);
  socket.receive(server.started);
  const count = t.told.length;
  t.live.warm(workspace);
  expect(socket.sent.at(-1)).toEqual({ type: "frame.prefetch" });
  expect(t.told).toHaveLength(count);
  t.submit();
  t.live.warm(workspace);
  expect(socket.sent.at(-1)).toEqual(client.command);
  socket.receive(server.done);
  t.live.dismiss();
  t.live.warm(workspace);
  expect(socket.sent).toHaveLength(3);
  t.live.close();
});

it("sends live words only over the idle socket and logs only the speculation flag", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.live.warm(workspace, "private-draft");
  expect(socket.sent.at(-1)).toEqual({
    type: "frame.prefetch",
    draft: "private-draft",
  });
  t.submit();
  t.live.warm(workspace, "private-draft");
  expect(socket.sent.at(-1)).toEqual(client.command);
  socket.receive({ ...server.step, speculated: "private-draft" });
  expect(JSON.stringify([log.mock.calls, t.told])).not.toContain("private-draft");
  t.live.close();
});

it("replaces pending and running commands and still stops on an old unknown outcome", async () => {
  const t = setup();
  const socket = await t.open();
  t.submit();
  t.live.submit("c2", "Open Notes", workspace);
  socket.receive(server.started);
  expect(socket.sent.slice(1)).toEqual([
    { type: "user.command", command_id: "c2", text: "Open Notes" },
  ]);
  expect(t.told).toContainEqual(
    expect.objectContaining({ requestId: "c1", ok: false })
  );
  socket.receive({ ...server.step, command_id: "c2" });
  socket.receive({ ...server.say, command_id: "c2" });
  t.live.submit("c3", "Open Mail", workspace);
  expect(socket.sent.at(-1)).toMatchObject({ type: "user.command", command_id: "c3" });
  for (const frame of [server.step, server.say, server.done, server.error])
    socket.receive({ ...frame, command_id: "c2" });
  expect(t.status()).toMatchObject({ running: 1, steps: [] });
  socket.receive({ ...server.step, command_id: "c2", receipt: { outcome: "unknown" } });
  expect(socket.close).toHaveBeenCalledOnce();
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [{ state: "failed", text: expect.stringMatching(/unknown/) }],
  });
});

it("cancels just the current command and accepts another on the same socket", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  t.live.cancel("other");
  expect(socket.sent.at(-1)).toEqual(client.command);
  t.live.cancel(workspace);
  expect(socket.sent.at(-1)).toEqual({ type: "user.cancel" });
  expect(t.status()?.running).toBe(0);
  t.live.submit("c2", "Open Mail", workspace);
  socket.receive(server.idle);
  expect(t.status()).toMatchObject({ running: 1, steps: [] });
  expect(socket.sent.at(-1)).toMatchObject({ type: "user.command", command_id: "c2" });
  expect(socket.close).not.toHaveBeenCalled();
  t.live.close();
});

it("reports an unknown receipt even after cancel cleared the command", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  t.live.cancel(workspace);
  socket.receive({ ...server.step, command_id: "c1", receipt: { outcome: "unknown" } });
  expect(socket.close).toHaveBeenCalledOnce();
  expect(t.status()?.steps.at(-1)).toEqual({
    state: "failed",
    text: expect.stringMatching(/unknown/),
  });
});

it("bounds trimmed drafts by UTF-8 bytes", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  const draft = "字".repeat(1365) + "a";
  t.live.warm(workspace, "  " + draft + " ");
  expect(socket.sent.at(-1)).toEqual({ type: "frame.prefetch", draft });
  t.live.warm(workspace, draft + "x");
  expect(socket.sent.at(-1)).toEqual({ type: "frame.prefetch" });
  t.live.close();
});

it("does not append a stop when the terminal event won the race", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  socket.receive(server.done);
  const done = t.status();
  t.live.cancel(workspace);
  expect(t.status()).toBe(done);
  t.live.close();
});

it("reconnects on a pause and lets session.start prefetch the frame", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  socket.emit("close");
  const count = t.told.length;
  t.live.warm(workspace);
  await t.advance(0);
  const next = connected.mock.calls.at(-1)![0];
  expect(next).not.toBe(socket);
  next.emit("open");
  next.receive(server.started);
  expect(next.sent).toEqual([expect.objectContaining({ type: "session.start" })]);
  expect(t.told).toHaveLength(count);
  t.live.close();
});

it("warms up, sends one command after started, and keeps it running across the initial idle", async () => {
  vi.stubEnv("COMMA_LIVE_CONTROL_MODEL", client.start.model_override);
  const t = setup();
  const socket = await t.open();
  expect(t.call).toHaveBeenCalledWith("voice.createKey", {
    workspace,
    name: "Live Control",
    expiresAt: t.clock.now() / 1000 + 900,
  });
  expect(connected).toHaveBeenCalledWith(
    socket,
    liveControlUrl(sessions_url),
    "comma.cua.v1",
    expect.objectContaining({
      headers: { Authorization: `Bearer ${key}` },
    })
  );
  t.submit();
  expect(socket.sent).toEqual([client.start]);
  socket.receive(server.started);
  socket.receive(server.idle);
  expect(t.told).toContainEqual({ type: "result", requestId: "c1", ok: true });
  expect(t.status()).toMatchObject({ epoch: 7, running: 1 });
  socket.receive(server.observing);
  socket.receive(server.acting);
  socket.receive(server.step);
  expect(t.status()).toMatchObject({
    running: 1,
    steps: [{ text: "Click", state: "working" }],
  });
  await t.advance(20_000);
  expect(socket.sent).toEqual([client.start, client.command, client.ping]);
  socket.receive(server.pong);
  socket.receive({ ...server.say, text: "Finishing" });
  expect(t.status()?.steps.at(-1)).toEqual({ text: "Finishing", state: "working" });
  socket.receive({ ...server.done, command_id: "other" });
  socket.receive({ ...server.handoff, command_id: "other" });
  socket.receive({ type: "done", say: "Missing command id" });
  socket.receive(server.idle);
  expect(t.status()?.running).toBe(1);
  socket.receive(server.done);
  socket.receive(server.idle);
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [
      { text: "Click", state: "past" },
      { text: "Finished", state: "done" },
    ],
  });
  t.live.dismiss();
  await t.advance(14_999);
  expect(socket.close).not.toHaveBeenCalled();
  await t.advance(1);
  expect(socket.close).toHaveBeenCalledOnce();
  expect(t.clock.nextDue()).toBeUndefined();
  expect(t.call).toHaveBeenLastCalledWith("voice.deleteKey", {
    workspace,
    key: created.key_id,
  });
});

it("bounds the history and keeps typed content, keys, URLs, and command echoes out of bubbles", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  for (const action of [
    { type: "click" },
    { type: "double_click" },
    { type: "right_click" },
    { type: "type", text: key },
    { type: "key", key: "cmd+k" },
    { type: "open_url", url: "https://example.com" },
    { type: "open_app", name: "Spotify" },
    { type: "zoom" },
    { type: "wait" },
  ])
    socket.receive({ ...server.step, action });
  expect(t.status()?.steps.map((s) => s.text)).toEqual([
    "Type",
    "Key",
    "Open URL",
    "Open Spotify",
    "Zoom",
    "Wait",
  ]);
  socket.receive({ ...server.done, say: client.command.text });
  expect(t.status()?.steps.at(-1)).toEqual({ state: "done", text: "Done" });
  expect(t.status()?.steps).toHaveLength(6);
  t.live.submit("c2", "Another command", workspace);
  socket.receive({ ...server.say, text: key });
  expect(JSON.stringify(t.told)).not.toMatch(
    /salix_vk_|cmd\+k|example\.com|Click Example/
  );
  t.live.close();
});

it.each([
  [server.done, "done", /Finished/],
  [{ ...server.idle, state: "paused_user_takeover" }, "stopped", /took control/],
  [{ ...server.idle, state: "stopped" }, "stopped", /Stopped/],
  [{ ...server.step, receipt: { outcome: "unknown" } }, "failed", /unknown/],
] as const)("settles the current command on %j", async (frame, state, message) => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  socket.receive(frame);
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [{ state, text: expect.stringMatching(message) }],
  });
  expect(socket.sent).toHaveLength(2);
  t.live.shutDown();
});

it("stops only the selected workspace and ignores stale replies and close events", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  await t.live.stop("other");
  expect(t.status()?.running).toBe(1);
  await t.live.stop(workspace);
  expect(socket.sent.at(-1)).toEqual(client.stop);
  expect(t.status()?.running).toBe(0);
  expect(socket.close).toHaveBeenCalledOnce();
  const next = await t.open();
  next.receive(server.started);
  t.live.submit("c2", "Another command", workspace);
  socket.receive(server.say);
  socket.emit("close");
  expect(t.status()?.running).toBe(1);
  next.emit("error", new Error(key));
  expect(t.status()?.steps.at(-1)?.text).toMatch(/unknown/);
  expect(JSON.stringify(t.told)).not.toContain("salix_vk_");
  expect(t.call.mock.calls.map(([name]) => name)).toEqual([
    "voice.createKey",
    "voice.deleteKey",
    "voice.createKey",
    "voice.deleteKey",
  ]);
});

it("revokes a late key without connecting after session replacement", async () => {
  const t = setup();
  t.live.listen(1, workspace);
  t.live.sessionEnded();
  await t.advance(0);
  expect(connected).not.toHaveBeenCalled();
  expect(t.call).toHaveBeenLastCalledWith("voice.deleteKey", {
    workspace,
    key: created.key_id,
  });
});

it("rejects an unavailable device and expires a pending command without replay", async () => {
  const t = setup();
  t.canVoice.mockReturnValue(false);
  t.live.listen(1, workspace);
  t.submit();
  expect(t.told.at(-1)).toMatchObject({ ok: false });
  t.canVoice.mockReturnValue(true);
  t.deviceId.mockReturnValue(undefined);
  t.submit();
  expect(t.call).not.toHaveBeenCalled();
  t.deviceId.mockReturnValue(device);
  const socket = await t.open();
  t.submit();
  await t.advance(10_000);
  socket.receive(server.started);
  expect(t.told).toContainEqual(
    expect.objectContaining({ requestId: "c1", ok: false })
  );
  expect(socket.sent).toHaveLength(1);
  expect(socket.close).toHaveBeenCalledOnce();
  expect(t.clock.nextDue()).toBeUndefined();
});

it("keeps the session after a recoverable error and closes quietly on handoff", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  socket.receive(server.error);
  socket.receive(server.idle);
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [{ state: "failed", text: expect.stringMatching(/permissions/) }],
  });
  t.live.submit("c2", "Another command", workspace);
  expect(socket.sent.at(-1)).toMatchObject({ type: "user.command", command_id: "c2" });
  socket.receive({ ...server.handoff, command_id: "c2" });
  expect(socket.close).toHaveBeenCalledOnce();
  expect(socket.sent.at(-1)).toMatchObject({ type: "user.command" });
  expect(t.call).toHaveBeenCalledWith("voice.deleteKey", {
    workspace,
    key: created.key_id,
  });
  const count = t.told.length;
  socket.emit("close", 1000, "");
  socket.receive({ ...server.idle, state: "stopped" });
  expect(t.told).toHaveLength(count);
  expect(JSON.stringify(t.told)).not.toContain("Connection interrupted");
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [{ state: "done", text: "Handed off: Review Example" }],
  });
});

it("preserves a rejected replacement when the previous command finishes handoff", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  t.live.submit("c2", "Next", workspace);
  socket.receive({ type: "error", code: "step_failed", command_id: "c2" });
  const count = t.told.length;
  socket.receive(server.handoff);
  socket.emit("close", 1000, "");
  expect(t.told).toHaveLength(count);
  expect(t.status()?.steps.at(-1)).toEqual({
    text: "The step failed.",
    state: "failed",
  });
});

it("reports secure input once and drops late errors from that socket", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  socket.receive({ ...server.idle, state: "paused_secure_input" });
  const count = t.told.length;
  socket.receive({ ...server.error, code: "secure_input" });
  expect(t.told).toHaveLength(count);
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [{ state: "stopped", text: "Paused for secure input." }],
  });
  expect(socket.close).toHaveBeenCalledOnce();
});

it("keeps active steps but clears stale bubbles on a new listening even offline", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  socket.receive(server.step);
  t.live.listen(8, workspace);
  expect(t.status()).toMatchObject({
    epoch: 8,
    running: 1,
    steps: [{ text: "Click" }],
  });
  socket.receive(server.done);
  t.live.dismiss();
  t.deviceId.mockReturnValue(undefined);
  t.live.listen(9, workspace);
  expect(t.status()).toMatchObject({ epoch: 9, running: 0, steps: [] });
  t.live.close();
});

it("redacts free text on steps, feedback and handoff without carrying typed text into a later command", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  for (const name of [undefined, "  "]) {
    socket.receive({ ...server.step, action: { type: "open_app", name } });
    expect(t.status()?.steps.at(-1)?.text).toBe("Open app");
  }
  socket.receive({ ...server.step, action: { type: "type", text: "Example   note" } });
  socket.receive({
    ...server.step,
    action: { type: "open_app", name: "example NOTE" },
  });
  expect(t.status()?.steps.at(-1)?.text).toBe("Open app");
  for (const text of [
    "SALIX_VK_example",
    "salix_CONN_example",
    "EXAMPLE\nnote",
    "Clic…",
  ]) {
    socket.receive({ ...server.say, text });
    expect(t.status()?.steps.at(-1)?.text).toBe("Working");
  }
  socket.receive({
    ...server.say,
    text: "  See\nHTTPS://example:demo@example.com/path?demo#page   Wss://example.com/path",
  });
  expect(t.status()?.steps.at(-1)?.text).toBe("See [link] [link]");
  socket.receive({ ...server.handoff, summary: "EXAMPLE note" });
  expect(JSON.stringify(t.told)).not.toMatch(
    /salix_|example\s+note|example\.com|demo|Clic…/i
  );
  t.live.submit("c2", "Next command", workspace);
  const next = await t.connectedSocket();
  expect(next).not.toBe(socket);
  next.receive(server.started);
  expect(next.sent.at(-1)).toMatchObject({ type: "user.command", command_id: "c2" });
  next.receive({ ...server.done, command_id: "c2", say: "Example note" });
  expect(t.status()?.steps.at(-1)?.text).toBe("Example note");
  t.live.close();
});

it("revokes an in-flight key on workspace change or stop without affecting the new workspace", async () => {
  let active = workspace;
  const t = setup({ workspace: () => active });
  t.call
    .mockResolvedValueOnce(created)
    .mockResolvedValueOnce({ ...created, key_id: "key-2" });
  t.live.listen(1, workspace);
  active = "other";
  t.live.listen(2, active);
  await t.live.stop(active);
  await t.advance(0);
  expect(connected).not.toHaveBeenCalled();
  const deletions = t.call.mock.calls.filter(
    ([method]) => method === "voice.deleteKey"
  );
  expect(deletions).toEqual([
    ["voice.deleteKey", { workspace, key: "key-1" }],
    ["voice.deleteKey", { workspace: active, key: "key-2" }],
  ]);
});

it("releases a half-open connection at the first missed pong without resending the command", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  await t.advance(20_000);
  socket.receive(server.pong);
  await t.advance(20_000);
  expect(socket.close).not.toHaveBeenCalled();
  await t.advance(20_000);
  expect(socket.sent.slice(1)).toEqual([client.command, client.ping, client.ping]);
  expect(t.status()?.running).toBe(0);
  expect(t.status()?.steps.at(-1)?.text).toMatch(/unknown/);
  expect(socket.close).toHaveBeenCalledOnce();
  expect(t.clock.nextDue()).toBeUndefined();
});

it("delegates voice preemption and task opening without requiring a capability callback", async () => {
  const fallback = setup().live;
  const preemptVoiceCall = vi.spyOn(fallback, "preemptVoiceCall");
  const openTask = vi.spyOn(fallback, "openTask");
  const t = setup({ fallback }, false);
  const socket = await t.open();
  expect(socket.sent.at(0)).toMatchObject({ type: "session.start" });
  t.live.preemptVoiceCall(workspace);
  t.live.openTask("example-task");
  expect(preemptVoiceCall).toHaveBeenCalledWith(workspace);
  expect(openTask).toHaveBeenCalledWith("example-task");
  t.live.close();
});
