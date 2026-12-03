// Grok Build driver: one `grok agent stdio` per session, spoken to in ACP (./acp.ts) with one ACP session in it.
//
// Behaviour pinned against Grok Build 1.0, beside what ACP says:
// - `session/load` takes up a persisted session;
// - the prompt's answer carries the turn's usage in its `_meta`;
// - what comes in while a turn runs goes into it with `_x.ai/interject` (at the next safe point), not as a prompt of its own;
// - the model and effort are flags of the process, the station's instructions `_meta.rules`; `--always-approve` runs
//   without approvals, as the other runtimes do.
import { readFileSync } from "node:fs";
import { mkdir } from "node:fs/promises";
import { join } from "node:path";
import { log } from "../ops/log.ts";
import {
  AcpDriver,
  AcpSession,
  ACP_STALL_MS,
  MCP_TOKEN_VAR,
  MCP_URL_VAR,
  STEER,
  failureOf,
  isMachineProfile,
  nowIso,
  profileCustomEnv,
  profileModelOf,
  type AcpLiveState,
  type AcpStart,
  type AcpTurn,
} from "./acp.ts";
import { grokAuthFile, type Env } from "./machine-logins.ts";
import { cleanEnv, uuid, type FailureReason, type OpenOptions, type RuntimeEvent } from "./runtime.ts";

type Json = any;

/// Inherited variables that would let a session use another account or configuration than its profile's.
const SCRUBBED_BASE = [
  "XAI_API_KEY",
  "GROK_CODE_XAI_API_KEY",
  "GROK_AUTH",
  "GROK_AUTH_PATH",
  "GROK_AUTH_PROVIDER_COMMAND",
  "GROK_CONFIG",
  "GROK_CONFIG_PATH",
  "GROK_DEFAULT_MODEL",
  "GROK_AGENT_SECRET",
  "GROK_SANDBOX",
];
const SCRUBBED_ISOLATED = [...SCRUBBED_BASE, "GROK_HOME"];

/// Grok Build's home in an isolated profile's (GROK_HOME).
export const grokHome = (home: string) => join(home, "grok");

/// Reasoning effort in the station's terms as Grok Build takes it (low, medium, high, xhigh, max).
export const grokEffort = (effort: string | undefined) =>
  effort && ["low", "medium", "high", "xhigh", "max"].includes(effort) ? effort : undefined;

/// What failed a turn, from what Grok Build said of it.
export const classifyFailure = (text: string): FailureReason => failureOf(text, { auth: ["access token", "subscription"] });

/// The models `grok models` lists: a line each, `* id (default)` or `- id`.
export function grokModels(text: string): string[] {
  return text.split("\n").flatMap((line) => {
    const m = /^\s*[*-]\s+(\S+)/.exec(line);
    return m ? [m[1]!] : [];
  });
}

/// Whose account Grok Build is signed in with, from `auth.json`.
export function grokEmailIn(text: string): string | null {
  try {
    const auth: Json = JSON.parse(text);
    for (const entry of Object.values(auth ?? {})) {
      const email = (entry as Json)?.email;
      if (typeof email === "string" && email !== "") return email;
    }
    return null;
  } catch {
    return null;
  }
}

/// Whose account the machine's Grok Build is signed in as, from its `auth.json` (null when absent or unreadable).
export function grokMachineEmail(env: Env): string | null {
  try {
    return grokEmailIn(readFileSync(grokAuthFile(env), "utf8"));
  } catch {
    return null;
  }
}

/// The station's instructions as Grok Build is given them: naming `comma__<tool>` so no turn spends a step searching.
export const grokRules = (instructions: string) =>
  `${instructions}${instructions === "" ? "" : "\n\n"}The station's tools (chat_post, chat_state and the others named in these instructions) are the comma MCP server's: call one with use_tool and its full name, comma__<tool> (for example comma__chat_post), without searching for it first.`;

/// The process's arguments: no approvals, its own process (not a shared leader), the model and effort chosen.
export function grokArgs(model: string | undefined, effort: string | undefined): string[] {
  const args = ["agent", "--always-approve", "--no-leader"];
  if (model !== undefined) args.push("--model", model);
  const e = grokEffort(effort);
  if (e !== undefined) args.push("--reasoning-effort", e);
  args.push("stdio");
  return args;
}

