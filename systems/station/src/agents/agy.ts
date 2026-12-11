// Antigravity CLI driver: one `agy acp` per session, under a runner whose id comes from the session key, spoken to in
// the Agent Client Protocol (JSON-RPC 2.0 over stdio, agentclientprotocol.com). Ported from still.fail's station
// (AFK-surf/monoid `station/src/agents/agy.ts`, `acp.ts`), for the machine's own login only.
//
// - `initialize`, then `session/new` (the CLI names the session) or `session/load` (one it keeps), given the station's
//   tools as an HTTP MCP server and the station's instructions after its own system prompt
//   (`_meta.antigravity.systemPrompt.append`). What `session/load` says again of the session's past is no turn.
// - A model is `session/set_model`, with the thinking level in its id (`gemini-4-carbon-high`).
// - A turn is a `session/prompt`, ended by its answer: `stopReason` (`cancelled` after `session/cancel`), or an error.
//   A message for the running turn is a `session/prompt` of its own that takes the turn over: the CLI answers the
//   superseded prompt at once and the new one when the turn ends.
// - What the model says and does streams in `session/update`s: text and thinking in chunks, a call as `tool_call` and
//   then `tool_call_update`s until it completed or failed.
// - A permission it asks is granted (the station runs agents without approvals); any other request of its own is
//   refused.
// - It runs on the machine's own sign-in, as `agy` run in a terminal does (its ~/.gemini and the OS keyring): nothing
//   is copied. Its own transcript is a database the station does not read, so the station keeps one
//   (<home>/agy-sessions/<id>.jsonl, read/transcript.ts).
import { execFile, spawn } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { log } from "../ops/log.ts";
import { wall } from "../ops/fibers.ts";
import { platform } from "../platform/index.ts";
import { iso } from "../read/transcript.ts";
import { chars } from "./live.ts";
import { agyTokenFile, type Env } from "./machine-logins.ts";
import { AgentProcess, findRunner, runnerId } from "./process.ts";
import { cleanEnv, uuid, type AgentDriver, type AgentSession, type FailureReason, type LiveEvent, type OpenOptions, type RuntimeEvent, type TurnOutcome } from "./runtime.ts";

type Json = any;

const MCP_TOKEN_VAR = "COMMA_STATION_MCP_TOKEN";
const MCP_URL_VAR = "COMMA_STATION_MCP_URL";
/// Inherited variables that would point it at another account or project than the machine's own sign-in.
const SCRUBBED = ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GENAI_USE_VERTEXAI", "GOOGLE_APPLICATION_CREDENTIALS", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION", "ANTIGRAVITY_GEMINI_DIR"];

/// How long an opening (initialize, session/new or session/load, set_model) may take before it is given up.
export const AGY_OPEN_MS = 90_000;

/// How long a running turn may hear nothing of its process (no line) with no call open before its process is ended and
/// the turn fails: a call may run quietly for long, the model's own request does not (still.fail's agy sat 46 minutes at
/// 0% CPU on a request upstream that never answered).
export const AGY_STALL_MS = 15 * 60_000;

/// `agy acp` that cannot reach its backend as it starts (a machine just woken, its network not up yet) answers
/// session/new with no models and takes none for the rest of its life: such a process is ended and another opened after
/// these waits.
export const AGY_CATALOG_RETRY_MS = [1000, 2000, 4000];

/// What an opening that offered no models fails with: the network's words, so the session's owner says the network
/// failed.
export class AgyNoCatalog extends Error {
  constructor() {
    super("Antigravity CLI could not load its model catalog: connection failed");
  }
}

/// The ids of the requests the station makes. A prompt carries its own, so whatever answers one is known for what it is.
const INIT = "init";
const OPEN = "open";
const PROMPT = "prompt:";

const rpc = (id: string, method: string, params: Json) => JSON.stringify({ jsonrpc: "2.0", id, method, params });

/// The process's arguments: no approvals, no telemetry. The machine's own files (~/.gemini).
export const agyArgs = () => ["acp", "--dangerously-skip-permissions", "--disable-telemetry"];

/// The station's tools as ACP gives an MCP server.
export const agyMcpServers = (url: string, token: string) => (url === "" ? [] : [{ type: "http", name: "comma", url, headers: [{ name: "Authorization", value: `Bearer ${token}` }] }]);

/// What session/new and session/load are given besides the working directory and the station's tools.
export const agyOpening = (instructions: string): Json => (instructions === "" ? {} : { _meta: { antigravity: { systemPrompt: { append: instructions } } } });


/// The email of the account a sign-in file is of.
export function agyEmailIn(text: string): string | null {
  try {
    const email = JSON.parse(text)?.id_token_email;
    return typeof email === "string" && email !== "" ? email : null;
  } catch {
    return null;
  }
}

