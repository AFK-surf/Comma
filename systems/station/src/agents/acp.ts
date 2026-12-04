// Shared Agent Client Protocol (JSON-RPC 2.0 over stdio, agentclientprotocol.com) driver base on top of AgentProcess
// (./process.ts), used by ACP runtimes (Grok Build, Devin, Hermes Agent, Kiro).
//
// NOTE: This module deliberately does NOT import `./profiles.ts` (which loads the `@comma/mesh` native addon) so that
// runtime discovery (`connector/runtime-discovery.ts`) can import auth helpers from driver files without requiring the
// native addon.
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { wall } from "../ops/fibers.ts";
import { log } from "../ops/log.ts";
import { endCommand, startCommand } from "../ops/processes.ts";
import { platform } from "../platform/index.ts";
import { iso } from "../read/transcript.ts";
import { chars } from "./live.ts";
import { AgentProcess, findRunner, runnerId } from "./process.ts";
import {
  runtimeLabel,
  uuid,
  type AgentDriver,
  type AgentSession,
  type FailureReason,
  type LiveEvent,
  type OpenOptions,
  type Profile,
  type RuntimeEvent,
  type RuntimeKind,
  type TurnOutcome,
} from "./runtime.ts";

type Json = any;

export const MCP_TOKEN_VAR = "COMMA_STATION_MCP_TOKEN";
export const MCP_URL_VAR = "COMMA_STATION_MCP_URL";

/// How long an ACP opening request (initialize, session/new, session/load, set_model) may take by default.
export const ACP_OPEN_MS = 90_000;

/// How long a running turn may hear nothing from its process with no tool call open before its process is ended and
/// the turn fails.
export const ACP_STALL_MS = 15 * 60_000;

/// Ordered thinking/reasoning effort levels used by ACP runtimes.
export const EFFORT_LEVELS = ["none", "minimal", "low", "medium", "high", "xhigh", "max"] as const;

export const INIT = "init";
export const OPEN = "open";
export const PROMPT = "prompt:";
export const STEER = "steer:";

const CLIENT = { name: "comma-station", version: "1" };
export const SESSION_ID_RE = /^[a-zA-Z0-9_-]+$/;

export const rpc = (id: string, method: string, params: Json) => JSON.stringify({ jsonrpc: "2.0", id, method, params });

/// The station's tools as ACP gives an HTTP MCP server.
export const acpMcpServers = (url: string, token: string) =>
  url === "" ? [] : [{ type: "http", name: "comma", url, headers: [{ name: "Authorization", value: `Bearer ${token}` }] }];

/// Pure profile helpers (avoiding `./profiles.ts` and the mesh native addon).
export const isMachineProfile = (p: Profile): boolean => p.credential === "machine";
export const profileModelOf = (p: Profile): string | undefined => (typeof p.model === "string" && p.model.trim() !== "" ? p.model.trim() : undefined);
export function profileCustomEnv(p: Profile, route: string): Record<string, string> {
  const raw = p.env;
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
    if (typeof v === "string") out[k] = v.replaceAll("{route}", route);
  }
  return out;
}

/// What a JSON-RPC error answer says: its message and optional data detail.
export function errorText(error: Json): string {
  const text = typeof error?.message === "string" ? error.message.replace(/^Internal error: /, "") : JSON.stringify(error);
  const data =
    typeof error?.data === "string"
      ? `: ${error.data}`
      : typeof error?.data?.message === "string"
        ? `: ${error.data.message}`
        : typeof error?.data?.details === "string"
          ? `: ${error.data.details}`
          : "";
  return `${text}${data}`;
}

const AUTH_PHRASES = [
  "authentication required",
  "not authenticated",
  "not logged in",
  "authentication expired",
  "unauthenticated",
  "unauthorized",
  "invalid_grant",
  "token expired",
  "login required",
  "log in required",
  "please log in",
  "please sign in",
  "sign in required",
  "must sign in",
  "invalid api key",
  "missing api key",
  "no api key",
  "api key not valid",
  "api key is invalid",
  "code 401",
  "http 401",
  "status 401",
];

const RATE_LIMIT_PHRASES = [
  "rate limit",
  "rate_limit",
  "too many requests",
  "resource_exhausted",
  "quota exceeded",
  "exceeded your current quota",
  "overloaded",
  "code 429",
  "http 429",
  "status 429",
];

