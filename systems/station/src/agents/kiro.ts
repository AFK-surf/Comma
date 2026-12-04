// Kiro CLI driver: one `kiro-cli acp --trust-all-tools` per session, spoken to in ACP (./acp.ts) with one ACP session in it.
//
// Behaviour pinned against `kiro-cli` 2.25.0 and 3.7.1:
// - `--trust-all-tools` runs without interactive approvals;
// - the station's instructions go in a session-private `KIRO_HOME` (`steering/comma.md`, `inclusion: always`), keeping
//   them out of the user's project directory;
// - machine profiles use the machine's own Kiro sign-in store while still isolating `KIRO_HOME` per session; isolated
//   profiles keep their sign-in under `<profile.home>/kiro/data/kiro-cli` (plus a macOS HOME shim when needed);
// - supports both v2 (`models.availableModelIds` + `session/set_model` + `_kiro.dev/commands/options`/`execute`) and
//   v3 (`configOptions` `model` + `thought_level` via `session/set_config_option`) harness shapes.
import { createHash } from "node:crypto";
import { access, lstat, mkdir, readdir, readFile, readlink, rename, rm, symlink, unlink, writeFile } from "node:fs/promises";
import { isAbsolute, join, relative, resolve, sep } from "node:path";
import { link } from "../ops/links.ts";
import { log } from "../ops/log.ts";
import { platform } from "../platform/index.ts";
import {
  AcpDriver,
  AcpSession,
  ACP_STALL_MS,
  EFFORT_LEVELS,
  MCP_TOKEN_VAR,
  MCP_URL_VAR,
  SESSION_ID_RE,
  acpProbe,
  failureOf,
  isMachineProfile,
  nowIso,
  profileCustomEnv,
  profileModelOf,
  type AcpLiveState,
  type AcpStart,
  type AcpTurn,
} from "./acp.ts";
import type { Env } from "./machine-logins.ts";
import { cleanEnv, uuid, type FailureReason, type OpenOptions, type RuntimeEvent } from "./runtime.ts";

type Json = any;

const SCRUBBED_BASE = ["KIRO_HOME", "KIRO_API_KEY", "KIRO_MODEL", "KIRO_NO_AUTO_UPDATE", "KIRO_DISABLE_AUTO_UPDATE"];
const SCRUBBED_ISOLATED = [...SCRUBBED_BASE, "KIRO_DATA_DIR", "XDG_DATA_HOME"];

export const kiroHome = (home: string) => join(home, "kiro");
export const kiroData = (home: string) => join(kiroHome(home), "data");
export const kiroAccountFile = (home: string) => join(kiroHome(home), "account.json");
export const kiroMacAuthHome = (home: string) => join(kiroHome(home), "mac-home");
export const kiroMacSessionHome = (data: string, home: string) =>
  join(data, "run", "kiro-home", createHash("sha256").update(resolve(home)).digest("hex").slice(0, 16));

const KIRO_MAC_AUTH_LINK = "../../../data/kiro-cli";
const pathExists = (p: string) => access(p).then(() => true, () => false);

export async function isLegacyMacKiro(home: string, realHome: string | undefined): Promise<boolean> {
  if (!home || typeof realHome !== "string" || realHome === "" || !isAbsolute(realHome)) return false;
  const cliDir = join(kiroData(home), "kiro-cli");
  const [hasMacHome, hasDb, hasAside, hasAccount, hasSharedDb] = await Promise.all([
    pathExists(kiroMacAuthHome(home)),
    pathExists(join(cliDir, "data.sqlite3")),
    pathExists(join(cliDir, "data.sqlite3.before-sign-in")),
    pathExists(kiroAccountFile(home)),
    pathExists(join(realHome, "Library", "Application Support", "kiro-cli", "data.sqlite3")),
  ]);
  return !hasMacHome && !hasDb && !hasAside && hasAccount && hasSharedDb;
}