/// Whether a sign-in file's text holds a credential that may still work, at `now` (the machine's time when the file was
/// read): JSON whose `token.access_token` is a string with more than white space, and either a `refresh_token` of the
/// same kind (the CLI renews an expired access token itself), or no expiry said (none, or Go's zero time
/// `0001-01-01T00:00:00Z`, which the CLI writes for none), or an RFC 3339 `expiry` after `now`. Anything else counts
/// as none (an expiry that is not a real date and time, `1970-01-01T00:00:00Z` included, is past), so the OS keyring is
/// asked. Nothing is asked of Google: whether the credential still works is for the opening of a Session to find.
export function agyCredentialIn(text: string, now: number = wall.now()): boolean {
  let token: Json;
  try {
    token = JSON.parse(text)?.token;
  } catch {
    return false;
  }
  if (token === null || typeof token !== "object" || Array.isArray(token)) return false;
  const filled = (v: unknown) => typeof v === "string" && v.trim() !== "";
  if (!filled(token.access_token)) return false;
  if (filled(token.refresh_token)) return true;
  const expiry: unknown = token.expiry;
  if (expiry === undefined || expiry === null || expiry === "" || expiry === GO_ZERO_TIME) return true;
  if (typeof expiry !== "string") return false;
  const at = rfc3339Ms(expiry);
  return at !== null && at > now;
}

/// Go's zero `time.Time` as it marshals to JSON: what `oauth2.Token` holds for an expiry that was never set.
const GO_ZERO_TIME = "0001-01-01T00:00:00Z";
const RFC3339 = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|([+-])(\d{2}):(\d{2}))$/;

/// An RFC 3339 date and time as milliseconds since the epoch; null unless every field is in range (a February 30th
/// is no date, where `Date.parse` would take it for a day in March).
export function rfc3339Ms(text: string): number | null {
  const m = RFC3339.exec(text);
  if (m === null) return null;
  const [year, month, day, hour, minute, second] = [m[1], m[2], m[3], m[4], m[5], m[6]].map(Number) as [number, number, number, number, number, number];
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0);
  const days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1];
  if (days === undefined || day < 1 || day > days || hour > 23 || minute > 59 || second > 59) return null;
  let offset = 0;
  if (m[8] !== "Z") {
    const [oh, om] = [Number(m[10]), Number(m[11])];
    if (oh > 23 || om > 59) return null;
    offset = (m[9] === "-" ? -1 : 1) * (oh * 60 + om) * 60_000;
  }
  const ms = Number((m[7] ?? "").padEnd(3, "0").slice(0, 3));
  const utc = new Date(0);
  utc.setUTCFullYear(year, month - 1, day);
  utc.setUTCHours(hour, minute, second, ms);
  return utc.getTime() - offset;
}

/// A command run to its end within five seconds: whether it exited 0, and what it wrote.
export type KeyringRun = (file: string, args: string[]) => Promise<{ ok: boolean; stdout: string }>;

const keyringRun =
  (env: Env): KeyringRun =>
  (file, args) =>
    new Promise((resolve) => {
      execFile(file, args, { env: env as NodeJS.ProcessEnv, timeout: 5000, killSignal: "SIGKILL" }, (error, stdout) => resolve({ ok: error === null, stdout: String(stdout) }));
    });

/// The OS keyring item `agy` keeps its sign-in in on a desktop (go-keyring): on macOS a generic password of service
/// `gemini`, account `antigravity`; in the Linux Secret Service an item with attributes `service` and `username`.
const AGY_KEYRING = { service: "gemini", user: "antigravity" };

/// The Secret Service searched over D-Bus (PyGObject) without unlocking anything: how many items it keeps, unlocked or
/// locked, of `agy`'s; exit 3 where PyGObject or the session bus is not there.
const LINUX_KEYRING_PY = [
  "import sys",
  "try:",
  "    from gi.repository import Gio, GLib",
  "    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)",
  "    svc = Gio.DBusProxy.new_sync(bus, 0, None, 'org.freedesktop.secrets', '/org/freedesktop/secrets', 'org.freedesktop.Secret.Service', None)",
  `    unlocked, locked = svc.call_sync('SearchItems', GLib.Variant('(a{ss})', ({'service': '${AGY_KEYRING.service}', 'username': '${AGY_KEYRING.user}'},)), Gio.DBusCallFlags.NONE, 3000, None).unpack()`,
  "except Exception:",
  "    sys.exit(3)",
  "print(len(unlocked) + len(locked))",
].join("\n");