/// Classifies a runtime failure message into a FailureReason.
export function failureOf(text: string, extra?: { auth?: readonly string[]; rateLimit?: readonly string[] }): FailureReason {
  const lower = text.toLowerCase();
  const auth = extra?.auth ? [...AUTH_PHRASES, ...extra.auth] : AUTH_PHRASES;
  if (auth.some((s) => lower.includes(s))) return "auth";
  const rate = extra?.rateLimit ? [...RATE_LIMIT_PHRASES, ...extra.rateLimit] : RATE_LIMIT_PHRASES;
  if (rate.some((s) => lower.includes(s))) return "rate_limit";
  return "model";
}

/// How an ACP prompt answer ends a turn.
export function acpOutcome(answer: Json, classify: (text: string) => FailureReason): TurnOutcome {
  if (answer?.error !== undefined) {
    const said = errorText(answer.error);
    return { kind: "failed", reason: classify(said), message: chars(said, 1000) };
  }
  const stop = answer?.result?.stopReason;
  if (stop === "cancelled") return { kind: "aborted" };
  if (stop === "refusal") return { kind: "failed", reason: "model", message: "the model refused" };
  return { kind: "completed" };
}

/// A line of the station-kept transcript (<home>/<runtime>-sessions/<id>.jsonl).
export type KeptLine =
  | { type: "session"; id: string; cwd: string; at: string; [key: string]: unknown }
  | { type: "user"; text: string; at: string }
  | { type: "assistant" | "thinking"; text: string; at: string }
  | { type: "tool"; id: string; name: string; input: Json; output: string; ok: boolean; at: string }
  | { type: "usage"; run: string; model: string | null; usage: Record<string, number>; calls?: number; context?: number; window?: number | null; at: string }
  | { type: "end"; outcome: string; at: string };

export const nowIso = () => iso(wall.now());

/// Where the station keeps transcripts for a kept-transcript runtime under `home`.
export const keptSessionsDir = (home: string, runtime: RuntimeKind) => join(home, `${runtime}-sessions`);

/// Path to the station-kept transcript for `id` (null when `id` is not a safe path segment).
export const keptTranscriptPath = (home: string, runtime: RuntimeKind, id: string): string | null =>
  SESSION_ID_RE.test(id) ? join(keptSessionsDir(home, runtime), `${id}.jsonl`) : null;

/// A tool call's text output, as ACP's `content` (or `rawOutput`) gives it.
export function toolOutput(update: Json): string {
  const parts: string[] = [];
  for (const c of Array.isArray(update?.content) ? update.content : []) {
    const text = c?.content?.text ?? c?.text;
    if (typeof text === "string") parts.push(text);
    else if (c?.type === "diff" && typeof c.path === "string") parts.push(`(edited ${c.path})`);
  }
  if (parts.length === 0 && update?.rawOutput !== undefined) parts.push(typeof update.rawOutput === "string" ? update.rawOutput : JSON.stringify(update.rawOutput));
  return parts.join("\n");
}

function normalizeToolName(candidate: string | undefined, kind: string | undefined): string {
  if (candidate !== undefined) {
    const own = /^(?:Run )?(?:mcp__comma__|mcp_comma_|comma__)([A-Za-z0-9_]+)(?:\s*:.*)?$/.exec(candidate);
    if (own) return `mcp__comma__${own[1]}`;
    const legacy = /^(?:Run )?(?:mcp__stillfail__|mcp_stillfail_|stillfail__)([A-Za-z0-9_]+)(?:\s*:.*)?$/.exec(candidate);
    if (legacy) return `mcp__comma__${legacy[1]}`;
  }
  return chars(candidate ?? kind ?? "tool", 200);
}