const KIRO_DB_FILES = ["data.sqlite3", "data.sqlite3-wal", "data.sqlite3-shm"] as const;

async function rescueManualKiroDb(realDir: string, cliDir: string): Promise<void> {
  const st = await lstat(realDir).catch(() => null);
  if (!st?.isDirectory() || st.isSymbolicLink()) return;
  const srcDb = join(realDir, KIRO_DB_FILES[0]);
  if (!(await pathExists(srcDb))) return;
  if ((await pathExists(join(cliDir, KIRO_DB_FILES[0]))) || (await pathExists(join(cliDir, `${KIRO_DB_FILES[0]}.before-sign-in`)))) return;
  await rename(srcDb, join(cliDir, KIRO_DB_FILES[0]));
  for (const extra of KIRO_DB_FILES.slice(1)) {
    await rename(join(realDir, extra), join(cliDir, extra)).catch((e: any) => {
      if (e?.code !== "ENOENT") throw e;
    });
  }
}

async function ensureSymlink(target: string, dest: string, rescueToDir?: string): Promise<void> {
  try {
    const existing = await readlink(dest);
    if (existing === target) return;
    await unlink(dest).catch(() => {});
  } catch (e: any) {
    if (e?.code !== "ENOENT") {
      if (rescueToDir !== undefined) await rescueManualKiroDb(dest, rescueToDir);
      await rm(dest, { recursive: true, force: true });
    }
  }
  try {
    await symlink(target, dest);
  } catch (e: any) {
    if (e?.code === "EEXIST" && (await readlink(dest).catch(() => null)) === target) return;
    throw e;
  }
}

export async function prepareKiroMacAuthHome(home: string): Promise<string> {
  const macHome = kiroMacAuthHome(home);
  const cliDir = join(kiroData(home), "kiro-cli");
  const appSupport = join(macHome, "Library", "Application Support");
  await mkdir(cliDir, { recursive: true, mode: 0o700 });
  await mkdir(appSupport, { recursive: true, mode: 0o700 });
  await ensureSymlink(KIRO_MAC_AUTH_LINK, join(appSupport, "kiro-cli"), cliDir);
  return macHome;
}

function childSegmentIn(parent: string, target: string): string | null {
  const rel = relative(resolve(parent), resolve(target));
  if (rel === "" || rel.startsWith("..") || isAbsolute(rel)) return null;
  const idx = rel.indexOf(sep);
  return idx >= 0 ? rel.slice(0, idx) : rel;
}

async function mirrorShallowDir(srcDir: string, dstDir: string, skip: ReadonlySet<string>): Promise<void> {
  const [srcNames, dstNames] = await Promise.all([
    readdir(srcDir).catch(() => [] as string[]),
    readdir(dstDir).catch(() => [] as string[]),
  ]);
  const wanted = new Set(srcNames.filter((n) => !skip.has(n)));
  for (const name of dstNames) {
    if (skip.has(name) || wanted.has(name)) continue;
    const dst = join(dstDir, name);
    const st = await lstat(dst).catch(() => null);
    if (st?.isSymbolicLink()) await unlink(dst).catch(() => {});
  }
  for (const name of wanted) {
    const src = join(srcDir, name);
    const dst = join(dstDir, name);
    const st = await lstat(dst).catch(() => null);
    if (st === null) {
      await symlink(src, dst).catch(() => {});
    } else if (st.isSymbolicLink()) {
      const cur = await readlink(dst).catch(() => null);
      if (cur !== src) {
        await unlink(dst).catch(() => {});
        await symlink(src, dst).catch(() => {});
      }
    }
  }
}

