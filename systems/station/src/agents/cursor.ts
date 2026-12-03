// Cursor driver: one Node process per session, under a runner whose id comes from the session key, running
// `assets/agents/cursor-bridge.mjs` on Cursor's TypeScript SDK (`@cursor/sdk`).
//
// NOTE: Does NOT import `./profiles.ts` (avoiding `@comma/mesh` native addon) so `connector/runtime-discovery.ts` can
// import SDK/auth helpers cleanly.
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { access, readFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { wall } from "../ops/fibers.ts";
import { log } from "../ops/log.ts";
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
import { chars } from "./live.ts";
import { cursorAuthFile, cursorConfigAuthFile, type Env } from "./machine-logins.ts";
import { AgentProcess, findRunner, runnerId } from "./process.ts";
import { rulesFolder } from "./rules-folder.ts";
import {
  cleanEnv,
  uuid,
  type AgentDriver,
  type AgentSession,
  type FailureReason,
  type LiveEvent,
  type OpenOptions,
  type RuntimeEvent,
  type RuntimeKind,
  type TurnOutcome,
} from "./runtime.ts";

type Json = any;

const SCRUBBED_BASE = ["COMMA_CURSOR_SDK", "COMMA_CURSOR_HOME"];
const SCRUBBED_ISOLATED = [...SCRUBBED_BASE, "CURSOR_API_KEY", "CURSOR_AUTH_TOKEN", "CURSOR_BACKEND_URL", "CURSOR_WEBSITE_URL"];

export const SDK_PACKAGE = "@cursor/sdk";
export const BRIDGE = fileURLToPath(
  import.meta.url.endsWith(".ts") ? new URL("../../assets/agents/cursor-bridge.mjs", import.meta.url) : new URL("./cursor-bridge.mjs", import.meta.url),
);

export const cursorHome = (home: string) => join(home, "cursor");
export const sdkPrefix = (data: string) => join(data, "runtimes", "cursor");

const OPEN = "open";
const PROMPT = "prompt:";
const STEER = "steer:";

/// Finds `@cursor/sdk` via `COMMA_CURSOR_SDK` env override or the station's runtime prefix (`<data>/runtimes/cursor`).
export function findCursorSdkSync(data?: string, env: Env = process.env): string | null {
  const candidates: string[] = [];
  if (typeof env.COMMA_CURSOR_SDK === "string" && env.COMMA_CURSOR_SDK.trim() !== "") candidates.push(env.COMMA_CURSOR_SDK.trim());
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

export async function findCursorSdk(data?: string, env: Env = process.env): Promise<string | null> {
  const found = findCursorSdkSync(data, env);
  if (found !== null) return found;
  return null;
}

export function cursorSdkVersion(sdkDir: string): string | null {
  try {
    const v = JSON.parse(readFileSync(join(sdkDir, "package.json"), "utf8"))?.version;
    return typeof v === "string" && v !== "" ? v : null;
  } catch {
    return null;
  }
}

export async function cursorKey(home: string): Promise<string | null> {
  try {
    const key = JSON.parse(await readFile(join(cursorHome(home), "auth.json"), "utf8"))?.apiKey;
    return typeof key === "string" && key !== "" ? key : null;
  } catch {
    return null;
  }
}

/// Whether the machine has Cursor credentials (`CURSOR_API_KEY` or `auth.json` in `~/.cursor` / `~/.config/cursor`).
export function cursorSignedIn(env: Env): { email: string | null; apiKey: string } | null {
  if (typeof env.CURSOR_API_KEY === "string" && env.CURSOR_API_KEY.trim() !== "") {
    return { email: null, apiKey: env.CURSOR_API_KEY.trim() };
  }
  for (const file of [cursorAuthFile(env), cursorConfigAuthFile(env)]) {
    try {
      if (!existsSync(file)) continue;
      const parsed: Json = JSON.parse(readFileSync(file, "utf8"));
      const key = typeof parsed?.apiKey === "string" ? parsed.apiKey.trim() : "";
      if (key !== "") {
        const email = typeof parsed?.email === "string" && parsed.email !== "" ? parsed.email : null;
        return { email, apiKey: key };
      }
    } catch {}
  }
  return null;
}

export function cursorRulesFolder(home: string, key: string, instructions: string): Promise<string> {
  const rule = `---\ndescription: Comma station\nalwaysApply: true\n---\n${instructions}\n`;
  return rulesFolder(cursorHome(home), key, ".cursor", { file: "comma.mdc", text: rule }, "Cursor");
}

export const classifyFailure = (code: string, text: string): FailureReason => failureOf(`${code} ${text}`);

/// Shared outcome translation for Cursor & Copilot bridge `{ ev: "end", status, error? }` lines.
export function bridgeOutcome(end: Json, classify: (code: string, text: string) => FailureReason = classifyFailure): TurnOutcome {
  if (end?.status === "cancelled") return { kind: "aborted" };
  if (end?.status === "finished") return { kind: "completed" };
  const message = typeof end?.error?.message === "string" ? end.error.message : `the run ended ${String(end?.status ?? "without saying how")}`;
  return { kind: "failed", reason: classify(String(end?.error?.code ?? ""), message), message: chars(message, 1000) };
}

function normalizeBridgeTool(message: Json): { name: string; input: Json } {
  if (message?.name === "mcp" && typeof message?.args?.providerIdentifier === "string" && typeof message?.args?.toolName === "string") {
    const prov = message.args.providerIdentifier;
    const name = prov === "comma" || prov === "stillfail" ? `mcp__comma__${message.args.toolName}` : `mcp__${prov}__${message.args.toolName}`;
    return { name, input: message.args.args ?? null };
  }
  const raw = String(message?.name ?? "tool");
  const m = /^(?:mcp__comma__|mcp_comma_|comma__|comma-|mcp__stillfail__|stillfail__|stillfail-)([A-Za-z0-9_]+)$/.exec(raw);
  return { name: m ? `mcp__comma__${m[1]}` : chars(raw, 200), input: message?.args ?? null };
}

export type BridgeLiveState = {
  said: { id: string; step: "text" | "thinking" } | null;
  openCalls: string[];
  n: number;
};

/// Shared live-event translator for Cursor & Copilot bridge `{ ev: "message", message }` lines.
export class BridgeLive {
  private said: BridgeLiveState["said"];
  private openCalls: Set<string>;
  private n: number;

  constructor(state?: BridgeLiveState) {
    this.said = state?.said ?? null;
    this.openCalls = new Set(state?.openCalls ?? []);
    this.n = state?.n ?? 0;
  }

  state(): BridgeLiveState {
    return { said: this.said, openCalls: [...this.openCalls], n: this.n };
  }

  callOpen(): boolean {
    return this.openCalls.size > 0;
  }

  private endSaid(out: LiveEvent[]) {
    if (this.said === null) return;
    out.push({ kind: "end", id: this.said.id });
    this.said = null;
  }

  feed(message: Json): LiveEvent[] {
    const out: LiveEvent[] = [];
    const type = message?.type;
    if (type === "assistant" || type === "thinking") {
      const step = type === "thinking" ? "thinking" : "text";
      const text =
        type === "thinking"
          ? String(message.text ?? "")
          : (Array.isArray(message.message?.content) ? message.message.content : [])
              .map((c: Json) => (c?.type === "text" && typeof c.text === "string" ? c.text : ""))
              .join("");
      if (this.said !== null && this.said.step !== step) this.endSaid(out);
      if (this.said === null) {
        this.said = { id: `${step}:${++this.n}`, step };
        out.push({ kind: "phase", phase: "responding" });
        out.push({ kind: "start", id: this.said.id, step });
      }
      if (text !== "") out.push({ kind: "delta", id: this.said.id, field: "text", text });
    } else if (type === "tool_call") {
      const callId = typeof message.call_id === "string" ? message.call_id : "";
      if (callId === "") return out;
      const id = `call:${callId}`;
      this.endSaid(out);
      if (!this.openCalls.has(id) && message.status === "running") {
        this.openCalls.add(id);
        const { name, input } = normalizeBridgeTool(message);
        out.push({ kind: "phase", phase: "working" });
        const text = input === null ? undefined : chars(typeof input === "string" ? input : JSON.stringify(input), 4000);
        out.push(text === undefined ? { kind: "start", id, step: "tool", tool: name } : { kind: "start", id, step: "tool", tool: name, input: text });
      } else if (message.status !== "running") {
        if (!this.openCalls.has(id)) {
          const { name, input } = normalizeBridgeTool(message);
          const text = input === null ? undefined : chars(typeof input === "string" ? input : JSON.stringify(input), 4000);
          out.push(text === undefined ? { kind: "start", id, step: "tool", tool: name } : { kind: "start", id, step: "tool", tool: name, input: text });
        }
        this.openCalls.delete(id);
        if (message.result !== undefined && message.result !== "") {
          out.push({ kind: "delta", id, field: "output", text: chars(typeof message.result === "string" ? message.result : JSON.stringify(message.result), 4000) });
        }
        out.push({ kind: "end", id });
      }
    }
    return out;
  }

  end(): LiveEvent[] {
    const out: LiveEvent[] = [];
    this.endSaid(out);
    for (const id of this.openCalls) out.push({ kind: "end", id });
    this.openCalls.clear();
    return out;
  }
}

export type CursorSnapshot = {
  runtime: "cursor";
  id: string;
  runner: string;
  turn: { busy: boolean; aborting: boolean };
  live: BridgeLiveState;
  model: string | null;
};

export type CursorDriverOptions = {
  data: string;
  node?: string;
  bridge?: string;
  sdk?: string;
  stallMs?: number;
};

type Waiting = { resolve: (answer: Json) => void; reject: (error: Error) => void };

export class CursorDriver implements AgentDriver {
  private readonly data: string;
  private readonly node: string;
  private readonly bridge: string;
  private readonly sdk: string | undefined;
  readonly stallMs: number;
  private live = new Set<CursorSession>();

  constructor(options: CursorDriverOptions) {
    this.data = options.data;
    this.node = options.node ?? process.execPath;
    this.bridge = options.bridge ?? BRIDGE;
    this.sdk = options.sdk;
    this.stallMs = options.stallMs ?? ACP_STALL_MS;
  }

  runtime(): RuntimeKind {
    return "cursor";
  }

  private async env(options: OpenOptions, sdk: string): Promise<Record<string, string>> {
    const machine = isMachineProfile(options.profile);
    const env: Record<string, string> = {
      ...cleanEnv(machine ? SCRUBBED_BASE : SCRUBBED_ISOLATED),
      ...profileCustomEnv(options.profile, options.route),
    };
    if (env.CURSOR_API_KEY === undefined) {
      const key = (await cursorKey(options.profile.home)) ?? (machine ? cursorSignedIn(process.env as Env)?.apiKey ?? null : null);
      if (key !== null) env.CURSOR_API_KEY = key;
    }
    env.COMMA_CURSOR_SDK = sdk;
    env.COMMA_CURSOR_HOME = join(cursorHome(options.profile.home), "sdk-home");
    env[MCP_TOKEN_VAR] = options.mcpToken;
    env[MCP_URL_VAR] = options.mcpUrl;
    return env;
  }

  async open(options: OpenOptions, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const home = options.profile.home;
    const sessions = keptSessionsDir(home, "cursor");
    mkdirSync(sessions, { recursive: true });
    const sdk = this.sdk ?? (await findCursorSdk(this.data, process.env as Env));
    if (sdk === null) throw new Error("Cursor SDK (@cursor/sdk) is not installed");
    if (options.resume !== undefined) {
      const kept = keptTranscriptPath(home, "cursor", options.resume);
      if (kept === null || !(await access(kept).then(() => true, () => false))) throw new Error(`no Cursor session ${options.resume}`);
    }
    const model = options.model ?? profileModelOf(options.profile) ?? null;
    const rules = await cursorRulesFolder(home, options.key, options.instructions);

    let failed = false;
    const session = new CursorSession(this, "", { busy: false, aborting: false, closed: false }, undefined, (e) => {
      if (!failed) events(e);
    }, model);
    const proc = await AgentProcess.start(
      this.data,
      runnerId("cursor", options.key),
      this.node,
      [this.bridge],
      await this.env(options, sdk),
      options.cwd,
      session.processOptions(`cursor ${options.key}`),
    );
    session.attach(proc);
    try {
      const opened = await session.request(OPEN, "open", {
        cwd: options.cwd,
        ...(options.resume !== undefined ? { resume: options.resume } : {}),
        ...(model !== null ? { model } : {}),
        mcpUrl: options.mcpUrl,
        rules,
        sessions,
      });
      const id = typeof opened?.session === "string" ? opened.session : "";
      if (!SESSION_ID_RE.test(id)) throw new Error("Cursor's SDK named no agent");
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
    const handed = snapshot as CursorSnapshot | null;
    const id = handed?.runner ?? runnerId("cursor", options.key);
    const info = await findRunner(this.data, id);
    if (!info) throw new Error(`no runner keeps cursor for ${options.key}`);
    if (!handed) {
      const proc = AgentProcess.adopt(info, { label: `cursor ${options.key}`, line: () => {}, exit: () => {} });
      await proc.kill(5000);
      throw new Error("a cursor process left by a crashed station is not taken up");
    }
    const session = new CursorSession(this, handed.id, { ...handed.turn, closed: false }, handed.live, events, handed.model);
    session.attach(AgentProcess.adopt(info, session.processOptions(`cursor ${handed.id}`)));
    session.armStall();
    this.live.add(session);
    return session;
  }

  forget(session: CursorSession) {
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

export class CursorSession implements AgentSession {
  private proc!: AgentProcess;
  private readonly driver: CursorDriver;
  private sessionId: string;
  private turn: { busy: boolean; aborting: boolean; closed: boolean };
  private live: BridgeLive;
  private readonly events: (event: RuntimeEvent) => void;
  private model: string | null;
  private waiting = new Map<string, Waiting>();
  private stallDeadline: (() => void) | null = null;
  private stalled = false;

  constructor(
    driver: CursorDriver,
    sessionId: string,
    turn: { busy: boolean; aborting: boolean; closed: boolean },
    liveState: BridgeLiveState | undefined,
    events: (event: RuntimeEvent) => void,
    model: string | null,
  ) {
    this.driver = driver;
    this.sessionId = sessionId;
    this.turn = turn;
    this.live = new BridgeLive(liveState);
    this.events = events;
    this.model = model;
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
      log.warn("agents::cursor", "turn stalled with no call open; ending process", { session: this.sessionId });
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
        reject(new Error(`cursor ${op}: no answer in ${timeoutMs / 1000} s`));
      });
      this.waiting.set(id, {
        resolve: (answer) => {
          cancel();
          if (typeof answer?.error === "string") reject(new Error(`cursor ${op}: ${answer.error}`));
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
        for (const w of this.waiting.values()) w.reject(new Error(`cursor exited (${said})${why}`));
        this.waiting.clear();
        const wasBusy = this.turn.busy;
        this.turn.busy = false;
        if (wasBusy) {
          for (const event of this.live.end()) this.events({ type: "live", event });
          const message = this.stalled
            ? `Cursor heard nothing from its model for ${Math.round(this.driver.stallMs / 60_000)} min with no tool running: its process was ended`
            : `cursor exited (${said}) during the turn${why}`;
          this.events({ type: "turnEnded", outcome: { kind: "failed", reason: this.stalled ? "other" : "exited", message } });
        }
        this.events({ type: "closed", why: `cursor exited (${said})${why}` });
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
        log.warn("agents::cursor", "cursor refused a request", { session: this.sessionId, request: msg.id, error: msg.error });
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
      const outcome = this.turn.aborting && msg.status === "error" ? ({ kind: "aborted" } as const) : bridgeOutcome(msg);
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
    if (this.turn.closed) throw new Error("cursor session is closed");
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
      log.warn("agents::cursor", "a message could not go into the running turn", { session: this.sessionId, error: (e as Error).message });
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
    for (const w of this.waiting.values()) w.reject(new Error("cursor session disposed"));
    this.waiting.clear();
    await this.proc.kill(5000);
  }

  snapshot(): CursorSnapshot {
    this.stopStall();
    this.proc.freeze();
    this.turn.closed = true;
    return {
      runtime: "cursor",
      id: this.sessionId,
      runner: this.proc.info.id,
      turn: { busy: this.turn.busy, aborting: this.turn.aborting },
      live: this.live.state(),
      model: this.model,
    };
  }

  detach() {
    this.stopStall();
    this.turn.closed = true;
    this.driver.forget(this);
    this.proc.detach();
  }
}
