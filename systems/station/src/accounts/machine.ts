// Who this machine's own Claude Code and Codex are signed in as, in their usual homes (~/.claude, ~/.codex)
// (the Rust station's machine_logins.rs `MachineLogins`): for the pages that ask for a first profile, and for making a
// `machine` profile. How such a profile uses the login is agents/machine-logins.ts's (and oauth.ts renews Claude's).
//
// A runtime's login is read only while it is allowed (`allow`: the accounts give "some Workspace chose the local sign-in
// for it", accounts/sources.ts); until then nothing in ~/.claude or ~/.codex is read for it, and once it is no longer
// allowed its last reading is not shown and it is not read again. While allowed: read when it becomes allowed, when a
// profile on it is made, after a runtime is installed, and when the overview is read with a reading older than two
// minutes (in the background: the overview answers with the last one). Nothing on the machine says when someone signs
// in or out in a terminal, so that age is what tells it to read again; who follows hears a reading that differs from
// the last (`changes`).
import { runtimeLabel, type RuntimeKind } from "../agents/runtime.ts";
import { agySignedIn } from "../agents/agy.ts";
import { applyClaudePrivacyEnv } from "../agents/claude-privacy-env.ts";
import { copilotSignedIn, findCopilotSdkSync } from "../agents/copilot.ts";
import { cursorSignedIn, findCursorSdkSync } from "../agents/cursor.ts";
import { devinEmailIn } from "../agents/devin.ts";
import { dshSignedIn } from "../agents/dsh.ts";
import { grokMachineEmail } from "../agents/grok.ts";
import { hermesSignedIn } from "../agents/hermes.ts";
import { kiroWhoami } from "../agents/kiro.ts";
import { piSignedIn } from "../agents/pi.ts";
import type { Clock } from "effect";
import { execFile } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { codexHome, type Env, readClaudeCredentials } from "../agents/machine-logins.ts";
import { liveClock } from "../ops/fibers.ts";
import { type Lang, stationLang, tr } from "../ops/i18n.ts";
import type { ProfileQuota } from "./profiles.ts";
import { platform } from "../platform/index.ts";

type Json = any;

export type MachineLogin = {
  runtime: RuntimeKind;
  /// Its command is on the station's PATH.
  installed: boolean;
  /// Signed in with an account (a subscription or a key).
  loggedIn: boolean;
  email: string | null;
  plan: string | null;
  /// A profile can use it as it is (kept in a file, not only in the keychain).
  usable: boolean;
  /// Its allowance, as a profile on it would show (none until read, or when it cannot be).
  quota: Json | null;
  /// In a line, as the pages show it.
  text: string;
};

const RUNTIMES = ["claude", "codex", "agy", "grok", "devin", "hermes", "kiro", "dsh", "pi", "cursor", "copilot"] as const;

/// How long a reading serves before the next overview reads again.
const FRESH_MS = 2 * 60_000;

const label = (runtime: RuntimeKind) => runtimeLabel(runtime);

const login = (runtime: RuntimeKind, installed: boolean, loggedIn: boolean, text: string): MachineLogin => ({
  runtime, installed, loggedIn, email: null, plan: null, usable: false, quota: null, text,
});

/// How a login's allowance is read (quota.ts machineUsage).
export type Usage = (runtime: RuntimeKind, env: Env) => Promise<ProfileQuota | Json | null>;

export class MachineLogins {
  private logins: MachineLogin[] = [];
  private readAt = 0;
  private reading: Promise<void> | null = null;
  private listeners = new Set<() => void>();

  readonly env: Env;
  private usage?: Usage;
  private lang: () => Lang;
  private data?: string;

  private clock: Clock.Clock;
  /// Which runtimes' logins may be read (all, for a reader on its own).
  private allowed: (runtime: RuntimeKind) => boolean = () => true;

  constructor(env: Env, usage?: Usage, lang: () => Lang = stationLang, clock: Clock.Clock = liveClock, data?: string) {
    this.clock = clock;
    this.env = env;
    this.usage = usage;
    this.lang = lang;
    this.data = data;
  }

