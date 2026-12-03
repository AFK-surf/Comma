// Pi Coding Agent driver: one `pi --mode rpc` per session, under a runner whose id comes from the session key,
// loading our extension (`assets/agents/pi-bridge.mjs`) for the station's HTTP MCP server ("comma").
//
// NOTE: Does NOT import `./profiles.ts` (avoiding `@comma/mesh` native addon) so `connector/runtime-discovery.ts` can
// import auth helpers cleanly.
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, readFileSync } from "node:fs";
import { mkdir, stat, writeFile } from "node:fs/promises";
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
  nowIso,
  profileCustomEnv,
  profileModelOf,
  type KeptLine,
} from "./acp.ts";
import { chars } from "./live.ts";
import { piAuthFile, piModelsFile, type Env } from "./machine-logins.ts";
import { AgentProcess, findRunner, runnerId } from "./process.ts";
import {
  cleanEnv,
  uuid,
  type AgentDriver,
  type AgentSession,
  type LiveEvent,
  type OpenOptions,
  type RuntimeEvent,
  type TurnOutcome,
} from "./runtime.ts";

type Json = any;

const SCRUBBED_BASE = ["PI_SESSION_ID", "PI_SESSION_FILE", "COMMA_PI_SETUP"];
const SCRUBBED_ISOLATED = [...SCRUBBED_BASE, "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR"];

export const piHome = (home: string) => join(home, "pi");
export const SESSIONS = "sessions";
export const sessionFile = (home: string, id: string) => join(piHome(home), SESSIONS, `${id}.jsonl`);

export const BRIDGE = fileURLToPath(
  import.meta.url.endsWith(".ts") ? new URL("../../assets/agents/pi-bridge.mjs", import.meta.url) : new URL("./pi-bridge.mjs", import.meta.url),
);

const OPEN = "open";
const EFFORTS = ["minimal", "low", "medium", "high", "xhigh", "max"];
const DIALOGS = ["select", "confirm", "input", "editor"];
const PROVIDER_KEYS = [
  "ANTHROPIC_API_KEY",
  "OPENAI_API_KEY",
  "GEMINI_API_KEY",
  "DEEPSEEK_API_KEY",
  "OPENROUTER_API_KEY",
  "XAI_API_KEY",
  "GROQ_API_KEY",
  "MISTRAL_API_KEY",
];

function normalizeToolName(raw: string): string {
  const m = /^(?:mcp__comma__|mcp_comma_|comma__|mcp__stillfail__|stillfail__)([A-Za-z0-9_]+)$/.exec(raw);
  return m ? `mcp__comma__${m[1]}` : chars(raw, 200);
}

/// Whether this machine has Pi auth/models or a standard LLM provider API key configured.
export function piSignedIn(env: Env): { email: string | null } | null {
  try {
    const authPath = piAuthFile(env);
    if (existsSync(authPath)) {
      const parsed = JSON.parse(readFileSync(authPath, "utf8"));
      if (parsed && typeof parsed === "object" && Object.keys(parsed).length > 0) {
        const email = typeof parsed.email === "string" && parsed.email !== "" ? parsed.email : null;
        return { email };
      }
    }
  } catch {}
  try {
    const modelsPath = piModelsFile(env);
    if (existsSync(modelsPath)) {
      const parsed = JSON.parse(readFileSync(modelsPath, "utf8"));
      if (parsed && typeof parsed === "object" && Object.keys(parsed).length > 0) return { email: null };
    }
  } catch {}
  if (PROVIDER_KEYS.some((k) => typeof env[k] === "string" && env[k]!.trim() !== "")) return { email: null };
  return null;
}

export type PiSetup = { args: string[]; setup: Json };

export function piSetup(
  model: string | undefined,
  options: OpenOptions,
  file: string,
  instructionsFile: string | null,
  bridge = BRIDGE,
): PiSetup {
  const args = ["--mode", "rpc", "--offline", "--no-extensions", "-e", "builtin:mcp", "-e", bridge, "--no-approve", "--no-skills", "--session", file];
  if (instructionsFile !== null) args.push("--append-system-prompt", instructionsFile);
  if (model !== undefined) args.push("--model", model);
  if (options.effort !== undefined && EFFORTS.includes(options.effort)) args.push("--thinking", options.effort);
  const setup: Json = options.mcpUrl !== "" ? { tools: { url: options.mcpUrl } } : {};
  return { args, setup };
}

