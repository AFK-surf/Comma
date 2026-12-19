import { EventEmitter } from "node:events";
import { readFileSync } from "node:fs";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { QuickCuaCommand } from "../../quick-chat-host/messages";
import {
  isLiveControlEnabled,
  LiveControlClient,
  liveControlUrl,
} from "../live-control-client";
import { localApps, type LocalApp } from "../quick-cua-local";
import { ManualMainClock } from "../test-clock";

const fixture = new URL(
  "../../../../../../systems/station/test/fixtures/live-control-v1.json",
  import.meta.url
);
const { client, server, step_log } = JSON.parse(readFileSync(fixture, "utf8"));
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
  send(data: string | Buffer) {
    this.sent.push(Buffer.isBuffer(data) ? data : JSON.parse(data));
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
    audio: false,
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

it("logs only the shared step fields for the active command", async () => {
  log.mockClear();
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.live.warm(workspace, client.prefetch.draft);
  expect(socket.sent.at(-1)).toEqual(client.prefetch);
  t.submit();
  socket.receive({ ...server.step, steps: 9 });
  socket.receive(server.say);
  expect(t.status()?.steps.at(-1)?.text).toBe(server.say.text);
  t.live.cancel(workspace);
  expect(socket.sent.at(-1)).toEqual(client.cancel);
  socket.receive(server.step);
  t.live.submit("c2", "Next command", workspace);
  socket.receive(server.step);
  socket.receive({
    ...server.step,
    command_id: "c2",
    receipt: { ...server.step.receipt, outcome: "unknown", reason: "transport_error" },
  });
  const prefix = "live_control.step ";
  const steps = log.mock.calls
    .map(([line]) => String(line))
    .filter((line) => line.startsWith(prefix))
    .map((line) => JSON.parse(line.slice(prefix.length)));
  expect(steps).toEqual([
    step_log,
    { ...step_log, outcome: "unknown", reason: "transport_error" },
  ]);
  expect(socket.close).toHaveBeenCalledOnce();
});

it("logs session timing and outcomes without commands, screen content or credentials", async () => {
  log.mockClear();
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  const metrics = {
    step: 1,
    queue_ms: 0,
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
  expect(records[1]).toEqual({
    session_id: server.started.session_id,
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
    socket.receive({
      type: "step",
      step: 1,
      action: { type },
      receipt: null,
      act_ms: null,
      elapsed_ms: 50,
    });
    const line = String(log.mock.calls.at(-1)?.[0]);
    expect(line).toContain(`"action_type":"${type}"`);
    expect(line).toContain('"act_ms":null');
    expect(line).not.toMatch(/queue_ms|mac_act_ms|outcome|reason/);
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
  log.mockClear();
  for (const frame of [server.step, server.say, server.done, server.error])
    socket.receive({ ...frame, command_id: "c2" });
  expect(t.status()).toMatchObject({ running: 1, steps: [] });
  socket.receive({ ...server.step, command_id: "c2", receipt: { outcome: "unknown" } });
  expect(JSON.stringify(log.mock.calls)).not.toContain("live_control.step");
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
  expect(t.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toHaveLength(0);
  t.live.close();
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
    { type: "system" },
  ])
    socket.receive({ ...server.step, action });
  expect(t.status()?.steps.map((s) => s.text)).toEqual([
    "Key",
    "Open URL",
    "Open Spotify",
    "Zoom",
    "Wait",
    "System",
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
  const count = t.told.length;
  const stopping = t.live.stop(workspace);
  t.live.warm(workspace, "late");
  await stopping;
  await t.advance(0);
  expect(connected).toHaveBeenCalledOnce();
  expect(socket.sent.at(-1)).toEqual(client.stop);
  expect(t.told).toHaveLength(count);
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
  // Stop kept key-1 (15 minutes left) for the next listening; the lost socket after it revokes it.
  expect(t.call.mock.calls.map(([name]) => name)).toEqual([
    "voice.createKey",
    "voice.deleteKey",
  ]);
});

it("keeps a key with more than a minute left across stop and revokes it near expiry", async () => {
  const minted = [created, { ...created, key: "salix_vk_fresh", key_id: "key-2" }];
  const t = setup();
  t.call.mockImplementation(async (method) =>
    method === "voice.createKey" ? minted.shift() : null
  );
  const first = await t.open();
  first.receive(server.started);
  await t.live.stop(workspace);
  expect(first.sent.at(-1)).toEqual(client.stop);
  expect(first.close).toHaveBeenCalledOnce();
  expect(t.call.mock.calls.map(([m]) => m)).toEqual(["voice.createKey"]);

  // The next listening opens at once with the same key.
  await t.advance(60_000);
  const second = await t.open();
  expect(connected.mock.calls.at(-1)?.[3]).toMatchObject({
    headers: { Authorization: `Bearer ${created.key}` },
  });
  expect(t.call.mock.calls.map(([m]) => m)).toEqual(["voice.createKey"]);
  second.receive(server.started);

  // A minute or less left: stop revokes it, and the next listening mints a new one.
  await t.advance(780_000);
  await t.live.stop(workspace);
  expect(t.call.mock.calls).toEqual([
    ["voice.createKey", expect.objectContaining({ workspace })],
    ["voice.deleteKey", { workspace, key: "key-1" }],
  ]);
  const third = await t.open();
  expect(connected.mock.calls.at(-1)?.[3]).toMatchObject({
    headers: { Authorization: "Bearer salix_vk_fresh" },
  });
  third.receive(server.started);
  t.live.close();
});

it("revokes the key at stop when the focus left its workspace", async () => {
  let active = workspace;
  const t = setup({ workspace: () => active });
  const socket = await t.open();
  socket.receive(server.started);
  active = "other";
  await t.live.stop(workspace);
  expect(socket.close).toHaveBeenCalledOnce();
  expect(t.call).toHaveBeenLastCalledWith("voice.deleteKey", {
    workspace,
    key: created.key_id,
  });
});

it.each(["close", "sessionEnded", "shutDown"] as const)(
  "%s revokes a kept key",
  async (end) => {
    const t = setup();
    const first = await t.open();
    first.receive(server.started);
    await t.live.stop(workspace);
    expect(t.call.mock.calls.map(([m]) => m)).toEqual(["voice.createKey"]);
    t.live[end]();
    expect(t.call).toHaveBeenLastCalledWith("voice.deleteKey", {
      workspace,
      key: created.key_id,
    });
  }
);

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

it("reports an unavailable model and accepts the next command on the same socket", async () => {
  const t = setup();
  const socket = await t.open();
  socket.receive(server.started);
  t.submit();
  socket.receive({ ...server.error, code: "model_unavailable" });
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [{ state: "failed", text: "Live Control model is unavailable." }],
  });
  t.live.submit("c2", "Another command", workspace);
  expect(socket.sent.at(-1)).toMatchObject({ type: "user.command", command_id: "c2" });
  t.live.close();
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

it("buffers a draft warmed before session.started and flushes it once started", async () => {
  const t = setup();
  const socket = await t.open();
  t.live.warm(workspace, "  open settings  ");
  expect(socket.sent).toHaveLength(1);
  socket.receive(server.started);
  expect(socket.sent.at(-1)).toEqual({
    type: "frame.prefetch",
    draft: "open settings",
  });
  t.live.close();
});

it("clears a buffered pre-start draft on submit or dismiss before session.started", async () => {
  const t1 = setup();
  const s1 = await t1.open();
  t1.live.warm(workspace, "stale draft");
  t1.submit();
  s1.receive(server.started);
  expect(s1.sent.slice(1)).toEqual([client.command]);
  t1.live.close();

  const t2 = setup();
  const s2 = await t2.open();
  t2.live.warm(workspace, "stale draft");
  t2.live.dismiss();
  // Re-listen before session.started reuses the same socket without flushing the stale pre-dismiss draft.
  t2.live.listen(8, workspace);
  s2.receive(server.started);
  expect(s2.sent).toHaveLength(1);
  t2.live.close();
});

it("reuses a cached voiceKey across 15s idle dismiss and remints within 60s of expiry", async () => {
  const minted = [created, { ...created, key: "salix_vk_fresh", key_id: "key-2" }];
  const t = setup();
  t.call.mockImplementation(async (method) =>
    method === "voice.createKey" ? minted.shift() : null
  );
  const s1 = await t.open();
  s1.receive(server.started);
  t.live.dismiss();
  await t.advance(15_000);
  expect(s1.close).toHaveBeenCalledOnce();
  expect(t.call.mock.calls.map(([m]) => m)).toEqual(["voice.createKey"]);

  // Re-listening in the same workspace while > 60s remain reuses key-1 without createKey/deleteKey.
  await t.advance(824_000);
  const s2 = await t.open();
  expect(s2).not.toBe(s1);
  expect(connected.mock.calls.at(-1)?.[3]).toMatchObject({
    headers: { Authorization: `Bearer ${created.key}` },
  });
  expect(t.call.mock.calls.map(([m]) => m)).toEqual(["voice.createKey"]);
  s2.receive(server.started);
  t.live.dismiss();
  await t.advance(15_000);
  expect(s2.close).toHaveBeenCalledOnce();
  // At 15s dismiss with <= 60s left (total elapsed 854s >= 840s), key-1 is revoked immediately.
  expect(t.call.mock.calls).toEqual([
    ["voice.createKey", expect.objectContaining({ workspace })],
    ["voice.deleteKey", { workspace, key: "key-1" }],
  ]);

  // Next listen mints a fresh key-2.
  const s3 = await t.open();
  expect(connected.mock.calls.at(-1)?.[3]).toMatchObject({
    headers: { Authorization: "Bearer salix_vk_fresh" },
  });
  expect(t.call.mock.calls).toEqual([
    ["voice.createKey", expect.objectContaining({ workspace })],
    ["voice.deleteKey", { workspace, key: "key-1" }],
    ["voice.createKey", expect.objectContaining({ workspace })],
  ]);
  s3.receive(server.started);
  t.live.dismiss();
  await t.advance(15_000);
  // Key-2 kept at dismiss (> 60s left), then expires while idle (<= 60s left): next listen revokes & remints.
  expect(t.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toHaveLength(1);
  minted.push({ ...created, key: "salix_vk_third", key_id: "key-3" });
  await t.advance(825_000);
  const s4 = await t.open();
  expect(connected.mock.calls.at(-1)?.[3]).toMatchObject({
    headers: { Authorization: "Bearer salix_vk_third" },
  });
  expect(t.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toEqual([
    ["voice.deleteKey", { workspace, key: "key-1" }],
    ["voice.deleteKey", { workspace, key: "key-2" }],
  ]);
  s4.receive(server.started);
  t.live.close();
  expect(t.call).toHaveBeenLastCalledWith("voice.deleteKey", {
    workspace,
    key: "key-3",
  });
});

it("revokes cached or in-flight voiceKey immediately on workspaceChanged before next listen", async () => {
  // 1. After 15s idle dismiss, workspaceChanged() revokes cached key before any next listen().
  let active: string | undefined = workspace;
  const t1 = setup({ workspace: () => active });
  const s1 = await t1.open();
  s1.receive(server.started);
  t1.live.dismiss();
  await t1.advance(15_000);
  expect(t1.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toHaveLength(0);
  active = "other";
  t1.live.workspaceChanged();
  expect(t1.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toEqual([
    ["voice.deleteKey", { workspace, key: "key-1" }],
  ]);

  // 2. In-flight voice.createKey interrupted by workspaceChanged() is revoked on arrival without connecting.
  let resolveMint!: (v: unknown) => void;
  const mintPromise = new Promise((r) => {
    resolveMint = r;
  });
  active = workspace;
  const beforeConnects = connected.mock.calls.length;
  const t2 = setup({ workspace: () => active });
  t2.call.mockImplementation(async (method) =>
    method === "voice.createKey" ? mintPromise : null
  );
  t2.live.listen(1, workspace);
  active = "other";
  t2.live.workspaceChanged();
  resolveMint({ ...created, key_id: "key-inflight" });
  await t2.advance(0);
  expect(connected.mock.calls.length).toBe(beforeConnects);
  expect(t2.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toEqual([
    ["voice.deleteKey", { workspace, key: "key-inflight" }],
  ]);
  // Confirm #key was not installed: next listen in old workspace must mint anew.
  active = workspace;
  t2.call.mockImplementation(async (method) =>
    method === "voice.createKey" ? { ...created, key_id: "key-new" } : null
  );
  const s2 = await t2.open();
  expect(s2.sent.at(0)).toMatchObject({ type: "session.start" });
  expect(t2.call.mock.calls.filter(([m]) => m === "voice.createKey")).toHaveLength(2);
  t2.live.close();
});

it("revokes cached voiceKey on workspace switch, close, or pre-start auth/handshake failure", async () => {
  // 1. Workspace switch after 15s idle dismiss revokes old workspace key immediately.
  let active = workspace;
  const wsKeys = [created, { ...created, key_id: "key-ws2" }];
  const t1 = setup({ workspace: () => active });
  t1.call.mockImplementation(async (method) =>
    method === "voice.createKey" ? wsKeys.shift() : null
  );
  const s1 = await t1.open();
  s1.receive(server.started);
  t1.live.dismiss();
  await t1.advance(15_000);
  active = "other";
  t1.live.listen(8, active);
  await t1.advance(0);
  expect(t1.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toEqual([
    ["voice.deleteKey", { workspace, key: "key-1" }],
  ]);
  t1.live.sessionEnded();
  expect(t1.call).toHaveBeenLastCalledWith("voice.deleteKey", {
    workspace: active,
    key: "key-ws2",
  });

  // 2. Pre-start 4401 / 4403 / handshake error clears & revokes cached key so next listen mints fresh.
  for (const trigger of [
    (s: Socket) => s.emit("close", 4401),
    (s: Socket) => s.emit("close", 4403),
    (s: Socket) => s.emit("error", new Error("handshake failed")),
  ]) {
    const retryKeys = [
      created,
      { ...created, key: "salix_vk_retry", key_id: "key-retry" },
    ];
    const t2 = setup();
    t2.call.mockImplementation(async (method) =>
      method === "voice.createKey" ? retryKeys.shift() : null
    );
    const a = await t2.open();
    a.receive(server.started);
    t2.live.dismiss();
    await t2.advance(15_000);

    // Reopen reuses cached key, then server rejects before session.started.
    t2.live.listen(8, workspace);
    await t2.advance(0);
    const b = connected.mock.calls.at(-1)![0];
    trigger(b);
    expect(t2.call.mock.calls.filter(([m]) => m === "voice.deleteKey")).toEqual([
      ["voice.deleteKey", { workspace, key: "key-1" }],
    ]);

    // Next listen mints a fresh key instead of looping on the rejected one.
    const c = await t2.open();
    expect(connected.mock.calls.at(-1)?.[3]).toMatchObject({
      headers: { Authorization: "Bearer salix_vk_retry" },
    });
    c.receive(server.started);
    t2.live.shutDown();
    expect(t2.call).toHaveBeenLastCalledWith("voice.deleteKey", {
      workspace,
      key: "key-retry",
    });
  }
});

it("uses the channel default unless the operator selects 1 or 0", () => {
  for (const flavor of ["staging", "prod", "dev"] as const) {
    for (const value of [undefined, "other", "0", "1"]) {
      vi.stubEnv("COMMA_LIVE_CONTROL", value);
      expect(isLiveControlEnabled(flavor)).toBe(
        value === "1" || (value !== "0" && flavor === "staging")
      );
    }
  }
});

function localActions() {
  const run = vi.fn(async () => {});
  const local = localApps({
    dirs: [],
    extra: ["/Applications/Safari.app"],
    stat: async () => ({ isDirectory: () => true }),
    run,
  });
  return { local, run };
}

it.each(["open Safari", "open https://example.org/page", "mute"])(
  "executes %s locally before the socket is ready",
  async (words) => {
    const { local, run } = localActions();
    const t = setup({ local });
    const socket = await t.open();
    t.live.submit("local", words, workspace);
    await t.advance(0);
    expect(run).toHaveBeenCalledOnce();
    expect(t.told).toContainEqual({ type: "result", requestId: "local", ok: true });
    expect(t.status()?.steps.map((s) => s.state)).toEqual(["past", "done"]);
    socket.receive(server.started);
    expect(socket.sent).toHaveLength(1);
    expect(t.call.mock.calls.map(([method]) => method)).toEqual(["voice.createKey"]);
    t.live.close();
  }
);

it("keeps connected clauses remote and cancels the remote before an independent local action", async () => {
  const { local } = localActions();
  const t = setup({ local });
  const socket = await t.open();
  socket.receive(server.started);
  t.live.submit("remote", "open Safari and click Settings", workspace);
  await t.advance(0);
  t.live.submit("next", "然后打开 Safari", workspace);
  expect(socket.sent.slice(1)).toMatchObject([
    { type: "user.command", command_id: "remote" },
    { type: "user.command", command_id: "next" },
  ]);
  const open = vi.spyOn(local, "open").mockImplementation(async () => {
    expect(socket.sent.at(-1)).toEqual({ type: "user.cancel" });
  });
  t.live.submit("independent", "open Safari", workspace);
  await t.advance(0);
  expect(open).toHaveBeenCalledOnce();
  expect(socket.sent).toHaveLength(4);
  t.live.close();
});

it("sends a slow lookup remotely at 250 ms and ignores its late match", async () => {
  const match = Promise.withResolvers<LocalApp | null>();
  const local = { match: () => match.promise, open: vi.fn(async () => {}) };
  const t = setup({ local });
  const socket = await t.open();
  socket.receive(server.started);
  t.live.submit("slow", "open Safari", workspace);
  await t.advance(249);
  expect(socket.sent).toHaveLength(1);
  await t.advance(1);
  expect(socket.sent.at(-1)).toMatchObject({
    type: "user.command",
    command_id: "slow",
  });
  match.resolve({ name: "Safari", path: "/Applications/Safari.app" });
  await t.advance(0);
  expect(local.open).not.toHaveBeenCalled();
  t.live.close();
});

it.each(["stop", "move", "dismiss", "replace"] as const)(
  "discards a lookup after %s",
  async (action) => {
    const match = Promise.withResolvers<LocalApp | null>();
    const local = {
      match: vi.fn().mockReturnValueOnce(match.promise).mockResolvedValue(null),
      open: vi.fn(),
    };
    let active = workspace;
    const t = setup({ local, workspace: () => active });
    const socket = await t.open();
    socket.receive(server.started);
    t.live.submit("old", "open Safari", workspace);
    if (action === "stop") await t.live.stop();
    if (action === "move") {
      active = "other";
      t.live.workspaceChanged();
    }
    if (action === "dismiss") t.live.dismiss();
    if (action === "replace") t.live.submit("new", "click Settings", workspace);
    match.resolve({ name: "Safari", path: "/Applications/Safari.app" });
    await t.advance(0);
    expect(local.open).not.toHaveBeenCalled();
    expect(socket.sent).not.toContainEqual(
      expect.objectContaining({ command_id: "old" })
    );
    t.live.close();
  }
);

it.each(["stop", "move"])("ignores a late open completion after %s", async (action) => {
  const opened = Promise.withResolvers<void>();
  let active = workspace;
  const { local } = localActions();
  local.open = () => opened.promise;
  const t = setup({ local, workspace: () => active });
  await t.open();
  t.live.submit("app", "open Safari", workspace);
  await t.advance(0);
  expect(t.status()).toMatchObject({ running: 1, steps: [{ state: "working" }] });
  if (action === "stop") await t.live.stop();
  else {
    active = "other";
    t.live.workspaceChanged();
  }
  const before = t.told.length;
  opened.resolve();
  await t.advance(0);
  expect(t.told.length).toBe(before);
  t.live.close();
});

it("reports a local open failure with no remote device or connection", async () => {
  const { local, run } = localActions();
  run.mockRejectedValueOnce(new Error("launch failed"));
  const t = setup({ local, deviceId: () => undefined });
  t.live.listen(1, workspace);
  t.live.submit("app", "open Safari", workspace);
  await t.advance(0);
  expect(t.status()).toMatchObject({
    running: 0,
    steps: [{ state: "past" }, { state: "failed" }],
  });
  t.live.submit("remote", "click Settings", workspace);
  await t.advance(0);
  expect(t.told).toContainEqual(
    expect.objectContaining({ requestId: "remote", ok: false })
  );
  expect(t.call).not.toHaveBeenCalled();
  t.live.close();
});

it("replaces a pending remote command locally without sending it on startup", async () => {
  const { local } = localActions();
  const t = setup({ local });
  const socket = await t.open();
  t.live.submit("old", "click Settings", workspace);
  await t.advance(0);
  t.live.submit("app", "open Safari", workspace);
  socket.receive(server.started);
  await t.advance(0);
  expect(t.told).toContainEqual({
    type: "result",
    requestId: "old",
    ok: false,
    message: "Stopped",
  });
  expect(t.status()?.steps.at(-1)?.state).toBe("done");
  expect(socket.sent).toHaveLength(1);
  expect(t.call.mock.calls.map(([method]) => method)).toEqual(["voice.createKey"]);
  t.live.close();
});

it.each(["prewarm failure", "socket loss", "stop"])(
  "shows only the local outcome on %s before session.started",
  async (event) => {
    const opened = Promise.withResolvers<void>();
    const { local } = localActions();
    local.open = () => opened.promise;
    const t = setup({ local });
    const socket = await t.open();
    t.live.submit("app", "open Safari", workspace);
    await t.advance(0);
    const count = t.told.length;
    if (event === "stop") await t.live.stop();
    else if (event === "socket loss") socket.emit("close");
    else socket.receive({ type: "error", code: "permission_denied" });
    opened.resolve();
    await t.advance(0);
    if (event === "stop") expect(t.told).toHaveLength(count);
    else expect(t.status()?.steps.map((step) => step.state)).toEqual(["past", "done"]);
    t.live.close();
  }
);

const keys = (t: ReturnType<typeof setup>) =>
  t.call.mock.calls.filter(([method]) => method === "voice.createKey").length;
const audioErrors = (t: ReturnType<typeof setup>) =>
  t.told.filter((m) => m.type === "cuaTranscriptError");

describe("with Quick CUA's microphone on the socket", () => {
  const pcm = Buffer.alloc(1_280, 7);
  const said = (t: ReturnType<typeof setup>, type: string, extra: object = {}) =>
    t.live.audio({ type, epoch: 7, ...extra }, workspace);
  const utter = (t: ReturnType<typeof setup>, commandId: string) => {
    said(t, "cuaAudioBegin", { commandId });
    said(t, "cuaAudioChunk", { pcm: pcm.toString("base64") });
    said(t, "cuaAudioEnd", { commandId });
  };
  const start = { ...client.start, model_override: null };

  it("asks for audio and sends an utterance said before session.started in order once it starts", async () => {
    const t = setup({ audio: true });
    const socket = await t.open();
    utter(t, "u1");
    expect(socket.sent).toEqual([{ ...start, audio: { format: "pcm16_16k" } }]);
    socket.receive(server.started);
    expect(socket.sent.slice(1)).toEqual([
      { type: "audio.begin", command_id: "u1" },
      pcm,
      { type: "audio.end", command_id: "u1" },
    ]);
    utter(t, "u2");
    expect(socket.sent.at(-2)).toEqual(pcm);
    t.live.close();
  });

  it("runs only final words, hands every transcript to the helper, and logs none of them", async () => {
    log.mockClear();
    const t = setup({ audio: true });
    const socket = await t.open();
    socket.receive(server.started);
    said(t, "cuaAudioBegin", { commandId: "u1" });
    socket.receive({ type: "transcript.partial", command_id: "u1", text: "Click Ex" });
    socket.receive({ type: "transcript.error", command_id: "u1", code: "asr_failed" });
    utter(t, "u2");
    socket.receive({
      type: "transcript.final",
      command_id: "u2",
      text: "Click Example",
    });
    socket.receive({ ...server.step, command_id: "u2" });
    socket.receive({ ...server.done, command_id: "u2" });
    expect(t.told.filter((m) => m.type !== "cuaStatus")).toEqual([
      {
        type: "cuaTranscript",
        epoch: 7,
        commandId: "u1",
        text: "Click Ex",
        final: false,
      },
      { type: "cuaTranscriptError", epoch: 7, commandId: "u1", code: "asr_failed" },
      {
        type: "cuaTranscript",
        epoch: 7,
        commandId: "u2",
        text: "Click Example",
        final: true,
      },
      { type: "result", requestId: "u2", ok: true },
    ]);
    expect(t.status()?.steps.at(-1)?.state).toBe("done");
    // The server ran it: nothing is sent as a typed command.
    expect(
      socket.sent.some((frame) => (frame as { type?: string }).type === "user.command")
    ).toBe(false);
    expect(JSON.stringify(log.mock.calls)).not.toContain("Click Ex");
    t.live.close();
  });

  it.each(["audio_unavailable", "audio_limit"])(
    "starts the same socket without audio on %s and lets the helper transcribe",
    async (code) => {
      const t = setup({ audio: true });
      const socket = await t.open();
      utter(t, "u1");
      socket.receive({ type: "error", code, message: code });
      expect(socket.sent).toEqual([
        { ...start, audio: { format: "pcm16_16k" } },
        start,
      ]);
      expect(t.told).toContainEqual({ type: "listenCua", epoch: 7 });
      expect(t.live.liveAudio).toBe(false);
      socket.receive(server.started);
      utter(t, "u2");
      expect(socket.sent).toHaveLength(2);
      expect(socket.close).not.toHaveBeenCalled();
      expect(connected.mock.calls.at(-1)![0]).toBe(socket);
      t.live.close();
    }
  );

  it("cancels what was said when the overlay closes, and hears nothing after", async () => {
    const t = setup({ audio: true });
    const socket = await t.open();
    socket.receive(server.started);
    utter(t, "u1");
    t.live.dismiss();
    expect(socket.sent.at(-1)).toEqual({ type: "audio.cancel" });
    const sent = socket.sent.length;
    utter(t, "u2");
    expect(socket.sent).toHaveLength(sent);
    t.live.close();
  });

  it("gives up a start with more than 8 s of audio waiting, and opens nothing more for audio", async () => {
    const t = setup({ audio: true });
    const socket = await t.open();
    said(t, "cuaAudioBegin", { commandId: "u1" });
    for (let i = 0; i <= 204; i++)
      said(t, "cuaAudioChunk", { pcm: pcm.toString("base64") });
    expect(socket.close).toHaveBeenCalledOnce();
    expect(t.call).toHaveBeenCalledWith("voice.deleteKey", { workspace, key: "key-1" });
    said(t, "cuaAudioChunk", { pcm: pcm.toString("base64") });
    said(t, "cuaAudioEnd", { commandId: "u1" });
    said(t, "cuaAudioCancel", {});
    utter(t, "u2");
    await t.advance(0);
    expect(keys(t)).toBe(1);
    expect(connected.mock.calls.at(-1)![0]).toBe(socket);
    expect(audioErrors(t)).toEqual([
      {
        type: "cuaTranscriptError",
        epoch: 7,
        commandId: "u1",
        code: "audio_unavailable",
      },
      {
        type: "cuaTranscriptError",
        epoch: 7,
        commandId: "u2",
        code: "audio_unavailable",
      },
    ]);
    t.live.close();
  });

  it("opens nothing for audio after secure input paused the session, until the next listening", async () => {
    const t = setup({ audio: true });
    const socket = await t.open();
    socket.receive(server.started);
    socket.receive({ type: "status", state: "paused_secure_input" });
    expect(socket.close).toHaveBeenCalledOnce();
    utter(t, "u1");
    await t.advance(0);
    expect(keys(t)).toBe(1);
    expect(audioErrors(t)).toHaveLength(1);
    const next = await t.open();
    expect(next).not.toBe(socket);
    t.live.close();
  });

  it("without a device in the workspace, says no utterance was heard and asks no key", async () => {
    const t = setup({ audio: true });
    t.deviceId.mockReturnValue(undefined);
    t.live.listen(7, workspace);
    utter(t, "u1");
    await t.advance(0);
    expect(keys(t)).toBe(0);
    expect(audioErrors(t)).toHaveLength(1);
    t.live.close();
  });

  it("stops final words that come after the overlay closed", async () => {
    const t = setup({ audio: true });
    const socket = await t.open();
    socket.receive(server.started);
    utter(t, "u1");
    t.live.dismiss();
    const told = t.told.length;
    socket.receive({
      type: "transcript.final",
      command_id: "u1",
      text: "Click Example",
    });
    expect(socket.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "u1" });
    expect(t.told).toHaveLength(told);
    t.live.close();
  });

  it("sends audio said before session.started only from the device it was said on", async () => {
    const t = setup({ audio: true });
    const socket = await t.open();
    utter(t, "u1");
    t.deviceId.mockReturnValue("device-2");
    socket.receive(server.started);
    expect(socket.sent).toEqual([{ ...start, audio: { format: "pcm16_16k" } }]);
    expect(socket.close).toHaveBeenCalledOnce();
    t.live.close();
  });

  it("cancels active, sealed, and pre-start audio without running late finals or sending when idle", async () => {
    // 1. Idle cancel (no active/sealed audio and no command) sends nothing.
    const t = setup({ audio: true });
    const socket = await t.open();
    socket.receive(server.started);
    const idleSent = socket.sent.length;
    t.live.cancel(workspace);
    expect(socket.sent).toHaveLength(idleSent);

    // 2. Mid-utterance cancel clears utterance state and sends user.cancel without closing socket.
    said(t, "cuaAudioBegin", { commandId: "u1" });
    said(t, "cuaAudioChunk", { pcm: pcm.toString("base64") });
    t.live.cancel(workspace);
    expect(socket.sent.at(-1)).toEqual({ type: "user.cancel" });
    const sentAfterActiveCancel = socket.sent.length;
    said(t, "cuaAudioChunk", { pcm: pcm.toString("base64") });
    expect(socket.sent).toHaveLength(sentAfterActiveCancel);
    expect(socket.close).not.toHaveBeenCalled();

    // 3. Sealed utterance awaiting transcript.final sends user.cancel and drops a racing late final.
    utter(t, "u2");
    t.live.cancel(workspace);
    expect(socket.sent.at(-1)).toEqual({ type: "user.cancel" });
    expect(socket.close).not.toHaveBeenCalled();
    const toldBeforeLateFinal = t.told.length;
    socket.receive({
      type: "transcript.final",
      command_id: "u2",
      text: "Click Example",
    });
    expect(t.status()?.running).toBe(0);
    expect(t.told).toHaveLength(toldBeforeLateFinal);
    expect(t.told).not.toContainEqual({ type: "result", requestId: "u2", ok: true });
    t.live.close();

    // 4. Pre-start buffered audio is cleared on cancel() and never flushed on session.started.
    const t2 = setup({ audio: true });
    const s2 = await t2.open();
    utter(t2, "u3");
    t2.live.cancel(workspace);
    s2.receive(server.started);
    expect(s2.sent).toEqual([{ ...start, audio: { format: "pcm16_16k" } }]);
    expect(s2.close).not.toHaveBeenCalled();
    utter(t2, "u4");
    expect(s2.sent.slice(1)).toEqual([
      { type: "audio.begin", command_id: "u4" },
      pcm,
      { type: "audio.end", command_id: "u4" },
    ]);
    t2.live.close();

    // 5. Pre-start dismiss resets audioBytes so a reopened pre-start utterance does not overflow early.
    const tDismiss = setup({ audio: true });
    const sDismiss = await tDismiss.open();
    said(tDismiss, "cuaAudioBegin", { commandId: "u-pre" });
    for (let i = 0; i < 150; i++)
      said(tDismiss, "cuaAudioChunk", { pcm: pcm.toString("base64") });
    tDismiss.live.dismiss();
    tDismiss.live.listen(8, workspace);
    said(tDismiss, "cuaAudioBegin", { commandId: "u-next" });
    for (let i = 0; i < 150; i++)
      said(tDismiss, "cuaAudioChunk", { pcm: pcm.toString("base64") });
    expect(sDismiss.close).not.toHaveBeenCalled();
    tDismiss.live.close();

    // 6. Send failure on user.cancel disconnects as uncertain.
    const t3 = setup({ audio: true });
    const s3 = await t3.open();
    s3.receive(server.started);
    utter(t3, "u5");
    s3.send = () => {
      throw new Error("broken pipe");
    };
    t3.live.cancel(workspace);
    expect(s3.close).toHaveBeenCalledOnce();
    expect(t3.status()?.steps.at(-1)).toEqual({
      state: "failed",
      text: expect.stringMatching(/unknown/),
    });
  });

  it("drops late dismissed audio transcripts after reopening the same workspace and cancels only the stale command", async () => {
    // 1. seal(c1) -> dismiss() -> listen(epoch2, sameWs) -> late partial/final(c1): no pollution, targeted user.cancel(c1).
    const t = setup({ audio: true });
    const socket = await t.open();
    socket.receive(server.started);
    utter(t, "c1");
    t.live.dismiss();
    t.live.listen(8, workspace);
    expect(connected.mock.calls.at(-1)![0]).toBe(socket);
    const toldAfterReopen = t.told.length;
    socket.receive({ type: "transcript.partial", command_id: "c1", text: "Open Mail" });
    expect(t.told).toHaveLength(toldAfterReopen);
    socket.receive({ type: "transcript.final", command_id: "c1", text: "Open Mail" });
    expect(socket.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "c1" });
    expect(t.told).toHaveLength(toldAfterReopen);
    expect(t.status()).toMatchObject({ epoch: 8, running: 0, steps: [] });
    expect(t.told).not.toContainEqual(
      expect.objectContaining({ type: "cuaTranscript", commandId: "c1" })
    );

    // 2. Late transcript.error(c1) after dismiss -> reopen is also silently dropped (no error leaked, no user.cancel).
    utter(t, "c-err");
    t.live.dismiss();
    t.live.listen(9, workspace);
    const sentBeforeErr = socket.sent.length;
    const toldBeforeErr = t.told.length;
    socket.receive({
      type: "transcript.error",
      command_id: "c-err",
      code: "asr_failed",
    });
    expect(socket.sent).toHaveLength(sentBeforeErr);
    expect(t.told).toHaveLength(toldBeforeErr);

    // 3. Same sequence while epoch2 already started c2: late final(c1) sends targeted user.cancel(c1) and keeps c2 running.
    utter(t, "c-stale");
    t.live.dismiss();
    t.live.listen(10, workspace);
    t.live.submit("c2", "Scroll down", workspace);
    expect(t.status()).toMatchObject({ epoch: 10, running: 1 });
    const toldWhileC2 = t.told.length;
    socket.receive({
      type: "transcript.final",
      command_id: "c-stale",
      text: "Open Mail",
    });
    expect(socket.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "c-stale" });
    expect(t.told).toHaveLength(toldWhileC2);
    expect(t.status()).toMatchObject({ epoch: 10, running: 1 });
    socket.receive({ ...server.done, command_id: "c2" });
    expect(t.status()).toMatchObject({
      epoch: 10,
      running: 0,
      steps: [{ state: "done", text: "Finished" }],
    });

    // 4. Send failure on targeted user.cancel fails closed as uncertain.
    utter(t, "c-fail");
    t.live.dismiss();
    t.live.listen(11, workspace);
    socket.send = () => {
      throw new Error("broken pipe");
    };
    socket.receive({
      type: "transcript.final",
      command_id: "c-fail",
      text: "Open Mail",
    });
    expect(socket.close).toHaveBeenCalledOnce();
    expect(t.status()?.steps.at(-1)).toEqual({
      state: "failed",
      text: expect.stringMatching(/unknown/),
    });
  });

  it("settles a superseded running command on scoped idle status and drops the 1st of 65 dismissed utterances", async () => {
    // 1. A running -> seal B -> dismiss -> reopen -> final(B) then status(idle, command_id: A) (real server order)
    //    cancels B, settles A (running=0), keeps socket open past 15s until status(idle, B) arrives, then arms 15s.
    const t = setup({ audio: true });
    const socket = await t.open();
    socket.receive(server.started);
    t.live.submit("cmdA", "Click Settings", workspace);
    expect(t.status()?.running).toBe(1);
    utter(t, "cmdB");
    t.live.dismiss();
    t.live.listen(8, workspace);
    socket.receive({ type: "transcript.final", command_id: "cmdB", text: "Open Mail" });
    expect(socket.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "cmdB" });
    expect(t.status()?.running).toBe(1);
    socket.receive({
      type: "status",
      state: "idle",
      step: 0,
      detail: null,
      command_id: "cmdA",
    });
    expect(t.status()?.running).toBe(0);
    t.live.dismiss();
    await t.advance(20_000);
    expect(socket.close).not.toHaveBeenCalled();
    socket.receive({ type: "pong" });
    socket.receive({
      type: "status",
      state: "idle",
      step: 0,
      detail: null,
      command_id: "cmdB",
    });
    await t.advance(14_999);
    expect(socket.close).not.toHaveBeenCalled();
    await t.advance(1);
    expect(socket.close).toHaveBeenCalledOnce();

    // 2. While dismissed with A running, late final(B) cancels B without clearing A or arming 15s;
    //    status(idle, A) settles A but keeps socket open until status(idle, B) settles the pending cancel.
    const t1b = setup({ audio: true });
    const s1b = await t1b.open();
    s1b.receive(server.started);
    t1b.live.submit("cmdA", "Click Settings", workspace);
    utter(t1b, "cmdB");
    t1b.live.dismiss();
    s1b.receive({ type: "transcript.final", command_id: "cmdB", text: "Open Mail" });
    expect(s1b.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "cmdB" });
    await t1b.advance(20_000);
    expect(s1b.close).not.toHaveBeenCalled();
    s1b.receive({ type: "pong" });
    s1b.receive({
      type: "status",
      state: "idle",
      step: 0,
      detail: null,
      command_id: "cmdA",
    });
    await t1b.advance(20_000);
    expect(s1b.close).not.toHaveBeenCalled();
    s1b.receive({ type: "pong" });
    s1b.receive({
      type: "status",
      state: "idle",
      step: 0,
      detail: null,
      command_id: "cmdB",
    });
    await t1b.advance(14_999);
    expect(s1b.close).not.toHaveBeenCalled();
    await t1b.advance(1);
    expect(s1b.close).toHaveBeenCalledOnce();

    // 3. Receipt-barrier frame order from A (stay dismissed & reopen-then-dismiss) across >15s delay.
    for (const reopen of [false, true]) {
      const t3 = setup({ audio: true });
      const s3 = await t3.open();
      s3.receive(server.started);
      t3.live.submit("cmdA", "Click Settings", workspace);
      expect(t3.status()?.running).toBe(1);
      utter(t3, "cmdB");
      s3.receive({ type: "transcript.final", command_id: "cmdB", text: "Open Notes" });
      expect(t3.status()?.running).toBe(1);
      utter(t3, "cmdC");
      t3.live.dismiss();
      if (reopen) t3.live.listen(9, workspace);
      s3.receive({ type: "transcript.final", command_id: "cmdC", text: "Open Mail" });
      expect(s3.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "cmdC" });
      if (reopen) {
        expect(t3.status()?.running).toBe(1);
        t3.live.dismiss();
      }
      await t3.advance(20_000);
      expect(s3.close).not.toHaveBeenCalled();
      s3.receive({ type: "pong" });
      s3.receive({
        type: "step",
        command_id: "cmdA",
        step: 1,
        action: { type: "click" },
        receipt: { outcome: "posted", elapsed_ms: 12 },
      });
      s3.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdB",
      });
      s3.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdC",
      });
      s3.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdA",
      });
      await t3.advance(14_999);
      expect(s3.close).not.toHaveBeenCalled();
      await t3.advance(1);
      expect(s3.close).toHaveBeenCalledOnce();
    }

    // 4. Same >15s delay followed by outcome_unknown keeps connection alive until receipt, then halts uncertain.
    for (const unknownFrame of [
      {
        type: "step",
        command_id: "cmdA",
        step: 1,
        action: { type: "click" },
        receipt: { outcome: "unknown", reason: "transport_error" },
      },
      { type: "error", code: "outcome_unknown" },
    ]) {
      const tu = setup({ audio: true });
      const su = await tu.open();
      su.receive(server.started);
      tu.live.submit("cmdA", "Click Settings", workspace);
      utter(tu, "cmdB");
      su.receive({ type: "transcript.final", command_id: "cmdB", text: "Open Notes" });
      utter(tu, "cmdC");
      tu.live.dismiss();
      tu.live.listen(9, workspace);
      su.receive({ type: "transcript.final", command_id: "cmdC", text: "Open Mail" });
      await tu.advance(20_000);
      expect(su.close).not.toHaveBeenCalled();
      su.receive({ type: "pong" });
      su.receive(unknownFrame);
      expect(su.close).toHaveBeenCalledOnce();
      expect(tu.status()?.running).toBe(0);
      expect(tu.status()?.steps.at(-1)).toEqual({
        state: "failed",
        text: expect.stringMatching(/unknown/),
      });
    }

    // 5. Reopened owned final(D) is never cleared by late status(idle, B/C/A) from the prior turn.
    const td = setup({ audio: true });
    const sd = await td.open();
    sd.receive(server.started);
    td.live.submit("cmdA", "Click Settings", workspace);
    utter(td, "cmdB");
    sd.receive({ type: "transcript.final", command_id: "cmdB", text: "Open Notes" });
    utter(td, "cmdC");
    td.live.dismiss();
    td.live.listen(10, workspace);
    sd.receive({ type: "transcript.final", command_id: "cmdC", text: "Open Mail" });
    expect(sd.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "cmdC" });
    utter(td, "cmdD");
    sd.receive({ type: "transcript.final", command_id: "cmdD", text: "Scroll down" });
    expect(td.status()?.running).toBe(1);
    sd.receive({
      type: "step",
      command_id: "cmdA",
      step: 1,
      action: { type: "click" },
      receipt: { outcome: "posted", elapsed_ms: 12 },
    });
    for (const staleId of ["cmdB", "cmdC", "cmdA"]) {
      sd.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: staleId,
      });
    }
    expect(td.status()?.running).toBe(1);
    sd.receive({ ...server.done, command_id: "cmdD" });
    expect(td.status()).toMatchObject({
      epoch: 10,
      running: 0,
      steps: [{ state: "done", text: "Finished" }],
    });
    td.live.close();

    // 6. 65 consecutive sealed utterances -> dismiss -> reopen -> late final(u1) still dropped & cancelled.
    const t2 = setup({ audio: true });
    const s2 = await t2.open();
    s2.receive(server.started);
    for (let i = 1; i <= 65; i++) utter(t2, `u${i}`);
    t2.live.dismiss();
    t2.live.listen(10, workspace);
    const toldAfterReopen = t2.told.length;
    s2.receive({ type: "transcript.final", command_id: "u1", text: "Open Mail" });
    expect(s2.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "u1" });
    expect(t2.told).toHaveLength(toldAfterReopen);
    expect(t2.status()).toMatchObject({ epoch: 10, running: 0 });
    t2.live.close();
  });

  it("holds the socket open past 15s while a targeted cancel awaits its own receipt and disarms an existing idle timer", async () => {
    // 1. A -> B -> C where A settles early at 200ms (step(A), idle(B), idle(A)) while C already entered acting:
    //    both stay-dismissed and reopen-then-dismiss paths keep socket alive past 15s until C settles or halts uncertain.
    for (const reopen of [false, true]) {
      const t = setup({ audio: true });
      const s = await t.open();
      s.receive(server.started);
      t.live.submit("cmdA", "Click Settings", workspace);
      utter(t, "cmdB");
      s.receive({ type: "transcript.final", command_id: "cmdB", text: "Open Notes" });
      utter(t, "cmdC");
      t.live.dismiss();
      if (reopen) t.live.listen(9, workspace);
      s.receive({ type: "transcript.final", command_id: "cmdC", text: "Open Mail" });
      expect(s.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "cmdC" });
      if (reopen) t.live.dismiss();
      await t.advance(200);
      s.receive({
        type: "step",
        command_id: "cmdA",
        step: 1,
        action: { type: "click" },
        receipt: { outcome: "posted", elapsed_ms: 10 },
      });
      s.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdB",
      });
      s.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdA",
      });
      // B settled, but targeted cancel(C) is still awaiting receipt: must NOT close after 20s (>15s).
      await t.advance(20_000);
      expect(s.close).not.toHaveBeenCalled();
      s.receive({ type: "pong" });
      s.receive({
        type: "step",
        command_id: "cmdC",
        step: 1,
        action: { type: "click" },
        receipt: { outcome: "posted", elapsed_ms: 15 },
      });
      s.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdC",
      });
      await t.advance(14_999);
      expect(s.close).not.toHaveBeenCalled();
      await t.advance(1);
      expect(s.close).toHaveBeenCalledOnce();
    }

    // 2. Same A -> B -> C early-A-settle path followed by >15s delay then outcome_unknown for C:
    //    stays connected and halts uncertain even while dismissed with no displayed command.
    for (const unknownFrame of [
      {
        type: "step",
        command_id: "cmdC",
        step: 1,
        action: { type: "click" },
        receipt: { outcome: "unknown", reason: "transport_error" },
      },
      { type: "error", code: "outcome_unknown" },
    ]) {
      const tu = setup({ audio: true });
      const su = await tu.open();
      su.receive(server.started);
      tu.live.submit("cmdA", "Click Settings", workspace);
      utter(tu, "cmdB");
      su.receive({ type: "transcript.final", command_id: "cmdB", text: "Open Notes" });
      utter(tu, "cmdC");
      tu.live.dismiss();
      su.receive({ type: "transcript.final", command_id: "cmdC", text: "Open Mail" });
      await tu.advance(200);
      su.receive({
        type: "step",
        command_id: "cmdA",
        step: 1,
        action: { type: "click" },
        receipt: { outcome: "posted", elapsed_ms: 10 },
      });
      su.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdB",
      });
      su.receive({
        type: "status",
        state: "idle",
        step: 0,
        detail: null,
        command_id: "cmdA",
      });
      await tu.advance(20_000);
      expect(su.close).not.toHaveBeenCalled();
      su.receive({ type: "pong" });
      su.receive(unknownFrame);
      expect(su.close).toHaveBeenCalledOnce();
      expect(tu.call).toHaveBeenCalledWith("voice.deleteKey", {
        workspace,
        key: "key-1",
      });
    }

    // 3. No local command: seal C -> dismiss (arms 15s) -> 200ms late final(C) sends user.cancel(C)
    //    and MUST disarm the 15s timer; verify both normal settle (re-arms 15s) and unknown halt.
    const tn = setup({ audio: true });
    const sn = await tn.open();
    sn.receive(server.started);
    utter(tn, "cmdC");
    tn.live.dismiss();
    await tn.advance(200);
    sn.receive({ type: "transcript.final", command_id: "cmdC", text: "Open Mail" });
    expect(sn.sent.at(-1)).toEqual({ type: "user.cancel", command_id: "cmdC" });
    await tn.advance(20_000);
    expect(sn.close).not.toHaveBeenCalled();
    sn.receive({ type: "pong" });
    sn.receive({
      type: "step",
      command_id: "cmdC",
      step: 1,
      action: { type: "click" },
      receipt: { outcome: "posted", elapsed_ms: 12 },
    });
    sn.receive({
      type: "status",
      state: "idle",
      step: 0,
      detail: null,
      command_id: "cmdC",
    });
    await tn.advance(14_999);
    expect(sn.close).not.toHaveBeenCalled();
    await tn.advance(1);
    expect(sn.close).toHaveBeenCalledOnce();

    const tnu = setup({ audio: true });
    const snu = await tnu.open();
    snu.receive(server.started);
    utter(tnu, "cmdC");
    tnu.live.dismiss();
    await tnu.advance(200);
    snu.receive({ type: "transcript.final", command_id: "cmdC", text: "Open Mail" });
    await tnu.advance(20_000);
    expect(snu.close).not.toHaveBeenCalled();
    snu.receive({ type: "pong" });
    snu.receive({
      type: "step",
      command_id: "cmdC",
      step: 1,
      action: { type: "click" },
      receipt: { outcome: "unknown", reason: "transport_error" },
    });
    expect(snu.close).toHaveBeenCalledOnce();
    expect(tnu.call).toHaveBeenCalledWith("voice.deleteKey", {
      workspace,
      key: "key-1",
    });
  });
});