/// Whether the Linux Secret Service keeps `agy`'s sign-in: searched over D-Bus first (no unlock prompt), else asked of
/// `secret-tool`.
export async function agyLinuxKeyring(run: KeyringRun): Promise<boolean> {
  const searched = await run("python3", ["-c", LINUX_KEYRING_PY]);
  if (searched.ok) return Number(searched.stdout.trim()) > 0;
  const looked = await run("secret-tool", ["lookup", "service", AGY_KEYRING.service, "username", AGY_KEYRING.user]);
  return looked.ok && looked.stdout !== "";
}

/// Whether the machine's `agy` is signed in, and as whom where that can be read: its sign-in file while it holds a
/// credential (`agyCredentialIn` at `now()` once the file is read, with the account's email), else the OS keyring item
/// it keeps it in on a desktop (only whether it is there). Null when neither is: an empty file, or one holding no
/// credential, is as none. The file is read asynchronously (`readText`), so a slow disk holds up no other request.
export async function agySignedIn(
  env: Env,
  run: KeyringRun = keyringRun(env),
  readText: (path: string) => Promise<string> = (path) => readFile(path, "utf8"),
  now: () => number = wall.now,
): Promise<{ email: string | null } | null> {
  try {
    const text = await readText(agyTokenFile(env));
    if (agyCredentialIn(text, now())) return { email: agyEmailIn(text) };
  } catch {
    // Not in a file.
  }
  if (platform.hasKeychain) {
    const found = await run("security", ["find-generic-password", "-s", AGY_KEYRING.service, "-a", AGY_KEYRING.user]);
    return found.ok ? { email: null } : null;
  }
  if (platform.hasSecretService) return (await agyLinuxKeyring(run)) ? { email: null } : null;
  return null;
}

/// Where the station keeps the transcripts of a profile's Antigravity sessions.
export const agySessionsDir = (home: string) => join(home, "agy-sessions");
const SESSION_ID = /^[a-zA-Z0-9_-]+$/;
export const agyTranscript = (home: string, id: string): string | null => (SESSION_ID.test(id) ? join(agySessionsDir(home), `${id}.jsonl`) : null);

/// The thinking levels Antigravity's ACP model ids end with (`gemini-4-carbon-high`, `claude-opus-5-5-medium`).
export const AGY_LEVELS = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];

/// A model id split into its base model and thinking level.
export function agyBaseModel(id: string): { model: string; effort?: string } {
  const trimmed = id.trim();
  const effort = AGY_LEVELS.find((l) => trimmed.endsWith(`-${l}`) && trimmed.length > l.length + 1);
  return effort === undefined ? { model: trimmed } : { model: trimmed.slice(0, -effort.length - 1), effort };
}

export type AgyCatalog = { models: string[]; efforts: Record<string, string[]> };

/// The base models of the ids offered, and each one's thinking levels (none where at most one is offered).
export function agyCatalog(available: readonly string[]): AgyCatalog {
  const models: string[] = [];
  const levels = new Map<string, Set<string>>();
  for (const raw of available) {
    const { model, effort } = agyBaseModel(raw);
    if (model === "") continue;
    if (!models.includes(model)) models.push(model);
    if (effort !== undefined) {
      const set = levels.get(model) ?? new Set<string>();
      set.add(effort);
      levels.set(model, set);
    }
  }
  const efforts: Record<string, string[]> = {};
  for (const model of models) {
    const sorted = AGY_LEVELS.filter((l) => levels.get(model)?.has(l) === true);
    efforts[model] = sorted.length >= 2 ? sorted : [];
  }
  return { models, efforts };
}

/// The model id for `(model, effort)` among those offered; null where none of the model is.
export function agyVariant(model: string, effort: string | undefined, available: readonly string[]): string | null {
  const { model: base, effort: inline } = agyBaseModel(model);
  const wanted = effort !== undefined && AGY_LEVELS.includes(effort) ? effort : inline;
  if (available.length === 0) return wanted !== undefined ? `${base}-${wanted}` : model;
  if (wanted !== undefined && available.includes(`${base}-${wanted}`)) return `${base}-${wanted}`;
  if (available.includes(model)) return model;
  if (available.includes(base)) return base;
  const variants = available.filter((m) => agyBaseModel(m).model === base);
  if (variants.length === 0) return null;
  return variants.find((m) => m === `${base}-medium`) ?? variants.find((m) => m === `${base}-high`) ?? variants[0]!;
}

/// The model ids session/new or session/load offers (ACP's `models`), the current first.
export function agyModels(result: Json): string[] {
  const valid = (v: unknown): v is string => typeof v === "string" && v.trim() !== "";
  const out = new Set<string>();
  if (valid(result?.models?.currentModelId)) out.add(result.models.currentModelId);
  for (const m of Array.isArray(result?.models?.availableModels) ? result.models.availableModels : []) if (valid(m?.modelId)) out.add(m.modelId);
  return [...out];
}