export async function prepareKiroMacSessionHome(data: string, home: string, realHome: string | undefined): Promise<string> {
  await prepareKiroMacAuthHome(home);
  const shim = kiroMacSessionHome(data, home);
  const cliDir = resolve(kiroData(home), "kiro-cli");
  const libDir = join(shim, "Library");
  const appSupport = join(libDir, "Application Support");
  await mkdir(cliDir, { recursive: true, mode: 0o700 });
  await mkdir(appSupport, { recursive: true, mode: 0o700 });
  await ensureSymlink(cliDir, join(appSupport, "kiro-cli"));
  if (typeof realHome === "string" && realHome !== "" && isAbsolute(realHome) && resolve(realHome) !== resolve(shim)) {
    const skipRoot = new Set(["Library", ".kiro"]);
    const rootSeg = childSegmentIn(realHome, shim);
    if (rootSeg !== null) skipRoot.add(rootSeg);
    const skipLib = new Set(["Application Support"]);
    const libSeg = childSegmentIn(join(realHome, "Library"), shim);
    if (libSeg !== null) skipLib.add(libSeg);
    const skipApp = new Set(["kiro-cli"]);
    const appSeg = childSegmentIn(join(realHome, "Library", "Application Support"), shim);
    if (appSeg !== null) skipApp.add(appSeg);
    await mirrorShallowDir(realHome, shim, skipRoot);
    await mirrorShallowDir(join(realHome, "Library"), libDir, skipLib);
    await mirrorShallowDir(join(realHome, "Library", "Application Support"), appSupport, skipApp);
  }
  return shim;
}

export const classifyFailure = (text: string): FailureReason => failureOf(text);

export type KiroMethod = "google" | "github" | "builder-id";

export function kiroMethodOf(accountType: unknown): KiroMethod | null {
  if (typeof accountType !== "string") return null;
  const type = accountType.toLowerCase();
  if (type.includes("google")) return "google";
  if (type.includes("github")) return "github";
  if (type.includes("builder")) return "builder-id";
  return null;
}

/// Parses `kiro-cli whoami --format json`.
export function kiroWhoami(stdout: string): { loggedIn: boolean; email: string | null; method: KiroMethod | null; recognized: boolean } {
  const out = { loggedIn: false, email: null, method: null, recognized: false };
  const start = stdout.indexOf("{");
  if (start < 0) return out;
  let parsed: Json;
  try {
    parsed = JSON.parse(stdout.slice(start));
  } catch {
    return out;
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) return out;
  const rawEmail = typeof parsed.email === "string" ? parsed.email : typeof parsed.account?.email === "string" ? parsed.account.email : "";
  const email = rawEmail.trim() !== "" ? rawEmail.trim() : null;
  const hasAccountType = typeof parsed.accountType === "string" && parsed.accountType.trim() !== "";
  if (parsed.account === null && !hasAccountType && email === null) {
    return { loggedIn: false, email: null, method: null, recognized: true };
  }
  const loggedIn = hasAccountType || email !== null || (parsed.account !== null && typeof parsed.account === "object" && !Array.isArray(parsed.account));
  const recognized = loggedIn || "account" in parsed || "accountType" in parsed || "email" in parsed;
  return { loggedIn, email, method: kiroMethodOf(parsed.accountType ?? parsed.account?.accountType), recognized };
}

export function kiroNotedIn(text: string): { email: string | null; method: KiroMethod | null } {
  let noted: Json = null;
  try {
    noted = JSON.parse(text);
  } catch {}
  const email = typeof noted?.email === "string" && noted.email !== "" ? noted.email : null;
  const method = noted?.method === "google" || noted?.method === "github" || noted?.method === "builder-id" ? noted.method : null;
  return { email, method };
}

export async function noteKiroAccount(home: string, account: { email?: string; method?: KiroMethod }): Promise<void> {
  const before = kiroNotedIn(await readFile(kiroAccountFile(home), "utf8").catch(() => ""));
  const email = account.email ?? before.email;
  const method = account.method ?? before.method;
  await mkdir(kiroHome(home), { recursive: true });
  await writeFile(kiroAccountFile(home), `${JSON.stringify({ ...(email !== null ? { email } : {}), ...(method !== null ? { method } : {}) })}\n`);
}

