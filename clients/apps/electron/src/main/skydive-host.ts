import { StringDecoder } from "node:string_decoder";
import { randomUUID } from "node:crypto";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import type { SkydiveAuthState } from "@comma/native-bridge";
import log from "electron-log/main";
import { realMainClock, type MainClock } from "./clock";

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
  sub?: string;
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
    ...(text("sub", 512) ? { sub: text("sub", 512) } : {}),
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
  paused?: boolean;
  annotationsCount?: number;
  online: boolean;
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
    paused: m.paused_by_user === true,
    annotationsCount: count(m.annotations_count),
    online: m.online === true,
    micOn: m.mic_on === true,
    micRms: Math.min(1, Math.max(0, rms)),
    confirmId: words(m.confirm_id, 256),
    confirmAction: words(m.confirm_action, 8192),
    confirmRemainingMs: count(m.confirm_remaining_ms),
    confirmTotalMs: count(m.confirm_total_ms),
    lastError: words(m.last_error, 400),
  };
}

interface TextStatus {
  sessionGen: number;
  submissionId: string;
  status: "queued" | "sent" | "accepted" | "failed" | "unconfirmed";
  text?: string;
  error?: string;
}

/** The helper's process, as the host uses it (`child_process.spawn` with pipes). */
export interface SkydiveChild {
  stdin: {
    write(line: string, callback?: (error?: Error | null) => void): unknown;
    on?(event: "error", listener: () => void): unknown;
    end(): unknown;
  };
  stdout: { on(event: "data", listener: (chunk: Buffer | string) => void): unknown };
  stderr?: { on(event: "data", listener: (chunk: Buffer | string) => void): unknown };
  on(event: "exit" | "error", listener: (...args: unknown[]) => void): unknown;
  once(event: "exit" | "close", listener: () => void): unknown;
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
  clock?: MainClock;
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
const EXCLUDED_WINDOWS = [
  "Quick Control Computer",
  "QuickChatHost",
  "Comma Quick Chat",
];
const EXCLUDED_BUNDLES = ["surf.comma.QuickChatHost"];

function skydiveLogDir(): string {
  if (process.platform === "darwin") return join(homedir(), "Library/Logs/Comma");
  if (process.platform === "win32" && process.env.LOCALAPPDATA)
    return join(process.env.LOCALAPPDATA, "Comma", "logs");
  return "";
}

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
  #authGen = 0;
  #logoutCount = 0;
  #storage: Promise<void> | undefined;
  #auth: SkydiveAuthState = { revision: 0, status: "signed_out" };
  #loadPromise: Promise<void> | undefined;
  #stoppedGen = -1;
  #acceptingRun = false;
  #pendingStops = 0;
  #stopCount = 0;
  #inFlight = new Map<string, { text: string; generation: number }>();
  #submissionGen = 0;
  #onlineDone = false;
  #textListeners = new Set<(event: TextStatus) => void>();
  #stored: SkydiveTokens | undefined;
  #reasoning = "medium";
  #dryRun = false;
  #allowSensitive = false;
  #running = false;
  // Each new helper starts at generation one.
  #genOffset = 0;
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
    const generation = this.#logoutCount;
    if (!(await this.#ensure()) || generation !== this.#logoutCount)
      return this.authState();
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
    const generation = this.#logoutCount;
    if (!(await this.#ensure())) return this.authState();
    const path = await this.opts.pickAuthFile?.();
    if (path && generation === this.#logoutCount)
      this.#write({ type: "auth_import_file", path });
    return this.#auth;
  }

  async logout(): Promise<SkydiveAuthState> {
    this.#logoutCount++;
    this.#loadPromise = Promise.resolve();
    if (this.#lastSessionGen > this.#stoppedGen) {
      this.#emit({
        ...parseSkydiveSnapshot({}),
        phase: "idle",
        sessionGen: this.#lastSessionGen,
        rev: ++this.#lastRev,
      });
    }
    this.#forgetRun();
    this.#stored = undefined;
    if (this.#child) {
      this.#authGen++;
      if (this.#write({ type: "auth_logout" })) this.#pendingStops++;
    }
    this.#setAuth({
      status: this.available ? "signed_out" : "unavailable",
      email: undefined,
      error: undefined,
    });
    await this.#persist(() => this.opts.store.clear());
    return this.#auth;
  }

  #persist(write: () => Promise<void>) {
    const pending = this.#storage ? this.#storage.then(write) : write();
    this.#storage = pending.catch(() => this.#log("warn", "skydive.store_failed"));
    return this.#storage;
  }

