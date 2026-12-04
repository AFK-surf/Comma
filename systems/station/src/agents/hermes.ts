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

// Matches upstream Hermes `_has_any_provider_configured()` (`hermes_cli/main.py` + `PROVIDER_REGISTRY`).
const HERMES_PROVIDER_ENV_VARS = new Set([
  "OPENROUTER_API_KEY",
  "OPENAI_API_KEY",
  "OPENAI_BASE_URL",
  "ANTHROPIC_API_KEY",
  "ANTHROPIC_TOKEN",
  "CLAUDE_CODE_OAUTH_TOKEN",
  "NOUS_API_KEY",
  "GOOGLE_API_KEY",
  "GEMINI_API_KEY",
  "LM_API_KEY",
  "GLM_API_KEY",
  "ZAI_API_KEY",
  "Z_AI_API_KEY",
  "KIMI_API_KEY",
  "KIMI_CODING_API_KEY",
  "KIMI_CN_API_KEY",
  "STEPFUN_API_KEY",
  "ARCEEAI_API_KEY",
  "GMI_API_KEY",
  "ACTUAL_API_KEY",
  "MINIMAX_API_KEY",
  "MINIMAX_CN_API_KEY",
  "DASHSCOPE_API_KEY",
  "ALIBABA_CODING_PLAN_API_KEY",
  "DEEPSEEK_API_KEY",
  "DEEPINFRA_API_KEY",
  "XAI_API_KEY",
  "NVIDIA_API_KEY",
  "AI_GATEWAY_API_KEY",
  "OPENCODE_ZEN_API_KEY",
  "OPENCODE_GO_API_KEY",
  "KILOCODE_API_KEY",
  "HF_TOKEN",
  "XIAOMI_API_KEY",
  "TOKENHUB_API_KEY",
  "TOKENPLAN_API_KEY",
  "OLLAMA_API_KEY",
  "AWS_BEARER_TOKEN_BEDROCK",
  "AZURE_FOUNDRY_API_KEY",
]);

const HERMES_DEFAULT_BASE_URL = "https://openrouter.ai/api/v1";

function unquoteValue(raw: string): string {
  const trimmed = raw.trim();
  if (trimmed === "" || trimmed.startsWith("#")) return "";
  if (trimmed.startsWith('"') || trimmed.startsWith("'")) {
    const q = trimmed[0]!;
    const end = trimmed.indexOf(q, 1);
    if (end > 0) return trimmed.slice(1, end).trim();
  }
  const comment = trimmed.indexOf(" #");
  return (comment >= 0 ? trimmed.slice(0, comment) : trimmed).trim();
}

function isYamlPresent(val: string): boolean {
  return val !== "" && !/^(?:null|~)$/i.test(val);
}

function hermesModelConfigConfigured(yamlText: string): boolean {
  let inModel = false;
  let modelIndent = -1;
  for (const line of yamlText.split(/\r?\n/)) {
    if (/^\s*(?:#.*)?$/.test(line)) continue;
    if (!/^\s/.test(line)) {
      inModel = /^model\s*:\s*(?:#.*)?$/.test(line);
      modelIndent = -1;
      continue;
    }
    if (!inModel) continue;
    const indent = line.length - line.trimStart().length;
    if (modelIndent < 0) modelIndent = indent;
    if (indent !== modelIndent) continue;
    const m = /^\s*(provider|base_url|api_key)\s*:\s*(.*)$/.exec(line);
    if (!m) continue;
    const key = m[1]!;
    const val = unquoteValue(m[2]!);
    if (!isYamlPresent(val)) continue;
    if (key === "api_key") return true;
    if (key === "provider" && val.toLowerCase() !== "auto") return true;
    if (key === "base_url" && val.replace(/\/+$/, "").toLowerCase() !== HERMES_DEFAULT_BASE_URL) return true;
  }
  return false;
}

/// Whether the machine's Hermes home has LLM provider credentials or a custom endpoint configured
/// (`auth.json`, provider keys in `.env`, or non-default `model:` settings in `config.yaml`).
export function hermesSignedIn(env: Env): { email: string | null } | null {
  try {
    const authPath = hermesAuthFile(env);
    if (existsSync(authPath)) {
      const parsed = JSON.parse(readFileSync(authPath, "utf8"));
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        const active = typeof parsed.active_provider === "string" && parsed.active_provider.trim() !== "" ? parsed.active_provider.trim() : null;
        const providers = parsed.providers && typeof parsed.providers === "object" && !Array.isArray(parsed.providers) ? parsed.providers : null;
        const hasProvider = providers !== null && Object.values(providers).some((v) => v && typeof v === "object" && !Array.isArray(v) && Object.keys(v as object).length > 0);
        const hasDirectCred = ["token", "access_token", "api_key", "apiKey", "refresh_token"].some(
          (k) => typeof parsed[k] === "string" && parsed[k].trim() !== "",
        );
        if (active !== null || hasProvider || hasDirectCred) {
          const activeEmail = active && providers && typeof providers[active]?.email === "string" ? providers[active].email.trim() : "";
          const rawEmail = typeof parsed.email === "string" && parsed.email.trim() !== "" ? parsed.email.trim() : activeEmail;
          return { email: rawEmail !== "" ? rawEmail : null };
        }
      }
    }
  } catch {}
  try {
    const envPath = hermesEnvFile(env);
    if (existsSync(envPath)) {
      for (const line of readFileSync(envPath, "utf8").split(/\r?\n/)) {
        const m = /^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/.exec(line);
        if (!m) continue;
        const key = m[1]!.toUpperCase();
        if (!HERMES_PROVIDER_ENV_VARS.has(key)) continue;
        if (unquoteValue(m[2]!) !== "") return { email: null };
      }
    }
  } catch {}
  try {
    const cfgPath = hermesConfigFile(env);
    if (existsSync(cfgPath) && hermesModelConfigConfigured(readFileSync(cfgPath, "utf8"))) return { email: null };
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
