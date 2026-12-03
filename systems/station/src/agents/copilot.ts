// GitHub Copilot driver: one Node process per session, under a runner whose id comes from the session key, running
// `assets/agents/copilot-bridge.mjs` on GitHub's Copilot SDK (`@microsoft/copilot-sdk`).
//
// NOTE: Does NOT import `./profiles.ts` (avoiding `@comma/mesh` native addon) so `connector/runtime-discovery.ts` can
// import SDK/auth helpers cleanly.
import { execFile } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { access, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { wall } from "../ops/fibers.ts";
import { log } from "../ops/log.ts";
import { endCommand, startCommand } from "../ops/processes.ts";
import { platform } from "../platform/index.ts";
import {
  ACP_OPEN_MS,
  ACP_STALL_MS,
  MCP_TOKEN_VAR,
  MCP_URL_VAR,
  SESSION_ID_RE,
  failureOf,
  isMachineProfile,
  keptSessionsDir,
  keptTranscriptPath,
  profileCustomEnv,
  profileModelOf,
} from "./acp.ts";
import { BridgeLive, bridgeOutcome, type BridgeLiveState } from "./cursor.ts";
import { chars } from "./live.ts";
import { copilotConfigDir, copilotMachineDir, type Env } from "./machine-logins.ts";
import { AgentProcess, findRunner, runnerId } from "./process.ts";
import {
  cleanEnv,
  uuid,
  type AgentDriver,
  type AgentSession,
  type FailureReason,
  type OpenOptions,
  type RuntimeEvent,
  type RuntimeKind,
} from "./runtime.ts";

type Json = any;

export const SCRUBBED_BASE = ["COMMA_COPILOT_SDK", "COMMA_COPILOT_TOKEN"];
export const SCRUBBED_ISOLATED = [
  ...SCRUBBED_BASE,
  "COPILOT_HOME",
  "GITHUB_COPILOT_API_TOKEN",
  "COPILOT_API_URL",
  "COPILOT_GITHUB_TOKEN",
  "GH_TOKEN",
  "GITHUB_TOKEN",
  "GH_ENTERPRISE_TOKEN",
  "GITHUB_ENTERPRISE_TOKEN",
  "COPILOT_PROVIDERS_CONFIG",
  "COPILOT_PROVIDER_BASE_URL",
  "COPILOT_PROVIDER_API_KEY",
  "COPILOT_PROVIDER_TYPE",
  "COPILOT_SDK_DEFAULT_CONNECTION",
];

export const SDK_PACKAGE = "@microsoft/copilot-sdk";
export const BRIDGE = fileURLToPath(
  import.meta.url.endsWith(".ts") ? new URL("../../assets/agents/copilot-bridge.mjs", import.meta.url) : new URL("./copilot-bridge.mjs", import.meta.url),
);

export const copilotHome = (home: string) => join(home, "copilot");
export const sdkPrefix = (data: string) => join(data, "runtimes", "copilot");

const OPEN = "open";
const PROMPT = "prompt:";
const STEER = "steer:";
const GH_TOKEN_RE = /^(gho_|ghu_|github_pat_)/;

export function findCopilotSdkSync(data?: string, env: Env = process.env): string | null {
  const candidates: string[] = [];
  if (typeof env.COMMA_COPILOT_SDK === "string" && env.COMMA_COPILOT_SDK.trim() !== "") candidates.push(env.COMMA_COPILOT_SDK.trim());
  if (data) {
    candidates.push(
      join(sdkPrefix(data), "lib", "node_modules", ...SDK_PACKAGE.split("/")),
      join(sdkPrefix(data), "node_modules", ...SDK_PACKAGE.split("/")),
    );
  }
  for (const dir of candidates) {
    if (existsSync(join(dir, "package.json"))) return dir;
  }
  return null;
}

export async function findCopilotSdk(data?: string, env: Env = process.env): Promise<string | null> {
  return findCopilotSdkSync(data, env);
}

export function copilotSdkVersion(sdkDir: string): string | null {
  try {
    const v = JSON.parse(readFileSync(join(sdkDir, "package.json"), "utf8"))?.version;
    return typeof v === "string" && v !== "" ? v : null;
  } catch {
    return null;
  }
}

/// The station's instructions as Copilot is given them: MCP tools on the `comma` server are named `comma-<tool>`.
export const copilotRules = (instructions: string) =>
  `${instructions}${instructions === "" ? "" : "\n\n"}The station's tools (chat_post, chat_state and the others named in these instructions) are MCP tools named comma-<tool>: comma-chat_post and so on. Call one by that name without listing the server's tools first.`;

/// Reads a GitHub Copilot token from machine env or local Copilot credential files (`~/.copilot/github-token`,
/// `~/.config/github-copilot/{hosts.json,apps.json}`).
export function copilotMachineToken(env: Env): { token: string; user: string | null } | null {
  for (const key of ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"]) {
    const val = env[key]?.trim() ?? "";
    if (GH_TOKEN_RE.test(val)) return { token: val, user: null };
  }
  try {
    const tok = readFileSync(join(copilotMachineDir(env), "github-token"), "utf8").trim();
    if (tok !== "") return { token: tok, user: null };
  } catch {}
  for (const name of ["hosts.json", "apps.json"]) {
    const file = join(copilotConfigDir(env), name);
    try {
      if (!existsSync(file)) continue;
      const parsed: Json = JSON.parse(readFileSync(file, "utf8"));
      if (parsed && typeof parsed === "object") {
        for (const entry of Object.values(parsed)) {
          const tok = typeof (entry as Json)?.oauth_token === "string" ? (entry as Json).oauth_token.trim() : "";
          if (tok !== "") {
            const user = typeof (entry as Json)?.user === "string" && (entry as Json).user !== "" ? (entry as Json).user : null;
            return { token: tok, user };
          }
        }
      }
    } catch {}
  }
  return null;
}

export function copilotSignedIn(env: Env): { user: string | null } | null {
  const found = copilotMachineToken(env);
  return found !== null ? { user: found.user } : null;
}

/// Reads the GitHub CLI token via `gh auth token` when no explicit Copilot token file/env is present.
export function ghAuthToken(env: Env): Promise<string | null> {
  return new Promise((resolve) => {
    const r = platform.runnable("gh", ["auth", "token"], env as NodeJS.ProcessEnv);
    execFile(r.file, r.args, { env: env as NodeJS.ProcessEnv, timeout: 5_000, killSignal: "SIGKILL", windowsVerbatimArguments: r.windowsVerbatimArguments }, (error, stdout) => {
      if (error) return resolve(null);
      const tok = String(stdout).trim();
      resolve(tok !== "" ? tok : null);
    });
  });
}

export async function copilotProfileToken(profile: OpenOptions["profile"], env: Env): Promise<string | undefined> {
  const fromProfile = (profile.env as Record<string, unknown> | undefined)?.COPILOT_GITHUB_TOKEN;
  if (typeof fromProfile === "string" && fromProfile.trim() !== "") return fromProfile.trim();
  const kept = await readFile(join(copilotHome(profile.home), "github-token"), "utf8").then((t) => t.trim(), () => "");
  if (kept !== "") return kept;
  if (isMachineProfile(profile)) {
    const direct = copilotMachineToken(env)?.token;
    if (direct !== undefined) return direct;
    return (await ghAuthToken(env)) ?? undefined;
  }
  return undefined;
}

function usableModel(m: Json, requireChatType: boolean): boolean {
  if (typeof m?.id !== "string" || m.id === "") return false;
  if (m?.policy != null && m.policy.state !== "enabled") return false;
  if (m?.model_picker_enabled === false) return false;
  const type = m?.capabilities?.type;
  if (requireChatType ? type !== "chat" : type !== undefined && type !== "chat") return false;
  const supports = m?.capabilities?.supports;
  if (supports?.tool_calls === false || supports?.toolCalls === false) return false;
  return true;
}

/// Filters enabled chat models supporting tool calls from Copilot SDK `listModels()` or `/models` responses.
export function copilotChatModels(body: Json): string[] {
  const list = Array.isArray(body)
    ? body
    : Array.isArray(body?.models?.data)
      ? body.models.data
      : Array.isArray(body?.data)
        ? body.data
        : [];
  const requireChatType = !Array.isArray(body);
  const seen = new Set<string>();
  const out: string[] = [];
  for (const m of list) {
    if (!usableModel(m, requireChatType)) continue;
    const id = m.id as string;
    if (seen.has(id)) continue;
    seen.add(id);
    out.push(id);
  }
  return out;
}

/// One-shot model listing via `copilot-bridge.mjs --models`, passing the token over stdin (never in child env).
export async function copilotListModels(options: {
  sdk: string;
  token?: string;
  useLoggedInUser?: boolean;
  api?: string;
  node?: string;
  bridge?: string;
  env?: Env;
  timeoutMs?: number;
}): Promise<{ ok: true; models: string[] } | { ok: false; error: string; auth: boolean }> {
  const home = mkdtempSync(join(tmpdir(), "comma-copilot-models-"));
  const timeoutMs = options.timeoutMs ?? 35_000;
  const childEnv: Record<string, string> = {
    ...cleanEnv(SCRUBBED_ISOLATED),
    ...(options.env ? Object.fromEntries(Object.entries(options.env).filter((e): e is [string, string] => e[1] !== undefined && !SCRUBBED_ISOLATED.includes(e[0]))) : {}),
    COMMA_COPILOT_SDK: options.sdk,
  };
  let stdout = "";
  let stderr = "";
  let failed: string | null = null;
  try {
    await new Promise<void>((resolve) => {
      let child: ReturnType<typeof startCommand>;
      try {
        child = startCommand(options.node ?? process.execPath, [options.bridge ?? BRIDGE, "--models"], {
          env: childEnv,
          stdio: ["pipe", "pipe", "pipe"],
        });
      } catch (err) {
        failed = (err as Error).message;
        resolve();
        return;
      }
      let done = false;
      const finish = () => {
        if (done) return;
        done = true;
        cancel();
        resolve();
      };
      const cancel = wall.after(timeoutMs, () => {
        failed = `Copilot SDK listModels timed out after ${timeoutMs}ms`;
        try {
          endCommand(child, "SIGKILL");
        } catch {}
        finish();
      });
      child.stdout?.on("data", (c: Buffer) => {
        if (stdout.length < 4 * 1024 * 1024) stdout += c.toString("utf8");
      });
      child.stderr?.on("data", (c: Buffer) => {
        if (stderr.length < 256 * 1024) stderr += c.toString("utf8");
      });
      child.on("error", (err) => {
        failed = err.message;
        finish();
      });
      child.on("close", (code, signal) => {
        if (failed === null && (code !== 0 || signal !== null)) failed = stderr.trim() || `Copilot SDK bridge exited (${signal ?? code})`;
        finish();
      });
      child.stdin?.on("error", () => {});
      try {
        child.stdin?.end(
          `${JSON.stringify({
            ...(options.token ? { token: options.token } : {}),
            ...(options.useLoggedInUser ? { useLoggedInUser: true } : {}),
            ...(options.api ? { api: options.api } : {}),
            home,
          })}\n`,
        );
      } catch {}
    });
  } finally {
    try {
      rmSync(home, { recursive: true, force: true });
    } catch {}
  }
  const line = stdout.split("\n").map((l) => l.trim()).filter(Boolean).at(-1);
  if (line !== undefined) {
    try {
      const parsed: Json = JSON.parse(line);
      if (Array.isArray(parsed?.models)) return { ok: true, models: copilotChatModels(parsed.models) };
      if (typeof parsed?.error === "string") {
        return { ok: false, error: parsed.error, auth: failureOf(parsed.error) === "auth" || /"status"\s*:\s*(401|403)/.test(parsed.error) };
      }
    } catch {}
  }
  const err = failed ?? "Copilot SDK bridge returned no models";
  return { ok: false, error: err, auth: failureOf(err) === "auth" };
}

export const classifyFailure = (code: string, text: string): FailureReason => failureOf(`${code} ${text}`);

export type CopilotSnapshot = {
  runtime: "copilot";
  id: string;
  runner: string;
  turn: { busy: boolean; aborting: boolean };
  live: BridgeLiveState;
  model: string | null;
  effort: string | null;
};

export type CopilotDriverOptions = {
  data: string;
  node?: string;
  bridge?: string;
  sdk?: string;
  stallMs?: number;
};

type Waiting = { resolve: (answer: Json) => void; reject: (error: Error) => void };

export class CopilotDriver implements AgentDriver {
  private readonly data: string;
  private readonly node: string;
  private readonly bridge: string;
  private readonly sdk: string | undefined;
  readonly stallMs: number;
  private live = new Set<CopilotSession>();

  constructor(options: CopilotDriverOptions) {
    this.data = options.data;
    this.node = options.node ?? process.execPath;
    this.bridge = options.bridge ?? BRIDGE;
    this.sdk = options.sdk;
    this.stallMs = options.stallMs ?? ACP_STALL_MS;
  }

  runtime(): RuntimeKind {
    return "copilot";
  }

  async open(options: OpenOptions, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const home = options.profile.home;
    const sessions = keptSessionsDir(home, "copilot");
    mkdirSync(sessions, { recursive: true });
    const sdk = this.sdk ?? (await findCopilotSdk(this.data, process.env as Env));
    if (sdk === null) throw new Error("GitHub Copilot SDK (@microsoft/copilot-sdk) is not installed");
    if (options.resume !== undefined) {
      const kept = keptTranscriptPath(home, "copilot", options.resume);
      if (kept === null || !(await access(kept).then(() => true, () => false))) throw new Error(`no GitHub Copilot session ${options.resume}`);
    }
    const machine = isMachineProfile(options.profile);
    const token = await copilotProfileToken(options.profile, process.env as Env);
    if (!machine && token === undefined) {
      throw new Error("GitHub Copilot is not signed in on this profile: sign in with `gh auth login` or set COPILOT_GITHUB_TOKEN");
    }
    const env: Record<string, string> = {
      ...cleanEnv(machine ? SCRUBBED_BASE : SCRUBBED_ISOLATED),
      ...profileCustomEnv(options.profile, options.route),
    };
    delete env.COPILOT_GITHUB_TOKEN;
    env.COMMA_COPILOT_SDK = sdk;
    if (token !== undefined) env.COMMA_COPILOT_TOKEN = token;
    env[MCP_TOKEN_VAR] = options.mcpToken;
    env[MCP_URL_VAR] = options.mcpUrl;

    const model = options.model ?? profileModelOf(options.profile) ?? null;
    const effort = options.effort ?? null;

    let failed = false;
    const session = new CopilotSession(this, "", { busy: false, aborting: false, closed: false }, undefined, (e) => {
      if (!failed) events(e);
    }, model, effort);
    const proc = await AgentProcess.start(
      this.data,
      runnerId("copilot", options.key),
      this.node,
      [this.bridge],
      env,
      options.cwd,
      session.processOptions(`copilot ${options.key}`),
    );
    session.attach(proc);
    try {
      const opened = await session.request(OPEN, "open", {
        cwd: options.cwd,
        ...(options.resume !== undefined ? { resume: options.resume } : {}),
        ...(model !== null ? { model } : {}),
        ...(effort !== null ? { effort } : {}),
        mcpUrl: options.mcpUrl,
        instructions: copilotRules(options.instructions),
        own: copilotHome(home),
        sessions,
        useLoggedInUser: machine && token === undefined,
      });
      const id = typeof opened?.session === "string" ? opened.session : "";
      if (!SESSION_ID_RE.test(id)) throw new Error("GitHub Copilot's SDK named no session");
      session.named(id);
      this.live.add(session);
      return session;
    } catch (error) {
      failed = true;
      await session.dispose();
      throw error;
    }
  }

  async adopt(options: OpenOptions, snapshot: unknown | null, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const handed = snapshot as CopilotSnapshot | null;
    const id = handed?.runner ?? runnerId("copilot", options.key);
    const info = await findRunner(this.data, id);
    if (!info) throw new Error(`no runner keeps copilot for ${options.key}`);
    if (!handed) {
      const proc = AgentProcess.adopt(info, { label: `copilot ${options.key}`, line: () => {}, exit: () => {} });
      await proc.kill(5000);
      throw new Error("a copilot process left by a crashed station is not taken up");
    }
    const session = new CopilotSession(this, handed.id, { ...handed.turn, closed: false }, handed.live, events, handed.model, handed.effort);
    session.attach(AgentProcess.adopt(info, session.processOptions(`copilot ${handed.id}`)));
    session.armStall();
    this.live.add(session);
    return session;
  }

  forget(session: CopilotSession) {
    this.live.delete(session);
  }

  async shutdown() {
    const all = [...this.live];
    this.live.clear();
    await Promise.all(all.map((s) => s.dispose()));
  }

  detach() {
    for (const s of this.live) s.detach();
    this.live.clear();
  }
}

export class CopilotSession implements AgentSession {
  private proc!: AgentProcess;
  private readonly driver: CopilotDriver;
  private sessionId: string;
  private turn: { busy: boolean; aborting: boolean; closed: boolean };
  private live: BridgeLive;
  private readonly events: (event: RuntimeEvent) => void;
  private model: string | null;
  private effort: string | null;
  private waiting = new Map<string, Waiting>();
  private stallDeadline: (() => void) | null = null;
  private stalled = false;

  constructor(
    driver: CopilotDriver,
    sessionId: string,
    turn: { busy: boolean; aborting: boolean; closed: boolean },
    liveState: BridgeLiveState | undefined,
    events: (event: RuntimeEvent) => void,
    model: string | null,
    effort: string | null,
  ) {
    this.driver = driver;
    this.sessionId = sessionId;
    this.turn = turn;
    this.live = new BridgeLive(liveState);
    this.events = events;
    this.model = model;
    this.effort = effort;
  }

  attach(proc: AgentProcess) {
    this.proc = proc;
  }

  named(id: string) {
    this.sessionId = id;
  }

  armStall() {
    this.stopStall();
    if (this.turn.closed || !this.turn.busy || this.turn.aborting || this.live.callOpen()) return;
    this.stallDeadline = wall.after(this.driver.stallMs, () => {
      this.stallDeadline = null;
      if (this.turn.closed || !this.turn.busy || this.turn.aborting || this.live.callOpen()) return;
      this.stalled = true;
      log.warn("agents::copilot", "turn stalled with no call open; ending process", { session: this.sessionId });
      void this.proc.kill(5000);
    });
  }

  private stopStall() {
    this.stallDeadline?.();
    this.stallDeadline = null;
  }

  request(id: string, op: string, params: Json, timeoutMs = ACP_OPEN_MS): Promise<Json> {
    return new Promise<Json>((resolve, reject) => {
      const cancel = wall.after(timeoutMs, () => {
        this.waiting.delete(id);
        reject(new Error(`copilot ${op}: no answer in ${timeoutMs / 1000} s`));
      });
      this.waiting.set(id, {
        resolve: (answer) => {
          cancel();
          if (typeof answer?.error === "string") reject(new Error(`copilot ${op}: ${answer.error}`));
          else resolve(answer);
        },
        reject: (err) => {
          cancel();
          reject(err);
        },
      });
      this.proc.write(JSON.stringify({ id, op, ...params }));
    });
  }

  processOptions(label: string) {
    return {
      label,
      line: (line: string) => {
        this.heard(line);
        this.armStall();
      },
      exit: (said: string, stderr: string) => {
        this.stopStall();
        this.turn.closed = true;
        const why = stderr === "" ? "" : `: ${stderr}`;
        for (const w of this.waiting.values()) w.reject(new Error(`copilot exited (${said})${why}`));
        this.waiting.clear();
        const wasBusy = this.turn.busy;
        this.turn.busy = false;
        if (wasBusy) {
          for (const event of this.live.end()) this.events({ type: "live", event });
          const message = this.stalled
            ? `GitHub Copilot heard nothing from its model for ${Math.round(this.driver.stallMs / 60_000)} min with no tool running: its process was ended`
            : `copilot exited (${said}) during the turn${why}`;
          this.events({ type: "turnEnded", outcome: { kind: "failed", reason: this.stalled ? "other" : "exited", message } });
        }
        this.events({ type: "closed", why: `copilot exited (${said})${why}` });
        this.driver.forget(this);
      },
    };
  }

  private heard(line: string) {
    let msg: Json;
    try {
      msg = JSON.parse(line);
    } catch {
      return;
    }
    if (!msg || typeof msg !== "object") return;
    if (typeof msg.id === "string") {
      const w = this.waiting.get(msg.id);
      if (w !== undefined) {
        this.waiting.delete(msg.id);
        w.resolve(msg);
        return;
      }
      if (typeof msg.error === "string") {
        log.warn("agents::copilot", "copilot refused a request", { session: this.sessionId, request: msg.id, error: msg.error });
        if (msg.id.startsWith(PROMPT) && this.turn.busy) {
          for (const event of this.live.end()) this.events({ type: "live", event });
          this.turn.busy = false;
          this.turn.aborting = false;
          this.stopStall();
          this.events({ type: "turnEnded", outcome: { kind: "failed", reason: classifyFailure(String(msg.code ?? ""), msg.error), message: chars(msg.error, 1000) } });
        }
      }
      return;
    }
    if (msg.ev === "message" && this.turn.busy) {
      for (const event of this.live.feed(msg.message)) this.events({ type: "live", event });
    } else if (msg.ev === "end" && this.turn.busy) {
      for (const event of this.live.end()) this.events({ type: "live", event });
      const outcome = this.turn.aborting && msg.status === "error" ? ({ kind: "aborted" } as const) : bridgeOutcome(msg, classifyFailure);
      this.turn.busy = false;
      this.turn.aborting = false;
      this.stopStall();
      this.events({ type: "turnEnded", outcome });
    }
  }

  id() {
    return this.sessionId;
  }

  busy() {
    return this.turn.busy;
  }

  async prompt(text: string) {
    if (this.turn.closed) throw new Error("copilot session is closed");
    if (this.turn.busy) throw new Error("a turn is already running");
    this.turn.busy = true;
    this.stalled = false;
    this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
    this.proc.write(JSON.stringify({ id: `${PROMPT}${uuid()}`, op: "prompt", text, ...(this.model !== null ? { model: this.model } : {}) }));
    this.armStall();
  }

  async steer(text: string): Promise<boolean> {
    if (this.turn.closed || !this.turn.busy || this.turn.aborting) return false;
    try {
      const answer = await this.request(`${STEER}${uuid()}`, "steer", { text });
      return answer?.delivered === true;
    } catch (e) {
      log.warn("agents::copilot", "a message could not go into the running turn", { session: this.sessionId, error: (e as Error).message });
      return false;
    }
  }

  async backgroundTools() {}

  async abort() {
    if (this.turn.closed || !this.turn.busy || this.turn.aborting) return;
    this.turn.aborting = true;
    this.stopStall();
    this.proc.write(JSON.stringify({ id: `cancel:${uuid()}`, op: "cancel" }));
  }

  async dispose() {
    this.stopStall();
    this.driver.forget(this);
    for (const w of this.waiting.values()) w.reject(new Error("copilot session disposed"));
    this.waiting.clear();
    await this.proc.kill(5000);
  }

  snapshot(): CopilotSnapshot {
    this.stopStall();
    this.proc.freeze();
    this.turn.closed = true;
    return {
      runtime: "copilot",
      id: this.sessionId,
      runner: this.proc.info.id,
      turn: { busy: this.turn.busy, aborting: this.turn.aborting },
      live: this.live.state(),
      model: this.model,
      effort: this.effort,
    };
  }

  detach() {
    this.stopStall();
    this.turn.closed = true;
    this.driver.forget(this);
    this.proc.detach();
  }
}
