import { EventEmitter } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { settle } from "@comma/core-kernel/testing";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { WebSocket } from "ws";
import type { QuickCuaCommand } from "../../quick-chat-host/messages";
import { LiveControlClient } from "../live-control-client";
import { ManualMainClock } from "../test-clock";
import type { QuickChatCua } from "../quick-chat";
import { QuickCuaRouter, SkydiveClient } from "../skydive-client";
import {
  SkydiveHost,
  parseSkydiveSnapshot,
  safeStorageTokenStore,
  skydiveHostPath,
  type SafeStorageLike,
  type SkydiveChild,
  type SkydiveSnapshot,
} from "../skydive-host";
import {
  SkydiveOverlayWindow,
  skydivePillLimit,
  type SkydiveOverlayWindowLike,
} from "../skydive-overlay-win";

vi.mock("electron-log/main", () => ({
  default: { info: vi.fn(), warn: vi.fn(), error: vi.fn() },
}));

const types = (written: Record<string, unknown>[]) => written.map((f) => f.type);
const allowed = (written: Record<string, unknown>[]) =>
  written.filter((f) => f.type === "set_allow_sensitive").map((f) => f.allow);

function makeFakeChild() {
  const written: Record<string, unknown>[] = [];
  const stdoutListeners: Array<(chunk: Buffer | string) => void> = [];
  const exitListeners: Array<(...args: unknown[]) => void> = [];
  let ended = false;
  let killed = false;
  const child: SkydiveChild = {
    stdin: {
      write(line: string) {
        written.push(JSON.parse(line.trim()) as Record<string, unknown>);
      },
      end() {
        ended = true;
      },
    },
    stdout: {
      on(_event, listener) {
        stdoutListeners.push(listener);
      },
    },
    on(event, listener) {
      if (event === "exit") exitListeners.push(listener);
    },
    once(event, listener) {
      if (event === "exit") exitListeners.push(listener);
    },
    kill() {
      killed = true;
    },
  };
  return {
    child,
    written,
    get ended() {
      return ended;
    },
    get killed() {
      return killed;
    },
    emitBytes(msg: Record<string, unknown>) {
      for (const byte of Buffer.from(JSON.stringify(msg) + "\n"))
        for (const listener of stdoutListeners) listener(Buffer.from([byte]));
    },
    emitStdout(msg: Record<string, unknown>) {
      const line = `${JSON.stringify(msg)}\n`;
      for (const l of stdoutListeners) l(line);
    },
    emitExit() {
      for (const l of exitListeners) l(1);
    },
  };
}

const mockSkydiveHostExists = (p: string) =>
  p === "/custom/SkydiveHost" ||
  p.endsWith("native/darwin/arm64/SkydiveHost") ||
  p.endsWith("native/win32/x64/SkydiveHost.exe");

const makeCua = (overrides: Partial<QuickChatCua>): QuickChatCua => ({
  listen: vi.fn(),
  workspace: () => "wsp",
  submit: vi.fn(),
  stop: async () => undefined,
  openTask: () => undefined,
  dismiss: vi.fn(),
  sessionEnded: vi.fn(),
  shutDown: vi.fn(),
  ...overrides,
});

describe("skydiveHostPath", () => {
  it("resolves unpackaged override and packaged native paths", () => {
    expect(
      skydiveHostPath({
        packaged: false,
        resourcesPath: "/res",
        appPath: "/app",
        platform: "darwin",
        arch: "arm64",
        env: { SKYDIVE_HOST_BIN: "/custom/SkydiveHost" },
        exists: mockSkydiveHostExists,
      })
    ).toBe("/custom/SkydiveHost");
    expect(
      skydiveHostPath({
        packaged: true,
        resourcesPath: "/res",
        appPath: "/app",
        platform: "darwin",
        arch: "arm64",
        env: { SKYDIVE_HOST_BIN: "/custom/SkydiveHost" },
        exists: mockSkydiveHostExists,
      })
    ).toBe(join("/res", "native", "darwin", "arm64", "SkydiveHost"));
    expect(
      skydiveHostPath({
        packaged: true,
        resourcesPath: "/res",
        appPath: "/app",
        platform: "win32",
        arch: "x64",
        env: {},
        exists: mockSkydiveHostExists,
      })
    ).toBe(join("/res", "native", "win32", "x64", "SkydiveHost.exe"));
    expect(
      skydiveHostPath({
        packaged: false,
        resourcesPath: "/res",
        appPath: "/app",
        platform: "linux",
        arch: "x64",
        env: {},
        exists: mockSkydiveHostExists,
      })
    ).toBeUndefined();
  });
});

describe("safeStorageTokenStore", () => {
  const dirs: string[] = [];
  afterEach(async () => {
    for (const d of dirs.splice(0)) await rm(d, { recursive: true, force: true });
  });

  it("encrypts tokens on disk when safeStorage is available and clears cleanly", async () => {
    const dir = await mkdtemp(join(tmpdir(), "skydive-store-"));
    dirs.push(dir);
    const file = join(dir, "skydive-oauth.enc");
    const safeStorage: SafeStorageLike = {
      isEncryptionAvailable: () => true,
      encryptString: (plain) => Buffer.from(`ENC:${plain}`, "utf8"),
      decryptString: (buf) => buf.toString("utf8").replace(/^ENC:/, ""),
    };
    const store = safeStorageTokenStore({ file, safeStorage });
    await store.save({
      access_token: "tok_secret_123",
      refresh_token: "ref_456",
      account_id: "acct_1",
      expires_at_ms: 999999,
      email: "lin@example.com",
    });
    const raw = await readFile(file, "utf8");
    expect(raw.startsWith("ENC:")).toBe(true);

    const store2 = safeStorageTokenStore({ file, safeStorage });
    const loaded = await store2.load();
    expect(loaded?.access_token).toBe("tok_secret_123");
    expect(loaded?.email).toBe("lin@example.com");

    await store2.clear();
    expect(await store2.load()).toBeUndefined();
  });

  it("keeps tokens in memory only when safeStorage encryption is unavailable", async () => {
    const dir = await mkdtemp(join(tmpdir(), "skydive-mem-"));
    dirs.push(dir);
    const file = join(dir, "skydive-oauth.enc");
    const safeStorage: SafeStorageLike = {
      isEncryptionAvailable: () => false,
      encryptString: () => {
        throw new Error("should not encrypt");
      },
      decryptString: () => {
        throw new Error("should not decrypt");
      },
    };
    const store = safeStorageTokenStore({ file, safeStorage });
    await store.save({
      access_token: "mem_tok",
      refresh_token: "",
      account_id: "",
      expires_at_ms: 0,
      email: "lin@example.com",
    });
    expect((await store.load())?.access_token).toBe("mem_tok");
    await expect(readFile(file)).rejects.toThrow();
  });
});