  /// Limits what is read to the runtimes `allowed` says.
  allow(allowed: (runtime: RuntimeKind) => boolean) {
    this.allowed = allowed;
  }

  /// The last reading of the allowed runtimes, at once; read again in the background when it is old.
  get(): MachineLogin[] {
    const logins = this.logins.filter((l) => this.allowed(l.runtime));
    if (RUNTIMES.some((r) => this.allowed(r)) && this.clock.currentTimeMillisUnsafe() - this.readAt > FRESH_MS) void this.refresh();
    return logins.map((l) => ({ ...l }));
  }

  /// Whether a runtime's login was read (while allowed).
  has(runtime: RuntimeKind): boolean {
    return this.allowed(runtime) && this.logins.some((l) => l.runtime === runtime);
  }

  /// Hears each reading that differs from the last.
  changes(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  /// Reads them now (or waits for the reading under way).
  refresh(): Promise<void> {
    this.reading ??= this.read().finally(() => (this.reading = null));
    return this.reading;
  }

  /// A reading begun now: one under way began before what is to be seen (a sign-in that just ended), so it is waited
  /// out first.
  async refreshNew(): Promise<void> {
    await this.reading?.catch(() => undefined);
    await this.refresh();
  }

  private async read() {
    const lang = this.lang();
    const reads = {
      claude: claudeLogin,
      codex: codexLogin,
      agy: agyLogin,
      grok: grokLogin,
      devin: devinLogin,
      hermes: hermesLogin,
      kiro: kiroLogin,
      dsh: dshLogin,
      pi: piLogin,
      cursor: (e: Env, l: Lang) => cursorLogin(e, l, this.data),
      copilot: (e: Env, l: Lang) => copilotLogin(e, l, this.data),
    };
    const logins = await Promise.all(RUNTIMES.filter((r) => this.allowed(r)).map((r) => reads[r](this.env, lang)));
    // Each one a profile could use, with its allowance: an account refused (suspended, say) shows before it is used.
    if (this.usage) {
      for (const l of logins.filter((l) => l.loggedIn && l.usable)) {
        try {
          const q = (await this.usage(l.runtime, this.env)) ?? null;
          l.quota = q !== null && typeof q === "object" ? { ...q, checkedAt: this.clock.currentTimeMillisUnsafe() } : q;
        } catch {
          l.quota = null;
        }
      }
    }
    // When it was read is not a change: what was read is.
    const said = (ls: MachineLogin[]) => JSON.stringify(ls, (k, v) => (k === "checkedAt" ? undefined : v));
    const changed = said(logins) !== said(this.logins);
    this.logins = logins;
    this.readAt = this.clock.currentTimeMillisUnsafe();
    if (changed) for (const listener of this.listeners) listener();
  }
}

/// The environment the machine's own CLI would run in: none of what points it at another home or account.
const machineEnv = (env: Env, drop: string[]): Env => Object.fromEntries(Object.entries(env).filter(([k, v]) => v !== undefined && !drop.includes(k)));

const CLAUDE_DROP = ["CLAUDE_CONFIG_DIR", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"];

/// What a command said, and how it ended: undefined when it could not be run at all (not installed).
function run(command: string, args: string[], env: Env): Promise<{ ok: boolean; stdout: string; stderr: string } | undefined | Error> {
  return new Promise((resolve) => {
    const r = platform.runnable(command, args, env as NodeJS.ProcessEnv);
    execFile(r.file, r.args, { env: env as NodeJS.ProcessEnv, timeout: 20_000, killSignal: "SIGKILL", windowsVerbatimArguments: r.windowsVerbatimArguments }, (error, stdout, stderr) => {
      if (error && (error as NodeJS.ErrnoException).code === "ENOENT") return resolve(undefined);
      if (error && error.killed) return resolve(new Error(`${command} took too long`));
      resolve({ ok: !error, stdout: String(stdout), stderr: String(stderr) });
    });
  });
}

async function claudeLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "claude";
  const name = label(rt);
  const claudeEnv = machineEnv(env, CLAUDE_DROP);
  applyClaudePrivacyEnv(claudeEnv);
  const ran = await run("claude", ["auth", "status"], claudeEnv);
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  // `auth status` exits non-zero when signed out, still printing its JSON.
  let status: Json;
  try {
    status = JSON.parse(ran.stdout);
  } catch {
    return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  }
  if (status?.loggedIn !== true) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  const email = typeof status.email === "string" ? status.email : null;
  const plan = typeof status.subscriptionType === "string" ? status.subscriptionType : null;
  const usable = (await readClaudeCredentials(env as Record<string, string | undefined>)) !== undefined;
  const text = said(name, email, plan, lang);
  return { runtime: rt, installed: true, loggedIn: true, email, plan, usable, quota: null, text: usable ? text : tr(lang, "station.machine.inKeychainUnreadable", { text }) };
}

async function codexLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "codex";
  const name = label(rt);
  const home = codexHome(env);
  const ran = await run("codex", ["login", "status"], { ...machineEnv(env, ["OPENAI_API_KEY", "CODEX_API_KEY"]), CODEX_HOME: home });
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  // `login status` exits non-zero when signed out.
  const text = ran instanceof Error ? "" : `${ran.stdout}${ran.stderr}`;
  const lower = text.toLowerCase();
  if (!lower.includes("logged in") || lower.includes("not logged in")) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  const [email, plan] = codexAccount(home);
  const usable = existsSync(join(home, "auth.json"));
  const line = said(name, email, plan, lang);
  return { runtime: rt, installed: true, loggedIn: true, email, plan, usable, quota: null, text: usable ? line : tr(lang, "station.machine.inKeychain", { text: line }) };
}

