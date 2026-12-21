// Live mode sends real screen and audio to the configured service. Dry run disables input actions.
import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { resolve } from "node:path";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

const phases = new Set([
  "idle",
  "connecting",
  "listening",
  "working",
  "confirming",
  "done",
  "error",
]);
const count = (n) => (Number.isSafeInteger(n) && n > 0 ? n : 0);

const forbidden = (name) => /(?:^|[\\/])\.codex[\\/]auth\.json$/i.test(name);

function parse(args, files) {
  const string = { type: "string" };
  const { values: v } = parseArgs({
    args,
    options: {
      live: { type: "boolean" },
      "require-mic": { type: "boolean" },
      selftest: { type: "boolean" },
      bin: string,
      "auth-file": string,
      "follow-up": string,
      prompt: string,
      duration: string,
      signaling: string,
    },
  });
  if (!!v.selftest === !!v.live || !v.bin) throw Error();
  if (v.selftest) {
    if (Object.keys(v).length !== 2) throw Error();
    return v;
  }
  const seconds = Number(v.duration ?? 30);
  if (!Number.isFinite(seconds) || seconds <= 0 || seconds > 3600) throw Error();
  const path = resolve(v["auth-file"]);
  const blocked = new Set([resolve(homedir(), ".codex/auth.json")]);
  if (process.env.CODEX_HOME) blocked.add(resolve(process.env.CODEX_HOME, "auth.json"));
  if (blocked.has(path) || forbidden(path)) throw Error();
  const auth = files.realpathSync(path);
  if (blocked.has(auth) || forbidden(auth)) throw Error();
  const file = files.statSync(auth);
  if (!file.isFile()) throw Error();
  const digest = (name) =>
    createHash("sha256").update(files.readFileSync(name)).digest();
  for (const name of blocked) {
    let other;
    try {
      other = files.statSync(name);
    } catch (err) {
      if (err.code === "ENOENT") continue;
      throw err;
    }
    if (other.dev === file.dev && other.ino === file.ino) throw Error();
    if (other.size === file.size && digest(name).equals(digest(auth))) throw Error();
  }
  return { ...v, auth, seconds };
}

const mediaCounters = { mic_on: false, mic_frames_sent: 0, video_updates: 0 };