/// What an error answer says.
export function errorText(error: Json): string {
  const text = typeof error?.message === "string" ? error.message.replace(/^Internal error: /, "") : JSON.stringify(error);
  const data = typeof error?.data === "string" ? `: ${error.data}` : typeof error?.data?.message === "string" ? `: ${error.data.message}` : typeof error?.data?.details === "string" ? `: ${error.data.details}` : "";
  return `${text}${data}`;
}

/// What failed a turn, from what was said of it.
export function classifyFailure(text: string): FailureReason {
  const lower = text.toLowerCase();
  const auth = ["authentication required", "not logged into antigravity", "authentication expired", "couldn't sign in", "invalid_grant", "unauthenticated", "token expired", "verification required", "code 401"];
  if (auth.some((s) => lower.includes(s))) return "auth";
  if (["resource_exhausted", "quota", "rate limit", "code 429"].some((s) => lower.includes(s))) return "rate_limit";
  return "model";
}

/// A failure the CLI tells only in words: a turn whose answer is `end_turn`, its last words one line of its own notice
/// (⚠): an executor's error, a spent quota, a sign-in refused. What the model says is never one.
export function noticeFailure(said: string): FailureReason | null {
  const text = said.trim();
  const last = text.slice(text.lastIndexOf("\n") + 1).trim();
  const lower = last.toLowerCase();
  if (!lower.startsWith("⚠")) return null;
  if (lower === "⚠ agent execution terminated due to error.") return "other";
  if (lower.startsWith("⚠ agent executor error:")) {
    const reason = classifyFailure(last);
    return reason === "model" ? "other" : reason;
  }
  if (lower.startsWith("⚠ unauthenticated") || lower.startsWith("⚠ verification required")) return "auth";
  if (lower.startsWith("⚠ individual quota reached") || lower.startsWith("⚠ third-party quota reached")) return "rate_limit";
  if (lower.startsWith("⚠ unable to submit request")) return "other";
  if (text.includes("\n")) return null;
  const reason = classifyFailure(last);
  return reason === "model" ? null : reason;
}

/// How a prompt's answer ends the turn (`said`: the turn's last words, for a failure told only in them).
export function agyOutcome(answer: Json, said: string): TurnOutcome {
  if (answer?.error !== undefined) {
    const text = errorText(answer.error);
    return { kind: "failed", reason: classifyFailure(text), message: chars(text, 1000) };
  }
  const stop = answer?.result?.stopReason;
  if (stop === "cancelled") return { kind: "aborted" };
  if (stop === "refusal") return { kind: "failed", reason: "model", message: "the model refused" };
  const notice = noticeFailure(said);
  if (notice !== null) return { kind: "failed", reason: notice, message: chars(said.trim().split("\n").at(-1)!.trim(), 1000) };
  return { kind: "completed" };
}

/// A line of the transcript the station keeps.
export type KeptLine =
  | { type: "session"; id: string; cwd: string; at: string }
  | { type: "user"; text: string; at: string }
  | { type: "assistant" | "thinking"; text: string; at: string }
  | { type: "tool"; id: string; name: string; input: Json; output: string; ok: boolean; at: string }
  | { type: "end"; outcome: string; at: string };

const nowIso = () => iso(wall.now());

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

/// A call's name: the station's own tools as Claude Code names them (`mcp__comma__chat_post`; the CLI titles one
/// `Run mcp_comma_chat_post`), else the CLI's title for it.
export const toolName = (update: Json): string => {
  const title = typeof update?.title === "string" && update.title !== "" ? update.title : undefined;
  const kind = typeof update?.kind === "string" && update.kind !== "" ? update.kind : undefined;
  const own = title === undefined ? null : /^(?:Run )?mcp_comma_([A-Za-z0-9_]+)$/.exec(title);
  if (own) return `mcp__comma__${own[1]}`;
  return chars(title ?? kind ?? "tool", 200);
};

/// What a session's live steps are as a next station takes them up.
export type AgyLiveState = { said: { id: string; step: "text" | "thinking"; text: string } | null; calls: [string, { name: string; input: Json; output: string }][]; n: number };

/// `session/update`s as live steps and transcript lines. Text and thinking are steps that end when something else comes;
/// a call ends once it completed or failed.
export class AgyLive {
  private said: AgyLiveState["said"];
  private calls: Map<string, { name: string; input: Json; output: string }>;
  private n: number;

  constructor(state?: AgyLiveState) {
    this.said = state?.said ?? null;
    this.calls = new Map(state?.calls ?? []);
    this.n = state?.n ?? 0;
  }