  /** Quick Control Computer listens: the helper starts a run, by voice, and the overlay follows its snapshots. */
  async start({ dryRun, prompt = "" }: { dryRun: boolean; prompt?: string }) {
    const stop = this.#stopCount;
    if (!(await this.#ensure()) || stop !== this.#stopCount) return false;
    this.#dryRun = dryRun;
    const written = this.#write({
      type: "start",
      prompt,
      reasoning: this.#reasoning,
      voice_mode: true,
      dry_run: dryRun,
    });
    if (written) {
      if (!this.#running) this.#inFlight.clear();
      this.#expectRun();
    }
    return written;
  }

  #expectRun() {
    this.#acceptingRun = true;
    this.#running = true;
  }

  #localGen() {
    return Math.max(1, this.#lastSessionGen, this.#stoppedGen + 1);
  }

  setReasoning(reasoning: "low" | "medium" | "high") {
    if (this.#reasoning === reasoning) return;
    this.#reasoning = reasoning;
    if (this.#child) this.#write({ type: "set_reasoning", reasoning });
  }

  onTextStatus(listener: (event: TextStatus) => void) {
    this.#textListeners.add(listener);
    return () => void this.#textListeners.delete(listener);
  }

  #delivery(
    submissionId: string,
    status: TextStatus["status"],
    error?: string,
    sessionGen = this.#localGen()
  ) {
    const text = this.#inFlight.get(submissionId)?.text;
    if (text === undefined) return;
    if (status !== "queued" && status !== "sent") this.#inFlight.delete(submissionId);
    const event: TextStatus = {
      sessionGen,
      submissionId,
      status,
    };
    if (status === "failed" || status === "unconfirmed") {
      event.text = text;
      event.error =
        error ||
        (status === "failed"
          ? "Failed to send follow-up."
          : "Delivery unconfirmed. Check before resending.");
    }
    for (const listener of this.#textListeners) listener(event);
  }

  sendText(text: string, submissionId: string = randomUUID()) {
    if (!submissionId) submissionId = randomUUID();
    if (this.#inFlight.has(submissionId)) return;
    // A completed task can still accept an append on the current channel.
    if (!this.#running && !this.#onlineDone)
      this.#submissionGen = this.#lastSessionGen + 1;
    this.#inFlight.set(submissionId, { text, generation: this.#submissionGen });
    // A false return from Node's Writable.write signals backpressure, not rejection.
    const failed = () => this.#delivery(submissionId, "failed");
    if (
      this.#inFlight.size > 64 ||
      !this.#write({ type: "send_text", text, submission_id: submissionId }, failed)
    ) {
      failed();
    } else if (this.#inFlight.has(submissionId)) {
      this.#expectRun();
    }
  }

  control(action: string, value: string) {
    if (action === "send_text") return this.sendText(value);
    if (!this.#child) return;
    if (action === "pause" || action === "resume" || action === "clear_annotations")
      this.#write({ type: action });
    if (action === "set_mic") this.#write({ type: action, on: value === "1" });
  }

  setDryRun(dryRun: boolean) {
    if (dryRun === this.#dryRun) return;
    this.#dryRun = dryRun;
    if (this.#child) this.#write({ type: "set_dry_run", dry_run: dryRun });
  }

  /** Settings' unrestricted switch: each new helper hears it before anything runs, off or on. */
  setAllowSensitive(allow: boolean) {
    if (allow === this.#allowSensitive) return;
    this.#allowSensitive = allow;
    this.#tellAllowSensitive();
  }

  #tellAllowSensitive() {
    this.#write({ type: "set_allow_sensitive", allow: this.#allowSensitive });
  }

  confirmReply(commandId: string, review: "continued" | "cancelled" | "elapsed") {
    if (!this.#child || !commandId) return;
    this.#write({ type: "confirm_reply", command_id: commandId, review });
  }

  #forgetRun() {
    this.#stopCount++;
    this.#acceptingRun = false;
    this.#onlineDone = false;
    this.#stoppedGen = Math.max(this.#stoppedGen, this.#lastSessionGen);
    this.#running = false;
    this.#inFlight.clear();
  }

  stop() {
    this.#forgetRun();
    if (this.#child && this.#write({ type: "stop" })) this.#pendingStops++;
  }

  close() {
    this.#closed = true;
    this.#pendingStops = 0;
    this.#forgetRun();
    const child = this.#child;
    this.#child = undefined;
    this.#ready = undefined;
    if (!child) return;
    const kill = () => {
      try {
        child.kill();
      } catch {
        // The helper may have already exited.
      }
    };
    let cancelTimer: (() => void) | undefined;
    let exited = false;
    const clear = () => {
      exited = true;
      cancelTimer?.();
    };
    try {
      child.once("exit", clear);
      child.once("close", clear);
      child.stdin.write(`${JSON.stringify({ type: "shutdown" })}\n`);
      child.stdin.end();
      if (!exited) {
        cancelTimer = (this.opts.clock ?? realMainClock).setTimer(3000, kill);
      }
    } catch {
      cancelTimer?.();
      if (!exited) kill();
    }
  }

  #load() {
    return (this.#loadPromise ??= this.#readStore());
  }

  async #readStore() {
    const generation = this.#logoutCount;
    let stored: SkydiveTokens | undefined;
    try {
      stored = await this.opts.store.load();
    } catch {
      stored = undefined;
    }
    if (generation !== this.#logoutCount) return;
    this.#stored = stored;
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
      this.#authGen = 0;
      this.#child = child;
      this.#buffer = "";
      const decoder = new StringDecoder("utf8");
      child.stdout.on("data", (chunk) => {
        if (this.#child === child)
          this.#receive(typeof chunk === "string" ? chunk : decoder.write(chunk));
      });
      child.stderr?.on("data", () => undefined);
      const gone = () => {
        if (this.#child !== child) return;
        this.#child = undefined;
        this.#ready = undefined;
        this.#log("warn", "skydive.exited");
        for (const id of this.#inFlight.keys()) this.#delivery(id, "unconfirmed");
        if (this.#auth.status === "pending") this.#setAuth(this.#kept());
        if (this.#running) {
          this.#running = false;
          const exitGen = this.#localGen();
          this.#lastSessionGen = exitGen;
          this.#lastRev += 1;
          this.#emit({
            ...parseSkydiveSnapshot({}),
            sessionGen: exitGen,
            rev: this.#lastRev,
            phase: "error",
            lastError: "Skydive stopped.",
          });
        }
        this.#acceptingRun = false;
        this.#pendingStops = 0;
        this.#genOffset = Math.max(
          this.#genOffset,
          this.#lastSessionGen,
          this.#stoppedGen
        );
      };
      child.stdin.on?.("error", gone);
      child.on("exit", gone);
      child.on("error", gone);
      this.#write({
        type: "configure",
        mock_mode: false,
        signaling_url: this.opts.signalingUrl ?? DEFAULT_SIGNALING,
        dry_run: this.#dryRun,
        exclude_windows: EXCLUDED_WINDOWS,
        exclude_bundles: EXCLUDED_BUNDLES,
        log_dir: skydiveLogDir(),
      });
      this.#tellAllowSensitive();
      if (this.#stored) this.#write({ type: "auth_set", ...this.#stored });
      return true;
    })();
    this.#ready = ready;
    return ready;
  }

  #write(frame: object, failed?: () => void) {
    const child = this.#child;
    if (!child) return false;
    try {
      child.stdin.write(`${JSON.stringify(frame)}\n`, (error) => {
        if (error && this.#child === child) failed?.();
      });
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
        if ((m.auth_gen ?? 0) !== this.#authGen) return;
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
        if (status === "signed_out" && error) {
          this.#stored = undefined;
          void this.#persist(() => this.opts.store.clear());
        }
        this.#setAuth({
          status,
          email:
            email ||
            (status === "signed_in" ? this.#stored?.email || undefined : undefined),
          error:
            status === "error" || status === "signed_out"
              ? error || undefined
              : undefined,
        });
        return;
      }
      case "auth_tokens": {
        if ((m.auth_gen ?? 0) !== this.#authGen) return;
        const tokens = readTokens(m);
        if (!tokens) return;
        this.#stored = tokens;
        void this.#persist(() => this.opts.store.save(tokens));
        return;
      }
      case "text_status": {
        const { submission_id: id, status, session_gen: gen } = m;
        if (
          this.#pendingStops > 0 ||
          !this.#acceptingRun ||
          typeof id !== "string" ||
          typeof gen !== "number" ||
          gen + this.#genOffset !== this.#localGen() ||
          gen + this.#genOffset <= this.#stoppedGen
        )
          return;
        if (
          status === "queued" ||
          status === "sent" ||
          status === "accepted" ||
          status === "failed" ||
          status === "unconfirmed"
        )
          this.#delivery(
            id,
            status,
            typeof m.error === "string" ? m.error : undefined,
            gen + this.#genOffset
          );
        return;
      }
      case "snapshot": {
        const snapshot = parseSkydiveSnapshot(m);
        snapshot.sessionGen += this.#genOffset;
        // Each stop or logout produces one idle snapshot in command order.
        // A follow-up after done can reuse the channel, so only the helper knows which generation stopped.
        if (this.#pendingStops > 0) {
          if (snapshot.phase === "idle") {
            this.#pendingStops--;
            if (snapshot.sessionGen > this.#lastSessionGen)
              this.#lastRev = snapshot.rev;
            else if (snapshot.sessionGen === this.#lastSessionGen)
              this.#lastRev = Math.max(this.#lastRev, snapshot.rev);
            this.#lastSessionGen = Math.max(this.#lastSessionGen, snapshot.sessionGen);
            this.#stoppedGen = Math.max(this.#stoppedGen, snapshot.sessionGen);
          }
          return;
        }
        if (!this.#acceptingRun) return;
        if (
          snapshot.sessionGen < this.#lastSessionGen ||
          snapshot.sessionGen <= this.#stoppedGen
        )
          return;
        if (
          snapshot.sessionGen === this.#lastSessionGen &&
          snapshot.rev < this.#lastRev
        )
          return;
        const unresolved: string[] = [];
        if (
          snapshot.sessionGen > this.#lastSessionGen &&
          this.#lastSessionGen > this.#stoppedGen &&
          this.#lastSessionGen > 0
        ) {
          for (const [id, entry] of this.#inFlight) {
            if (entry.generation !== snapshot.sessionGen) unresolved.push(id);
          }
        }
        this.#onlineDone = snapshot.phase === "done" && snapshot.online === true;
        this.#submissionGen = snapshot.sessionGen;
        this.#lastSessionGen = snapshot.sessionGen;
        this.#lastRev = snapshot.rev;
        this.#running = !(
          snapshot.phase === "done" ||
          snapshot.phase === "error" ||
          snapshot.phase === "idle"
        );
        if (snapshot.phase === "idle") this.#inFlight.clear();
        this.#emit(snapshot);
        // Let the overlay switch generations before publishing recoverable text.
        for (const id of unresolved)
          this.#delivery(id, "unconfirmed", undefined, snapshot.sessionGen);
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