/// The machine's own Antigravity CLI (`agy`), signed in as `agySignedIn` reads it (its sign-in file, else the OS keyring
/// item it keeps it in). A profile on it runs `agy` as a terminal does, so it is usable once signed in.
async function agyLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "agy";
  const name = label(rt);
  const ran = await run("agy", ["--version"], env);
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const signedIn = await agySignedIn(env);
  if (signedIn === null) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  return { runtime: rt, installed: true, loggedIn: true, email: signedIn.email, plan: null, usable: true, quota: null, text: said(name, signedIn.email, null, lang) };
}

async function grokLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "grok";
  const name = label(rt);
  const ran = await run(
    "grok",
    ["models"],
    { ...machineEnv(env, ["XAI_API_KEY", "GROK_CODE_XAI_API_KEY", "GROK_AUTH", "GROK_AUTH_PATH"]), GROK_DISABLE_AUTOUPDATER: "1" },
  );
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const text = `${ran.stdout}${ran.stderr}`;
  if (/not authenticated|not logged in|sign in/i.test(text)) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  if (!ran.ok) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const email = grokMachineEmail(env);
  return { runtime: rt, installed: true, loggedIn: true, email, plan: null, usable: true, quota: null, text: said(name, email, null, lang) };
}

async function devinLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "devin";
  const name = label(rt);
  const ran = await run("devin", ["auth", "status"], machineEnv(env, ["WINDSURF_API_KEY", "DEVIN_API_URL", "DEVIN_WEBAPP_URL"]));
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const text = `${ran.stdout}${ran.stderr}`;
  if (/not logged in|not authenticated|sign in/i.test(text)) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  if (!ran.ok) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const email = devinEmailIn(text);
  return { runtime: rt, installed: true, loggedIn: true, email, plan: null, usable: true, quota: null, text: said(name, email, null, lang) };
}

async function hermesLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "hermes";
  const name = label(rt);
  const ran = await run("hermes", ["--version"], env);
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const signedIn = hermesSignedIn(env);
  if (signedIn === null) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  return { runtime: rt, installed: true, loggedIn: true, email: signedIn.email, plan: null, usable: true, quota: null, text: said(name, signedIn.email, null, lang) };
}

async function kiroLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "kiro";
  const name = label(rt);
  const ran = await run("kiro-cli", ["whoami", "--format", "json"], { ...env, KIRO_NO_AUTO_UPDATE: "1", KIRO_DISABLE_TELEMETRY: "1" });
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const parsed = kiroWhoami(ran.stdout);
  if (!parsed.loggedIn) {
    const text = `${ran.stdout}${ran.stderr}`;
    if (parsed.recognized || ran.ok || /not logged in|not authenticated|sign in/i.test(text)) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
    return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  }
  return { runtime: rt, installed: true, loggedIn: true, email: parsed.email, plan: null, usable: true, quota: null, text: said(name, parsed.email, null, lang) };
}