describe("SkydiveHost", () => {
  it("manages auth flow, https open_url, token persistence, and snapshots", async () => {
    const fake = makeFakeChild();
    const opened: string[] = [];
    const saved: unknown[] = [];
    const authStates: unknown[] = [];
    const snapshots: SkydiveSnapshot[] = [];
    const host = new SkydiveHost({
      path: () => "/bin/SkydiveHost",
      store: {
        load: async () => undefined,
        save: async (tokens) => {
          saved.push(tokens);
        },
        clear: async () => undefined,
      },
      openUrl: (url) => opened.push(url),
      pickAuthFile: async () => "/tmp/auth.json",
      onAuthChanged: (state) => authStates.push(state),
      spawn: () => fake.child,
      logger: { info: vi.fn(), warn: vi.fn() },
    });
    host.onSnapshot((s) => snapshots.push(s));

    const pending = await host.login();
    expect(pending.status).toBe("pending");
    expect(fake.written[0]?.type).toBe("configure");
    expect(fake.written[1]).toEqual({ type: "set_allow_sensitive", allow: false });
    expect(fake.written[2]?.type).toBe("auth_login");
    host.control("pause", "");
    expect(fake.written.at(-1)).toEqual({ type: "pause" });

    fake.emitStdout({ type: "open_url", url: "https://auth.openai.com/authorize?x=1" });
    fake.emitStdout({ type: "open_url", url: "javascript:alert(1)" });
    expect(opened).toEqual(["https://auth.openai.com/authorize?x=1"]);

    fake.emitStdout({
      type: "auth_tokens",
      access_token: "tok_abc",
      refresh_token: "ref_xyz",
      account_id: "acct_1",
      expires_at_ms: 12345,
      email: "lin@example.com",
    });
    expect(saved).toHaveLength(1);

    fake.emitStdout({
      type: "auth_state",
      signed_in: true,
      status: "signed_in",
      email: "lin@example.com",
      account_id: "acct_1",
      error: "",
    });
    expect((await host.authState()).status).toBe("signed_in");
    expect(authStates.length).toBeGreaterThan(0);

    await host.start({ dryRun: true, prompt: "open settings" });
    expect(fake.written.at(-1)).toMatchObject({
      type: "start",
      prompt: "open settings",
      voice_mode: true,
      dry_run: true,
    });

    fake.emitStdout({
      type: "snapshot",
      session_gen: 1,
      rev: 2,
      phase: "confirming",
      activity: "Click Delete",
      dry_run: true,
      mic_on: true,
      mic_rms: 0.42,
      confirm_id: "cmd_1",
      confirm_action: "Delete draft",
      confirm_remaining_ms: 4200,
      confirm_total_ms: 8000,
      last_error: "",
    });
    expect(snapshots).toHaveLength(1);
    expect(snapshots[0]?.confirmId).toBe("cmd_1");

    host.confirmReply("cmd_1", "continued");
    expect(fake.written.at(-1)).toEqual({
      type: "confirm_reply",
      command_id: "cmd_1",
      review: "continued",
    });

    await host.importAuthFile();
    expect(fake.written.at(-1)).toEqual({
      type: "auth_import_file",
      path: "/tmp/auth.json",
    });

    await host.logout();
    fake.emitStdout({
      type: "auth_tokens",
      access_token: "late",
      refresh_token: "expired",
    });
    fake.emitStdout({ type: "auth_state", status: "signed_in", auth_gen: 0 });
    expect((await host.authState()).status).toBe("signed_out");
    expect(saved).toHaveLength(1);
    host.close();
    expect(fake.ended).toBe(true);
  });
});