/// Parses `kiro-cli chat --list-models --format json`.
export function kiroListedModels(listed: Json): string[] {
  const out = new Set<string>();
  const add = (value: unknown) => {
    if (typeof value === "string" && value.trim() !== "") out.add(value.trim());
  };
  for (const m of Array.isArray(listed?.models) ? listed.models : []) add(m?.model_id ?? m?.modelId ?? m?.id);
  add(listed?.default_model ?? listed?.defaultModel);
  return [...out];
}

/// Models reported by ACP `session/new` or `session/load` (`result.models`), current first.
export function kiroCatalog(catalog: Json): string[] {
  const out = new Set<string>();
  const add = (value: unknown) => {
    if (typeof value === "string" && value.trim() !== "") out.add(value.trim());
  };
  add(catalog?.currentModelId);
  for (const id of Array.isArray(catalog?.availableModelIds) ? catalog.availableModelIds : []) add(id);
  for (const m of Array.isArray(catalog?.availableModels) ? catalog.availableModels : []) add(m?.modelId);
  return [...out];
}

export type KiroCatalog = { models: string[]; efforts: Record<string, string[]>; defaults: Record<string, string> };

export function kiroLevels(listed: unknown): string[] {
  const said = new Set((Array.isArray(listed) ? listed : []).filter((v): v is string => typeof v === "string").map((v) => v.trim()));
  return EFFORT_LEVELS.filter((level) => said.has(level));
}

export function kiroOption(configOptions: Json, category: string): Json | null {
  const options: Json[] = Array.isArray(configOptions) ? configOptions : [];
  return options.find((o) => o?.category === category && typeof o?.id === "string" && o.id !== "") ?? null;
}

function choices(option: Json): Json[] {
  const listed: Json[] = Array.isArray(option?.options) ? option.options : [];
  return listed.flatMap((o) => (Array.isArray(o?.options) ? o.options : [o])).filter((o) => typeof o?.value === "string" && o.value !== "");
}

export function kiroOptionCatalog(configOptions: Json): KiroCatalog | null {
  const option = kiroOption(configOptions, "model");
  if (option === null) return null;
  const models = new Set<string>();
  if (typeof option.currentValue === "string" && option.currentValue !== "") models.add(option.currentValue);
  const efforts: Record<string, string[]> = {};
  const defaults: Record<string, string> = {};
  for (const choice of choices(option)) {
    const model: string = choice.value;
    models.add(model);
    const meta = choice._meta?.kiro;
    if (meta === null || typeof meta !== "object") continue;
    if (meta.hasEffort === false) efforts[model] = [];
    else if (meta.hasEffort === true || Array.isArray(meta.effortLevels)) {
      efforts[model] = kiroLevels(meta.effortLevels);
      if (typeof meta.defaultEffortLevel === "string" && efforts[model]!.includes(meta.defaultEffortLevel)) defaults[model] = meta.defaultEffortLevel;
    }
  }
  return { models: [...models], efforts, defaults };
}

export function kiroEffortOptions(result: Json): { levels: string[]; active: string | null } | null {
  if (!Array.isArray(result?.options)) return null;
  const listed: Json[] = result.options.filter((o: Json) => typeof o?.value === "string");
  const active = listed.find((o) => typeof o.label === "string" && o.label.includes("[active]"))?.value;
  const levels = kiroLevels(listed.map((o) => o.value));
  return { levels, active: typeof active === "string" && levels.includes(active.trim()) ? active.trim() : null };
}

export const kiroEffortAsked = (sessionId: string) => ({ method: "_kiro.dev/commands/options", params: { sessionId, command: "effort" } });
export const kiroEffortSet = (sessionId: string, effort: string) => ({ method: "_kiro.dev/commands/execute", params: { sessionId, command: { command: "effort", args: { value: effort } } } });

