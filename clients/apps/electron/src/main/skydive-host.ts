import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import type { SkydiveAuthState } from "@comma/native-bridge";
import log from "electron-log/main";

// SkydiveHost: the helper (native/<os>/<arch>/SkydiveHost[.exe]) that drives this computer straight from the person's
// own ChatGPT account, for Quick Control Computer's Skydive engine and Settings › Debug's ChatGPT sign-in. One
// process per app, started when first needed; Main and it speak JSON lines on its stdin and stdout (the frozen
// SkydiveHost protocol). The tokens it hands back (`auth_tokens`) go only to the encrypted store here: never to a log,
// a renderer or a Comma Session.

/** Where the helper is: `SKYDIVE_HOST_BIN` in an unpackaged run, else the build's native folder. */
export function skydiveHostPath({
  packaged,
  resourcesPath,
  appPath,
  platform = process.platform,
  arch = process.arch,
  env = process.env,
  exists = existsSync,
}: {
  packaged: boolean;
  resourcesPath: string;
  appPath: string;
  platform?: NodeJS.Platform;
  arch?: string;
  env?: NodeJS.ProcessEnv;
  exists?: (path: string) => boolean;
}): string | undefined {
  if (platform !== "darwin" && platform !== "win32") return undefined;
  const override = env.SKYDIVE_HOST_BIN?.trim();
  if (!packaged && override) return exists(override) ? override : undefined;
  const root = packaged ? resourcesPath : join(appPath, "dist");
  const name = platform === "win32" ? "SkydiveHost.exe" : "SkydiveHost";
  const path = join(root, "native", platform, arch, name);
  return exists(path) ? path : undefined;
}

/** The ChatGPT sign-in the helper hands back for keeping (`auth_tokens`) and is handed again (`auth_set`). */
export interface SkydiveTokens {
  access_token: string;
  refresh_token: string;
  account_id: string;
  expires_at_ms: number;
  email: string;
}

/** Where the tokens are kept: encrypted on disk, or (no OS encryption) in memory only. */
export interface SkydiveTokenStore {
  load(): Promise<SkydiveTokens | undefined>;
  save(tokens: SkydiveTokens): Promise<void>;
  clear(): Promise<void>;
}

/** Electron's `safeStorage`, as the store uses it. */
export interface SafeStorageLike {
  isEncryptionAvailable(): boolean;
  encryptString(plain: string): Buffer;
  decryptString(encrypted: Buffer): string;
}

function readTokens(value: unknown): SkydiveTokens | undefined {
  if (!value || typeof value !== "object") return undefined;
  const v = value as Record<string, unknown>;
  const text = (key: string, max: number) =>
    typeof v[key] === "string" && (v[key] as string).length <= max
      ? (v[key] as string)
      : "";
  const access = text("access_token", 64 * 1024);
  if (!access) return undefined;
  const expires = v.expires_at_ms;
  return {
    access_token: access,
    refresh_token: text("refresh_token", 64 * 1024),
    account_id: text("account_id", 512),
    expires_at_ms:
      typeof expires === "number" && Number.isSafeInteger(expires) && expires >= 0
        ? expires
        : 0,
    email: text("email", 320),
  };
}

/**
 * The tokens in `file`, encrypted by the OS (`safeStorage`). Without OS encryption they live in memory only, so a
 * restart asks for the sign-in again; they are never written in the clear.
 */
export function safeStorageTokenStore({
  file,
  safeStorage,
}: {
  file: string;
  safeStorage: SafeStorageLike;
}): SkydiveTokenStore {
  let memory: SkydiveTokens | undefined;
  const encrypted = () => {
    try {
      return safeStorage.isEncryptionAvailable();
    } catch {
      return false;
    }
  };
  return {
    async load() {
      if (memory) return memory;
      if (!encrypted()) return undefined;
      try {
        const sealed = await readFile(file);
        memory = readTokens(JSON.parse(safeStorage.decryptString(sealed)));
      } catch {
        memory = undefined;
      }
      return memory;
    },
    async save(tokens) {
      memory = tokens;
      if (!encrypted()) return;
      await mkdir(dirname(file), { recursive: true });
      const temp = `${file}.tmp`;
      await writeFile(temp, safeStorage.encryptString(JSON.stringify(tokens)), {
        mode: 0o600,
      });
      await rename(temp, file);
    },
    async clear() {
      memory = undefined;
      await rm(file, { force: true });
    },
  };
}

export type SkydivePhase =
  | "idle"
  | "connecting"
  | "listening"
  | "working"
  | "confirming"
  | "done"
  | "error";