/// Extracts an ACP tool call's normalized name and input, recognizing Cognition `_meta`, Grok `_meta["x.ai/tool"]`,
/// Grok's `use_tool{tool_name, tool_input}` wrapper, and the station's own MCP tools (`mcp__comma__<tool>`).
export function acpToolCall(update: Json): { name: string; input: Json } {
  const cognitionName = update?._meta?.["cognition.ai/inferenceToolName"];
  const xaiName = update?._meta?.["x.ai/tool"]?.name;
  const rawTitle = typeof update?.title === "string" && update.title !== "" ? update.title : undefined;
  let candidate =
    typeof cognitionName === "string" && cognitionName !== ""
      ? cognitionName
      : typeof xaiName === "string" && xaiName !== ""
        ? xaiName
        : rawTitle;
  let input: Json = update?.rawInput ?? null;
  if (candidate === "use_tool" && input !== null && typeof input === "object" && !Array.isArray(input) && typeof input.tool_name === "string" && input.tool_name !== "") {
    candidate = input.tool_name;
    input = input.tool_input !== undefined ? input.tool_input : input;
  }
  const kind = typeof update?.kind === "string" && update.kind !== "" ? update.kind : undefined;
  return { name: normalizeToolName(candidate, kind), input };
}

/// Normalizes an ACP tool call's name, recognizing the station's own MCP tools (`mcp__comma__<tool>`).
export function acpToolName(update: Json): string {
  return acpToolCall(update).name;
}

export type AcpLiveState = {
  said: { id: string; step: "text" | "thinking"; text: string } | null;
  calls: [string, { name: string; input: Json; output: string }][];
  n: number;
};

/// Translates ACP `session/update` notifications into LiveEvents and KeptLines.
export class AcpLive {
  private said: AcpLiveState["said"];
  private calls: Map<string, { name: string; input: Json; output: string }>;
  private n: number;
  private readonly callOf: (update: Json) => { name: string; input: Json };

  constructor(state?: AcpLiveState, callOf: (update: Json) => { name: string; input: Json } = acpToolCall) {
    this.said = state?.said ?? null;
    this.calls = new Map(state?.calls ?? []);
    this.n = state?.n ?? 0;
    this.callOf = callOf;
  }

  state(): AcpLiveState {
    return { said: this.said, calls: [...this.calls.entries()], n: this.n };
  }

  private endSaid(out: LiveEvent[], kept: KeptLine[]) {
    if (this.said === null) return;
    out.push({ kind: "end", id: this.said.id });
    if (this.said.text.trim() !== "") kept.push({ type: this.said.step === "text" ? "assistant" : "thinking", text: this.said.text, at: nowIso() });
    this.said = null;
  }

  callOpen(): boolean {
    return this.calls.size > 0;
  }

  lastText(): string {
    return this.said?.step === "text" ? this.said.text : "";
  }

  feed(update: Json): { live: LiveEvent[]; kept: KeptLine[] } {
    const out: LiveEvent[] = [];
    const kept: KeptLine[] = [];
    const kind = typeof update?.sessionUpdate === "string" ? update.sessionUpdate : "";
    if (kind === "agent_message_chunk" || kind === "agent_thought_chunk") {
      const text = typeof update?.content?.text === "string" ? update.content.text : "";
      const step = kind === "agent_message_chunk" ? "text" : "thinking";
      if (this.said !== null && this.said.step !== step) this.endSaid(out, kept);
      if (this.said === null) {
        this.said = { id: `${step}:${++this.n}`, step, text: "" };
        out.push({ kind: "phase", phase: "responding" });
        out.push({ kind: "start", id: this.said.id, step });
      }
      if (text !== "") {
        this.said.text += text;
        out.push({ kind: "delta", id: this.said.id, field: "text", text });
      }
    } else if (kind === "tool_call" || kind === "tool_call_update") {
      const callId = typeof update?.toolCallId === "string" ? update.toolCallId : "";
      if (callId === "") return { live: out, kept };
      const id = `call:${callId}`;
      this.endSaid(out, kept);
      let call = this.calls.get(id);
      if (call === undefined && kind === "tool_call") {
        const parsed = this.callOf(update);
        call = { name: parsed.name, input: parsed.input ?? null, output: "" };
        this.calls.set(id, call);
        out.push({ kind: "phase", phase: "working" });
        const input = call.input === null ? undefined : chars(typeof call.input === "string" ? call.input : JSON.stringify(call.input), 4000);
        out.push(input === undefined ? { kind: "start", id, step: "tool", tool: call.name } : { kind: "start", id, step: "tool", tool: call.name, input });
      }
      if (call === undefined) return { live: out, kept };
      if (update?.rawInput !== undefined) {
        if (call.name === "use_tool" && update.rawInput !== null && typeof update.rawInput === "object" && !Array.isArray(update.rawInput) && typeof update.rawInput.tool_name === "string" && update.rawInput.tool_name !== "") {
          call.name = normalizeToolName(update.rawInput.tool_name, undefined);
          call.input = update.rawInput.tool_input !== undefined ? update.rawInput.tool_input : update.rawInput;
        } else if (call.input === null) {
          call.input = update.rawInput;
        }
      }
      const output = toolOutput(update);
      if (output !== "" && output !== call.output) {
        const delta = output.startsWith(call.output) ? output.slice(call.output.length) : output;
        call.output = output;
        if (delta !== "") out.push({ kind: "delta", id, field: "output", text: chars(delta, 4000) });
      }
      const status = update?.status;
      if (status === "completed" || status === "failed") {
        this.calls.delete(id);
        out.push({ kind: "end", id });
        kept.push({ type: "tool", id: callId, name: call.name, input: call.input, output: chars(call.output, 4000), ok: status === "completed", at: nowIso() });
      }
    }
    return { live: out, kept };
  }