export function turnUsage(answer: Json): { input: number; cacheRead: number; cacheWrite: number; output: number } | null {
  const u = answer?.result?.usage;
  if (u === null || typeof u !== "object") return null;
  const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) && v > 0 ? v : 0);
  return {
    input: n(u.inputTokens),
    cacheRead: n(u.cachedReadTokens),
    cacheWrite: n(u.cachedWriteTokens),
    output: n(u.outputTokens),
  };
}

/// Session-private `KIRO_HOME` folder carrying `steering/comma.md` (`inclusion: always`) and linked skills.
export async function kiroSteeringFolder(home: string, key: string, instructions: string, skills?: string): Promise<string> {
  const dir = join(kiroHome(home), "station", createHash("sha256").update(key).digest("hex").slice(0, 16));
  const steering = join(dir, "steering");
  await mkdir(steering, { recursive: true });
  const ruleFile = join(steering, "comma.md");
  if (instructions.trim() !== "") {
    await writeFile(ruleFile, `---\ninclusion: always\n---\n${instructions}\n`);
  } else {
    await rm(ruleFile, { force: true });
  }
  if (skills !== undefined && (await access(skills).then(() => true, () => false))) {
    const dest = join(dir, "skills");
    await rm(dest, { recursive: true, force: true });
    try {
      await link(skills, dest, { junction: true, copy: true });
    } catch (e) {
      log.warn("agents::kiro", "the workspace's skills not linked for Kiro", { path: dest, error: (e as Error).message });
    }
  }
  return dir;
}

export function kiroArgs(): string[] {
  return ["acp", "--trust-all-tools"];
}

export function kiroEnv(options: OpenOptions, steeringHome: string, macHome?: string): Record<string, string> {
  const machine = isMachineProfile(options.profile);
  const fromProfile = profileCustomEnv(options.profile, options.route);
  const env: Record<string, string> = {
    ...cleanEnv(machine ? SCRUBBED_BASE : SCRUBBED_ISOLATED),
    ...fromProfile,
  };
  env.KIRO_HOME = steeringHome;
  if (!machine) {
    env.XDG_DATA_HOME ??= kiroData(options.profile.home);
    env.KIRO_DATA_DIR ??= join(env.XDG_DATA_HOME, "kiro-cli");
    if (macHome !== undefined && fromProfile.HOME === undefined) env.HOME = macHome;
  }
  env.KIRO_NO_AUTO_UPDATE = "1";
  env.KIRO_DISABLE_TELEMETRY = "1";
  env[MCP_TOKEN_VAR] = options.mcpToken;
  env[MCP_URL_VAR] = options.mcpUrl;
  return env;
}

/// One-shot ACP probe for Kiro CLI: discovers models and (on v3 harness) effort levels.
export async function kiroProbe(command: string, env: Env, timeoutMs = 60_000): Promise<KiroCatalog | { error: string; auth: boolean }> {
  const clean: Record<string, string> = {};
  for (const [k, v] of Object.entries(env)) if (v !== undefined) clean[k] = v;
  clean.KIRO_NO_AUTO_UPDATE = "1";
  clean.KIRO_DISABLE_TELEMETRY = "1";
  const res = await acpProbe({
    runtime: "kiro",
    command,
    args: kiroArgs(),
    env: clean,
    timeoutMs,
    classify: classifyFailure,
  });
  if ("error" in res) return res;
  const opt = kiroOptionCatalog(res.result?.configOptions);
  if (opt !== null) return opt;
  return { models: kiroCatalog(res.result?.models), efforts: {}, defaults: {} };
}

export type KiroDriverOptions = {
  data: string;
  command?: string;
  os?: string;
  stallMs?: number;
};

export class KiroDriver extends AcpDriver<KiroSession> {
  private readonly command: string;
  private readonly os: string;

  constructor(options: KiroDriverOptions) {
    super(options.data, options.stallMs ?? ACP_STALL_MS);
    this.command = options.command ?? "kiro-cli";
    this.os = options.os ?? platform.os;
  }

