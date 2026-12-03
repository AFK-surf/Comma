// DeepSeek Harness driver: one `dsh --profile acp --patch <file>` per session, under a runner whose id comes from the
// session key, loading our Cordis driver plugin (`assets/agents/dsh-bridge.mjs`).
//
// NOTE: Does NOT import `./profiles.ts` (avoiding `@comma/mesh` native addon) so `connector/runtime-discovery.ts` can
// import auth helpers cleanly.
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, readFileSync } from "node:fs";
import { mkdir, writeFile } from "node:fs/promises";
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
import { dshMachineHome, type Env } from "./machine-logins.ts";
import { AgentProcess, findRunner, runnerId } from "./process.ts";
import {
  cleanEnv,
  uuid,
  type AgentDriver,
  type AgentSession,
  type FailureReason,
  type LiveEvent,
  type OpenOptions,
  type RuntimeEvent,
  type TurnOutcome,
} from "./runtime.ts";

type Json = any;

const SCRUBBED_BASE = ["DSH_PERMISSION_MODE"];
const SCRUBBED_ISOLATED = [...SCRUBBED_BASE, "DEEPSEEK_API_KEY", "DEEPSEEK_BASE_URL", "DSH_HOME", "DSH_AGENTS_HOME"];

const DEEPSEEK_ROUTE = "deepseek-official";
const TOOLS = "comma-tools";
const OPEN = "open";
const TOKEN_HEADER = "__comma_mcp_authorization__";

export const BRIDGE = fileURLToPath(
  import.meta.url.endsWith(".ts") ? new URL("../../assets/agents/dsh-bridge.mjs", import.meta.url) : new URL("./dsh-bridge.mjs", import.meta.url),
);

const deepseekEffort = (effort: string | undefined) =>
  effort === "low" ? "low" : effort === "medium" || effort === "high" ? "high" : effort === "max" ? "max" : undefined;

/// dsh's prompt variables are `{{name}}`: break `{{` in station instructions so they are taken literally.
const literal = (text: string) => text.replaceAll("{{", "{\u200b{");

export type DshSetup = { patch: Json[]; provider?: string; model?: string; effort?: string };

export function dshSetup(
  model: string | undefined,
  effort: string | undefined,
  instructions: string,
  home: string,
  mcpUrl: string,
  bridge = BRIDGE,
): DshSetup {
  const patch: Json[] = [{ id: "acp", disabled: true }];
  if (mcpUrl !== "") {
    const tools = { transport: "streamable-http", serverName: "comma", url: mcpUrl, headers: { Authorization: TOKEN_HEADER }, failOnStartupError: true };
    patch.push({ insert: [{ id: "comma-bridge", name: bridge, config: { tools: TOOLS } }, { id: TOOLS, name: "@deepseek-ai/dsh-mcp-client", config: tools }] });
  } else {
    patch.push({ insert: [{ id: "comma-bridge", name: bridge, config: {} }] });
  }
  let chosen: { provider: string; model: string } | undefined;
  const chosenEffort = deepseekEffort(effort);
  if (model !== undefined) {
    chosen = { provider: DEEPSEEK_ROUTE, model };
    patch.push({ id: "agent-default-model", config: chosen });
  }
  if (chosenEffort !== undefined) {
    patch.push({ id: "llm-deepseek", config: { reasoningEffort: chosenEffort } });
  }
  patch.push({ id: "system-prompt", config: { personaPrefix: "", personaSuffix: literal(instructions) } });
  patch.push({ id: "session-persistence-jsonl", config: { root: join(home, "dsh-native"), compression: "none" } });
  return { patch, ...chosen, ...(chosen && chosenEffort ? { effort: chosenEffort } : {}) };
}

export function patchText(patch: Json[]): string {
  return `${JSON.stringify(patch, null, 2).replace(`"${TOKEN_HEADER}"`, `!!js "'Bearer ' + process.env.${MCP_TOKEN_VAR}"`)}\n`;
}

export const classifyFailure = (code: string, text: string): FailureReason =>
  failureOf(`${code} ${text}`, {
    auth: ["missing_credential", "invalid_credential", "authentication"],
    rateLimit: ["insufficient balance"],
  });