  end(): { live: LiveEvent[]; kept: KeptLine[] } {
    const out: LiveEvent[] = [];
    const kept: KeptLine[] = [];
    this.endSaid(out, kept);
    for (const [id, call] of this.calls) {
      out.push({ kind: "end", id });
      kept.push({ type: "tool", id: id.slice("call:".length), name: call.name, input: call.input, output: chars(call.output, 4000), ok: false, at: nowIso() });
    }
    this.calls.clear();
    return { live: out, kept };
  }
}

export type AcpTurn = { busy: boolean; aborting: boolean; owner: string | null; steering: string[]; closed: boolean };

export type AcpSnapshot = {
  runtime: RuntimeKind;
  id: string;
  runner: string;
  turn: { busy: boolean; aborting: boolean; owner: string | null; steering: string[] };
  live: AcpLiveState;
  model?: string | null;
  extra?: Record<string, unknown>;
};

export type AcpStart = {
  command: string;
  args: string[];
  env: Record<string, string>;
  meta?: Json;
  opening?: Json;
  initializeTimeoutMs?: number;
};

type Waiting = { resolve: (answer: Json) => void; reject: (error: Error) => void };

const parse = (line: string): Json | undefined => {
  try {
    return JSON.parse(line);
  } catch {
    return undefined;
  }
};

export abstract class AcpSession implements AgentSession {
  protected proc!: AgentProcess;
  protected readonly driver: AcpDriver<any>;
  protected readonly kind: RuntimeKind;
  protected readonly home: string;
  protected sessionId: string;
  protected turn: AcpTurn;
  protected live: AcpLive;
  protected events: (event: RuntimeEvent) => void;
  model: string | null = null;
  private open: boolean;
  private waiting = new Map<string, Waiting>();
  private stallDeadline: (() => void) | null = null;
  private stalled = false;

  constructor(driver: AcpDriver<any>, home: string, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    this.driver = driver;
    this.kind = driver.runtime();
    this.home = home;
    this.events = events;
    this.sessionId = initial?.id ?? "";
    this.turn = initial?.turn ?? { busy: false, aborting: false, owner: null, steering: [], closed: false };
    this.live = new AcpLive(initial?.live);
    this.model = initial?.model ?? null;
    this.open = this.sessionId !== "";
  }

  attach(proc: AgentProcess) {
    this.proc = proc;
  }

  protected keep(line: KeptLine) {
    const path = keptTranscriptPath(this.home, this.kind, this.sessionId);
    if (path === null) return;
    try {
      appendFileSync(path, `${JSON.stringify(line)}\n`);
    } catch (error) {
      log.warn(`agents::${this.kind}`, "its transcript line not kept", { session: this.sessionId, error: (error as Error).message });
    }
  }

  /// Subclass hooks.
  protected classifyFailure(text: string): FailureReason {
    return failureOf(text);
  }
  protected promptText(text: string): string {
    return text;
  }
  protected sessionHeader(cwd: string): Record<string, unknown> {
    return { type: "session", id: this.sessionId, cwd, at: nowIso() };
  }
  protected opened(_result: Json, _resumed: boolean): void {}
  protected onMessage(_message: Json): void {}
  protected onUpdate(_update: Json, _owner: string | null): void {}
  protected onTurnEnd(_id: string, _answer: Json, _outcome: TurnOutcome): void {}
  protected onCutShort(_outcome: TurnOutcome): void {}
  protected kept(): Record<string, unknown> {
    return {};
  }
  protected takenExtra(_extra: Json): void {}