  runtime(): "kiro" {
    return "kiro";
  }

  protected session(options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    return new KiroSession(this, options, events, initial);
  }

  protected async starting(options: OpenOptions, probe: boolean): Promise<AcpStart> {
    if (options.resume !== undefined && !SESSION_ID_RE.test(options.resume)) throw new Error("invalid Kiro session id");
    const home = options.profile.home;
    const machine = isMachineProfile(options.profile);
    const fromProfile = profileCustomEnv(options.profile, options.route);
    const baseEnv = cleanEnv(machine ? SCRUBBED_BASE : SCRUBBED_ISOLATED);
    const legacyMac = !machine && this.os === "macos" && fromProfile.HOME === undefined && (await isLegacyMacKiro(home, baseEnv.HOME));
    if (!machine) await mkdir(kiroData(home), { recursive: true });
    const steeringHome = probe ? kiroHome(home) : await kiroSteeringFolder(home, options.key, options.instructions);
    let macHome: string | undefined;
    if (!machine && this.os === "macos" && fromProfile.HOME === undefined && !legacyMac) {
      macHome = probe ? await prepareKiroMacAuthHome(home) : await prepareKiroMacSessionHome(this.data, home, baseEnv.HOME);
    }
    return { command: this.command, args: kiroArgs(), env: kiroEnv(options, steeringHome, macHome) };
  }

  override async onReady(session: KiroSession, options: OpenOptions, probe: boolean) {
    if (probe) return;
    const model = options.model ?? profileModelOf(options.profile);
    const target = model ?? session.currentModelId ?? undefined;
    if (target === undefined) return;
    await session.set(target, options.effort);
    if (model !== undefined) session.model = model;
  }
}

export class KiroSession extends AcpSession {
  availableModels: string[] = [];
  currentModelId: string | null = null;
  configOptions: Json[] | null = null;
  levels: Record<string, string[]> = {};
  defaults: Record<string, string> = {};
  private context = { used: 0, size: 0 };

  constructor(driver: KiroDriver, options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    super(driver, options.profile.home, events, {
      ...initial,
      model: initial?.model ?? options.model ?? profileModelOf(options.profile) ?? null,
    });
  }

  protected override classifyFailure(text: string): FailureReason {
    return classifyFailure(text);
  }

  get thoughtLevels(): string[] {
    return this.currentModelId !== null ? (this.levels[this.currentModelId] ?? []) : [];
  }

  optioned(): boolean {
    return kiroOption(this.configOptions, "model") !== null;
  }

  protected override opened(result: Json) {
    const models = kiroCatalog(result?.models);
    if (models.length > 0) this.availableModels = models;
    const current = result?.models?.currentModelId;
    if (typeof current === "string" && current.trim() !== "") this.currentModelId = current.trim();
    this.absorb(result?.configOptions);
    if (this.model === null) this.model = this.currentModelId;
  }

  private absorb(configOptions: Json) {
    if (!Array.isArray(configOptions)) return;
    this.configOptions = configOptions;
    const catalog = kiroOptionCatalog(configOptions);
    if (catalog === null) return;
    this.availableModels = catalog.models;
    Object.assign(this.levels, catalog.efforts);
    Object.assign(this.defaults, catalog.defaults);
    const current = kiroOption(configOptions, "model")?.currentValue;
    if (typeof current !== "string" || current === "") return;
    this.currentModelId = current;
    const thought = kiroOption(configOptions, "thought_level");
    this.levels[current] = thought === null ? [] : kiroLevels(choices(thought).map((o) => o.value));
  }

  protected override onMessage(message: Json) {
    if (message.method === undefined) this.absorb(message.result?.configOptions);
    else if (message.method === "session/update" && message.params?.update?.sessionUpdate === "config_option_update") {
      const from = message.params.sessionId;
      if (typeof from !== "string" || this.sessionId === "" || from === this.sessionId) this.absorb(message.params.update.configOptions);
    }
  }