export function piEnv(options: OpenOptions, setup: Json): Record<string, string> {
  const machine = isMachineProfile(options.profile);
  const env: Record<string, string> = {
    ...cleanEnv(machine ? SCRUBBED_BASE : SCRUBBED_ISOLATED),
    ...profileCustomEnv(options.profile, options.route),
  };
  if (!machine) env.PI_CODING_AGENT_DIR = piHome(options.profile.home);
  env.PI_TELEMETRY = "0";
  env.PI_SKIP_VERSION_CHECK = "1";
  env.COMMA_PI_SETUP = JSON.stringify(setup);
  env[MCP_TOKEN_VAR] = options.mcpToken;
  env[MCP_URL_VAR] = options.mcpUrl;
  return env;
}

const isFile = (path: string): Promise<boolean> => stat(path).then((s) => s.isFile(), () => false);

type PiTurn = { busy: boolean; prompted: boolean; aborting: boolean; closed: boolean; error: string | null };
type PiLiveState = {
  said: { id: string; step: "text" | "thinking"; text: string } | null;
  calls: [string, { name: string; input: Json; output: string }][];
  n: number;
};

export type PiSnapshot = {
  runtime: "pi";
  id: string;
  runner: string;
  turn: { busy: boolean; prompted: boolean; aborting: boolean; error: string | null };
  live: PiLiveState;
  model: string | null;
};

export type PiDriverOptions = {
  data: string;
  command?: string;
  bridge?: string;
  stallMs?: number;
};

type Waiting = { resolve: (answer: Json) => void; reject: (error: Error) => void };

export class PiDriver implements AgentDriver {
  private readonly data: string;
  private readonly command: string;
  private readonly bridge: string;
  readonly stallMs: number;
  private live = new Set<PiSession>();

  constructor(options: PiDriverOptions) {
    this.data = options.data;
    this.command = options.command ?? "pi";
    this.bridge = options.bridge ?? BRIDGE;
    this.stallMs = options.stallMs ?? ACP_STALL_MS;
  }

  runtime(): "pi" {
    return "pi";
  }

  async open(options: OpenOptions, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const home = options.profile.home;
    const dir = piHome(home);
    await mkdir(join(dir, SESSIONS), { recursive: true });
    mkdirSync(keptSessionsDir(home, "pi"), { recursive: true });

    const id = options.resume ?? uuid();
    if (!SESSION_ID_RE.test(id)) throw new Error(`invalid Pi session id ${id}`);
    const file = sessionFile(home, id);
    if (options.resume !== undefined && !(await isFile(file))) throw new Error(`no Pi session ${options.resume}`);

    let instructionsFile: string | null = null;
    if (options.instructions !== "") {
      const own = join(dir, "comma");
      await mkdir(own, { recursive: true });
      instructionsFile = join(own, `${createHash("sha256").update(options.key).digest("hex").slice(0, 16)}.md`);
      await writeFile(instructionsFile, options.instructions, { mode: 0o600 });
    }
    const model = options.model ?? profileModelOf(options.profile);
    const { args, setup } = piSetup(model, options, file, instructionsFile, this.bridge);

    let failed = false;
    const session = new PiSession(this, home, id, (e) => {
      if (!failed) events(e);
    }, { model: model ?? null });
    const proc = await AgentProcess.start(
      this.data,
      runnerId("pi", options.key),
      this.command,
      args,
      piEnv(options, setup),
      options.cwd,
      session.processOptions(`pi ${options.key}`),
    );
    session.attach(proc);
    try {
      await session.request(OPEN, "get_state", {});
      if (options.resume === undefined) session.recordHeader(options.cwd);
      this.live.add(session);
      return session;
    } catch (error) {
      failed = true;
      await session.dispose();
      throw error;
    }
  }

  async adopt(options: OpenOptions, snapshot: unknown | null, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const handed = snapshot as PiSnapshot | null;
    const id = handed?.runner ?? runnerId("pi", options.key);
    const info = await findRunner(this.data, id);
    if (!info) throw new Error(`no runner keeps pi for ${options.key}`);
    if (!handed) {
      const proc = AgentProcess.adopt(info, { label: `pi ${options.key}`, line: () => {}, exit: () => {} });
      await proc.kill(5000);
      throw new Error("a pi process left by a crashed station is not taken up");
    }
    const session = new PiSession(this, options.profile.home, handed.id, events, {
      turn: { ...handed.turn, closed: false },
      live: handed.live,
      model: handed.model ?? null,
    });
    session.attach(AgentProcess.adopt(info, session.processOptions(`pi ${handed.id}`)));
    session.armStall();
    this.live.add(session);
    return session;
  }