export function outcomeOf(reason: Json): TurnOutcome {
  const kind = reason?.kind;
  if (kind === "aborted") return { kind: "aborted" };
  if (kind === "error") {
    const error = reason.error ?? {};
    const message = typeof error.message === "string" ? error.message : JSON.stringify(error);
    return { kind: "failed", reason: classifyFailure(String(error.code ?? ""), message), message: chars(message, 1000) };
  }
  return { kind: "completed" };
}

function normalizeToolName(raw: string): string {
  const m = /^(?:mcp__comma__|mcp_comma_|comma__|mcp__stillfail__|stillfail__)([A-Za-z0-9_]+)$/.exec(raw);
  return m ? `mcp__comma__${m[1]}` : chars(raw, 200);
}

/// Whether this machine has DeepSeek Harness credentials configured (`DEEPSEEK_API_KEY` or files under `~/.dsh`).
export function dshSignedIn(env: Env): { email: string | null } | null {
  if (typeof env.DEEPSEEK_API_KEY === "string" && env.DEEPSEEK_API_KEY.trim() !== "") return { email: null };
  const dir = dshMachineHome(env);
  for (const name of ["auth.json", "credentials.json", "config.json"]) {
    const path = join(dir, name);
    try {
      if (!existsSync(path)) continue;
      const parsed = JSON.parse(readFileSync(path, "utf8"));
      if (parsed && typeof parsed === "object" && Object.keys(parsed).length > 0) {
        const email = typeof parsed.email === "string" && parsed.email !== "" ? parsed.email : null;
        return { email };
      }
    } catch {}
  }
  for (const name of ["config.yml", "config.yaml", ".env"]) {
    const path = join(dir, name);
    try {
      if (!existsSync(path)) continue;
      const text = readFileSync(path, "utf8");
      if (/(?:api_?key|token|deepseek_api_key)\s*[:=]\s*\S/i.test(text)) return { email: null };
    } catch {}
  }
  return null;
}

export function dshEnv(options: OpenOptions): Record<string, string> {
  const machine = isMachineProfile(options.profile);
  const env: Record<string, string> = {
    ...cleanEnv(machine ? SCRUBBED_BASE : SCRUBBED_ISOLATED),
    ...profileCustomEnv(options.profile, options.route),
  };
  if (!machine) {
    env.DSH_HOME = join(options.profile.home, "dsh");
    env.DSH_AGENTS_HOME = join(options.profile.home, "dsh", "agents");
  }
  env.DSH_PERMISSION_MODE = "danger-full-access";
  env.DSH_TELEMETRY_MODE ??= "DISABLED";
  env[MCP_TOKEN_VAR] = options.mcpToken;
  env[MCP_URL_VAR] = options.mcpUrl;
  return env;
}

type DshTurn = { busy: boolean; prompted: boolean; aborting: boolean; closed: boolean };
type DshLiveState = {
  said: { id: string; step: "text" | "thinking"; text: string } | null;
  calls: [string, { name: string; input: Json }][];
  n: number;
};

export type DshSnapshot = {
  runtime: "dsh";
  id: string;
  runner: string;
  turn: { busy: boolean; prompted: boolean; aborting: boolean };
  live: DshLiveState;
  model: string | null;
};

export type DshDriverOptions = {
  data: string;
  command?: string;
  bridge?: string;
  stallMs?: number;
};

type Waiting = { resolve: (answer: Json) => void; reject: (error: Error) => void };

export class DshDriver implements AgentDriver {
  private readonly data: string;
  private readonly command: string;
  private readonly bridge: string;
  readonly stallMs: number;
  private live = new Set<DshSession>();

  constructor(options: DshDriverOptions) {
    this.data = options.data;
    this.command = options.command ?? "dsh";
    this.bridge = options.bridge ?? BRIDGE;
    this.stallMs = options.stallMs ?? ACP_STALL_MS;
  }

  runtime(): "dsh" {
    return "dsh";
  }

