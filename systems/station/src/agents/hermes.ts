// Hermes Agent driver: one `hermes acp` per session, spoken to in ACP (./acp.ts) with one ACP session in it.
//
// Behaviour pinned against Hermes Agent >= 0.21.7:
// - the station's instructions go with each prompt inside `<comma-context>`;
// - a message for the running turn waits for the next (Hermes would start another turn);
// - `initialize` requires version >= 0.21.7 (older adapters omit tool completion updates);
// - session header keeps `hermesHome` so resumed sessions stay on their original `HERMES_HOME`.
import { existsSync, readFileSync } from "node:fs";
import { open } from "node:fs/promises";
import { homedir } from "node:os";
import { isAbsolute, join, normalize } from "node:path";
import {
  AcpDriver,
  AcpSession,
  ACP_STALL_MS,
  MCP_TOKEN_VAR,
  MCP_URL_VAR,
  SESSION_ID_RE,
  acpProbe,
  failureOf,
  isMachineProfile,
  keptTranscriptPath,
  nowIso,
  profileCustomEnv,
  profileModelOf,
  type AcpLiveState,
  type AcpStart,
  type AcpTurn,
} from "./acp.ts";
import { hermesAuthFile, hermesConfigFile, hermesEnvFile, hermesMachineHome, type Env } from "./machine-logins.ts";
import { fileCredentials } from "./no-keychain.ts";
import { cleanEnv, uuid, type FailureReason, type OpenOptions, type RuntimeEvent } from "./runtime.ts";

type Json = any;

const INHERITED = new Set([
  "PATH", "PATHEXT", "HOME", "USERPROFILE", "USER", "LOGNAME", "SHELL", "SYSTEMROOT", "WINDIR", "COMSPEC",
  "TEMP", "TMP", "TMPDIR", "APPDATA", "LOCALAPPDATA", "PROGRAMDATA", "LANG", "LANGUAGE", "TZ", "TERM",
  "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE",
  "CURL_CA_BUNDLE", "NODE_EXTRA_CA_CERTS", "SSH_AUTH_SOCK",
]);

export const hermesHome = (home: string) => join(home, "hermes");

/// Resolves an explicit `HERMES_HOME` (supports `~`), falling back to `fallback`.
function configuredHome(value: string | undefined, fallback: string): string {
  const picked = value?.trim();
  if (!picked) return fallback;
  const path = picked === "~" ? homedir() : picked.startsWith("~/") || picked.startsWith("~\\") ? join(homedir(), picked.slice(2)) : picked;
  if (!isAbsolute(path)) throw new Error("HERMES_HOME must be an absolute path or start with ~/.");
  return normalize(path);
}

/// Native state stays where a conversation began, even if the profile now selects another home.
async function sessionHome(options: OpenOptions, configured: string): Promise<string> {
  if (options.resume === undefined) return configured;
  if (!SESSION_ID_RE.test(options.resume)) throw new Error("invalid Hermes session id");
  const path = keptTranscriptPath(options.profile.home, "hermes", options.resume);
  if (path === null) throw new Error("invalid Hermes session id");
  const file = await open(path, "r");
  try {
    const head = Buffer.alloc(16_384);
    const { bytesRead } = await file.read(head, 0, head.length, 0);
    const line = head.subarray(0, bytesRead).toString("utf8").split("\n", 1)[0]!;
    const header = JSON.parse(line);
    if (header.type !== "session") throw new Error("Hermes transcript has no session header");
    return configuredHome(header.hermesHome, configured);
  } finally {
    await file.close();
  }
}

function defaultHomeFor(options: OpenOptions): string {
  const custom = profileCustomEnv(options.profile, options.route).HERMES_HOME;
  const fallback = isMachineProfile(options.profile) ? hermesMachineHome(process.env) : hermesHome(options.profile.home);
  return configuredHome(custom, fallback);
}

/// Requires Hermes Agent >= 0.21.7 (earlier ACP adapters drop tool completion notifications).
export function hermesVersionOk(version: unknown): boolean {
  if (typeof version !== "string") return false;
  const m = /^v?(\d+)\.(\d+)\.(\d+)(?:[-+].*)?$/.exec(version.trim());
  if (!m) return false;
  const [maj, min, patch] = [+m[1]!, +m[2]!, +m[3]!];
  return maj > 0 || min > 21 || (min === 21 && patch >= 7);
}

export const HERMES_VERSION_ERROR = "Hermes Agent requires version 0.21.7 or newer; please update Hermes and retry.";

export const classifyFailure = (text: string): FailureReason => failureOf(text);

/// Whether the machine's Hermes home has credentials/config set up (`auth.json`, `.env`, or `config.yaml`).
export function hermesSignedIn(env: Env): { email: string | null } | null {
  try {
    const authPath = hermesAuthFile(env);
    if (existsSync(authPath)) {
      const parsed = JSON.parse(readFileSync(authPath, "utf8"));
      if (parsed && typeof parsed === "object" && Object.keys(parsed).length > 0) {
        const email = typeof parsed.email === "string" && parsed.email !== "" ? parsed.email : null;
        return { email };
      }
    }
  } catch {}
  try {
    const envPath = hermesEnvFile(env);
    if (existsSync(envPath)) {
      const lines = readFileSync(envPath, "utf8").split("\n");
      if (lines.some((l) => /^\s*[A-Za-z_][A-Za-z0-9_]*\s*=\s*\S/.test(l))) return { email: null };
    }
  } catch {}
  try {
    const cfgPath = hermesConfigFile(env);
    if (existsSync(cfgPath)) {
      const text = readFileSync(cfgPath, "utf8");
      if (/^\s*(?:model|provider|api_key)\s*:\s*\S/m.test(text)) return { email: null };
    }
  } catch {}
  return null;
}