async function dshLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "dsh";
  const name = label(rt);
  const ran = await run("dsh", ["--version"], env);
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const signedIn = dshSignedIn(env);
  if (signedIn === null) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  return { runtime: rt, installed: true, loggedIn: true, email: signedIn.email, plan: null, usable: true, quota: null, text: said(name, signedIn.email, null, lang) };
}

async function piLogin(env: Env, lang: Lang): Promise<MachineLogin> {
  const rt = "pi";
  const name = label(rt);
  const ran = await run("pi", ["--version"], env);
  if (ran === undefined) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  if (ran instanceof Error) return login(rt, true, false, tr(lang, "station.machine.unreadableFor", { name }));
  const signedIn = piSignedIn(env);
  if (signedIn === null) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  return { runtime: rt, installed: true, loggedIn: true, email: signedIn.email, plan: null, usable: true, quota: null, text: said(name, signedIn.email, null, lang) };
}

async function cursorLogin(env: Env, lang: Lang, data?: string): Promise<MachineLogin> {
  const rt = "cursor";
  const name = label(rt);
  if (findCursorSdkSync(data, env) === null) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  const signedIn = cursorSignedIn(env);
  if (signedIn === null) return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
  return { runtime: rt, installed: true, loggedIn: true, email: signedIn.email, plan: null, usable: true, quota: null, text: said(name, signedIn.email, null, lang) };
}

async function copilotLogin(env: Env, lang: Lang, data?: string): Promise<MachineLogin> {
  const rt = "copilot";
  const name = label(rt);
  if (findCopilotSdkSync(data, env) === null) return login(rt, false, false, tr(lang, "station.machine.notInstalled", { name }));
  const signedIn = copilotSignedIn(env);
  if (signedIn !== null) {
    return { runtime: rt, installed: true, loggedIn: true, email: signedIn.user, plan: null, usable: true, quota: null, text: said(name, signedIn.user, null, lang) };
  }
  const gh = await run("gh", ["auth", "token"], env);
  if (gh !== undefined && !(gh instanceof Error) && gh.ok && gh.stdout.trim() !== "") {
    return { runtime: rt, installed: true, loggedIn: true, email: null, plan: null, usable: true, quota: null, text: said(name, null, null, lang) };
  }
  return login(rt, true, false, tr(lang, "station.machine.signedOut", { name }));
}

/// The claims of a Codex home's id token (auth.json), when it has one.
export function codexClaims(home: string): Json | undefined {
  try {
    const auth = JSON.parse(readFileSync(join(home, "auth.json"), "utf8"));
    const payload = String(auth?.tokens?.id_token ?? "").split(".")[1];
    if (!payload) return undefined;
    return JSON.parse(Buffer.from(payload.replace(/=+$/, ""), "base64url").toString("utf8"));
  } catch {
    return undefined;
  }
}

/// The account in Codex's auth.json: its id token's email and ChatGPT plan (none for an API key, or in the keyring).
function codexAccount(home: string): [string | null, string | null] {
  const claims = codexClaims(home);
  if (!claims) return [null, null];
  const email = claims.email ?? claims["https://api.openai.com/profile"]?.email;
  const plan = claims["https://api.openai.com/auth"]?.chatgpt_plan_type;
  return [typeof email === "string" ? email : null, typeof plan === "string" ? plan : null];
}

export const capitalized = (plan: string) => (plan === "" ? "" : plan[0]!.toUpperCase() + plan.slice(1));

function said(name: string, email: string | null, plan: string | null, lang: Lang): string {
  const p = plan === null ? null : capitalized(plan);
  if (email !== null && p !== null) return tr(lang, "station.machine.signedInAsPlan", { name, email, plan: p });
  if (email !== null) return tr(lang, "station.machine.signedInAs", { name, email });
  if (p !== null) return tr(lang, "station.machine.signedInPlan", { name, plan: p });
  return tr(lang, "station.machine.signedIn", { name });
}