describe("SkydiveClient and QuickCuaRouter", () => {
  it.each(["macos", "windows"] as const)(
    "offers sign-in recovery on %s",
    async (platform) => {
      const commands: QuickCuaCommand[] = [];
      const onAction = vi.fn();
      let snapshot!: (s: ReturnType<typeof parseSkydiveSnapshot>) => void;
      const client = new SkydiveClient({
        platform,
        onAction,
        host: {
          available: true,
          authState: async () => ({ revision: 1, status: "signed_out" }),
          start: async () => true,
          stop: vi.fn(),
          confirmReply: vi.fn(),
          onSnapshot: (listen) => {
            snapshot = listen;
            return () => {};
          },
        },
        tell: (cmd) => commands.push(cmd),
        dryRun: () => false,
        workspace: () => undefined,
      });
      const open = { id: "open_debug_settings", label: "Open Settings", primary: true };
      const back = { id: "switch_live_control", label: "Switch to Live Control" };
      client.listen(1);
      await Promise.resolve();
      expect(commands.at(-1)).toMatchObject({
        steps: [
          {
            text: expect.stringContaining(
              platform === "macos" ? "Comma Live Control" : "to use Skydive"
            ),
          },
        ],
        actions: platform === "macos" ? [open, back] : [open],
      });
      client.action("switch_live_control");
      client.action("open_debug_settings");
      expect(onAction).toHaveBeenCalledExactlyOnceWith(
        platform === "macos" ? back.id : open.id
      );
      for (const end of [
        () => client.cancel(),
        () => client.stop(),
        () =>
          snapshot(parseSkydiveSnapshot({ session_gen: 3, rev: 1, phase: "working" })),
      ]) {
        client.listen(2);
        await Promise.resolve();
        end();
        client.action("open_debug_settings");
      }
      expect(onAction).toHaveBeenCalledOnce();
    }
  );

  it("translates Skydive snapshots into cuaStatus and forwards confirm replies", async () => {
    let listener: ((s: SkydiveSnapshot) => void) | undefined;
    const confirmReplies: Array<[string, string]> = [];
    const stopped: number[] = [];
    const commands: QuickCuaCommand[] = [];

    const client = new SkydiveClient({
      host: {
        available: true,
        authState: async () => ({
          revision: 1,
          status: "signed_in",
          email: "lin@example.com",
        }),
        start: async () => true,
        stop: () => stopped.push(1),
        confirmReply: (id, review) => confirmReplies.push([id, review]),
        onSnapshot: (l) => {
          listener = l;
          return () => {
            listener = undefined;
          };
        },
      },
      tell: (cmd) => commands.push(cmd),
      dryRun: () => false,
      workspace: () => "wsp_1",
    });

    client.listen(7);
    await Promise.resolve();
    await Promise.resolve();

    listener?.(
      parseSkydiveSnapshot({
        session_gen: 1,
        rev: 1,
        phase: "confirming",
        activity: "Submit form",
        mic_on: true,
        mic_rms: 0.5,
        confirm_id: "c_42",
        confirm_action: "Press Send",
        confirm_remaining_ms: 3500,
        confirm_total_ms: 5000,
      })
    );

    const last = commands.at(-1);
    expect(last?.type).toBe("cuaStatus");
    if (last?.type === "cuaStatus") {
      expect(last.epoch).toBe(7);
      expect(last.running).toBe(1);
      expect(last.level).toBe(0.5);
      expect(last.confirm?.id).toBe("c_42");
    }

    client.confirmReply("c_42", true);
    expect(confirmReplies).toEqual([["c_42", "continued"]]);

    const speech = "完整回复 ".repeat(50).trim();
    const activities = [
      "Listening",
      speech,
      "Paused (user took over)",
      "Working",
      "Next",
    ];
    for (const [index, activity] of activities.entries()) {
      listener?.(
        parseSkydiveSnapshot({
          session_gen: 1,
          rev: index + 2,
          phase: "listening",
          activity,
          agent_message: speech,
        })
      );
    }
    expect(commands.at(-1)).toMatchObject({
      speech,
      steps: [
        { text: "Submit form", state: "past" },
        { text: "Paused (user took over)", state: "stopped" },
        { text: "Next", state: "working" },
      ],
    });

    listener?.(
      parseSkydiveSnapshot({
        session_gen: 1,
        rev: 8,
        phase: "done",
        activity: "Done",
        agent_message: speech,
      })
    );
    expect(commands.at(-1)).toMatchObject({
      speech,
      steps: [
        { text: "Submit form", state: "past" },
        { text: "Paused (user took over)", state: "stopped" },
        { text: "Next", state: "done" },
      ],
    });

    client.dismiss();
    expect(stopped).toHaveLength(1);
  });

  it("stops a listening while authorization is pending", async () => {
    const auth = Promise.withResolvers<Awaited<ReturnType<SkydiveHost["authState"]>>>();
    const start = vi.fn(async () => true);
    const tell = vi.fn();
    const client = new SkydiveClient({
      host: {
        available: true,
        authState: () => auth.promise,
        start,
        stop: vi.fn(),
        confirmReply: vi.fn(),
        onSnapshot: () => () => undefined,
      },
      tell,
      dryRun: () => false,
      workspace: () => "wsp",
    });

    client.listen(1);
    client.cancel();
    auth.resolve({ revision: 1, status: "signed_in", email: "lin@example.com" });
    await auth.promise;
    expect(start).not.toHaveBeenCalled();
    expect(tell).toHaveBeenLastCalledWith(
      expect.objectContaining({
        type: "cuaStatus",
        epoch: 1,
        running: 0,
        steps: [expect.objectContaining({ state: "stopped" })],
      })
    );
  });

  it.each([false, true])(
    "stops a running LiveControl command on switch (dismiss first: %s)",
    async (dismissFirst) => {
      const clock = new ManualMainClock();
      const sent: unknown[] = [];
      const socket = Object.assign(new EventEmitter(), {
        readyState: 1 as const,
        send: (data: string) => sent.push(JSON.parse(data)),
        close: vi.fn(),
      });
      const call = vi.fn(async () => ({
        key: "example",
        key_id: "key-1",
        sessions_url: "wss://example.com/v1/agent-groups/wsp/voice/sessions",
      }));
      const commands: QuickCuaCommand[] = [];
      const liveControl = new LiveControlClient({
        clock,
        call,
        connect: () => socket as unknown as WebSocket,
        workspace: () => "wsp",
        deviceId: () => "device-1",
        tell: (command) => commands.push(command),
        audio: false,
      });
      let selected: "live_control" | "skydive" = "live_control";
      const skydive = makeCua({});
      const router = new QuickCuaRouter({
        liveControl,
        skydive,
        engine: () => selected,
      });
      router.listen(1, "wsp");
      await clock.advanceTo(clock.now());
      socket.emit("open");
      socket.emit(
        "message",
        JSON.stringify({ type: "session.started", session_id: "s1" }),
        false
      );
      router.submit("c1", "Click Example", "wsp");
      expect(sent.at(-1)).toMatchObject({ type: "user.command", command_id: "c1" });
      expect(commands.at(-1)).toMatchObject({ epoch: 1, running: 1 });
      if (dismissFirst) router.dismiss();
      expect(socket.close).not.toHaveBeenCalled();
      expect(sent.at(-1)).toMatchObject({ type: "user.command" });

      selected = "skydive";
      router.listen(2, "wsp");
      expect(sent.at(-1)).toEqual({ type: "session.stop", reason: "user_stop" });
      expect(socket.close).toHaveBeenCalledOnce();
      expect(skydive.listen).toHaveBeenCalledWith(2, "wsp");

      selected = "live_control";
      router.listen(3, "wsp");
      expect(commands.at(-1)).toMatchObject({ epoch: 3, running: 0 });
      expect(call).toHaveBeenCalledOnce();
      router.shutDown();
    }
  );

  function listeningClient(clock = new ManualMainClock()) {
    const first = makeFakeChild();
    const second = makeFakeChild();
    const host = new SkydiveHost({
      clock,
      path: () => "/bin/SkydiveHost",
      store: {
        load: async () => ({
          access_token: "example",
          refresh_token: "",
          account_id: "acct_1",
          expires_at_ms: 0,
          email: "lin@example.com",
        }),
        save: vi.fn(),
        clear: async () => undefined,
      },
      openUrl: vi.fn(),
      spawn: vi.fn(() => second.child).mockReturnValueOnce(first.child),
      logger: { info: vi.fn(), warn: vi.fn() },
    });
    const commands: QuickCuaCommand[] = [];
    const client = new SkydiveClient({
      host,
      tell: (command) => commands.push(command),
      dryRun: () => false,
      workspace: () => "wsp",
    });
    return { client, host, commands, first, second };
  }
  it.each([true, false])("shutdown grace period with helper exit=%s", async (exits) => {
    const clock = new ManualMainClock(0);
    const { client, host, first } = listeningClient(clock);
    client.listen(1);
    await settle();
    host.close();
    expect(first.ended).toBe(true);
    expect(first.written.at(-1)).toEqual({ type: "shutdown" });
    await clock.advanceTo(2999);
    expect(first.killed).toBe(false);
    if (exits) {
      first.emitExit();
      expect(clock.nextDue()).toBeUndefined();
    }
    await clock.advanceTo(3000);
    expect(first.killed).toBe(!exits);
  });

  it("distinguishes rejected writes, accepted messages and lost receipts", async () => {
    const { client, host, first, commands } = listeningClient();
    const events: unknown[] = [];
    host.onTextStatus((event) => events.push(event));
    client.listen(1);
    await settle();
    first.emitStdout({ type: "snapshot", session_gen: 1, rev: 1, phase: "listening" });
    vi.spyOn(first.child.stdin, "write").mockImplementationOnce(() => {
      throw new Error("closed");
    });
    host.sendText("retry", "one");
    expect(commands.at(-1)).toMatchObject({ draft: "retry" });
    host.sendText("confirmed", "two");
    first.emitStdout({
      type: "text_status",
      submission_id: "two",
      session_gen: 1,
      status: "accepted",
    });
    host.sendText("check", "three");
    first.emitExit();
    host.sendText("offline", "four");
    expect(events).toMatchObject([
      { status: "failed", text: "retry" },
      { status: "accepted", submissionId: "two" },
      { status: "unconfirmed", text: "check" },
      { status: "failed", text: "offline" },
    ]);
    client.shutDown();
    host.close();
  });

  it("discards late status and working frames after stop", async () => {
    const { client, host, first, commands } = listeningClient();
    const frames: SkydiveSnapshot[] = [];
    host.onSnapshot((frame) => frames.push(frame));
    client.listen(1);
    await settle();
    const frame = { type: "snapshot", session_gen: 1, rev: 1, phase: "working" };
    first.emitStdout(frame);
    host.sendText("old", "id");
    await client.stop();
    const n = commands.length;
    first.emitStdout({ ...frame, rev: 2 });
    first.emitStdout({
      type: "text_status",
      submission_id: "id",
      session_gen: 1,
      status: "failed",
      text: "old",
    });
    first.emitExit();
    expect(frames).toHaveLength(1);
    expect(commands).toHaveLength(n);
    client.shutDown();
    host.close();
  });

  it.each(["stop", "logout", "follow-up"])(
    "guards frames before the first snapshot after %s",
    async (mode) => {
      const { host, first } = listeningClient();
      const frames: SkydiveSnapshot[] = [];
      host.onSnapshot((s) => frames.push(s));
      await host.start({ dryRun: true });
      const restart = mode === "follow-up";
      if (restart) {
        first.emitStdout({ type: "snapshot", session_gen: 1, phase: "done", rev: 1 });
        host.sendText("next");
      }
      if (mode === "logout") await host.logout();
      else host.stop();
      const gen = restart ? 2 : 1;
      const late = { type: "snapshot", session_gen: gen, phase: "working", rev: 2 };
      first.emitStdout(late);
      await host.start({ dryRun: true });
      first.emitStdout({ ...late, rev: 3 });
      first.emitStdout({ ...late, phase: "idle", rev: 4 });
      first.emitStdout({ ...late, session_gen: gen + 1, rev: 5 });
      expect(
        frames.filter((s) => s.phase === "working").map((s) => s.sessionGen)
      ).toEqual([gen + 1]);
      host.close();
    }
  );

  it("keeps local failures and crashes before the first snapshot after reopening", async () => {
    const { host, client, first, commands } = listeningClient();
    client.listen(1);
    await settle();
    first.emitStdout({ type: "snapshot", session_gen: 1, phase: "working", rev: 1 });
    await client.stop();
    first.emitStdout({ type: "snapshot", session_gen: 1, phase: "idle", rev: 2 });
    client.listen(2);
    await settle();
    vi.spyOn(first.child.stdin, "write").mockImplementationOnce(() => {
      throw new Error("closed");
    });
    host.sendText("retry");
    expect(commands.at(-1)).toMatchObject({ epoch: 2, draft: "retry" });
    host.sendText("check");
    first.emitExit();
    expect(commands.at(-2)).toMatchObject({ epoch: 2, draft: "check" });
    expect(commands.at(-1)).toMatchObject({
      epoch: 2,
      steps: expect.arrayContaining([{ text: "Skydive stopped.", state: "failed" }]),
    });
    client.shutDown();
    host.close();
  });

  it("accepts the next generation after an online done reuses its channel", async () => {
    const { host, first } = listeningClient();
    const frames: SkydiveSnapshot[] = [];
    host.onSnapshot((s) => frames.push(s));
    await host.start({ dryRun: true });
    const frame = { type: "snapshot", session_gen: 2, phase: "done", rev: 1 };
    first.emitStdout(frame);
    host.sendText("continue");
    host.stop();
    first.emitStdout({ ...frame, phase: "idle", rev: 2 });
    await host.start({ dryRun: true });
    first.emitStdout({ ...frame, phase: "working", session_gen: 3, rev: 3 });
    expect(frames.map((s) => s.sessionGen)).toEqual([2, 3]);
    host.close();
  });

  it("keeps receipts when a start reuses the active channel", async () => {
    const { host, first } = listeningClient();
    const events: unknown[] = [];
    host.onTextStatus((e) => events.push(e));
    await host.start({ dryRun: true });
    first.emitStdout({ type: "snapshot", session_gen: 1, phase: "working", rev: 1 });
    host.sendText("next", "id");
    await host.start({ dryRun: true });
    first.emitStdout({
      type: "text_status",
      session_gen: 1,
      submission_id: "id",
      status: "accepted",
    });
    first.emitExit();
    expect(events).toMatchObject([{ submissionId: "id", status: "accepted" }]);
    host.close();
  });

  it("waits for each stop acknowledgement across rapid restarts", async () => {
    const { host, first } = listeningClient();
    const frames: SkydiveSnapshot[] = [];
    host.onSnapshot((s) => frames.push(s));
    await host.start({ dryRun: true });
    host.stop();
    await host.start({ dryRun: true });
    host.stop();
    await host.start({ dryRun: true });
    const idle = { type: "snapshot", phase: "idle", session_gen: 1, rev: 1 };
    first.emitStdout(idle);
    first.emitStdout({ ...idle, phase: "working", session_gen: 2, rev: 2 });
    first.emitStdout({ ...idle, session_gen: 2, rev: 3 });
    first.emitStdout({ ...idle, phase: "working", session_gen: 3, rev: 4 });
    expect(frames.map((s) => s.sessionGen)).toEqual([3]);
    host.close();
  });

  it("clears old submissions on explicit start", async () => {
    const { host, first } = listeningClient();
    const events: unknown[] = [];
    host.onTextStatus((e) => events.push(e));
    await host.start({ dryRun: true });
    host.sendText("old");
    first.emitStdout({ type: "snapshot", session_gen: 1, phase: "done", rev: 1 });
    await host.start({ dryRun: true });
    first.emitExit();
    expect(events).toEqual([]);
    host.close();
  });

  it("handles synchronous store exceptions", async () => {
    const { host, load } = coldHost();
    load.mockImplementationOnce(() => {
      throw new Error("unavailable");
    });
    expect((await host.authState()).status).toBe("signed_out");
    expect(await host.start({ dryRun: true })).toBe(true);
    host.close();
  });

  function coldHost() {
    const fake = makeFakeChild();
    const gate = Promise.withResolvers<void>();
    const spawn = vi.fn(() => fake.child);
    const load = vi.fn(async () => {
      await gate.promise;
      return {
        access_token: "example",
        refresh_token: "",
        account_id: "acct",
        expires_at_ms: 0,
        email: "lin@example.com",
      };
    });
    const host = new SkydiveHost({
      path: () => "/bin/SkydiveHost",
      store: { load, save: vi.fn(), clear: async () => undefined },
      openUrl: vi.fn(),
      spawn,
    });
    return { host, gate, fake, spawn, load };
  }

  it("discards a cold read and start if logout wins", async () => {
    const { host, gate, fake } = coldHost();
    const auth = host.authState();
    const start = host.start({ dryRun: true });
    await host.logout();
    gate.resolve();
    expect(await start).toBe(false);
    expect((await auth).status).toBe("signed_out");
    expect(fake.written.map((frame) => frame.type)).toEqual([
      "configure",
      "set_allow_sensitive",
    ]);
    host.close();
  });

  it("shares cold storage reads with concurrent starts", async () => {
    const { host, gate, fake, spawn, load } = coldHost();
    const a = host.authState();
    const b = host.authState();
    const start = host.start({ dryRun: true });
    await settle();
    gate.resolve();
    await start;
    expect(fake.written.map((frame) => frame.type)).toEqual([
      "configure",
      "set_allow_sensitive",
      "auth_set",
      "start",
    ]);
    expect(await a).toEqual(await b);
    expect((await b).status).toBe("signed_in");
    expect(load).toHaveBeenCalledTimes(1);
    expect(spawn).toHaveBeenCalledTimes(1);
    host.close();
  });

  it.each(["done", "error"])(
    "reports helper exit after a follow-up restarts %s",
    async (phase) => {
      const { client, host, first } = listeningClient();
      const frames: SkydiveSnapshot[] = [];
      host.onSnapshot((frame) => frames.push(frame));
      client.listen(1);
      await settle();
      first.emitStdout({ type: "snapshot", session_gen: 1, rev: 1, phase });
      host.control("send_text", "next");
      first.emitStdout({ type: "snapshot", session_gen: 2, rev: 2, phase: "working" });
      first.emitExit();
      expect(frames.at(-1)).toMatchObject({ sessionGen: 2, phase: "error" });
      client.shutDown();
      host.close();
    }
  );

  it.each(["stop", "logout", "new generation"])(
    "settles pending originals only on implicit rollover (%s)",
    async (mode) => {
      const { client, host, first, commands } = listeningClient();
      client.listen(1);
      await settle();
      first.emitStdout({ type: "snapshot", session_gen: 1, rev: 1, phase: "working" });
      host.sendText("stale");
      if (mode === "stop") await client.stop();
      else if (mode === "logout") await host.logout();
      else
        first.emitStdout({
          type: "snapshot",
          session_gen: 2,
          rev: 1,
          phase: "working",
        });
      if (mode === "new generation") {
        expect(commands.at(-1)).toMatchObject({
          drafts: ["stale"],
          steps: [{ copyText: "stale" }],
        });
      }
      const before = commands.length;
      first.emitExit();
      for (const command of commands.slice(before))
        expect(command).not.toHaveProperty("draft");
      client.shutDown();
      host.close();
    }
  );

  it("decodes split UTF-8 and recovers text before the first snapshot", async () => {
    const { client, host, first, commands } = listeningClient();
    client.listen(1);
    await settle();
    host.sendText("A", "early");
    first.emitBytes({
      type: "text_status",
      session_gen: 1,
      submission_id: "early",
      status: "failed",
      error: "失败🙂",
    });
    expect(commands.at(-1)).toMatchObject({
      drafts: ["A"],
      steps: [{ text: "失败🙂" }],
    });
    first.emitBytes({
      type: "snapshot",
      session_gen: 1,
      rev: 1,
      phase: "done",
      online: true,
    });
    host.sendText("B", "late");
    first.emitStdout({ type: "snapshot", session_gen: 2, rev: 1, phase: "working" });
    expect(commands.at(-1)).toMatchObject({ drafts: ["A", "B"], draftNonce: 2 });
    client.shutDown();
    host.close();
  });

  it.each([false, true])("accepts a done follow-up with online=%s", async (online) => {
    const { client, host, first } = listeningClient();
    const events: { sessionGen: number; status: string }[] = [];
    host.onTextStatus((e) => events.push(e));
    client.listen(1);
    await settle();
    first.emitStdout({
      type: "snapshot",
      session_gen: 1,
      rev: 1,
      phase: "done",
      online,
    });
    host.sendText("B", "late");
    const session_gen = online ? 1 : 2;
    first.emitStdout({ type: "snapshot", session_gen, rev: 2, phase: "working" });
    first.emitStdout({
      type: "text_status",
      session_gen,
      submission_id: "late",
      status: "accepted",
    });
    expect(events.map((e) => e.status)).not.toContain("unconfirmed");
    expect(events.at(-1)).toMatchObject({
      sessionGen: session_gen,
      status: "accepted",
    });
    client.shutDown();
    host.close();
  });

  it("keeps distinct originals for failed and unconfirmed bubbles across generations", async () => {
    const { client, host, first, commands } = listeningClient();
    client.listen(1);
    await settle();
    first.emitStdout({ type: "snapshot", session_gen: 1, rev: 1, phase: "working" });
    for (const text of ["A", "B"]) {
      host.control("send_text", text);
      first.emitStdout({
        type: "text_status",
        session_gen: 1,
        submission_id: first.written.at(-1)?.submission_id,
        status: text === "A" ? "failed" : "unconfirmed",
      });
    }
    expect(commands.at(-1)).toMatchObject({
      drafts: ["A", "B"],
      steps: [{ copyText: "A" }, { copyText: "B" }],
    });
    first.emitStdout({ type: "snapshot", session_gen: 2, rev: 1, phase: "working" });
    expect(commands.at(-1)).toMatchObject({ steps: [] });
    expect(commands.at(-1)).not.toHaveProperty("drafts");
    host.sendText("C", "next");
    first.emitStdout({
      type: "text_status",
      session_gen: 2,
      submission_id: "next",
      status: "failed",
    });
    expect(commands.at(-1)).toMatchObject({ drafts: ["A", "B", "C"], draftNonce: 3 });
    client.shutDown();
    host.close();
  });

  it.each(["failed", "unconfirmed"])(
    "restores %s follow-ups while working",
    async (status) => {
      const { client, host, first, commands } = listeningClient();
      client.listen(1);
      await settle();
      first.emitStdout({ type: "snapshot", session_gen: 1, rev: 1, phase: "working" });
      host.control("send_text", "next");
      first.emitStdout({
        type: "text_status",
        session_gen: 1,
        submission_id: first.written.at(-1)?.submission_id,
        status,
        text: "next",
      });
      expect(commands.at(-1)).toMatchObject({
        draft: "next",
        steps: [{ state: "failed" }],
      });
      client.shutDown();
      host.close();
    }
  );

  it("closes only when the current Skydive session returns to idle", async () => {
    const { client, host, commands, first } = listeningClient();
    client.listen(1);
    await settle();
    const live = { type: "snapshot", session_gen: 2, rev: 1, phase: "listening" };
    first.emitStdout(live);
    expect(commands.at(-1)).toMatchObject({ controls: { paused: false } });
    first.emitStdout({ ...live, rev: 2, paused_by_user: true, activity: "Paused" });
    expect(commands.at(-1)).toMatchObject({
      controls: { paused: true },
      steps: [],
    });
    const before = commands.length;
    first.emitStdout({ ...live, session_gen: 1, rev: 3, phase: "idle" });
    expect(commands).toHaveLength(before);
    first.emitStdout({ ...live, rev: 3, phase: "idle" });
    expect(commands.at(-1)).toEqual({ type: "cuaClose" });
    first.emitStdout({ ...live, rev: 4 });
    expect(commands).toHaveLength(before + 1);
    client.shutDown();
    host.close();
  });

  it.each(["stop", "cancel"] as const)(
    "ignores late confirmation and idle snapshots after %s and reopen",
    async (end) => {
      const { client, host, commands, first } = listeningClient();
      client.listen(1);
      await settle();
      const snapshot = { type: "snapshot", session_gen: 1, rev: 1, phase: "listening" };
      first.emitStdout(snapshot);
      expect(commands.at(-1)).toMatchObject({ epoch: 1, running: 0 });
      await client[end]();
      client.listen(2);
      await settle();
      const before = commands.length;
      first.emitStdout({
        ...snapshot,
        rev: 2,
        phase: "confirming",
        agent_message: "old reply",
        confirm_id: "old",
        confirm_action: "Send",
      });
      first.emitStdout({ ...snapshot, rev: 3, phase: "idle" });
      expect(commands).toHaveLength(before);
      first.emitStdout({ ...snapshot, session_gen: 2, rev: 4, phase: "connecting" });
      expect(commands).toHaveLength(before + 1);
      expect(commands.at(-1)).toMatchObject({
        epoch: 2,
        running: 1,
        speech: "",
        confirm: null,
      });
      client.submit("c2", "Continue");
      await settle();
      first.emitStdout({
        ...snapshot,
        session_gen: 2,
        rev: 5,
        agent_message: "new reply",
      });
      expect(commands.at(-1)).toMatchObject({ epoch: 2, speech: "new reply" });
      client.shutDown();
      host.close();
    }
  );

  it("tells every helper, before it starts, whether forbidden targets are allowed", async () => {
    const { client, host, first, second } = listeningClient();
    client.listen(1);
    await settle();
    expect(types(first.written).indexOf("set_allow_sensitive")).toBeLessThan(
      types(first.written).indexOf("start")
    );
    expect(allowed(first.written)).toEqual([false]);
    host.setAllowSensitive(true);
    host.setAllowSensitive(true);
    expect(allowed(first.written)).toEqual([false, true]);
    await client.stop();
    first.emitExit();
    client.listen(2);
    await settle();
    expect(allowed(second.written)).toEqual([true]);
    expect(types(second.written).indexOf("set_allow_sensitive")).toBeLessThan(
      types(second.written).indexOf("start")
    );
    host.setAllowSensitive(false);
    expect(allowed(second.written)).toEqual([true, false]);
    client.shutDown();
    host.close();
  });

  it("accepts the first snapshot from a restarted helper after stop", async () => {
    const { client, host, commands, first, second } = listeningClient();
    const generations: number[] = [];
    host.onSnapshot((s) => generations.push(s.sessionGen));
    client.listen(1);
    await settle();
    const snapshot = { type: "snapshot", session_gen: 2, rev: 4, phase: "listening" };
    first.emitStdout(snapshot);
    await client.stop();
    first.emitExit();
    client.listen(2);
    await settle();
    second.emitStdout({ ...snapshot, session_gen: 1, rev: 1, agent_message: "new" });
    expect(generations).toEqual([2, 3]);
    expect(commands.at(-1)).toMatchObject({ epoch: 2, speech: "new" });
    client.shutDown();
    host.close();
  });

  it("counts the exit snapshot when the helper dies before its first frame", async () => {
    const { client, host, commands, first, second } = listeningClient();
    const generations: number[] = [];
    host.onSnapshot((s) => generations.push(s.sessionGen));
    client.listen(1);
    await settle();
    first.emitExit();
    expect(generations).toEqual([1]);
    await client.stop();
    client.listen(2);
    await settle();
    second.emitStdout({
      type: "snapshot",
      session_gen: 1,
      rev: 1,
      phase: "listening",
      agent_message: "restarted",
    });
    expect(generations).toEqual([1, 2]);
    expect(commands.at(-1)).toMatchObject({ epoch: 2, speech: "restarted" });
    client.shutDown();
    host.close();
  });

  it("defaults to Skydive and uses Live Control when the helper is absent", () => {
    const liveListen = vi.fn();
    const skyListen = vi.fn();
    const engines = {
      liveControl: makeCua({ listen: liveListen }),
      engine: () => defaultCommaClientSettings.quickControlComputerEngine,
    };
    new QuickCuaRouter({
      ...engines,
      skydive: makeCua({ listen: skyListen }),
    }).listen(1, "wsp");
    expect(skyListen).toHaveBeenCalledWith(1, "wsp");
    new QuickCuaRouter({ ...engines, skydive: undefined }).listen(2, "wsp");
    expect(liveListen).toHaveBeenCalledWith(2, "wsp");
  });

  it("routes listen calls to selected engine and keeps engine stable per listening", () => {
    let selected: "live_control" | "skydive" = "live_control";
    const liveListen = vi.fn();
    const liveStop = vi.fn(async () => undefined);
    const skyStop = vi.fn(async () => undefined);
    const skyListen = vi.fn();
    const skyConfirm = vi.fn();
    const skyDismiss = vi.fn();

    const router = new QuickCuaRouter({
      liveControl: makeCua({ listen: liveListen, stop: liveStop }),
      skydive: makeCua({
        skydive: true,
        liveAudio: true,
        listen: skyListen,
        dismiss: skyDismiss,
        stop: skyStop,
        confirmReply: skyConfirm,
      }),
      engine: () => selected,
    });

    router.listen(1, "wsp");
    expect(liveListen).toHaveBeenCalledWith(1, "wsp");
    skyStop.mockClear();
    selected = "skydive";
    expect(router.skydive).toBe(true);
    expect(router.liveAudio).toBe(true);
    router.listen(2, "wsp");
    expect(liveStop).toHaveBeenCalledTimes(1);
    expect(skyListen).toHaveBeenCalledWith(2, "wsp");
    router.confirmReply("cmd_1", false);
    expect(skyConfirm).toHaveBeenCalledWith("cmd_1", false);

    selected = "live_control";
    expect(router.skydive).toBe(false);
    expect(router.liveAudio).toBe(false);
    router.dismiss();
    router.listen(3, "wsp");
    expect(skyStop).toHaveBeenCalledTimes(1);
    expect(skyDismiss).toHaveBeenCalledTimes(1);
    expect(liveListen).toHaveBeenLastCalledWith(3, "wsp");
  });
});