  state(): AgyLiveState {
    return { said: this.said, calls: [...this.calls.entries()], n: this.n };
  }

  /// What is being said, ended: its live end and its transcript line.
  private endSaid(out: LiveEvent[], kept: KeptLine[]) {
    if (this.said === null) return;
    out.push({ kind: "end", id: this.said.id });
    if (this.said.text.trim() !== "") kept.push({ type: this.said.step === "text" ? "assistant" : "thinking", text: this.said.text, at: nowIso() });
    this.said = null;
  }

  /// Whether a call of the running turn is open (it may run quietly for long).
  callOpen(): boolean {
    return this.calls.size > 0;
  }

  /// The turn's last words so far (for a failure told only in them).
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
        call = { name: toolName(update), input: update?.rawInput ?? null, output: "" };
        this.calls.set(id, call);
        out.push({ kind: "phase", phase: "working" });
        const input = call.input === null ? undefined : chars(typeof call.input === "string" ? call.input : JSON.stringify(call.input), 4000);
        out.push(input === undefined ? { kind: "start", id, step: "tool", tool: call.name } : { kind: "start", id, step: "tool", tool: call.name, input });
      }
      if (call === undefined) return { live: out, kept };
      if (update?.rawInput !== undefined && call.input === null) call.input = update.rawInput;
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

  /// The turn ended: what is open of it ends.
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

/// The running turn: whose prompt it is now, and the prompts it took over from (answered at once, not its end).
export type AgyTurn = { busy: boolean; aborting: boolean; owner: string | null; superseded: string[]; closed: boolean };

export type AgySnapshot = {
  runtime: "agy";
  id: string;
  runner: string;
  turn: { busy: boolean; aborting: boolean; owner: string | null; superseded: string[] };
  available: string[];
  live: AgyLiveState;
};

export type AgyDriverOptions = {
  /// The station's data directory: runners live in <data>/run/runners.
  data: string;
  /// The CLI, by name on the agent's PATH or a path.
  command?: string;
  /// The waits between openings of a process that offered no models (AGY_CATALOG_RETRY_MS by default).
  catalogRetryMs?: readonly number[];
  /// How long a running turn may hear nothing with no call open (AGY_STALL_MS by default).
  stallMs?: number;
};

const parse = (line: string): Json | undefined => {
  try {
    return JSON.parse(line);
  } catch {
    return undefined;
  }
};

export class AgyDriver implements AgentDriver {
  private readonly data: string;
  readonly command: string;
  readonly stallMs: number;
  private readonly catalogRetryMs: readonly number[];
  private live = new Set<AgySession>();

  constructor(options: AgyDriverOptions) {
    this.data = options.data;
    this.command = options.command ?? "agy";
    this.stallMs = options.stallMs ?? AGY_STALL_MS;
    this.catalogRetryMs = options.catalogRetryMs ?? AGY_CATALOG_RETRY_MS;
  }

  runtime(): "agy" {
    return "agy";
  }

  private env(options: OpenOptions): Record<string, string> {
    const env: Record<string, string> = cleanEnv(SCRUBBED);
    env.AGY_CLI_DISABLE_AUTO_UPDATE = "1";
    env[MCP_TOKEN_VAR] = options.mcpToken;
    env[MCP_URL_VAR] = options.mcpUrl;
    return env;
  }

  async open(options: OpenOptions, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    if (options.resume !== undefined) {
      const kept = agyTranscript(options.profile.home, options.resume);
      // Not one the station kept (the CLI would answer it, with none of its past the station can show).
      if (kept === null || !existsSync(kept)) throw new Error(`no Antigravity conversation ${options.resume}`);
    }
    mkdirSync(agySessionsDir(options.profile.home), { recursive: true });
    for (let attempt = 0; ; attempt++) {
      const session = new AgySession(this, options.profile.home, { busy: false, aborting: false, owner: null, superseded: [], closed: false }, new AgyLive(), [], events);
      const proc = await AgentProcess.start(this.data, runnerId("agy", options.key), this.command, agyArgs(), this.env(options), options.cwd, session.processOptions(`agy acp ${options.key}`));
      session.attach(proc);
      try {
        await session.begin(options);
        this.live.add(session);
        return session;
      } catch (error) {
        await session.dispose();
        const wait = this.catalogRetryMs[attempt];
        if (!(error instanceof AgyNoCatalog) || wait === undefined) throw error;
        log.warn("agents::agy", "its process offered no models (its network not up?); opened again after a wait", { key: options.key, attempt: attempt + 1, waitMs: wait });
        await wall.sleep(wait);
      }
    }
  }