/** The helper's `snapshot`: where its run is, the microphone's level, and an action waiting for the person. */
export interface SkydiveSnapshot {
  sessionGen: number;
  rev: number;
  phase: SkydivePhase;
  activity: string;
  agentMessage: string;
  dryRun: boolean;
  micOn: boolean;
  micRms: number;
  confirmId: string;
  confirmAction: string;
  confirmRemainingMs: number;
  confirmTotalMs: number;
  lastError: string;
}

const phases = new Set<SkydivePhase>([
  "idle",
  "connecting",
  "listening",
  "working",
  "confirming",
  "done",
  "error",
]);

const count = (value: unknown) =>
  typeof value === "number" && Number.isFinite(value) && value >= 0
    ? Math.min(Math.floor(value), 2_147_483_647)
    : 0;
const words = (value: unknown, max = 2000) =>
  typeof value === "string" ? Array.from(value.trim()).slice(0, max).join("") : "";

export function parseSkydiveSnapshot(m: Record<string, unknown>): SkydiveSnapshot {
  const rms =
    typeof m.mic_rms === "number" && Number.isFinite(m.mic_rms) ? m.mic_rms : 0;
  return {
    sessionGen: count(m.session_gen),
    rev: count(m.rev),
    phase: phases.has(m.phase as SkydivePhase) ? (m.phase as SkydivePhase) : "idle",
    activity: words(m.activity, 2000),
    agentMessage: words(m.agent_message, 2000),
    dryRun: m.dry_run === true,
    micOn: m.mic_on === true,
    micRms: Math.min(1, Math.max(0, rms)),
    confirmId: words(m.confirm_id, 256),
    confirmAction: words(m.confirm_action, 400),
    confirmRemainingMs: count(m.confirm_remaining_ms),
    confirmTotalMs: count(m.confirm_total_ms),
    lastError: words(m.last_error, 400),
  };
}

/** The helper's process, as the host uses it (`child_process.spawn` with pipes). */
export interface SkydiveChild {
  stdin: { write(line: string): unknown; end(): unknown };
  stdout: { on(event: "data", listener: (chunk: Buffer | string) => void): unknown };
  stderr?: { on(event: "data", listener: (chunk: Buffer | string) => void): unknown };
  on(event: "exit" | "error", listener: (...args: unknown[]) => void): unknown;
  kill(): unknown;
}

/** What Settings asks of Skydive's sign-in (`skydive.*` capabilities). */
export interface SkydiveAuthProvider {
  authState(input: void): Promise<SkydiveAuthState>;
  login(input: void): Promise<SkydiveAuthState>;
  cancelLogin(input: void): Promise<SkydiveAuthState>;
  importAuthFile(input: void): Promise<SkydiveAuthState>;
  logout(input: void): Promise<SkydiveAuthState>;
}

export const unavailableSkydiveAuth: SkydiveAuthProvider = {
  authState: async () => ({ revision: 0, status: "unavailable" }),
  login: async () => ({ revision: 0, status: "unavailable" }),
  cancelLogin: async () => ({ revision: 0, status: "unavailable" }),
  importAuthFile: async () => ({ revision: 0, status: "unavailable" }),
  logout: async () => ({ revision: 0, status: "unavailable" }),
};

export interface SkydiveHostOptions {
  /** The helper's path now; undefined where this build or computer has none. */
  path(): string | undefined;
  store: SkydiveTokenStore;
  /** The system browser, for the helper's sign-in page (`open_url`). */
  openUrl(url: string): unknown;
  /** The system's file picker for a Codex `auth.json`. */
  pickAuthFile?: () => Promise<string | undefined>;
  onAuthChanged?: (state: SkydiveAuthState) => void;
  signalingUrl?: string;
  spawn?: (path: string) => SkydiveChild;
  logger?: Pick<typeof log, "info" | "warn">;
}

const MAX_LINE = 1024 * 1024;
const DEFAULT_SIGNALING = "https://chatgpt.com/realtime/sd";

const spawnHost = (path: string): SkydiveChild =>
  spawn(path, [], {
    stdio: ["pipe", "pipe", "pipe"],
    windowsHide: true,
  }) as unknown as SkydiveChild;

/** One SkydiveHost per app: its sign-in, its run, and what it says. */
export class SkydiveHost implements SkydiveAuthProvider {
  #child: SkydiveChild | undefined;
  #ready: Promise<boolean> | undefined;
  #buffer = "";
  #auth: SkydiveAuthState = { revision: 0, status: "signed_out" };
  #loaded = false;
  #stored: SkydiveTokens | undefined;
  #dryRun = false;
  #running = false;
  #lastSessionGen = 0;
  #lastRev = 0;
  #snapshotListeners = new Set<(snapshot: SkydiveSnapshot) => void>();
  #closed = false;