  request(id: string, method: string, params: Json, timeoutMs = ACP_OPEN_MS): Promise<Json> {
    return new Promise<Json>((resolve, reject) => {
      const cancel = wall.after(timeoutMs, () => {
        this.waiting.delete(id);
        reject(new Error(`${this.kind} ${method}: no answer in ${timeoutMs / 1000} s`));
      });
      this.waiting.set(id, {
        resolve: (answer) => {
          cancel();
          if (answer?.error !== undefined) reject(new Error(`${this.kind} ${method}: ${errorText(answer.error)}`));
          else resolve(answer);
        },
        reject: (error) => {
          cancel();
          reject(error);
        },
      });
      this.proc.write(rpc(id, method, params));
    });
  }

  async begin(options: OpenOptions, start: AcpStart, probe: boolean) {
    const meta = start.meta === undefined ? {} : { _meta: start.meta };
    const initAnswer = await this.request(
      INIT,
      "initialize",
      { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false }, clientInfo: CLIENT, ...meta },
      start.initializeTimeoutMs ?? ACP_OPEN_MS,
    );
    await this.driver.onInitialized(this, initAnswer, options);
    const common = {
      cwd: options.cwd,
      mcpServers: probe || options.mcpUrl === "" ? [] : acpMcpServers(options.mcpUrl, options.mcpToken),
      ...start.opening,
      ...meta,
    };
    let answer: Json;
    if (options.resume !== undefined) {
      this.sessionId = options.resume;
      answer = await this.request(OPEN, "session/load", { sessionId: options.resume, ...common });
    } else {
      answer = await this.request(OPEN, "session/new", common);
      const id = typeof answer?.result?.sessionId === "string" ? answer.result.sessionId : "";
      if (!SESSION_ID_RE.test(id)) throw new Error(`${runtimeLabel(this.kind)} session/new named no session`);
      this.sessionId = id;
      if (!probe) this.keep(this.sessionHeader(options.cwd) as KeptLine);
    }
    this.open = true;
    this.opened(answer?.result, options.resume !== undefined);
    await this.driver.onReady(this, options, probe);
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
        for (const w of this.waiting.values()) w.reject(new Error(`${this.kind} exited (${said})${why}`));
        this.waiting.clear();
        const busy = this.turn.busy;
        this.turn.busy = false;
        if (busy) {
          for (const k of this.live.end().kept) this.keep(k);
          const message = this.stalled
            ? `${runtimeLabel(this.kind)} heard nothing from its model for ${Math.round(this.driver.stallMs / 60_000)} min with no tool running: its process was ended`
            : `${this.kind} exited (${said}) during the turn${why}`;
          const outcome: TurnOutcome = { kind: "failed", reason: this.stalled ? "other" : "exited", message };
          this.onCutShort(outcome);
          this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
          this.events({ type: "turnEnded", outcome });
        }
        this.events({ type: "closed", why: `${this.kind} exited (${said})${why}` });
        this.driver.forget(this);
      },
    };
  }

  private heard(line: string) {
    const message = parse(line);
    if (message === undefined || typeof message !== "object") return;
    this.onMessage(message);
    const id = message.id;
    if (typeof message.method === "string") {
      if (message.method === "session/update") return this.updated(message.params?.update);
      if (id === undefined) return;
      if (message.method === "session/request_permission") return this.permit(id, message.params?.options);
      this.proc.write(JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32601, message: `${message.method} is not supported` } }));
      return;
    }
    if (typeof id !== "string") return;
    const waiting = this.waiting.get(id);
    if (waiting !== undefined) {
      this.waiting.delete(id);
      waiting.resolve(message);
      return;
    }
    if (!id.startsWith(PROMPT) && !id.startsWith(STEER)) return;
    if (this.turn.steering.includes(id)) {
      this.turn.steering = this.turn.steering.filter((s) => s !== id);
      return;
    }
    if (id !== this.turn.owner) return;
    const ended = this.live.end();
    for (const event of ended.live) this.events({ type: "live", event });
    for (const k of ended.kept) this.keep(k);
    const outcome = this.turn.aborting && message.error !== undefined ? ({ kind: "aborted" } as const) : acpOutcome(message, (t) => this.classifyFailure(t));
    this.onTurnEnd(id, message, outcome);
    this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
    this.turn.busy = false;
    this.turn.aborting = false;
    this.turn.owner = null;
    // Retain unanswered steer prompts: if the runtime turns one into a standalone turn after the owner finishes,
    // `updated()` will promote it and emit `turnStarted`.
    this.turn.steering = this.turn.steering.filter((s) => s.startsWith(STEER));
    this.stopStall();
    this.events({ type: "turnEnded", outcome });
  }

  private updated(update: Json) {
    if (!this.open) return;
    if (!this.turn.busy) {
      const kind = typeof update?.sessionUpdate === "string" ? update.sessionUpdate : "";
      if (kind !== "agent_message_chunk" && kind !== "agent_thought_chunk" && kind !== "tool_call") return;
      const idx = this.turn.steering.findIndex((s) => s.startsWith(STEER));
      if (idx < 0) return;
      const promoted = this.turn.steering.splice(idx, 1)[0]!;
      this.turn.owner = promoted;
      this.turn.busy = true;
      this.turn.aborting = false;
      this.stalled = false;
      this.events({ type: "turnStarted" });
      this.armStall();
    }
    this.onUpdate(update, this.turn.owner);
    const { live, kept } = this.live.feed(update);
    for (const event of live) this.events({ type: "live", event });
    for (const k of kept) this.keep(k);
  }

  taken(extra?: Json) {
    if (extra !== undefined) this.takenExtra(extra);
    this.armStall();
  }

  private armStall() {
    this.stopStall();
    if (this.turn.closed || !this.turn.busy || this.turn.aborting || this.live.callOpen()) return;
    this.stallDeadline = wall.after(this.driver.stallMs, () => {
      this.stallDeadline = null;
      if (this.turn.closed || !this.turn.busy || this.turn.aborting || this.live.callOpen()) return;
      this.stalled = true;
      log.warn(`agents::${this.kind}`, "a turn heard nothing with no call open; its process is ended", { session: this.sessionId });
      void this.proc.kill(5000);
    });
  }

  private stopStall() {
    this.stallDeadline?.();
    this.stallDeadline = null;
  }

  private permit(id: Json, options: Json) {
    const list: Json[] = Array.isArray(options) ? options : [];
    const allow = list.find((o) => o?.kind === "allow_once") ?? list.find((o) => o?.kind === "allow_always") ?? list[0];
    const result = allow?.optionId === undefined ? { outcome: { outcome: "cancelled" } } : { outcome: { outcome: "selected", optionId: allow.optionId } };
    this.proc.write(JSON.stringify({ jsonrpc: "2.0", id, result }));
  }

  id() {
    return this.sessionId;
  }

  busy() {
    return this.turn.busy;
  }

  async prompt(text: string) {
    if (this.turn.closed) throw new Error(`${this.kind} session is closed`);
    if (this.turn.busy) throw new Error("a turn is already running");
    this.turn.busy = true;
    this.turn.steering = [];
    this.keep({ type: "user", text, at: nowIso() });
    this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
    const id = `${PROMPT}${uuid()}`;
    this.turn.owner = id;
    this.proc.write(rpc(id, "session/prompt", { sessionId: this.sessionId, prompt: [{ type: "text", text: this.promptText(text) }] }));
    this.stalled = false;
    this.armStall();
  }

  async steer(_text: string): Promise<boolean> {
    return false;
  }

  protected injectPrompt(text: string, takeOver: boolean): boolean {
    if (this.turn.closed || !this.turn.busy || this.turn.aborting) return false;
    const id = `${STEER}${uuid()}`;
    if (takeOver) {
      if (this.turn.owner !== null) this.turn.steering.push(this.turn.owner);
      this.turn.owner = id;
    } else {
      this.turn.steering.push(id);
    }
    this.keep({ type: "user", text, at: nowIso() });
    this.proc.write(rpc(id, "session/prompt", { sessionId: this.sessionId, prompt: [{ type: "text", text: this.promptText(text) }] }));
    return true;
  }

  protected promptInto(text: string): boolean {
    return this.injectPrompt(text, false);
  }

  protected promptTakeover(text: string): boolean {
    return this.injectPrompt(text, true);
  }

  async backgroundTools() {}

  async abort() {
    if (this.turn.closed || !this.turn.busy || this.turn.aborting) return;
    this.turn.aborting = true;
    this.stopStall();
    this.proc.write(JSON.stringify({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId: this.sessionId } }));
  }

  async dispose() {
    this.stopStall();
    this.driver.forget(this);
    for (const w of this.waiting.values()) w.reject(new Error(`${this.kind} session disposed`));
    this.waiting.clear();
    await this.proc.kill(5000);
  }

  snapshot(): AcpSnapshot {
    this.stopStall();
    this.proc.freeze();
    this.turn.closed = true;
    const extra = this.kept();
    return {
      runtime: this.kind,
      id: this.sessionId,
      runner: this.proc.info.id,
      turn: { busy: this.turn.busy, aborting: this.turn.aborting, owner: this.turn.owner, steering: this.turn.steering },
      live: this.live.state(),
      model: this.model,
      ...(Object.keys(extra).length > 0 ? { extra } : {}),
    };
  }

  detach() {
    this.stopStall();
    this.turn.closed = true;
    this.driver.forget(this);
    this.proc.detach();
  }
}