async function run(v, launch, clock) {
  const begin = performance.now();
  const elapsed = () => Math.round(performance.now() - begin);
  const result = {
    mode: v.live ? "live" : "selftest",
    ok: false,
    duration_ms: 0,
    frames_sent: 0,
    errors: [],
    ...mediaCounters,
    ...(v.live
      ? {
          connect_ms: null,
          first_frame_ms: null,
          phases: [],
          disconnects: 0,
          follow_up_acked: false,
        }
      : { audio_rx_samples: 0 }),
  };
  const child = launch(v.bin, v.live ? [] : ["--selftest"], {
    stdio: ["pipe", "pipe", "ignore"],
    windowsHide: true,
  });
  let stopping = false,
    started = false,
    sent = false,
    tested = false,
    connected = false;
  let timer, terminate, kill;
  const write = (obj) => child.stdin.write(JSON.stringify(obj) + "\n");
  function stop(error) {
    if (stopping) return;
    stopping = true;
    if (error) result.errors.push(error);
    clock.clearTimeout(timer);
    if (v.live && child.stdin.writable) {
      write({ type: "stop" });
      write({ type: "shutdown" });
    }
    child.stdin.end();
    terminate = clock.setTimeout(() => {
      result.errors.push("shutdown_timeout");
      child.kill("SIGTERM");
      kill = clock.setTimeout(() => {
        child.stdout.destroy();
        child.kill("SIGKILL");
      }, 1000);
    }, 2000);
  }
  const interrupt = () => stop("interrupted");
  process.once("SIGINT", interrupt);
  process.once("SIGTERM", interrupt);
  // Descendants may keep a copy of the pipe open after the host exits.
  const exited = new Promise((done) => {
    child.once("exit", done);
    child.once("error", () => {
      if (!child.pid) {
        result.errors.push("spawn_failed");
        done(null);
      } else stop("host_failed");
    });
  });
  child.stdin.on("error", () => stop("pipe_failed"));
  timer = clock.setTimeout(() => stop("timeout"), 30000);
  const lines = createInterface({ input: child.stdout, crlfDelay: Infinity });
  lines.on("line", (line) => {
    if (stopping) return;
    let m;
    try {
      m = JSON.parse(line);
    } catch {
      return;
    }
    if (!m || typeof m !== "object") return;
    if (v.selftest) {
      if (m.selftest === "ok") {
        result.frames_sent = count(m.frames_sent);
        result.audio_rx_samples = count(m.pulled_pcm);
        tested = result.frames_sent > 0 && result.audio_rx_samples > 0;
      } else if (m.selftest === "fail") stop("selftest_failed");
      return;
    }
    if (m.type === "auth_state" && !started) {
      if (m.status === "error") return stop("auth_failed");
      if (m.status !== "signed_in") return;
      started = true;
      write({ type: "start", dry_run: true, prompt: v.prompt ?? "", voice_mode: true });
      clock.clearTimeout(timer);
      timer = clock.setTimeout(() => stop(), v.seconds * 1000);
      return;
    }
    if (!started) return;
    if (m.type === "text_status" && sent && m.submission_id === "smoke") {
      if (m.status === "accepted") result.follow_up_acked = true;
      if (["failed", "unconfirmed"].includes(m.status)) stop("follow_up_failed");
    }
    if (m.type !== "snapshot" || !phases.has(m.phase)) return;
    if (m.dry_run !== true) return stop("dry_run_required");
    if (result.phases.at(-1) !== m.phase && result.phases.length < 128)
      result.phases.push(m.phase);
    if (
      connected &&
      (["idle", "error", "connecting"].includes(m.phase) ||
        (m.phase === "done" && m.online === false))
    ) {
      result.disconnects++;
      connected = false;
    }
    if (m.phase === "error" || m.last_error) return stop("session_error");
    if (m.mic_on === true) result.mic_on = true;
    result.mic_frames_sent = Math.max(result.mic_frames_sent, count(m.mic_frames_sent));
    if (count(m.frames_sent) > result.frames_sent) result.video_updates++;
    result.frames_sent = Math.max(result.frames_sent, count(m.frames_sent));
    if (result.frames_sent) result.first_frame_ms ??= elapsed();
    if (["working", "listening", "confirming"].includes(m.phase)) {
      connected = true;
      result.connect_ms ??= elapsed();
      if (v["follow-up"] && !sent) {
        sent = true;
        write({ type: "send_text", submission_id: "smoke", text: v["follow-up"] });
      }
    }
  });
  if (v.live) {
    write({
      type: "configure",
      mock_mode: false,
      dry_run: true,
      signaling_url: v.signaling,
    });
    write({ type: "auth_import_file", path: v.auth });
  }
  const code = await exited;
  // A selftest summary can still be buffered when exit fires.
  if (v.selftest && code === 0 && !tested && !child.stdout.readableEnded) {
    await new Promise((done) => {
      const grace = clock.setTimeout(done, 250);
      child.stdout.once("end", () => {
        clock.clearTimeout(grace);
        done();
      });
    });
  }
  lines.close();
  child.stdout.destroy();
  for (const handle of [timer, terminate, kill]) clock.clearTimeout(handle);
  process.off("SIGINT", interrupt);
  process.off("SIGTERM", interrupt);
  if (code !== 0 || (v.live && !stopping)) result.errors.push("host_exit");
  if (
    v.live &&
    (!result.frames_sent || result.connect_ms === null || result.disconnects)
  )
    result.errors.push("incomplete_session");
  if (v.live && !result.mic_on) result.mic_unavailable = true;
  if (v.live && (result.mic_on ? !result.mic_frames_sent : v["require-mic"]))
    result.errors.push("missing_mic_audio");
  if (v.live && result.video_updates < 2) result.errors.push("video_stalled");
  if (v.live && v["follow-up"] && !result.follow_up_acked)
    result.errors.push("missing_ack");
  if (v.selftest && !tested) result.errors.push("missing_media");
  result.ok = result.errors.length === 0;
  result.duration_ms = elapsed();
  return result;
}

// Only fixed codes and validated counters cross stdout. Never forward child output or exceptions.
export async function smoke(
  args,
  launch = spawn,
  files = { realpathSync, statSync, readFileSync },
  clock = globalThis
) {
  let options;
  try {
    options = parse(args, files);
  } catch {
    return {
      mode: args.includes("--live") ? "live" : "selftest",
      ok: false,
      duration_ms: 0,
      frames_sent: 0,
      ...mediaCounters,
      errors: ["invalid_arguments"],
    };
  }
  return run(options, launch, clock);
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const summary = await smoke(process.argv.slice(2)).catch(() => ({
    ok: false,
    ...mediaCounters,
    errors: ["host_failed"],
  }));
  console.log(JSON.stringify(summary));
  process.exitCode = summary.ok ? 0 : 1;
}