/// Its environment: the machine's own GROK_HOME for a machine profile, or the profile's isolated `grok/` dir.
export function grokEnv(options: OpenOptions): Record<string, string> {
  const machine = isMachineProfile(options.profile);
  const env: Record<string, string> = {
    ...cleanEnv(machine ? SCRUBBED_BASE : SCRUBBED_ISOLATED),
    ...profileCustomEnv(options.profile, options.route),
  };
  if (!machine) env.GROK_HOME = grokHome(options.profile.home);
  env.GROK_DISABLE_AUTOUPDATER = "1";
  env.GROK_TELEMETRY_ENABLED ??= "0";
  env.GROK_TELEMETRY_TRACE_UPLOAD ??= "0";
  for (const vendor of ["CLAUDE", "CURSOR"]) {
    for (const cell of ["SKILLS", "RULES", "AGENTS", "MCPS", "HOOKS", "SESSIONS"]) env[`GROK_${vendor}_${cell}_ENABLED`] = "false";
  }
  env[MCP_TOKEN_VAR] = options.mcpToken;
  env[MCP_URL_VAR] = options.mcpUrl;
  return env;
}

/// Extracts turn usage counts from Grok Build's `session/prompt` answer `_meta`.
export function grokUsage(answer: Json): { id: string; model: string | null; usage: Record<string, number>; calls: number; context: number } | null {
  const meta = answer?.result?._meta;
  const u = meta?.usage;
  if (u === null || typeof u !== "object") return null;
  const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
  const id = typeof meta.promptId === "string" ? meta.promptId : typeof meta.requestId === "string" ? meta.requestId : null;
  if (id === null) return null;
  const read = n(u.cachedReadTokens);
  const written = n(u.cacheCreationTokens);
  return {
    id,
    model: typeof meta.modelId === "string" ? meta.modelId : null,
    usage: { input: Math.max(0, n(u.inputTokens) - read - written), cacheRead: read, cacheWrite: written, output: n(u.outputTokens) },
    calls: n(u.modelCalls),
    context: n(meta.totalTokens),
  };
}

export type GrokDriverOptions = {
  data: string;
  command?: string;
  stallMs?: number;
};

export class GrokDriver extends AcpDriver<GrokSession> {
  private readonly command: string;

  constructor(options: GrokDriverOptions) {
    super(options.data, options.stallMs ?? ACP_STALL_MS);
    this.command = options.command ?? "grok";
  }

  runtime(): "grok" {
    return "grok";
  }

  protected session(options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    return new GrokSession(this, options, events, initial);
  }

  protected async starting(options: OpenOptions): Promise<AcpStart> {
    if (!isMachineProfile(options.profile)) await mkdir(grokHome(options.profile.home), { recursive: true });
    const model = options.model ?? profileModelOf(options.profile);
    return {
      command: this.command,
      args: grokArgs(model, options.effort),
      env: grokEnv(options),
      meta: { rules: grokRules(options.instructions) },
    };
  }
}

export class GrokSession extends AcpSession {
  private windows = new Map<string, number>();

  constructor(driver: GrokDriver, options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    super(driver, options.profile.home, events, {
      ...initial,
      model: initial?.model ?? options.model ?? profileModelOf(options.profile) ?? null,
    });
  }

  protected override classifyFailure(text: string): FailureReason {
    return classifyFailure(text);
  }

  protected override opened(result: Json) {
    const models = result?.models;
    if (typeof models?.currentModelId === "string" && models.currentModelId !== "") this.model = models.currentModelId;
    for (const m of Array.isArray(models?.availableModels) ? models.availableModels : []) {
      const size = m?._meta?.totalContextTokens;
      if (typeof m?.modelId === "string" && typeof size === "number") this.windows.set(m.modelId, size);
    }
  }

  protected override onTurnEnd(_id: string, answer: Json) {
    const info = grokUsage(answer);
    if (info === null) return;
    const model = info.model ?? this.model;
    this.keep({
      type: "usage",
      run: info.id,
      model,
      usage: info.usage,
      calls: info.calls,
      context: info.context,
      window: model !== null ? (this.windows.get(model) ?? null) : null,
      at: nowIso(),
    });
  }

  override async steer(text: string) {
    if (this.turn.closed || !this.turn.busy || this.turn.aborting) return false;
    try {
      const answer = await this.request(`${STEER}${uuid()}`, "_x.ai/interject", { sessionId: this.sessionId, text });
      return answer?.result?.status === "queued" || answer?.result !== undefined;
    } catch (e) {
      log.warn("agents::grok", "a message could not go into the running turn", { session: this.sessionId, error: (e as Error).message });
      return false;
    }
  }
}