  async adopt(options: OpenOptions, snapshot: unknown | null, events: (event: RuntimeEvent) => void): Promise<AgentSession> {
    const handed = snapshot as AgySnapshot | null;
    const id = handed?.runner ?? runnerId("agy", options.key);
    const info = await findRunner(this.data, id);
    if (!info) throw new Error(`no runner keeps agy for ${options.key}`);
    if (!handed) {
      // After a crash nothing says where its turn stood (the station's own requests are not in its output): it is ended,
      // and the session goes on in it again (`session/load`).
      const proc = AgentProcess.adopt(info, { label: `agy acp ${options.key}`, line: () => {}, exit: () => {} });
      await proc.kill(5000);
      throw new Error("an agy process left by a crashed station is not taken up");
    }
    log.info("agents::agy", "taking up an agy process handed over", { session: handed.id, pgid: info.pgid, busy: handed.turn.busy });
    const session = new AgySession(this, options.profile.home, { ...handed.turn, closed: false }, new AgyLive(handed.live), handed.available, events, handed.id);
    session.attach(AgentProcess.adopt(info, session.processOptions(`agy acp ${handed.id}`)));
    session.taken();
    this.live.add(session);
    return session;
  }

  forget(session: AgySession) {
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

type Waiting = { resolve: (answer: Json) => void; reject: (error: Error) => void };

export class AgySession implements AgentSession {
  private proc!: AgentProcess;
  private readonly driver: AgyDriver;
  private readonly home: string;
  private sessionId: string;
  private turn: AgyTurn;
  private live: AgyLive;
  private available: string[];
  private events: (event: RuntimeEvent) => void;
  /// Open (session/new's or session/load's answer came): what it says of its past before is no turn's.
  private open: boolean;
  private waiting = new Map<string, Waiting>();
  /// Calls off the running turn's deadline for hearing something (AgyDriver.stallMs).
  private stallDeadline: (() => void) | null = null;
  /// Its process was ended for its turn heard nothing.
  private stalled = false;

  constructor(driver: AgyDriver, home: string, turn: AgyTurn, live: AgyLive, available: string[], events: (event: RuntimeEvent) => void, id = "") {
    this.driver = driver;
    this.home = home;
    this.turn = turn;
    this.live = live;
    this.available = available;
    this.events = events;
    this.sessionId = id;
    this.open = id !== "";
  }

  attach(proc: AgentProcess) {
    this.proc = proc;
  }

  private keep(line: KeptLine) {
    const path = agyTranscript(this.home, this.sessionId);
    if (path === null) return;
    try {
      appendFileSync(path, `${JSON.stringify(line)}\n`);
    } catch (error) {
      log.warn("agents::agy", "its transcript line not kept", { session: this.sessionId, error: (error as Error).message });
    }
  }

  private request(id: string, method: string, params: Json, timeoutMs = AGY_OPEN_MS): Promise<Json> {
    return new Promise<Json>((resolve, reject) => {
      const cancel = wall.after(timeoutMs, () => {
        this.waiting.delete(id);
        reject(new Error(`agy ${method}: no answer in ${timeoutMs / 1000} s`));
      });
      this.waiting.set(id, {
        resolve: (answer) => {
          cancel();
          if (answer?.error !== undefined) reject(new Error(`agy ${method}: ${errorText(answer.error)}`));
          else resolve(answer?.result ?? null);
        },
        reject: (error) => {
          cancel();
          reject(error);
        },
      });
      this.proc.write(rpc(id, method, params));
    });
  }

  /// Opens its ACP session: initialize, then session/new or session/load, then its model.
  async begin(options: OpenOptions) {
    await this.request(INIT, "initialize", { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false }, clientInfo: { name: "comma-station", version: "1" } });
    const common = { cwd: options.cwd, mcpServers: agyMcpServers(options.mcpUrl, options.mcpToken), ...agyOpening(options.instructions) };
    let result: Json;
    if (options.resume !== undefined) {
      this.sessionId = options.resume;
      result = await this.request(OPEN, "session/load", { sessionId: options.resume, ...common });
    } else {
      result = await this.request(OPEN, "session/new", common);
      const id = typeof result?.sessionId === "string" ? result.sessionId : "";
      if (!SESSION_ID.test(id)) throw new Error("agy session/new named no session");
      this.sessionId = id;
      this.keep({ type: "session", id, cwd: options.cwd, at: nowIso() });
    }
    this.open = true;
    this.available = agyModels(result);
    // Its backend not reached as it started: it offers no model and takes none for the rest of its life.
    if (this.available.length === 0) throw new AgyNoCatalog();
    // (the profile's own, read here: ./profiles.ts loads the mesh addon, which the connector's discovery does not need)
    const model = options.model ?? (typeof options.profile.model === "string" && options.profile.model !== "" ? options.profile.model : undefined);
    if (model !== undefined) {
      const target = agyVariant(model, options.effort, this.available);
      if (target === null) throw new Error(`Antigravity CLI offers no model ${model}`);
      if (target !== this.available[0]) await this.request(`model:${uuid()}`, "session/set_model", { sessionId: this.sessionId, modelId: target });
    }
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
        for (const w of this.waiting.values()) w.reject(new Error(`agy exited (${said})${why}`));
        this.waiting.clear();
        const busy = this.turn.busy;
        this.turn.busy = false;
        if (busy) {
          for (const k of this.live.end().kept) this.keep(k);
          const message = this.stalled
            ? `Antigravity CLI heard nothing from its model for ${Math.round(this.driver.stallMs / 60_000)} min with no tool running: its process was ended`
            : `agy exited (${said}) during the turn${why}`;
          this.events({ type: "turnEnded", outcome: { kind: "failed", reason: this.stalled ? "other" : "exited", message } });
        }
        this.events({ type: "closed", why: `agy exited (${said})${why}` });
        this.driver.forget(this);
      },
    };
  }

  /// A line of its output: a request of its own, an update, or the answer to one of ours.
  private heard(line: string) {
    const message = parse(line);
    if (message === undefined || typeof message !== "object") return;
    const id = message.id;
    if (typeof message.method === "string") {
      if (message.method === "session/update") return this.updated(message.params?.update);
      if (id === undefined) return;
      if (message.method === "session/request_permission") return this.permit(id, message.params?.options);
      // A question of its own (a plan to approve, say) is asked in the chat, not here.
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
    if (!id.startsWith(PROMPT)) return;
    if (this.turn.superseded.includes(id)) {
      this.turn.superseded = this.turn.superseded.filter((s) => s !== id);
      return;
    }
    if (id !== this.turn.owner) return;
    const said = this.live.lastText();
    const ended = this.live.end();
    for (const event of ended.live) this.events({ type: "live", event });
    for (const k of ended.kept) this.keep(k);
    const outcome = this.turn.aborting && message.error !== undefined ? ({ kind: "aborted" } as const) : agyOutcome(message, said);
    this.keep({ type: "end", outcome: outcome.kind, at: nowIso() });
    this.turn.busy = false;
    this.turn.aborting = false;
    this.turn.owner = null;
    this.turn.superseded = [];
    this.events({ type: "turnEnded", outcome });
  }

  private updated(update: Json) {
    // What session/load says again of the session's past.
    if (!this.open || !this.turn.busy) return;
    const { live, kept } = this.live.feed(update);
    for (const event of live) this.events({ type: "live", event });
    for (const k of kept) this.keep(k);
  }

  /// Taken up with its turn running: that turn's deadline for hearing something starts now.
  taken() {
    this.armStall();
  }

  /// The running turn's deadline for hearing something, from now: only while it runs, is not being stopped, and has no
  /// call open.
  private armStall() {
    this.stopStall();
    if (this.turn.closed || !this.turn.busy || this.turn.aborting || this.live.callOpen()) return;
    this.stallDeadline = wall.after(this.driver.stallMs, () => {
      this.stallDeadline = null;
      if (this.turn.closed || !this.turn.busy || this.turn.aborting || this.live.callOpen()) return;
      this.stalled = true;
      log.warn("agents::agy", "a turn heard nothing with no call open; its process is ended", { session: this.sessionId });
      void this.proc.kill(5000);
    });
  }

  private stopStall() {
    this.stallDeadline?.();
    this.stallDeadline = null;
  }

  /// Granted for the call: the allowing option it offers, the first otherwise.
  private permit(id: Json, options: Json) {
    const list: Json[] = Array.isArray(options) ? options : [];
    const allow = list.find((o) => o?.kind === "allow_always") ?? list.find((o) => o?.kind === "allow_once") ?? list[0];
    const result = allow?.optionId === undefined ? { outcome: { outcome: "cancelled" } } : { outcome: { outcome: "selected", optionId: allow.optionId } };
    this.proc.write(JSON.stringify({ jsonrpc: "2.0", id, result }));
  }

  id() {
    return this.sessionId;
  }

  busy() {
    return this.turn.busy;
  }

  private send(text: string): string {
    const id = `${PROMPT}${uuid()}`;
    this.proc.write(rpc(id, "session/prompt", { sessionId: this.sessionId, prompt: [{ type: "text", text }] }));
    return id;
  }

  async prompt(text: string) {
    if (this.turn.closed) throw new Error("agy session is closed");
    if (this.turn.busy) throw new Error("a turn is already running");
    this.turn.busy = true;
    this.turn.superseded = [];
    this.keep({ type: "user", text, at: nowIso() });
    this.events({ type: "live", event: { kind: "phase", phase: "requesting" } });
    this.turn.owner = this.send(text);
    this.stalled = false;
    this.armStall();
  }

  /// Into the running turn, as a prompt that takes it over.
  async steer(text: string) {
    if (this.turn.closed || !this.turn.busy || this.turn.aborting) return false;
    if (this.turn.owner !== null) this.turn.superseded.push(this.turn.owner);
    this.keep({ type: "user", text, at: nowIso() });
    this.turn.owner = this.send(text);
    return true;
  }

  async backgroundTools() {}

  async abort() {
    if (this.turn.closed || !this.turn.busy || this.turn.aborting) return;
    this.turn.aborting = true;
    this.proc.write(JSON.stringify({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId: this.sessionId } }));
  }

  async dispose() {
    this.stopStall();
    this.driver.forget(this);
    for (const w of this.waiting.values()) w.reject(new Error("agy session disposed"));
    this.waiting.clear();
    await this.proc.kill(5000);
  }

  snapshot(): AgySnapshot {
    this.stopStall();
    this.proc.freeze();
    this.turn.closed = true;
    return {
      runtime: "agy",
      id: this.sessionId,
      runner: this.proc.info.id,
      turn: { busy: this.turn.busy, aborting: this.turn.aborting, owner: this.turn.owner, superseded: this.turn.superseded },
      available: this.available,
      live: this.live.state(),
    };
  }

  detach() {
    this.stopStall();
    this.turn.closed = true;
    this.driver.forget(this);
    this.proc.detach();
  }
}