export abstract class AcpDriver<S extends AcpSession> implements AgentDriver {
  protected readonly data: string;
  readonly stallMs: number;
  private live = new Set<S>();

  constructor(data: string, stallMs = ACP_STALL_MS) {
    this.data = data;
    this.stallMs = stallMs;
  }

  abstract runtime(): RuntimeKind;
  protected abstract session(options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }): S;
  protected abstract starting(options: OpenOptions, probe: boolean): AcpStart | Promise<AcpStart>;
  async onInitialized(_session: S, _answer: Json, _options: OpenOptions): Promise<void> {}
  async onReady(_session: S, _options: OpenOptions, _probe: boolean): Promise<void> {}

  open(options: OpenOptions, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    return this.begin(options, events, false);
  }

  protected async begin(options: OpenOptions, events: (event: RuntimeEvent) => void, probe: boolean): Promise<S> {
    const kind = this.runtime();
    if (!probe && options.resume !== undefined) {
      const kept = keptTranscriptPath(options.profile.home, kind, options.resume);
      if (kept === null || !existsSync(kept)) throw new Error(`no ${runtimeLabel(kind)} conversation ${options.resume}`);
    }
    mkdirSync(keptSessionsDir(options.profile.home, kind), { recursive: true });
    const start = await this.starting(options, probe);
    let failed = false;
    const session = this.session(options, (event) => {
      if (!failed) events(event);
    });
    const proc = await AgentProcess.start(
      this.data,
      runnerId(kind, options.key),
      start.command,
      start.args,
      start.env,
      options.cwd,
      session.processOptions(`${kind} acp ${options.key}`),
    );
    session.attach(proc);
    try {
      await session.begin(options, start, probe);
      this.live.add(session);
      return session;
    } catch (error) {
      failed = true;
      await session.dispose();
      throw error;
    }
  }

  async adopt(options: OpenOptions, snapshot: unknown | null, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const kind = this.runtime();
    const handed = snapshot as AcpSnapshot | null;
    const id = handed?.runner ?? runnerId(kind, options.key);
    const info = await findRunner(this.data, id);
    if (!info) throw new Error(`no runner keeps ${kind} for ${options.key}`);
    if (!handed) {
      const proc = AgentProcess.adopt(info, { label: `${kind} acp ${options.key}`, line: () => {}, exit: () => {} });
      await proc.kill(5000);
      throw new Error(`a ${kind} process left by a crashed station is not taken up`);
    }
    log.info(`agents::${kind}`, `taking up a ${kind} process handed over`, { session: handed.id, pgid: info.pgid, busy: handed.turn.busy });
    const session = this.session(options, events, {
      id: handed.id,
      turn: { ...handed.turn, closed: false },
      live: handed.live,
      model: handed.model ?? null,
    });
    session.attach(AgentProcess.adopt(info, session.processOptions(`${kind} acp ${handed.id}`)));
    session.taken(handed.extra);
    this.live.add(session);
    return session;
  }

  forget(session: S) {
    this.live.delete(session);
  }

  async shutdown() {
    const live = [...this.live];
    this.live.clear();
    await Promise.all(live.map((s) => s.dispose()));
  }

  detach() {
    for (const session of this.live) session.detach();
    this.live.clear();
  }
}

