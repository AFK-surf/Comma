// Devin driver: one `devin acp` per session (Cognition's Devin CLI), spoken to in ACP (./acp.ts) with one ACP session in it.
//
// Behaviour pinned against Devin CLI 3000.11, beside what ACP says:
// - `authenticate` with the profile's key (`_meta.api_key`, read from credentials.toml);
// - `session/load` takes up a session it keeps (`DEVIN_SESSIONS_DIR`);
// - a prompt given while a turn runs goes into that turn (`promptInto`) and is answered with it;
// - a call is named in `_meta["cognition.ai/inferenceToolName"]`; `usage_update` reports per-call counts;
// - runs in Bypass Permissions (`mode: "bypass"`); model + thinking level passed via `--model <family>-<level>` and
//   updated between turns via `model` and `thought_level` config options;
// - the station's instructions go in a session-private `.devin/rules/comma.md` folder passed via `additionalDirectories`.
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import {
  AcpDriver,
  AcpSession,
  ACP_STALL_MS,
  EFFORT_LEVELS,
  MCP_TOKEN_VAR,
  MCP_URL_VAR,
  failureOf,
  isMachineProfile,
  nowIso,
  profileCustomEnv,
  profileModelOf,
  type AcpLiveState,
  type AcpStart,
  type AcpTurn,
} from "./acp.ts";
import { devinCredentialsFile, type Env } from "./machine-logins.ts";
import { rulesFolder as folderOf } from "./rules-folder.ts";
import { cleanEnv, uuid, type FailureReason, type OpenOptions, type RuntimeEvent } from "./runtime.ts";

type Json = any;

const SCRUBBED = [
  "WINDSURF_API_KEY",
  "WINDSURF_API_SERVER_URL",
  "DEVIN_API_URL",
  "DEVIN_WEBAPP_URL",
  "DEVIN_MODEL",
  "DEVIN_SESSIONS_DIR",
  "DEVIN_PERMISSION_MODE",
  "DEVIN_SANDBOX",
  "ACP_BACKEND",
];

export const devinHome = (home: string) => join(home, "devin");
export const devinData = (home: string) => join(devinHome(home), "data");
export const SESSIONS = "sessions";
export const STORE = "store";

const AUTH = "auth";

/// Parses `windsurf_api_key = "..."` from a Devin `credentials.toml`.
export function devinKeyIn(text: string): string | null {
  const m = /^\s*windsurf_api_key\s*=\s*"([^"]+)"/m.exec(text);
  return m ? m[1]! : null;
}

/// Reads the profile's Devin key: from the machine's `credentials.toml` for a machine profile, else from the profile's data dir.
export async function devinKey(home: string, machine = false, env: Env = process.env): Promise<string | null> {
  const path = machine ? devinCredentialsFile(env) : join(devinData(home), "devin", "credentials.toml");
  try {
    return devinKeyIn(await readFile(path, "utf8"));
  } catch {
    return null;
  }
}

/// The account `devin auth status` says it is signed in as (its `Email:` line).
export function devinEmailIn(text: string): string | null {
  const m = /^\s*Email:\s*(\S+@\S+)\s*$/m.exec(text);
  return m ? m[1]! : null;
}

export const CONFIG = {
  read_config_from: { cursor: false, windsurf: false, claude: false, opencode: false, zed: false, copilot: false, cloud: false },
  auto_update: false,
  typewriter: false,
};

export const devinRules = (instructions: string) =>
  `${instructions}${instructions === "" ? "" : "\n\n"}The station's tools (chat_post, chat_state and the others named in these instructions) are the comma MCP server's: call one by its name (mcp__comma__chat_post and so on) without listing the server's tools first.`;

export function devinRulesFolder(home: string, key: string, instructions: string, skills?: string): Promise<string> {
  const rule = `---\ndescription: Comma station\ntrigger: always_on\n---\n${devinRules(instructions)}\n`;
  return folderOf(devinHome(home), key, ".devin", { file: "comma.md", text: rule }, "Devin", skills);
}

export const LEVELS: readonly string[] = EFFORT_LEVELS;

export function splitDevinFusion(id: string): { lead: string; effort?: string; side: string } | null {
  const s = id.trim().toLowerCase();
  if (!s.startsWith("fusion-")) return null;
  const at = s.indexOf("-sidekick-", 7);
  if (at < 0) return null;
  const rawLead = s.slice(7, at);
  const side = s.slice(at + 10);
  if (rawLead === "" || side === "") return null;
  const effort = LEVELS.find((l) => rawLead.endsWith(`-${l}`) && rawLead.length > l.length + 1);
  const lead = effort !== undefined ? rawLead.slice(0, -effort.length - 1) : rawLead;
  return { lead, ...(effort !== undefined ? { effort } : {}), side };
}