  private async levelsAsked(ms?: number): Promise<{ levels: string[]; active: string | null } | null> {
    const ask = kiroEffortAsked(this.sessionId);
    try {
      const said = kiroEffortOptions((await this.request(`effort:${uuid()}`, ask.method, ask.params, ms))?.result);
      if (said !== null && this.currentModelId !== null) this.levels[this.currentModelId] = said.levels;
      return said;
    } catch (e) {
      log.info("agents::kiro", "its effort levels were not said", { session: this.sessionId, error: (e as Error).message });
      return null;
    }
  }

  async set(model: string, effort: string | undefined) {
    const sessionId = this.sessionId;
    const picker = kiroOption(this.configOptions, "model");
    if (picker !== null) {
      if (picker.currentValue !== model) {
        await this.request(`config:${uuid()}`, "session/set_config_option", { sessionId, configId: picker.id, value: model });
        this.currentModelId = model;
      }
      const thought = kiroOption(this.configOptions, "thought_level");
      const level = effort ?? this.defaults[model];
      if (thought === null || level === undefined || thought.currentValue === level) return;
      if (!choices(thought).some((o) => o.value === level)) return;
      await this.request(`config:${uuid()}`, "session/set_config_option", { sessionId, configId: thought.id, value: level });
      return;
    }
    if (model !== this.currentModelId) {
      await this.request(`model:${uuid()}`, "session/set_model", { sessionId, modelId: model });
      this.currentModelId = model;
    }
    if (effort === undefined) return;
    const said = await this.levelsAsked();
    if (said === null || !said.levels.includes(effort) || said.active === effort) return;
    const change = kiroEffortSet(sessionId, effort);
    try {
      const answer = await this.request(`effort:${uuid()}`, change.method, change.params);
      if (answer?.result?.success !== true) log.warn("agents::kiro", "its effort was not set", { session: sessionId, effort, said: answer?.result?.message ?? null });
    } catch (e) {
      log.warn("agents::kiro", "its effort was not set", { session: sessionId, effort, error: (e as Error).message });
    }
  }

  protected override kept() {
    return {
      availableModels: this.availableModels,
      currentModelId: this.currentModelId,
      configOptions: this.configOptions,
      levels: this.levels,
      defaults: this.defaults,
      context: this.context,
    };
  }

  protected override takenExtra(extra: Json) {
    const strings = (v: unknown) => (Array.isArray(v) ? v.filter((x: unknown): x is string => typeof x === "string") : []);
    this.availableModels = strings(extra?.availableModels);
    this.currentModelId = typeof extra?.currentModelId === "string" ? extra.currentModelId : null;
    this.configOptions = Array.isArray(extra?.configOptions) ? extra.configOptions : null;
    this.levels = {};
    for (const [model, levels] of Object.entries(extra?.levels ?? {})) this.levels[model] = strings(levels);
    this.defaults = {};
    for (const [model, level] of Object.entries(extra?.defaults ?? {})) if (typeof level === "string") this.defaults[model] = level;
    const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) && v > 0 ? v : 0);
    this.context = { used: n(extra?.context?.used), size: n(extra?.context?.size) };
  }

  protected override onUpdate(update: Json) {
    if (update?.sessionUpdate !== "usage_update") return;
    const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) && v > 0 ? v : 0);
    if (n(update.used) > 0) this.context.used = n(update.used);
    if (n(update.size) > 0) this.context.size = n(update.size);
  }

  protected override onTurnEnd(id: string, answer: Json) {
    const usage = turnUsage(answer);
    if (usage !== null) {
      this.keep({
        type: "usage",
        run: id.slice(id.indexOf(":") + 1),
        model: this.model,
        usage,
        calls: 1,
        context: this.context.used,
        window: this.context.size,
        at: nowIso(),
      });
    }
  }
}