  async open(options: OpenOptions, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const home = options.profile.home;
    if (options.resume !== undefined) {
      const kept = keptTranscriptPath(home, "dsh", options.resume);
      if (kept === null || !existsSync(kept)) throw new Error(`no DeepSeek Harness conversation ${options.resume}`);
    }
    mkdirSync(keptSessionsDir(home, "dsh"), { recursive: true });
    const model = options.model ?? profileModelOf(options.profile);
    const setup = dshSetup(model, options.effort, options.instructions, home, options.mcpUrl, this.bridge);
    const patchDir = join(home, "dsh-patches");
    await mkdir(patchDir, { recursive: true });
    const patchFile = join(patchDir, `${createHash("sha256").update(options.key).digest("hex").slice(0, 16)}.patch.yml`);
    await writeFile(patchFile, patchText(setup.patch), { mode: 0o600 });

    let failed = false;
    const session = new DshSession(this, home, (e) => {
      if (!failed) events(e);
    }, { model: model ?? null });
    const proc = await AgentProcess.start(
      this.data,
      runnerId("dsh", options.key),
      this.command,
      ["--profile", "acp", "--patch", patchFile],
      dshEnv(options),
      options.cwd,
      session.processOptions(`dsh ${options.key}`),
    );
    session.attach(proc);
    try {
      const opened = await session.request(OPEN, "open", {
        cwd: options.cwd,
        ...(options.resume !== undefined ? { resume: options.resume } : {}),
        ...(setup.provider !== undefined ? { provider: setup.provider, model: setup.model } : {}),
        ...(setup.effort !== undefined ? { effort: setup.effort } : {}),
      });
      const id = typeof opened?.session === "string" ? opened.session : "";
      if (!SESSION_ID_RE.test(id)) throw new Error("dsh named no session");
      session.named(id, options.cwd, options.resume !== undefined);
      this.live.add(session);
      return session;
    } catch (error) {
      failed = true;
      await session.dispose();
      throw error;
    }
  }

  async adopt(options: OpenOptions, snapshot: unknown | null, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const handed = snapshot as DshSnapshot | null;
    const id = handed?.runner ?? runnerId("dsh", options.key);
    const info = await findRunner(this.data, id);
    if (!info) throw new Error(`no runner keeps dsh for ${options.key}`);
    if (!handed) {
      const proc = AgentProcess.adopt(info, { label: `dsh ${options.key}`, line: () => {}, exit: () => {} });
      await proc.kill(5000);
      throw new Error("a dsh process left by a crashed station is not taken up");
    }
    const session = new DshSession(this, options.profile.home, events, {
      id: handed.id,
      turn: { ...handed.turn, closed: false },
      live: handed.live,
      model: handed.model ?? null,
    });
    session.attach(AgentProcess.adopt(info, session.processOptions(`dsh ${handed.id}`)));
    session.armStall();
    this.live.add(session);
    return session;
  }