  constructor(private readonly opts: SkydiveHostOptions) {}

  get available() {
    return !this.#closed && this.opts.path() !== undefined;
  }

  /** The run's snapshots, newest as the helper says them; returns the unsubscribe. */
  onSnapshot(listener: (snapshot: SkydiveSnapshot) => void) {
    this.#snapshotListeners.add(listener);
    return () => void this.#snapshotListeners.delete(listener);
  }

  async authState(): Promise<SkydiveAuthState> {
    await this.#load();
    if (!this.available) return this.#setAuth({ status: "unavailable" });
    if (this.#auth.status === "unavailable") this.#setAuth({ status: "signed_out" });
    void this.#ensure();
    return this.#auth;
  }

  async login(): Promise<SkydiveAuthState> {
    if (!(await this.#ensure())) return this.authState();
    this.#write({ type: "auth_login" });
    return this.#setAuth({ status: "pending", error: undefined });
  }

  async cancelLogin(): Promise<SkydiveAuthState> {
    if (!(await this.#ensure())) return this.authState();
    this.#write({ type: "auth_cancel_login" });
    if (this.#auth.status === "pending") this.#setAuth(this.#kept());
    return this.#auth;
  }

  async importAuthFile(): Promise<SkydiveAuthState> {
    if (!(await this.#ensure())) return this.authState();
    const path = await this.opts.pickAuthFile?.();
    if (path) this.#write({ type: "auth_import_file", path });
    return this.#auth;
  }

  async logout(): Promise<SkydiveAuthState> {
    this.#stored = undefined;
    await this.opts.store.clear().catch(() => undefined);
    if (this.#child) this.#write({ type: "auth_logout" });
    return this.#setAuth({
      status: this.available ? "signed_out" : "unavailable",
      email: undefined,
      error: undefined,
    });
  }

  /** Quick Control Computer listens: the helper starts a run, by voice, and the overlay follows its snapshots. */
  async start({ dryRun, prompt = "" }: { dryRun: boolean; prompt?: string }) {
    if (!(await this.#ensure())) return false;
    this.#dryRun = dryRun;
    this.#running = true;
    return this.#write({
      type: "start",
      prompt,
      reasoning: "medium",
      voice_mode: true,
      dry_run: dryRun,
    });
  }

  setDryRun(dryRun: boolean) {
    if (dryRun === this.#dryRun) return;
    this.#dryRun = dryRun;
    if (this.#child) this.#write({ type: "set_dry_run", dry_run: dryRun });
  }

  confirmReply(commandId: string, review: "continued" | "cancelled" | "elapsed") {
    if (!this.#child || !commandId) return;
    this.#write({ type: "confirm_reply", command_id: commandId, review });
  }

  stop() {
    this.#running = false;
    if (this.#child) this.#write({ type: "stop" });
  }

  close() {
    this.#closed = true;
    this.#running = false;
    const child = this.#child;
    this.#child = undefined;
    this.#ready = undefined;
    if (!child) return;
    try {
      child.stdin.write(`${JSON.stringify({ type: "shutdown" })}\n`);
      child.stdin.end();
    } catch {
      child.kill();
    }
  }

  async #load() {
    if (this.#loaded) return;
    this.#loaded = true;
    this.#stored = await this.opts.store.load().catch(() => undefined);
    if (this.#stored && this.#auth.status === "signed_out") this.#setAuth(this.#kept());
  }

  /** What the kept sign-in says, before (or without) the helper's word on it. */
  #kept() {
    const stored = this.#stored;
    return stored
      ? {
          status: "signed_in" as const,
          email: stored.email || undefined,
          error: undefined,
        }
      : { status: "signed_out" as const, email: undefined, error: undefined };
  }

  /** The helper runs, configured and handed the kept sign-in: false where there is none. */
  #ensure(): Promise<boolean> {
    if (this.#closed) return Promise.resolve(false);
    if (this.#ready) return this.#ready;
    const ready = (async () => {
      await this.#load();
      const path = this.opts.path();
      if (!path || this.#closed) {
        this.#setAuth({ status: "unavailable" });
        return false;
      }
      let child: SkydiveChild;
      try {
        child = (this.opts.spawn ?? spawnHost)(path);
      } catch {
        this.#log("warn", "skydive.spawn_failed");
        return false;
      }
      this.#child = child;
      this.#buffer = "";
      child.stdout.on("data", (chunk) => {
        if (this.#child === child) this.#receive(String(chunk));
      });
      child.stderr?.on("data", () => undefined);
      const gone = () => {
        if (this.#child !== child) return;
        this.#child = undefined;
        this.#ready = undefined;
        this.#log("warn", "skydive.exited");
        if (this.#auth.status === "pending") this.#setAuth(this.#kept());
        if (this.#running) {
          this.#running = false;
          this.#lastRev += 1;
          this.#emit({
            ...parseSkydiveSnapshot({}),
            sessionGen: Math.max(1, this.#lastSessionGen),
            rev: this.#lastRev,
            phase: "error",
            lastError: "Skydive stopped.",
          });
        }
      };
      child.on("exit", gone);
      child.on("error", gone);
      this.#write({
        type: "configure",
        mock_mode: false,
        signaling_url: this.opts.signalingUrl ?? DEFAULT_SIGNALING,
        dry_run: this.#dryRun,
      });
      if (this.#stored) this.#write({ type: "auth_set", ...this.#stored });
      return true;
    })();
    this.#ready = ready;
    return ready;
  }

  #write(frame: object) {
    const child = this.#child;
    if (!child) return false;
    try {
      child.stdin.write(`${JSON.stringify(frame)}\n`);
      return true;
    } catch {
      return false;
    }
  }

  #receive(chunk: string) {
    this.#buffer += chunk;
    if (this.#buffer.length > MAX_LINE && !this.#buffer.includes("\n")) {
      this.#buffer = "";
      return;
    }
    let newline = this.#buffer.indexOf("\n");
    while (newline >= 0) {
      const line = this.#buffer.slice(0, newline).trim();
      this.#buffer = this.#buffer.slice(newline + 1);
      newline = this.#buffer.indexOf("\n");
      if (!line) continue;
      let message: unknown;
      try {
        message = JSON.parse(line);
      } catch {
        this.#log("warn", "skydive.bad_line");
        continue;
      }
      if (message && typeof message === "object")
        this.#handle(message as Record<string, unknown>);
    }
  }

  #handle(m: Record<string, unknown>) {
    switch (m.type) {
      case "ready":
        this.#log("info", "skydive.ready");
        return;
      case "open_url": {
        const url = typeof m.url === "string" ? URL.parse(m.url) : null;
        if (url && url.protocol === "https:") this.opts.openUrl(url.href);
        return;
      }
      case "auth_state": {
        const status = m.status;
        if (
          status !== "signed_out" &&
          status !== "pending" &&
          status !== "signed_in" &&
          status !== "error"
        )
          return;
        const email = words(m.email, 320);
        const error = words(m.error, 400);
        this.#setAuth({
          status,
          email:
            email ||
            (status === "signed_in" ? this.#stored?.email || undefined : undefined),
          error: status === "error" ? error || undefined : undefined,
        });
        return;
      }
      case "auth_tokens": {
        const tokens = readTokens(m);
        if (!tokens) return;
        this.#stored = tokens;
        void this.opts.store
          .save(tokens)
          .catch(() => this.#log("warn", "skydive.store_failed"));
        return;
      }
      case "snapshot": {
        const snapshot = parseSkydiveSnapshot(m);
        if (snapshot.sessionGen > this.#lastSessionGen)
          this.#lastSessionGen = snapshot.sessionGen;
        if (snapshot.rev > this.#lastRev) this.#lastRev = snapshot.rev;
        if (
          snapshot.phase === "done" ||
          snapshot.phase === "error" ||
          snapshot.phase === "idle"
        )
          this.#running = false;
        this.#emit(snapshot);
        return;
      }
      default:
        return;
    }
  }

  #emit(snapshot: SkydiveSnapshot) {
    for (const listener of this.#snapshotListeners) listener(snapshot);
  }

  #setAuth(next: {
    status: SkydiveAuthState["status"];
    email?: string | undefined;
    error?: string | undefined;
  }) {
    const email = "email" in next ? next.email : this.#auth.email;
    const error = "error" in next ? next.error : this.#auth.error;
    const state: SkydiveAuthState = {
      revision: this.#auth.revision + 1,
      status: next.status,
      ...(email && next.status === "signed_in" ? { email } : {}),
      ...(error && next.status === "error" ? { error } : {}),
    };
    const same =
      state.status === this.#auth.status &&
      state.email === this.#auth.email &&
      state.error === this.#auth.error;
    if (same) return this.#auth;
    this.#auth = state;
    this.opts.onAuthChanged?.(state);
    return state;
  }

  /** Only the kind of event goes to the log: never a token, an email or a prompt. */
  #log(level: "info" | "warn", event: string) {
    try {
      (this.opts.logger ?? log)[level](event);
    } catch {
      // Logging never stops the helper's protocol.
    }
  }
}