export type AcpProbeOptions = {
  runtime: RuntimeKind;
  command: string;
  args: string[];
  env: Record<string, string>;
  meta?: Json;
  opening?: Json;
  timeoutMs?: number;
  classify?: (text: string) => FailureReason;
  onInit?: (initResult: Json) => string | null;
};

/// One-shot ACP probe: spawns `command` in a temp directory, runs `initialize` and `session/new`, then ends it.
export function acpProbe(options: AcpProbeOptions): Promise<{ initResult: Json; result: Json } | { error: string; auth: boolean }> {
  const timeoutMs = options.timeoutMs ?? 60_000;
  const classify = options.classify ?? ((t) => failureOf(t));
  const label = runtimeLabel(options.runtime);
  return new Promise((resolve) => {
    const dir = mkdtempSync(join(tmpdir(), `comma-${options.runtime}-probe-`));
    const r = platform.runnable(options.command, options.args, options.env as NodeJS.ProcessEnv);
    let done = false;
    let buffer = "";
    let stderr = "";
    let initResult: Json = null;
    let child: ReturnType<typeof startCommand>;
    try {
      child = startCommand(r.file, r.args, { cwd: dir, env: options.env, stdio: ["pipe", "pipe", "pipe"] });
    } catch (error) {
      try {
        rmSync(dir, { recursive: true, force: true });
      } catch {}
      resolve({ error: (error as NodeJS.ErrnoException).code === "ENOENT" ? "not installed" : (error as Error).message, auth: false });
      return;
    }
    const stdin = child.stdin!;
    const stdout = child.stdout!;
    const stderrStream = child.stderr!;
    stdin.on("error", () => {});
    const writeLine = (line: string) => {
      if (done || stdin.destroyed || !stdin.writable) return;
      try {
        stdin.write(`${line}\n`);
      } catch {}
    };
    const finish = (out: { initResult: Json; result: Json } | { error: string; auth: boolean }) => {
      if (done) return;
      done = true;
      cancel();
      try {
        endCommand(child, "SIGKILL");
      } catch {}
      try {
        rmSync(dir, { recursive: true, force: true });
      } catch {}
      resolve(out);
    };
    const cancel = wall.after(timeoutMs, () => finish({ error: `${label} did not answer in time`, auth: false }));
    child.on("error", (error) => finish({ error: (error as NodeJS.ErrnoException).code === "ENOENT" ? "not installed" : error.message, auth: false }));
    stderrStream.on("data", (chunk: Buffer) => {
      stderr = (stderr + chunk.toString("utf8")).slice(-2000);
    });
    const meta = options.meta === undefined ? {} : { _meta: options.meta };
    stdout.on("data", (chunk: Buffer) => {
      buffer += chunk.toString("utf8");
      for (let i = buffer.indexOf("\n"); i >= 0; i = buffer.indexOf("\n")) {
        const line = buffer.slice(0, i).replace(/\r$/, "");
        buffer = buffer.slice(i + 1);
        const msg = parse(line);
        if (!msg || typeof msg !== "object") continue;
        if (msg.id === INIT) {
          if (msg.error !== undefined) {
            const text = errorText(msg.error);
            return finish({ error: text, auth: classify(text) === "auth" });
          }
          initResult = msg.result ?? null;
          if (options.onInit) {
            const problem = options.onInit(initResult);
            if (problem !== null) return finish({ error: problem, auth: false });
          }
          writeLine(rpc(OPEN, "session/new", { cwd: dir, mcpServers: [], ...options.opening, ...meta }));
        } else if (msg.id === OPEN) {
          if (msg.error !== undefined) {
            const text = errorText(msg.error);
            return finish({ error: text, auth: classify(text) === "auth" });
          }
          return finish({ initResult, result: msg.result ?? null });
        }
      }
    });
    child.on("close", (code) => {
      const detail = stderr.trim() || `exit ${code ?? "unknown"}`;
      finish({ error: detail, auth: classify(detail) === "auth" });
    });
    writeLine(rpc(INIT, "initialize", { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false }, clientInfo: CLIENT, ...meta }));
  });
}