  forget(session: PiSession) {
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

export class PiSession implements AgentSession {
  private proc!: AgentProcess;
  private readonly driver: PiDriver;
  private readonly home: string;
  private readonly sessionId: string;
  private readonly events: (event: RuntimeEvent) => void;
  private turn: PiTurn;
  private said: PiLiveState["said"];
  private calls: Map<string, { name: string; input: Json; output: string }>;
  private n: number;
  private model: string | null;
  private waiting = new Map<string, Waiting>();
  private stallDeadline: (() => void) | null = null;
  private stalled = false;

  constructor(
    driver: PiDriver,
    home: string,
    sessionId: string,
    events: (event: RuntimeEvent) => void,
    initial?: { turn?: PiTurn; live?: PiLiveState; model?: string | null },
  ) {
    this.driver = driver;
    this.home = home;
    this.sessionId = sessionId;
    this.events = events;
    this.turn = initial?.turn ?? { busy: false, prompted: false, aborting: false, closed: false, error: null };
    this.said = initial?.live?.said ?? null;
    this.calls = new Map(initial?.live?.calls ?? []);
    this.n = initial?.live?.n ?? 0;
    this.model = initial?.model ?? null;
  }

  attach(proc: AgentProcess) {
    this.proc = proc;
  }

  recordHeader(cwd: string) {
    this.keep({ type: "session", id: this.sessionId, cwd, at: nowIso() });
  }

  private keep(line: KeptLine) {
    const path = keptTranscriptPath(this.home, "pi", this.sessionId);
    if (path === null) return;
    try {
      appendFileSync(path, `${JSON.stringify(line)}\n`);
    } catch (e) {
      log.warn("agents::pi", "transcript line not kept", { session: this.sessionId, error: (e as Error).message });
    }
  }

  private endSaid() {
    if (this.said === null) return;
    this.events({ type: "live", event: { kind: "end", id: this.said.id } });
    if (this.said.text.trim() !== "") {
      this.keep({ type: this.said.step === "text" ? "assistant" : "thinking", text: this.said.text, at: nowIso() });
    }
    this.said = null;
  }

  private endOpen() {
    this.endSaid();
    for (const [id, call] of this.calls) {
      this.events({ type: "live", event: { kind: "end", id } });
      this.keep({ type: "tool", id: id.slice("call:".length), name: call.name, input: call.input, output: chars(call.output, 4000), ok: false, at: nowIso() });
    }
    this.calls.clear();
  }

  armStall() {
    this.stopStall();
    if (this.turn.closed || !this.busy() || this.turn.aborting || this.calls.size > 0) return;
    this.stallDeadline = wall.after(this.driver.stallMs, () => {
      this.stallDeadline = null;
      if (this.turn.closed || !this.busy() || this.turn.aborting || this.calls.size > 0) return;
      this.stalled = true;
      log.warn("agents::pi", "turn stalled with no call open; ending process", { session: this.sessionId });
      void this.proc.kill(5000);
    });
  }

  private stopStall() {
    this.stallDeadline?.();
    this.stallDeadline = null;
  }

  request(id: string, type: string, params: Json, timeoutMs = ACP_OPEN_MS): Promise<Json> {
    return new Promise<Json>((resolve, reject) => {
      const cancel = wall.after(timeoutMs, () => {
        this.waiting.delete(id);
        reject(new Error(`pi ${type}: no answer in ${timeoutMs / 1000} s`));
      });
      this.waiting.set(id, {
        resolve: (answer) => {
          cancel();
          if (answer?.success === false) reject(new Error(`pi ${type}: ${String(answer.error ?? "refused")}`));
          else resolve(answer);
        },
        reject: (err) => {
          cancel();
          reject(err);
        },
      });
      this.proc.write(JSON.stringify({ id, type, ...params }));
    });
  }

  private send(type: string, params: Json = {}) {
    this.proc.write(JSON.stringify({ id: `${type}:${uuid()}`, type, ...params }));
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
        for (const w of this.waiting.values()) w.reject(new Error(`pi exited (${said})${why}`));
        this.waiting.clear();
        const wasBusy = this.busy();
        this.turn.busy = false;
        this.turn.prompted = false;
        if (wasBusy) {
          this.endOpen();
          const message = this.stalled
            ? `Pi heard nothing from its model for ${Math.round(this.driver.stallMs / 60_000)} min with no tool running: its process was ended`
            : `pi exited (${said}) during the turn${why}`;
          const outcome: TurnOutcome = { kind: "failed", reason: this.stalled ? "other" : "exited", message };
          this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
          this.events({ type: "turnEnded", outcome });
        }
        this.events({ type: "closed", why: `pi exited (${said})${why}` });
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
    if (msg.type === "extension_ui_request") {
      if (DIALOGS.includes(msg.method)) this.proc.write(JSON.stringify({ type: "extension_ui_response", id: msg.id, cancelled: true }));
      return;
    }
    if (msg.type === "response" && typeof msg.id === "string") {
      const w = this.waiting.get(msg.id);
      if (w !== undefined) {
        this.waiting.delete(msg.id);
        w.resolve(msg);
        return;
      }
      if (msg.success === false) {
        const err = String(msg.error ?? "refused");
        log.warn("agents::pi", "pi refused a command", { session: this.sessionId, command: String(msg.command), error: err });
        if (msg.command === "prompt" && this.turn.prompted && !this.turn.busy) {
          this.turn.prompted = false;
          const outcome: TurnOutcome = { kind: "failed", reason: failureOf(err), message: chars(err, 1000) };
          this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
          this.events({ type: "turnEnded", outcome });
        }
      }
      return;
    }
    if (msg.type === "agent_start") {
      const wasPrompted = this.turn.prompted;
      this.turn.busy = true;
      this.turn.prompted = false;
      if (!wasPrompted) this.turn.aborting = false;
      this.turn.error = null;
      this.stalled = false;
      if (!wasPrompted) this.events({ type: "turnStarted" });
      this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
      return;
    }
    if (msg.type === "message_update") {
      if (!this.busy()) return;
      const ev = msg.assistantMessageEvent;
      if (!ev || typeof ev !== "object") return;
      if (ev.type === "text_delta" || ev.type === "thinking_delta") {
        const step = ev.type === "text_delta" ? "text" : "thinking";
        const delta = typeof ev.delta === "string" ? ev.delta : "";
        if (this.said !== null && this.said.step !== step) this.endSaid();
        if (this.said === null) {
          this.said = { id: `${step}:${++this.n}`, step, text: "" };
          this.events({ type: "live", event: { kind: "phase", phase: "responding" } });
          this.events({ type: "live", event: { kind: "start", id: this.said.id, step } });
        }
        if (delta !== "") {
          this.said.text += delta;
          this.events({ type: "live", event: { kind: "delta", id: this.said.id, field: "text", text: delta } });
        }
      } else if (ev.type === "error") {
        const errText = typeof ev.error?.errorMessage === "string" ? ev.error.errorMessage : typeof ev.error === "string" ? ev.error : "Pi model error";
        this.turn.error = errText;
      }
      return;
    }
    if (msg.type === "auto_retry_start") {
      if (this.busy()) {
        this.turn.error = null;
        this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
      }
      return;
    }
    if (msg.type === "message_end") {
      const m = msg.message;
      if (m?.role === "assistant") {
        if (typeof m.model === "string" && m.model !== "") this.model = m.model;
        if (m.stopReason === "error" && typeof m.errorMessage === "string") this.turn.error = m.errorMessage;
        else if (m.stopReason === "aborted") this.turn.aborting = true;
        else if (m.stopReason !== "error") this.turn.error = null;
        const u = m.usage;
        if (u && typeof u === "object") {
          const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : 0);
          if (n(u.input) + n(u.output) + n(u.cacheRead) + n(u.cacheWrite) > 0) {
            this.keep({
              type: "usage",
              run: uuid(),
              model: this.model,
              usage: { input: n(u.input), cacheRead: n(u.cacheRead), cacheWrite: n(u.cacheWrite), output: n(u.output) },
              calls: 1,
              at: nowIso(),
            });
          }
        }
      }
      return;
    }
    if (msg.type === "tool_execution_start") {
      if (!this.busy()) return;
      this.endSaid();
      const callId = typeof msg.toolCallId === "string" ? msg.toolCallId : `t${++this.n}`;
      const id = `call:${callId}`;
      const name = normalizeToolName(String(msg.toolName ?? "tool"));
      const input = msg.args ?? null;
      this.calls.set(id, { name, input, output: "" });
      this.events({ type: "live", event: { kind: "phase", phase: "working" } });
      const text = input === null ? undefined : chars(typeof input === "string" ? input : JSON.stringify(input), 4000);
      this.events({ type: "live", event: text === undefined ? { kind: "start", id, step: "tool", tool: name } : { kind: "start", id, step: "tool", tool: name, input: text } });
      return;
    }
    if (msg.type === "tool_execution_update") {
      const callId = typeof msg.toolCallId === "string" ? msg.toolCallId : "";
      const id = `call:${callId}`;
      const call = this.calls.get(id);
      if (!call) return;
      const chunk = extractToolText(msg.partialResult);
      if (chunk !== "" && chunk !== call.output) {
        const delta = chunk.startsWith(call.output) ? chunk.slice(call.output.length) : chunk;
        call.output = chunk;
        if (delta !== "") this.events({ type: "live", event: { kind: "delta", id, field: "output", text: chars(delta, 4000) } });
      }
      return;
    }
    if (msg.type === "tool_execution_end") {
      const callId = typeof msg.toolCallId === "string" ? msg.toolCallId : "";
      const id = `call:${callId}`;
      const call = this.calls.get(id) ?? { name: normalizeToolName(String(msg.toolName ?? "tool")), input: null, output: "" };
      this.calls.delete(id);
      const output = extractToolText(msg.result) || call.output;
      if (output !== "" && output !== call.output) {
        const delta = output.startsWith(call.output) ? output.slice(call.output.length) : output;
        if (delta !== "") this.events({ type: "live", event: { kind: "delta", id, field: "output", text: chars(delta, 4000) } });
      }
      this.events({ type: "live", event: { kind: "end", id } });
      this.keep({ type: "tool", id: callId, name: call.name, input: call.input, output: chars(output, 4000), ok: msg.isError !== true, at: nowIso() });
      return;
    }
    if (msg.type === "agent_settled") {
      if (!this.busy()) return;
      this.endOpen();
      const aborted = this.turn.aborting || msg.aborted === true;
      const outcome: TurnOutcome = aborted
        ? { kind: "aborted" }
        : this.turn.error !== null
          ? { kind: "failed", reason: failureOf(this.turn.error), message: chars(this.turn.error, 1000) }
          : { kind: "completed" };
      this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
      this.turn.busy = false;
      this.turn.prompted = false;
      this.turn.aborting = false;
      this.turn.error = null;
      this.stopStall();
      this.events({ type: "turnEnded", outcome });
    }
  }

  id() {
    return this.sessionId;
  }

  busy() {
    return this.turn.busy || this.turn.prompted;
  }

  async prompt(text: string) {
    if (this.turn.closed) throw new Error("pi session is closed");
    if (this.busy()) throw new Error("a turn is already running");
    this.turn.prompted = true;
    this.turn.aborting = false;
    this.turn.error = null;
    this.stalled = false;
    this.keep({ type: "user", text, at: nowIso() });
    this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
    this.send("prompt", { message: text });
    this.armStall();
  }

  async steer(text: string): Promise<boolean> {
    if (this.turn.closed || !this.busy() || this.turn.aborting) return false;
    this.keep({ type: "user", text, at: nowIso() });
    this.send("steer", { message: text });
    return true;
  }

  async backgroundTools() {}

  async abort() {
    if (this.turn.closed || !this.busy() || this.turn.aborting) return;
    this.turn.aborting = true;
    this.stopStall();
    this.send("abort");
  }

  async dispose() {
    this.stopStall();
    this.driver.forget(this);
    for (const w of this.waiting.values()) w.reject(new Error("pi session disposed"));
    this.waiting.clear();
    await this.proc.kill(5000);
  }

  snapshot(): PiSnapshot {
    this.stopStall();
    this.proc.freeze();
    this.turn.closed = true;
    return {
      runtime: "pi",
      id: this.sessionId,
      runner: this.proc.info.id,
      turn: { busy: this.turn.busy, prompted: this.turn.prompted, aborting: this.turn.aborting, error: this.turn.error },
      live: { said: this.said, calls: [...this.calls.entries()], n: this.n },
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

function extractToolText(result: Json): string {
  if (typeof result === "string") return result;
  if (Array.isArray(result?.content)) {
    return result.content.map((c: Json) => (typeof c?.text === "string" ? c.text : JSON.stringify(c))).join("\n");
  }
  if (typeof result?.text === "string") return result.text;
  return result === undefined || result === null ? "" : JSON.stringify(result);
}