export function devinFusionBase(id: string): { model: string; effort?: string } {
  const split = splitDevinFusion(id);
  return split !== null
    ? { model: `fusion-${split.lead}-sidekick-${split.side}`, ...(split.effort !== undefined ? { effort: split.effort } : {}) }
    : { model: id };
}

export function variant(model: string, effort: string | undefined): string {
  const split = splitDevinFusion(model);
  if (split !== null) {
    const lvl = effort !== undefined && LEVELS.includes(effort) ? effort : (split.effort ?? "high");
    return `fusion-${split.lead}-${lvl}-sidekick-${split.side}`;
  }
  return effort !== undefined && LEVELS.includes(effort) ? `${model}-${effort}` : model;
}

export type DevinFusion = { leads: Record<string, number[]>; sides: string[] };

export function expandDevinFusion(fusion: DevinFusion | undefined): string[] {
  if (!fusion) return [];
  const out: string[] = [];
  for (const [rawLead, idxs] of Object.entries(fusion.leads)) {
    const lead = splitDevinFusion(`fusion-${rawLead}-sidekick-x`)?.lead ?? rawLead;
    for (const i of idxs) {
      const side = fusion.sides[i];
      if (typeof side === "string" && side !== "") {
        const m = `fusion-${lead}-sidekick-${side}`;
        if (!out.includes(m)) out.push(m);
      }
    }
  }
  return out;
}

/// Parses `devin models list --format json` into base models, per-model effort levels, and optional Fusion catalog.
export function devinCatalog(listed: Json): { models: string[]; efforts: Record<string, string[]>; fusion: DevinFusion | null } {
  const models: string[] = [];
  const efforts: Record<string, string[]> = {};
  const sides: string[] = [];
  const leads: Record<string, number[]> = {};
  for (const family of Array.isArray(listed?.families) ? listed.families : []) {
    const seen: { model: string; level: string | undefined }[] = [];
    for (const v of Array.isArray(family?.variants) ? family.variants : []) {
      const uid = typeof v?.model_uid === "string" ? v.model_uid : "";
      if (uid === "" || /-(fast|priority|lightning)$/.test(uid)) continue;
      if (uid.startsWith("fusion-") && uid.includes("-sidekick-")) {
        if (!/-(fast|priority|lightning)-sidekick-/.test(uid)) {
          const split = splitDevinFusion(uid);
          if (split !== null) {
            let idx = sides.indexOf(split.side);
            if (idx < 0) {
              idx = sides.length;
              sides.push(split.side);
            }
            const list = (leads[split.lead] ??= []);
            if (!list.includes(idx)) list.push(idx);
          }
        }
        continue;
      }
      if (uid.includes("-sidekick-")) continue;
      const level = LEVELS.find((l) => uid.endsWith(`-${l}`));
      seen.push({ model: level === undefined ? uid : uid.slice(0, -level.length - 1), level });
    }
    const count = (m: string) => seen.filter((s) => s.model === m).length;
    const model = seen.reduce<string | undefined>((best, s) => (best === undefined || count(s.model) > count(best) ? s.model : best), undefined);
    if (model === undefined || models.includes(model)) continue;
    models.push(model);
    const levels = LEVELS.filter((l) => seen.some((s) => s.model === model && s.level === l));
    if (levels.length > 0) efforts[model] = levels;
  }
  return { models, efforts, fusion: sides.length > 0 ? { leads, sides } : null };
}

export const classifyFailure = (text: string): FailureReason => failureOf(text);

export function callOf(update: Json): { input: number; cacheRead: number; cacheWrite: number; output: number } {
  const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
  const meta = update?._meta ?? {};
  const read = n(meta["cognition.ai/cachedReadTokens"]);
  return { input: Math.max(0, n(meta["cognition.ai/inputTokens"]) - read), cacheRead: read, cacheWrite: 0, output: n(meta["cognition.ai/outputTokens"]) };
}

export function devinArgs(config: string, model: string | undefined, effort: string | undefined): string[] {
  const args = ["--config", config, "acp"];
  if (model !== undefined) args.push("--model", variant(model, effort));
  return args;
}