  forget(session: DshSession) {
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

export class DshSession implements AgentSession {
  private proc!: AgentProcess;
  private readonly driver: DshDriver;
  private readonly home: string;
  private readonly events: (event: RuntimeEvent) => void;
  private sessionId: string;
  private turn: DshTurn;
  private said: DshLiveState["said"];
  private calls: Map<string, { name: string; input: Json }>;
  private n: number;
  private model: string | null;
  private waiting = new Map<string, Waiting>();
  private stallDeadline: (() => void) | null = null;
  private stalled = false;

  constructor(
    driver: DshDriver,
    home: string,
    events: (event: RuntimeEvent) => void,
    initial?: { id?: string; turn?: DshTurn; live?: DshLiveState; model?: string | null },
  ) {
    this.driver = driver;
    this.home = home;
    this.events = events;
    this.sessionId = initial?.id ?? "";
    this.turn = initial?.turn ?? { busy: false, prompted: false, aborting: false, closed: false };
    this.said = initial?.live?.said ?? null;
    this.calls = new Map(initial?.live?.calls ?? []);
    this.n = initial?.live?.n ?? 0;
    this.model = initial?.model ?? null;
  }

  attach(proc: AgentProcess) {
    this.proc = proc;
  }

  named(id: string, cwd: string, resumed: boolean) {
    this.sessionId = id;
    if (!resumed) this.keep({ type: "session", id, cwd, at: nowIso() });
  }

  private keep(line: KeptLine) {
    const path = keptTranscriptPath(this.home, "dsh", this.sessionId);
    if (path === null) return;
    try {
      appendFileSync(path, `${JSON.stringify(line)}\n`);
    } catch (e) {
      log.warn("agents::dsh", "transcript line not kept", { session: this.sessionId, error: (e as Error).message });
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
      this.keep({ type: "tool", id: id.slice("call:".length), name: call.name, input: call.input, output: "", ok: false, at: nowIso() });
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
      log.warn("agents::dsh", "turn stalled with no call open; ending process", { session: this.sessionId });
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
        reject(new Error(`dsh ${op}: no answer in ${timeoutMs / 1000} s`));
      });
      this.waiting.set(id, {
        resolve: (answer) => {
          cancel();
          if (typeof answer?.error === "string") reject(new Error(`dsh ${op}: ${answer.error}`));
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

  private send(op: string, params: Json = {}) {
    this.proc.write(JSON.stringify({ id: `${op}:${uuid()}`, op, ...params }));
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
        for (const w of this.waiting.values()) w.reject(new Error(`dsh exited (${said})${why}`));
        this.waiting.clear();
        const wasBusy = this.busy();
        this.turn.busy = false;
        this.turn.prompted = false;
        if (wasBusy) {
          this.endOpen();
          const message = this.stalled
            ? `DeepSeek Harness heard nothing from its model for ${Math.round(this.driver.stallMs / 60_000)} min with no tool running: its process was ended`
            : `dsh exited (${said}) during the turn${why}`;
          const outcome: TurnOutcome = { kind: "failed", reason: this.stalled ? "other" : "exited", message };
          this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
          this.events({ type: "turnEnded", outcome });
        }
        this.events({ type: "closed", why: `dsh exited (${said})${why}` });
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
        log.warn("agents::dsh", "dsh refused a request", { session: this.sessionId, request: msg.id, error: msg.error });
        if (msg.id.startsWith("prompt:") && this.turn.prompted && !this.turn.busy) {
          this.turn.prompted = false;
          const outcome: TurnOutcome = { kind: "failed", reason: classifyFailure("", msg.error), message: chars(msg.error, 1000) };
          this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
          this.events({ type: "turnEnded", outcome });
        }
      }
      return;
    }
    if (msg.ev === "event") this.onEvent(msg.type, msg.data);
    else if (msg.ev === "stream") this.onStream(msg.frame);
  }

  private onEvent(type: unknown, data: Json) {
    if (type === "turn/start") {
      const wasPrompted = this.turn.prompted;
      this.turn.busy = true;
      this.turn.prompted = false;
      if (!wasPrompted) this.turn.aborting = false;
      this.stalled = false;
      if (!wasPrompted) this.events({ type: "turnStarted" });
      this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
      return;
    }
    if (type === "turn/end") {
      if (!this.busy()) return;
      this.endOpen();
      const usage = data?.usage;
      if (usage && typeof usage === "object") {
        const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : 0);
        this.keep({
          type: "usage",
          run: typeof data?.turnId === "string" ? data.turnId : uuid(),
          model: typeof data?.model === "string" ? data.model : this.model,
          usage: {
            input: n(usage.inputTokens ?? usage.input),
            cacheRead: n(usage.cacheReadTokens ?? usage.cachedReadTokens ?? usage.cacheRead),
            cacheWrite: n(usage.cacheWriteTokens ?? usage.cacheCreationTokens ?? usage.cacheWrite),
            output: n(usage.outputTokens ?? usage.output),
          },
          calls: 1,
          at: nowIso(),
        });
      }
      const outcome = this.turn.aborting && data?.reason?.kind === "error" ? ({ kind: "aborted" } as const) : outcomeOf(data?.reason);
      this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
      this.turn.busy = false;
      this.turn.prompted = false;
      this.turn.aborting = false;
      this.stopStall();
      this.events({ type: "turnEnded", outcome });
      return;
    }
    if (type === "tool/call") {
      this.endSaid();
      const callId = typeof data?.id === "string" ? data.id : typeof data?.callId === "string" ? data.callId : `t${++this.n}`;
      const id = `call:${callId}`;
      const name = normalizeToolName(String(data?.name ?? "tool"));
      const input = data?.input ?? data?.arguments ?? null;
      this.calls.set(id, { name, input });
      this.events({ type: "live", event: { kind: "phase", phase: "working" } });
      const text = input === null ? undefined : chars(typeof input === "string" ? input : JSON.stringify(input), 4000);
      this.events({ type: "live", event: text === undefined ? { kind: "start", id, step: "tool", tool: name } : { kind: "start", id, step: "tool", tool: name, input: text } });
      return;
    }
    if (type === "tool/result") {
      const callId = typeof data?.callId === "string" ? data.callId : typeof data?.id === "string" ? data.id : "";
      const id = `call:${callId}`;
      const call = this.calls.get(id) ?? { name: normalizeToolName(String(data?.name ?? "tool")), input: null };
      this.calls.delete(id);
      const parts = Array.isArray(data?.message?.content) ? data.message.content : [];
      const output = parts.map((c: Json) => (typeof c?.text === "string" ? c.text : JSON.stringify(c))).join("\n") || (typeof data?.output === "string" ? data.output : "");
      const ok = data?.isError !== true && data?.ok !== false;
      if (output !== "") this.events({ type: "live", event: { kind: "delta", id, field: "output", text: chars(output, 4000) } });
      this.events({ type: "live", event: { kind: "end", id } });
      this.keep({ type: "tool", id: callId, name: call.name, input: call.input, output: chars(output, 4000), ok, at: nowIso() });
    }
  }

  private onStream(frame: Json) {
    if (!this.busy()) return;
    const chunk = frame?.type === "chunk" ? frame.chunk : frame;
    if (!chunk || typeof chunk !== "object") return;
    const kind = chunk.type;
    if (kind === "text-delta" || kind === "text" || kind === "reasoning-delta" || kind === "thinking-delta") {
      const step = kind.startsWith("text") ? "text" : "thinking";
      const text = typeof chunk.delta === "string" ? chunk.delta : typeof chunk.text === "string" ? chunk.text : "";
      if (this.said !== null && this.said.step !== step) this.endSaid();
      if (this.said === null) {
        this.said = { id: `${step}:${++this.n}`, step, text: "" };
        this.events({ type: "live", event: { kind: "phase", phase: "responding" } });
        this.events({ type: "live", event: { kind: "start", id: this.said.id, step } });
      }
      if (text !== "") {
        this.said.text += text;
        this.events({ type: "live", event: { kind: "delta", id: this.said.id, field: "text", text } });
      }
    }
  }

  id() {
    return this.sessionId;
  }

  busy() {
    return this.turn.busy || this.turn.prompted;
  }

  async prompt(text: string) {
    if (this.turn.closed) throw new Error("dsh session is closed");
    if (this.busy()) throw new Error("a turn is already running");
    this.turn.prompted = true;
    this.turn.aborting = false;
    this.stalled = false;
    this.keep({ type: "user", text, at: nowIso() });
    this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
    this.send("prompt", { text });
    this.armStall();
  }

  async steer(text: string): Promise<boolean> {
    if (this.turn.closed || !this.busy() || this.turn.aborting) return false;
    this.keep({ type: "user", text, at: nowIso() });
    this.send("steer", { text });
    return true;
  }

  async backgroundTools() {}

  async abort() {
    if (this.turn.closed || !this.busy() || this.turn.aborting) return;
    this.turn.aborting = true;
    this.stopStall();
    this.send("cancel");
  }

  async dispose() {
    this.stopStall();
    this.driver.forget(this);
    for (const w of this.waiting.values()) w.reject(new Error("dsh session disposed"));
    this.waiting.clear();
    await this.proc.kill(5000);
  }

  snapshot(): DshSnapshot {
    this.stopStall();
    this.proc.freeze();
    this.turn.closed = true;
    return {
      runtime: "dsh",
      id: this.sessionId,
      runner: this.proc.info.id,
      turn: { busy: this.turn.busy, prompted: this.turn.prompted, aborting: this.turn.aborting },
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