describe("SkydiveOverlayWindow", () => {
  it("keeps the capsule inside the overlay margins up to 440 pixels", () => {
    expect(skydivePillLimit(480)).toBe(440);
    expect(skydivePillLimit(600)).toBe(440);
    expect(skydivePillLimit(400)).toBe(360);
  });

  it("projects takeover and annotation controls independently of Dry Run", () => {
    expect(
      parseSkydiveSnapshot({
        paused_by_user: true,
        mic_on: true,
        annotations_count: 2,
        dry_run: false,
      })
    ).toMatchObject({
      paused: true,
      micOn: true,
      annotationsCount: 2,
      dryRun: false,
    });
  });
  it("pushes cuaStatus updates and handles comma-skydive:// navigation actions", () => {
    const scripts: string[] = [];
    const navHandlers: Array<(event: { preventDefault(): void }, url: string) => void> =
      [];
    let loadHandler: (() => void) | undefined;
    let shown = false;

    const fakeWin: SkydiveOverlayWindowLike = {
      isDestroyed: () => false,
      setBounds: vi.fn(),
      setAlwaysOnTop: vi.fn(),
      setIgnoreMouseEvents: vi.fn(),
      showInactive: () => {
        shown = true;
      },
      hide: () => {
        shown = false;
      },
      destroy: vi.fn(),
      loadURL: async () => undefined,
      on: vi.fn(),
      webContents: {
        executeJavaScript: async (code) => {
          scripts.push(code);
        },
        on: (event, listener) => {
          if (event === "did-finish-load") loadHandler = listener as () => void;
          if (event === "will-navigate")
            navHandlers.push(
              listener as (event: { preventDefault(): void }, url: string) => void
            );
        },
      },
    };

    const onCancel = vi.fn();
    const onDismiss = vi.fn();
    const onConfirmReply = vi.fn();
    const registered = new Map<string, () => void>();
    const shortcut = {
      register: vi.fn((accel: string, cb: () => void) => {
        registered.set(accel, cb);
        return true;
      }),
      unregister: vi.fn((accel: string) => {
        registered.delete(accel);
      }),
    };
    const onControl = vi.fn();
    const writeClipboard = vi.fn();
    const onAction = vi.fn();
    const overlay = new SkydiveOverlayWindow({
      writeClipboard,
      onAction,
      onControl,
      onCancel,
      onDismiss,
      onConfirmReply,
      getWorkArea: () => ({ x: 0, y: 0, width: 1920, height: 1080 }),
      createWindow: () => fakeWin,
      shortcut,
    });

    overlay.show(3, {
      label: "Quick Control Computer",
      listening: "Say what to do",
      working: "Working",
      stop: "Stop",
      stopped: "Stopped",
      confirmTitle: "Confirm action",
      confirmContinue: "Continue",
      confirmCancel: "Cancel",
    });
    expect(shown).toBe(true);
    expect(fakeWin.setIgnoreMouseEvents).toHaveBeenCalledWith(true, { forward: true });
    expect(shortcut.register).toHaveBeenCalledWith(
      "CommandOrControl+Alt+End",
      expect.any(Function)
    );
    expect(shortcut.register).not.toHaveBeenCalledWith("Escape", expect.any(Function));
    loadHandler?.();
    expect(scripts).toHaveLength(1);

    const preventDefault = vi.fn();
    navHandlers[0]?.(
      { preventDefault },
      "comma-skydive://action?type=interactive&on=1"
    );
    expect(fakeWin.setIgnoreMouseEvents).toHaveBeenLastCalledWith(false, undefined);
    navHandlers[0]?.(
      { preventDefault },
      "comma-skydive://action?type=interactive&on=0"
    );
    expect(fakeWin.setIgnoreMouseEvents).toHaveBeenLastCalledWith(true, {
      forward: true,
    });

    overlay.apply({
      type: "cuaStatus",
      epoch: 3,
      running: 1,
      steps: [
        { text: "Opening settings", state: "working" },
        {
          text: "Could not open file",
          state: "failed",
          copyText: "Original follow-up",
        },
      ],
      speech: "Ready for review",
      level: 0.3,
      confirm: { id: "c1", action: "Click OK", remainingMs: 4000, totalMs: 5000 },
    });
    for (const epoch of [2, 3]) {
      navHandlers[0]?.(
        { preventDefault },
        `comma-skydive://action?type=control&epoch=${epoch}&action=send_text&value=a%2Bb`
      );
    }
    expect(onControl).toHaveBeenCalledExactlyOnceWith("send_text", "a+b");
    navHandlers[0]?.(
      { preventDefault },
      "comma-skydive://action?type=control&epoch=3&action=resume"
    );
    expect(onControl).toHaveBeenLastCalledWith("resume", "");
    for (const query of [
      "epoch=2&index=1",
      "epoch=3&index=0",
      "epoch=3&index=8",
      "epoch=3&index=1&text=ignored",
    ]) {
      navHandlers[0]?.({ preventDefault }, `comma-skydive://action?type=copy&${query}`);
    }
    expect(writeClipboard).toHaveBeenCalledExactlyOnceWith("Original follow-up");
    expect(scripts.at(-1)).toContain("Opening settings");
    expect(scripts.at(-1)).toContain("Click OK");
    expect(scripts.at(-1)).toContain("Ready for review");

    navHandlers[0]?.(
      { preventDefault },
      "comma-skydive://action?type=confirm&id=c1&continue=1"
    );
    expect(preventDefault).toHaveBeenCalled();
    expect(onConfirmReply).toHaveBeenCalledWith("c1", true);

    writeClipboard.mockClear();
    overlay.apply({
      type: "cuaStatus",
      epoch: 3,
      running: 0,
      steps: [{ text: "Connect ChatGPT", state: "failed" }],
      actions: [{ id: "open_debug_settings", label: "Open Settings", primary: true }],
    });
    expect(scripts.at(-1)).toContain("Open Settings");
    for (const epoch of [2, 3])
      navHandlers[0]?.(
        { preventDefault },
        `comma-skydive://action?type=cuaAction&epoch=${epoch}&action=open_debug_settings`
      );
    expect(onAction).toHaveBeenCalledExactlyOnceWith("open_debug_settings");
    expect(writeClipboard).not.toHaveBeenCalled();

    navHandlers[0]?.({ preventDefault }, "comma-skydive://action?type=stop");
    expect(onCancel).toHaveBeenCalledTimes(1);
    expect(overlay.visible).toBe(false);
    expect(shortcut.register).toHaveBeenCalledWith(
      "CommandOrControl+Alt+End",
      expect.any(Function)
    );
    expect(shortcut.register).not.toHaveBeenCalledWith("Escape", expect.any(Function));
    expect(shortcut.unregister).toHaveBeenCalledWith("CommandOrControl+Alt+End");

    overlay.close();
  });

  it("registers CommandOrControl+Alt+End (never bare Escape) for emergency stop and triggers cancel", () => {
    const callbacks = new Map<string, () => void>();
    const fakeWin: SkydiveOverlayWindowLike = {
      isDestroyed: () => false,
      setBounds: vi.fn(),
      setAlwaysOnTop: vi.fn(),
      setIgnoreMouseEvents: vi.fn(),
      showInactive: vi.fn(),
      hide: vi.fn(),
      destroy: vi.fn(),
      loadURL: async () => undefined,
      on: vi.fn(),
      webContents: {
        executeJavaScript: async () => undefined,
        on: vi.fn(),
      },
    };
    const onCancel = vi.fn();
    const shortcut = {
      register: vi.fn((accel: string, cb: () => void) => {
        callbacks.set(accel, cb);
        return true;
      }),
      unregister: vi.fn((accel: string) => {
        callbacks.delete(accel);
      }),
    };
    const overlay = new SkydiveOverlayWindow({
      onCancel,
      onDismiss: vi.fn(),
      onConfirmReply: vi.fn(),
      getWorkArea: () => ({ x: 0, y: 0, width: 1920, height: 1080 }),
      createWindow: () => fakeWin,
      shortcut,
    });
    overlay.show(9, {
      label: "Quick Control Computer",
      listening: "Say what to do",
      working: "Working",
      stop: "Stop",
      stopped: "Stopped",
    });
    expect(shortcut.register).not.toHaveBeenCalledWith("Escape", expect.any(Function));
    expect(shortcut.register).toHaveBeenCalledWith(
      "CommandOrControl+Alt+End",
      expect.any(Function)
    );
    callbacks.get("CommandOrControl+Alt+End")?.();
    expect(onCancel).toHaveBeenCalledTimes(1);
    expect(shortcut.unregister).toHaveBeenCalledWith("CommandOrControl+Alt+End");
    overlay.close();
  });
});