export function devinEnv(options: OpenOptions): Record<string, string> {
  const env: Record<string, string> = {
    ...cleanEnv(SCRUBBED),
    ...profileCustomEnv(options.profile, options.route),
  };
  env.DEVIN_SESSIONS_DIR = join(devinHome(options.profile.home), SESSIONS, STORE);
  env[MCP_TOKEN_VAR] = options.mcpToken;
  env[MCP_URL_VAR] = options.mcpUrl;
  return env;
}

export type DevinDriverOptions = {
  data: string;
  command?: string;
  stallMs?: number;
};

export class DevinDriver extends AcpDriver<DevinSession> {
  private readonly command: string;

  constructor(options: DevinDriverOptions) {
    super(options.data, options.stallMs ?? ACP_STALL_MS);
    this.command = options.command ?? "devin";
  }

  runtime(): "devin" {
    return "devin";
  }

  protected session(options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    return new DevinSession(this, options, events, initial);
  }

  protected async starting(options: OpenOptions): Promise<AcpStart> {
    const home = options.profile.home;
    const sessions = join(devinHome(home), SESSIONS);
    await mkdir(join(sessions, STORE), { recursive: true });
    const config = join(devinHome(home), "config.json");
    await writeFile(config, `${JSON.stringify(CONFIG, null, 2)}\n`);
    const rules = await devinRulesFolder(home, options.key, options.instructions);
    const model = options.model ?? profileModelOf(options.profile);
    return {
      command: this.command,
      args: devinArgs(config, model, options.effort),
      env: devinEnv(options),
      opening: { additionalDirectories: [rules] },
    };
  }

  override async onInitialized(session: DevinSession, _answer: Json, options: OpenOptions) {
    const key = await devinKey(options.profile.home, isMachineProfile(options.profile));
    if (key !== null) await session.request(AUTH, "authenticate", { methodId: "devin-browser", _meta: { api_key: key } });
  }

  override async onReady(session: DevinSession) {
    await session.request(`config:${uuid()}`, "session/set_config_option", { sessionId: session.id(), configId: "mode", value: "bypass" });
  }
}

type TurnUsage = { run: string; calls: number; lastCall: string; context: number; window: number };

export class DevinSession extends AcpSession {
  private usage: TurnUsage | null = null;

  constructor(driver: DevinDriver, options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    const rawModel = options.model ?? profileModelOf(options.profile);
    super(driver, options.profile.home, events, {
      ...initial,
      model: initial?.model ?? (rawModel !== undefined ? devinFusionBase(rawModel).model : null),
    });
  }

  protected override classifyFailure(text: string): FailureReason {
    return classifyFailure(text);
  }

  protected override opened(result: Json) {
    const model = (Array.isArray(result?.configOptions) ? result.configOptions : []).find((o: Json) => o?.id === "model");
    if (!model) return;
    if (typeof model.currentValue === "string" && model.currentValue !== "" && this.model === null) this.model = model.currentValue;
  }

  protected override kept() {
    return { usage: this.usage };
  }

  protected override takenExtra(extra: Json) {
    const u = extra?.usage;
    this.usage =
      u && typeof u === "object" && typeof u.run === "string" && typeof u.calls === "number"
        ? {
            run: u.run,
            calls: u.calls,
            lastCall: typeof u.lastCall === "string" ? u.lastCall : "",
            context: typeof u.context === "number" ? u.context : 0,
            window: typeof u.window === "number" ? u.window : 0,
          }
        : null;
  }

  protected override onUpdate(update: Json, owner: string | null) {
    if (update?.sessionUpdate !== "usage_update") return;
    const counts = callOf(update);
    const said = JSON.stringify(counts);
    const run = owner !== null ? owner.slice(owner.indexOf(":") + 1) : uuid();
    const u = (this.usage ??= { run, calls: 0, lastCall: "", context: 0, window: 0 });
    if (said === u.lastCall) return;
    u.lastCall = said;
    u.calls += 1;
    const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
    if (n(update.used) > 0) u.context = n(update.used);
    if (n(update.size) > 0) u.window = n(update.size);
    this.keep({
      type: "usage",
      run: u.calls === 1 ? u.run : `${u.run}:${u.calls}`,
      model: this.model,
      usage: counts,
      calls: 1,
      context: u.context,
      window: u.window,
      at: nowIso(),
    });
  }

  protected override onTurnEnd() {
    this.usage = null;
  }

  protected override onCutShort() {
    this.usage = null;
  }

  override async steer(text: string) {
    return this.promptInto(text);
  }
}
