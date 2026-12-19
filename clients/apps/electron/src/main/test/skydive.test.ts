import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { QuickCuaCommand } from "../../quick-chat-host/messages";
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
  type SkydiveOverlayWindowLike,
} from "../skydive-overlay-win";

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
    expect(fake.written[1]?.type).toBe("auth_login");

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

    host.close();
    expect(fake.ended).toBe(true);
  });
});

describe("SkydiveClient and QuickCuaRouter", () => {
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

  it("routes listen calls to selected engine and keeps engine stable per listening", () => {
    let selected: "live_control" | "skydive" = "live_control";
    const liveListen = vi.fn();
    const liveDismiss = vi.fn();
    const skyListen = vi.fn();
    const skyConfirm = vi.fn();
    const skyDismiss = vi.fn();

    const router = new QuickCuaRouter({
      liveControl: makeCua({ listen: liveListen, dismiss: liveDismiss }),
      skydive: makeCua({
        skydive: true,
        liveAudio: true,
        listen: skyListen,
        dismiss: skyDismiss,
        confirmReply: skyConfirm,
      }),
      engine: () => selected,
    });

    router.listen(1, "wsp");
    expect(liveListen).toHaveBeenCalledWith(1, "wsp");
    selected = "skydive";
    expect(router.skydive).toBe(true);
    expect(router.liveAudio).toBe(true);
    router.listen(2, "wsp");
    expect(liveDismiss).toHaveBeenCalledTimes(1);
    expect(skyListen).toHaveBeenCalledWith(2, "wsp");
    router.confirmReply("cmd_1", false);
    expect(skyConfirm).toHaveBeenCalledWith("cmd_1", false);

    selected = "live_control";
    expect(router.skydive).toBe(false);
    expect(router.liveAudio).toBe(false);
    router.dismiss();
    router.listen(3, "wsp");
    expect(skyDismiss).toHaveBeenCalledTimes(1);
    expect(liveListen).toHaveBeenLastCalledWith(3, "wsp");
  });
});

describe("SkydiveOverlayWindow", () => {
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
    const overlay = new SkydiveOverlayWindow({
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
      steps: [{ text: "Opening settings", state: "working" }],
      speech: "Ready for review",
      level: 0.3,
      confirm: { id: "c1", action: "Click OK", remainingMs: 4000, totalMs: 5000 },
    });
    expect(scripts.at(-1)).toContain("Opening settings");
    expect(scripts.at(-1)).toContain("Click OK");
    expect(scripts.at(-1)).toContain("Ready for review");

    navHandlers[0]?.(
      { preventDefault },
      "comma-skydive://action?type=confirm&id=c1&continue=1"
    );
    expect(preventDefault).toHaveBeenCalled();
    expect(onConfirmReply).toHaveBeenCalledWith("c1", true);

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