describe("SkydiveHost crash recovery snapshot", () => {
  it("emits error snapshot with monotonic sessionGen and rev when helper crashes mid-session", async () => {
    let stdoutHandler: ((chunk: Buffer | string) => void) | undefined;
    let exitHandler: (() => void) | undefined;
    const child: SkydiveChild = {
      stdin: { write: vi.fn(), end: vi.fn() },
      stdout: {
        on: (event, listener) => {
          if (event === "data") stdoutHandler = listener;
        },
      },
      on: (event, listener) => {
        if (event === "exit") exitHandler = listener;
      },
      once: vi.fn(),
      kill: vi.fn(),
    };
    const host = new SkydiveHost({
      path: () => "/tmp/fake-skydive-host",
      store: {
        load: async () => undefined,
        save: async () => undefined,
        clear: async () => undefined,
      },
      openUrl: vi.fn(),
      spawn: () => child,
    });
    const snapshots: SkydiveSnapshot[] = [];
    host.onSnapshot((s) => snapshots.push(s));
    await host.start({ dryRun: false });
    stdoutHandler?.(
      `${JSON.stringify({
        type: "snapshot",
        session_gen: 3,
        rev: 12,
        phase: "working",
        activity: "Clicking button",
      })}\n`
    );
    exitHandler?.();
    const crash = snapshots.at(-1);
    expect(crash?.phase).toBe("error");
    expect(crash?.sessionGen).toBe(3);
    expect(crash?.rev).toBe(13);
    expect(crash?.lastError).toBe("Skydive stopped.");
  });
});