export async function hermesEnv(options: OpenOptions): Promise<Record<string, string>> {
  const inherited = Object.fromEntries(Object.entries(cleanEnv([])).filter(([key]) => INHERITED.has(key.toUpperCase()) || /^LC_[A-Z_]+$/i.test(key)));
  const env: Record<string, string> = { ...inherited, ...profileCustomEnv(options.profile, options.route) };
  env.HERMES_HOME = await sessionHome(options, defaultHomeFor(options));
  env.CLAUDE_CONFIG_DIR ??= join(env.HERMES_HOME, "claude");
  env.CODEX_HOME ??= join(env.HERMES_HOME, "codex");
  fileCredentials(env);
  env[MCP_TOKEN_VAR] = options.mcpToken;
  env[MCP_URL_VAR] = options.mcpUrl;
  return env;
}

export const HERMES_MODEL_LIMIT = 50;

export function hermesCatalog(catalog: Json, profile?: Record<string, unknown>): string[] {
  const valid = (v: unknown): v is string => typeof v === "string" && v.trim() !== "";
  const found = new Set<string>((Array.isArray(catalog?.availableModels) ? catalog.availableModels : []).map((m: Json) => m?.modelId).filter(valid));
  const current = catalog?.currentModelId;
  if (valid(current)) found.add(current);
  const picked = new Set<string>();
  const take = (model: unknown) => {
    if (valid(model) && found.has(model) && picked.size < HERMES_MODEL_LIMIT) picked.add(model);
  };
  take(current);
  take(profile?.model);
  for (const model of Array.isArray(profile?.models) ? profile.models : []) take(model);
  for (const model of found) {
    take(model);
    if (picked.size === HERMES_MODEL_LIMIT) break;
  }
  return [...picked];
}

/// One-shot ACP probe for Hermes Agent: checks version >= 0.21.7 and lists available models.
export async function hermesProbe(
  command: string,
  env: Env,
  home: string,
  machine: boolean,
  timeoutMs = 60_000,
): Promise<{ models: string[] } | { error: string; auth: boolean }> {
  const inherited = Object.fromEntries(Object.entries(env).filter(([k, v]) => v !== undefined && (INHERITED.has(k.toUpperCase()) || /^LC_[A-Z_]+$/i.test(k)))) as Record<string, string>;
  const targetHome = machine ? hermesMachineHome(env) : hermesHome(home);
  inherited.HERMES_HOME = targetHome;
  inherited.CLAUDE_CONFIG_DIR ??= join(targetHome, "claude");
  inherited.CODEX_HOME ??= join(targetHome, "codex");
  fileCredentials(inherited);
  const res = await acpProbe({
    runtime: "hermes",
    command,
    args: ["acp"],
    env: inherited,
    timeoutMs,
    classify: classifyFailure,
    onInit: (initResult) => (hermesVersionOk(initResult?.agentInfo?.version) ? null : HERMES_VERSION_ERROR),
  });
  if ("error" in res) return res;
  return { models: hermesCatalog(res.result?.models) };
}

export type HermesDriverOptions = {
  data: string;
  command?: string;
  stallMs?: number;
};

export class HermesDriver extends AcpDriver<HermesSession> {
  private readonly command: string;

  constructor(options: HermesDriverOptions) {
    super(options.data, options.stallMs ?? ACP_STALL_MS);
    this.command = options.command ?? "hermes";
  }

  runtime(): "hermes" {
    return "hermes";
  }

  protected session(options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    return new HermesSession(this, options, events, initial);
  }

  protected async starting(options: OpenOptions): Promise<AcpStart> {
    if (options.resume !== undefined && !SESSION_ID_RE.test(options.resume)) throw new Error("invalid Hermes session id");
    return {
      command: this.command,
      args: ["acp"],
      env: await hermesEnv(options),
      initializeTimeoutMs: 600_000,
    };
  }

  override async onInitialized(_session: HermesSession, answer: Json) {
    if (!hermesVersionOk(answer?.result?.agentInfo?.version)) {
      throw new Error(HERMES_VERSION_ERROR);
    }
  }

  override async onReady(session: HermesSession, options: OpenOptions, probe: boolean) {
    const model = probe ? undefined : (options.model ?? profileModelOf(options.profile));
    if (model !== undefined) {
      await session.request(`model:${uuid()}`, "session/set_model", { sessionId: session.id(), modelId: model });
    }
  }
}

export class HermesSession extends AcpSession {
  private readonly instructions: string;
  private readonly options: OpenOptions;
  availableModels: string[] = [];

  constructor(driver: HermesDriver, options: OpenOptions, events: (event: RuntimeEvent) => void, initial?: { id?: string; turn?: AcpTurn; live?: AcpLiveState; model?: string | null }) {
    super(driver, options.profile.home, events, {
      ...initial,
      model: initial?.model ?? options.model ?? profileModelOf(options.profile) ?? null,
    });
    this.instructions = options.instructions;
    this.options = options;
  }

  protected override classifyFailure(text: string): FailureReason {
    return classifyFailure(text);
  }

  protected override sessionHeader(cwd: string): Record<string, unknown> {
    return { type: "session", id: this.sessionId, cwd, hermesHome: defaultHomeFor(this.options), at: nowIso() };
  }

  protected override opened(result: Json) {
    this.availableModels = hermesCatalog(result?.models, this.options.profile);
  }

  protected override promptText(text: string): string {
    return this.instructions
      ? `<comma-context>\n${this.instructions}\n\nYour Hermes persona and communication preferences from SOUL.md and memories apply to the text you send with chat_post, including progress updates. Use the configured form of address and tone in those tool arguments: they are the messages people read; ordinary assistant output stays internal.\n</comma-context>\n\n${text}`
      : text;
  }
}
