import { EventEmitter } from "node:events";
import { homedir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";
import { fileURLToPath } from "node:url";
import { expect, it, vi } from "vitest";

const script = new URL(
  "../../../../../pion/packages/comma_skydive_host/scripts/skydive-live-smoke.mjs",
  import.meta.url
);
const { smoke } = await import(script.href);

it("rejects ambiguous mode and default Codex credentials before spawning", async () => {
  const launch = vi.fn();
  for (const args of [
    ["--selftest", "--live"],
    ["--live", "--auth-file", join(homedir(), ".codex", "auth.json")],
  ]) {
    expect(await smoke(["--bin", "PRIVATE", ...args], launch)).toMatchObject({
      ok: false,
      errors: ["invalid_arguments"],
    });
  }
  expect(launch).not.toHaveBeenCalled();
});

it.each([
  { mic_on: true, mic_frames_sent: 2, requireMic: false, ok: true },
  { mic_on: false, mic_frames_sent: 0, requireMic: false, ok: true },
  { mic_on: false, mic_frames_sent: 0, requireMic: true, ok: false },
  { mic_on: true, mic_frames_sent: 0, requireMic: false, ok: false },
  { mic_on: true, mic_frames_sent: 2, requireMic: true, ok: true },
  ...[false, true].map((offline) => ({
    mic_on: true,
    mic_frames_sent: 2,
    requireMic: false,
    ok: !offline,
    offline,
  })),
])(
  "dry run with mic=$mic_on frames=$mic_frames_sent required=$requireMic",
  async (scenario) => {
    const { mic_on, mic_frames_sent, requireMic, ok } = scenario;
    const done = "offline" in scenario;
    const offline = done && scenario.offline;
    const child = Object.assign(new EventEmitter(), {
      stdin: new PassThrough(),
      stdout: new PassThrough(),
    });
    const sent: Record<string, unknown>[] = [];
    child.stdin.on("data", (data) => {
      const m = JSON.parse(data.toString());
      sent.push(m);
      if (m.type === "shutdown") child.emit("exit", 0);
    });
    const timers = new Map<number, () => void>();
    const result = smoke(
      [
        "--live",
        ...(requireMic ? ["--require-mic"] : []),
        "--bin",
        "mock",
        "--auth-file",
        fileURLToPath(script),
        "--prompt",
        "PRIVATE",
        "--follow-up",
        "PRIVATE",
        "--duration",
        "0.05",
      ],
      () => child,
      {
        readFileSync: (path: string) => path,
        realpathSync: (path: string) => path,
        statSync: (path: string) => ({ dev: 1, ino: path, isFile: () => true }),
      },
      {
        setTimeout: (fn: () => void, ms: number) => {
          timers.set(ms, fn);
          return ms;
        },
        clearTimeout: (ms: number) => timers.delete(ms),
      }
    );
    const emit = (frame: object) =>
      child.stdout.write(
        JSON.stringify({ ...frame, token: "PRIVATE", agent_message: "PRIVATE" }) + "\n"
      );
    expect(sent.map((m) => m.type)).toEqual(["configure", "auth_import_file"]);
    emit({ type: "auth_state", status: "signed_in" });
    emit({ type: "snapshot", phase: "connecting", dry_run: true });
    for (const frames_sent of [1, 6])
      emit({
        type: "snapshot",
        phase: "working",
        frames_sent,
        mic_on,
        mic_frames_sent,
        dry_run: true,
      });
    emit({
      type: "text_status",
      submission_id: sent.at(-1)?.submission_id,
      status: "accepted",
    });
    if (done) {
      for (const online of offline ? [true, false, false] : [true])
        emit({ type: "snapshot", phase: "done", online, dry_run: true });
    }
    timers.get(50)?.();
    const summary = await result;
    expect(child.stdout.destroyed).toBe(true);
    expect(sent[2]).toMatchObject({ type: "start", dry_run: true });
    expect(sent.slice(3).map((m) => m.type)).toEqual(["send_text", "stop", "shutdown"]);
    expect(JSON.stringify(summary)).not.toContain("PRIVATE");
    expect(summary).toMatchObject({
      ok,
      mic_on,
      mic_frames_sent,
      video_updates: 2,
      ...(!mic_on ? { mic_unavailable: true } : {}),
      frames_sent: 6,
      follow_up_acked: true,
      phases: done ? ["connecting", "working", "done"] : ["connecting", "working"],
      disconnects: offline ? 1 : 0,
      connect_ms: expect.any(Number),
      first_frame_ms: expect.any(Number),
      errors: offline ? ["incomplete_session"] : ok ? [] : ["missing_mic_audio"],
    });
  }
);

it("rejects CODEX_HOME and byte-identical credential copies before launch", async () => {
  const launch = vi.fn();
  const home = join(homedir(), "custom-codex");
  vi.stubEnv("CODEX_HOME", home);
  try {
    for (const path of [join(home, "auth.json"), join(homedir(), "copied.json")]) {
      const result = await smoke(
        ["--live", "--bin", "mock", "--auth-file", path],
        launch,
        {
          realpathSync: (name: string) => name,
          statSync: (name: string) => ({
            dev: 1,
            ino: name,
            size: 7,
            isFile: () => true,
          }),
          readFileSync: () => "PRIVATE",
        }
      );
      expect(result.errors).toEqual(["invalid_arguments"]);
      expect(JSON.stringify(result)).not.toContain("PRIVATE");
    }
    expect(launch).not.toHaveBeenCalled();
  } finally {
    vi.unstubAllEnvs();
  }
});

it("destroys inherited stdout when a timed out host requires a forced exit", async () => {
  const child = Object.assign(new EventEmitter(), {
    stdin: new PassThrough(),
    stdout: new PassThrough(),
    kill: vi.fn((signal: string) => {
      if (signal === "SIGKILL") child.emit("exit", null);
    }),
  });
  const timers = new Map<number, () => void>();
  const result = smoke(
    ["--selftest", "--bin", "mock"],
    () => child,
    {},
    {
      setTimeout: (fn: () => void, ms: number) => {
        timers.set(ms, fn);
        return ms;
      },
      clearTimeout: (ms: number) => timers.delete(ms),
    }
  );
  for (const delay of [30000, 2000, 1000]) timers.get(delay)?.();
  expect(child.stdout.destroyed).toBe(true);
  expect((await result).errors).toContain("shutdown_timeout");
});