/// What the machine's `agy` offers, asked of a process of its own that opens a session in an empty directory and is
/// ended: its models (null with why, when it could not say: not installed, not signed in, no network).
export function agyProbe(command: string, env: Env, timeoutMs = 60_000): Promise<{ available: string[] } | { error: string; auth: boolean }> {
  return new Promise((resolve) => {
    const dir = mkdtempSync(join(tmpdir(), "comma-agy-probe-"));
    const clean: Record<string, string> = {};
    for (const [k, v] of Object.entries(env)) if (v !== undefined && !SCRUBBED.includes(k)) clean[k] = v;
    clean.AGY_CLI_DISABLE_AUTO_UPDATE = "1";
    const r = platform.runnable(command, agyArgs(), clean as NodeJS.ProcessEnv);
    let done = false;
    let buffer = "";
    let stderr = "";
    const child = spawn(r.file, r.args, { cwd: dir, env: clean, stdio: ["pipe", "pipe", "pipe"], windowsVerbatimArguments: r.windowsVerbatimArguments });
    const finish = (out: { available: string[] } | { error: string; auth: boolean }) => {
      if (done) return;
      done = true;
      cancel();
      try {
        child.kill("SIGKILL");
      } catch {}
      try {
        rmSync(dir, { recursive: true, force: true });
      } catch {}
      resolve(out);
    };
    const cancel = wall.after(timeoutMs, () => finish({ error: "Antigravity CLI did not answer in time", auth: false }));
    child.on("error", (error) => finish({ error: (error as NodeJS.ErrnoException).code === "ENOENT" ? "not installed" : error.message, auth: false }));
    child.on("exit", (code) => finish({ error: `agy exited (${code})${stderr.trim() === "" ? "" : `: ${chars(stderr.trim(), 300)}`}`, auth: false }));
    child.stderr.on("data", (b: Buffer) => (stderr = (stderr + b.toString("utf8")).slice(-4000)));
    child.stdout.on("data", (b: Buffer) => {
      buffer += b.toString("utf8");
      for (let nl = buffer.indexOf("\n"); nl >= 0; nl = buffer.indexOf("\n")) {
        const message = parse(buffer.slice(0, nl));
        buffer = buffer.slice(nl + 1);
        if (message?.id === INIT) {
          if (message.error !== undefined) return finish({ error: errorText(message.error), auth: false });
          child.stdin.write(`${rpc(OPEN, "session/new", { cwd: dir, mcpServers: [] })}\n`);
        } else if (message?.id === OPEN) {
          if (message.error !== undefined) {
            const text = errorText(message.error);
            return finish({ error: text, auth: classifyFailure(text) === "auth" });
          }
          const available = agyModels(message.result);
          return finish(available.length > 0 ? { available } : { error: "Antigravity CLI could not load its model catalog: connection failed", auth: false });
        }
      }
    });
    child.stdin.on("error", () => {});
    child.stdin.write(`${rpc(INIT, "initialize", { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false }, clientInfo: { name: "comma-station", version: "1" } })}\n`);
  });
}
