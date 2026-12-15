// Single-attachment Home call file deliveries -> FileCardPresenter (windowCorner, copy/drag).
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { constants as fsConstants } from "node:fs";
import { access, mkdir, open, readdir, realpath, rm, stat } from "node:fs/promises";
import { homedir as osHomedir } from "node:os";
import { basename, extname, join } from "node:path";
import type {
  CallFileDelivery,
  ChatAppendedValue,
  VoiceCallFile,
  VoiceCallValue,
} from "@comma/core/contract";
import type { MainClock } from "../clock";
import { sanitizeDownloadFileName } from "../modules/files/downloads";
import type { FileCardShow } from "./file-card-host-bridge";
import type { FileCardPresenter, FileCardSlotEvent } from "./file-card-presenter";

export const CALL_DELIVERY_MAX_BYTES = 25 * 1024 * 1024;
export const CALL_DELIVERY_AUTO_DISMISS_MS = 45_000;
export const CALL_DELIVERY_TTL_MS = 24 * 60 * 60 * 1000;
export const CALL_DELIVERY_DEDUPE_MAX = 64;
export const CALL_DELIVERY_MAX_IN_FLIGHT = 4;
const OPEN_FLAGS =
  fsConstants.O_CREAT |
  fsConstants.O_EXCL |
  fsConstants.O_WRONLY |
  (fsConstants.O_NOFOLLOW ?? 0);
const IMG_EXT = /^(png|jpe?g|gif|webp|bmp|heic|heif|tiff?)$/u;
const SENSITIVE_HOME_PATHS = [
  ".ssh",
  ".aws",
  ".gnupg",
  ".kube",
  ".netrc",
  ".npmrc",
  ".config/gh",
  ".docker/config.json",
  ".git-credentials",
  ".config/gcloud",
  ".zsh_history",
  ".bash_history",
  ".python_history",
  "library/keychains",
  "library/cookies",
];
const isSensitiveHomeRel = (rel: string) => {
  const low = rel.toLowerCase();
  return SENSITIVE_HOME_PATHS.some((p) => low === p || low.startsWith(`${p}/`));
};
const CTRL_OR_BIDI = /[\p{Cc}\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/gu;
const cleanDisplay = (raw: string | undefined, fallback: string) =>
  (raw ?? "").replace(CTRL_OR_BIDI, "").trim() || fallback;
const COPY_AS =
  "on run argv\nset the clipboard to POSIX file (item 1 of argv)\nend run";
const noop = () => {};
const rmTree = (p: string) => rm(p, { recursive: true, force: true }).catch(noop);
const lsDir = (d: string) => readdir(d).catch(() => [] as string[]);
const seg = (s: string) => s.replace(/[^A-Za-z0-9._-]/gu, "_").slice(0, 80) || "item";
const hash = (k: string | null) =>
  k ? createHash("sha256").update(k).digest("hex").slice(0, 16) : "anon";
const macRun = (bin: string, args: string[], nonDarwin = false) =>
  process.platform === "darwin"
    ? new Promise<boolean>((r) => execFile(bin, args, { timeout: 3_000 }, (e) => r(!e)))
    : Promise.resolve(nonDarwin);

export function sanitizeCallDeliveryFileName(raw: string): string {
  const leaf = (raw.split(/[/\\]/u).pop() ?? "")
    .replace(CTRL_OR_BIDI, "")
    .replace(/\.\.+/gu, ".");
  const clean = sanitizeDownloadFileName(leaf);
  return clean === "download" && !/download/iu.test(leaf) ? "file" : clean;
}
type ThumbFn = (
  p: string,
  s: { width: number; height: number }
) => Promise<{ isEmpty(): boolean; toPNG(): Buffer }>;
export interface CallDeliveryPresenterDeps {
  clock: MainClock;
  cacheDir: string;
  fileCardPresenter: FileCardPresenter;
  fetchAttachment: (path: string, signal: AbortSignal) => Promise<Response>;
  copyFile?: ((filePath: string) => Promise<boolean>) | undefined;
  createThumbnail?: ThumbFn | undefined;
  applyQuarantine?: (filePath: string, nowMs: number) => Promise<boolean>;
  openFile?: typeof open;
  keepHomeAlive?: (workspaceId: string) => () => void;
  deviceId?: ((workspaceId: string) => string | undefined) | undefined;
  homedir?: (() => string) | undefined;
  resolveRealPath?: ((filePath: string) => Promise<string>) | undefined;
  locale?: () => string;
  appearance?: (() => FileCardShow["appearance"]) | undefined;
}

export class CallDeliveryPresenter {
  readonly #d: CallDeliveryPresenterDeps;
  #callId: string | null = null;
  #lastCall: VoiceCallValue | null = null;
  #ws: string | null = null;
  #locked = false;
  #acct: string | null = null;
  #seen = new Set<string>();
  #inFlight = new Map<string, { ac: AbortController; done: Promise<void> }>();
  #localInFlight = new Map<string, { ac: AbortController; done: Promise<void> }>();
  #queue: CallFileDelivery[] = [];
  #cardId: string | undefined;
  #homeStop: (() => void) | undefined;
  #disposed = false;
  constructor(deps: CallDeliveryPresenterDeps) {
    this.#d = deps;
  }
  async whenIdle(): Promise<void> {
    while (this.#inFlight.size > 0 || this.#localInFlight.size > 0)
      await Promise.all(
        [...this.#inFlight.values(), ...this.#localInFlight.values()].map((x) => x.done)
      );
  }
  onVoiceCall(call: VoiceCallValue): void {
    if (this.#disposed) return;
    const next =
      call.phase === "connected" || call.phase === "reconnecting" ? call.callId : null;
    const prev = this.#callId;
    this.#callId = next;
    if (!next) return this.#stop(false);
    this.#lastCall = call;
    if (prev && prev !== next) this.#abort();
    if (call.phase === "connected" && call.workspace && this.#ws !== call.workspace) {
      this.#homeStop?.();
      this.#ws = call.workspace;
      this.#homeStop = this.#d.keepHomeAlive?.(call.workspace);
    }
    this.#dispatchLocalFiles(next, call);
  }
  onLocalDeviceChanged(): void {
    if (this.#disposed || !this.#callId || !this.#lastCall?.files?.length) return;
    this.#dispatchLocalFiles(this.#callId, this.#lastCall);
  }
  #dispatchLocalFiles(callId: string, call: VoiceCallValue): void {
    if (!call.files?.length) return;
    if (this.#locked) {
      for (const f of call.files) this.#markSeen(`local:${callId}:${f.id}`);
      return;
    }
    const localDev = call.workspace ? this.#d.deviceId?.(call.workspace) : undefined;
    if (!localDev) return;
    for (const f of call.files) {
      if (f.deviceId !== localDev) continue;
      const key = `local:${callId}:${f.id}`;
      if (this.#seen.has(key)) continue;
      this.#markSeen(key);
      void this.#presentLocal(callId, f, key);
    }
  }
  onLockScreen(locked: boolean): void {
    if (this.#disposed || this.#locked === locked) return;
    this.#locked = locked;
    if (!locked) return;
    if (this.#callId && this.#lastCall?.files?.length)
      for (const f of this.#lastCall.files)
        this.#markSeen(`local:${this.#callId}:${f.id}`);
    this.#abort();
    this.#hide("screen_locked", true);
  }
  onAccountChanged(acct: string | null): void {
    if (this.#disposed || this.#acct === acct) return;
    const prev = this.#acct;
    this.#acct = acct;
    this.#callId = null;
    this.#stop(false);
    this.#hide("account_changed", true);
    this.#seen.clear();
    if (prev) void rmTree(join(this.#d.cacheDir, "call-deliveries", hash(prev)));
  }
  onAppended(appended: ChatAppendedValue): void {
    const list = appended.callFileDeliveries;
    if (this.#disposed || !this.#callId || this.#locked || !list?.length) return;
    for (const d of list) {
      if (
        d.voiceCallId !== this.#callId ||
        d.sizeBytes > CALL_DELIVERY_MAX_BYTES ||
        this.#seen.has(d.messageId)
      )
        continue;
      this.#markSeen(d.messageId);
      if (this.#inFlight.size < CALL_DELIVERY_MAX_IN_FLIGHT) void this.#dl(d);
      else if (this.#queue.length < CALL_DELIVERY_DEDUPE_MAX) this.#queue.push(d);
    }
  }
  async cleanupExpired(): Promise<void> {
    const root = join(this.#d.cacheDir, "call-deliveries");
    const cut = this.#d.clock.now() - CALL_DELIVERY_TTL_MS;
    for (const a of await lsDir(root))
      for (const e of await lsDir(join(root, a))) {
        const p = join(root, a, e);
        if (((await stat(p).catch(() => undefined))?.mtimeMs ?? Infinity) < cut)
          await rmTree(p);
      }
  }
  dispose(): void {
    if (this.#disposed) return;
    this.#disposed = true;
    this.#stop(true);
  }
  #markSeen(key: string) {
    this.#seen.add(key);
    if (this.#seen.size > CALL_DELIVERY_DEDUPE_MAX)
      this.#seen.delete(this.#seen.values().next().value!);
  }
  #stop(hide: boolean) {
    this.#lastCall = null;
    this.#abort();
    this.#homeStop?.();
    this.#homeStop = undefined;
    this.#ws = null;
    if (hide) this.#hide("disposed", true);
  }
  #abort() {
    for (const x of this.#inFlight.values()) x.ac.abort();
    for (const x of this.#localInFlight.values()) x.ac.abort();
    this.#inFlight.clear();
    this.#localInFlight.clear();
    this.#queue.length = 0;
  }
  #pump() {
    if (this.#disposed || this.#locked || !this.#callId) return;
    while (
      this.#inFlight.size < CALL_DELIVERY_MAX_IN_FLIGHT &&
      this.#queue.length > 0
    ) {
      const next = this.#queue.shift()!;
      if (next.voiceCallId === this.#callId) void this.#dl(next);
    }
  }
  #hide(reason: string, immediate: boolean, id = this.#cardId) {
    if (id) this.#d.fileCardPresenter.hideExplicit(id, { immediate, reason });
    if (id === this.#cardId) this.#cardId = undefined;
  }
  async #dl(d: CallFileDelivery): Promise<void> {
    const ac = new AbortController();
    let done!: () => void;
    const entry = { ac, done: new Promise<void>((r) => (done = r)) };
    this.#inFlight.set(d.messageId, entry);
    const api = `/v1/comma/groups/${encodeURIComponent(d.groupId)}/conversations/${encodeURIComponent(d.conversationId)}/messages/${encodeURIComponent(d.messageId)}/attachments/${d.attachmentIndex}`;
    const name = sanitizeCallDeliveryFileName(d.fileName);
    const dir = join(
      this.#d.cacheDir,
      "call-deliveries",
      hash(this.#acct),
      seg(d.messageId)
    );
    const file = join(dir, name);
    let created = false,
      bodyConsumed = false,
      res: Response | undefined;
    try {
      res = await this.#d.fetchAttachment(api, ac.signal);
      if (
        !res.ok ||
        !res.body ||
        ac.signal.aborted ||
        Number(res.headers.get("content-length") ?? "0") > CALL_DELIVERY_MAX_BYTES
      )
        return;
      await mkdir(dir, { recursive: true, mode: 0o700 });
      const fh = await (this.#d.openFile ?? open)(file, OPEN_FLAGS, 0o600);
      created = true;
      let n = 0;
      try {
        bodyConsumed = true;
        for await (const chunk of res.body) {
          if (ac.signal.aborted || (n += chunk.byteLength) > CALL_DELIVERY_MAX_BYTES)
            throw new Error("abort");
          for (let off = 0; off < chunk.byteLength; ) {
            const { bytesWritten } = await fh.write(chunk, off, chunk.byteLength - off);
            if (bytesWritten === 0) throw new Error("short_write");
            off += bytesWritten;
          }
        }
      } finally {
        await fh.close().catch(noop);
      }
      const stale = () =>
        this.#disposed ||
        this.#locked ||
        ac.signal.aborted ||
        this.#callId !== d.voiceCallId;
      if (stale()) throw new Error("stale");
      const now = this.#d.clock.now();
      const q = `0083;${Math.floor(now / 1000).toString(16)};Comma;`;
      const qJob =
        this.#d.applyQuarantine?.(file, now) ??
        macRun("/usr/bin/xattr", ["-w", "com.apple.quarantine", q, file], true);
      if (!(await qJob.catch(() => false)) || stale()) throw new Error("quarantine");
      created = false;
      this.#showCard(`call:${d.messageId}`, name, file, d.mimeType, undefined, true);
    } catch {
      if (created) await rmTree(file);
    } finally {
      if (res?.body && !bodyConsumed) await res.body.cancel().catch(noop);
      if (this.#inFlight.get(d.messageId) === entry) this.#inFlight.delete(d.messageId);
      this.#pump();
      done();
    }
  }
  async #presentLocal(callId: string, f: VoiceCallFile, key: string): Promise<void> {
    const ac = new AbortController();
    let done!: () => void;
    const entry = { ac, done: new Promise<void>((r) => (done = r)) };
    this.#localInFlight.set(key, entry);
    const acct = this.#acct;
    const stale = () =>
      this.#disposed ||
      this.#locked ||
      ac.signal.aborted ||
      this.#callId !== callId ||
      this.#acct !== acct;
    try {
      const homeRaw = this.#d.homedir?.() ?? osHomedir();
      if (!homeRaw) return;
      const expanded = f.path.startsWith("~/")
        ? join(homeRaw, f.path.slice(2))
        : f.path;
      const rp = this.#d.resolveRealPath ?? realpath;
      const [homeReal, realPath] = await Promise.all([rp(homeRaw), rp(expanded)]);
      const prefix = homeReal.replace(/\/+$/u, "");
      if (!prefix || !realPath.startsWith(`${prefix}/`)) return;
      if (isSensitiveHomeRel(realPath.slice(prefix.length + 1))) return;
      const st = await stat(realPath);
      if (!st.isFile()) return;
      await access(realPath, fsConstants.R_OK);
      if (stale()) return;
      this.#showCard(
        key,
        cleanDisplay(basename(realPath), "file"),
        realPath,
        "",
        f.label,
        st.size <= CALL_DELIVERY_MAX_BYTES
      );
    } catch {
      // Invalid, missing, or unreadable local file: ignore without modifying it.
    } finally {
      if (this.#localInFlight.get(key) === entry) this.#localInFlight.delete(key);
      done();
    }
  }
  #showCard(
    cardId: string,
    fileName: string,
    filePath: string,
    mimeType: string,
    label: string | undefined,
    allowThumb: boolean
  ) {
    const ext = extname(fileName).replace(/^\./u, "").toLowerCase();
    const isImg = mimeType.toLowerCase().startsWith("image/") || IMG_EXT.test(ext);
    const zh = (this.#d.locale?.() ?? "en").toLowerCase().startsWith("zh");
    if (
      !this.#d.fileCardPresenter.showExplicit(
        {
          cardId,
          fileName,
          fileExtension: ext,
          fileKind: isImg ? "image" : "file",
          filePath,
          reason: cleanDisplay(label, zh ? "通话中发来" : "Sent during call"),
          sourceLabel: "Comma",
          ageLabel: "",
          thumbnailPngBase64: null,
          actionMode: "copy_or_drag",
          primaryActionLabel: zh ? "复制文件" : "Copy",
          dismissLabel: zh ? "关闭" : "Dismiss",
          appearance: this.#d.appearance?.() ?? "system",
          placement: "windowCorner",
          autoDismissMs: CALL_DELIVERY_AUTO_DISMISS_MS,
        },
        (ev: FileCardSlotEvent) => {
          if (ev.type === "closed" || ev.type === "skipped" || ev.type === "exited") {
            if (this.#cardId === cardId) this.#cardId = undefined;
            return;
          }
          if (ev.type !== "action") return;
          if (ev.action === "dismiss" || ev.action === "drag_completed")
            return this.#hide(ev.action, false, cardId);
          if (ev.action === "copy" || ev.action === "attach") {
            void (
              this.#d.copyFile?.(filePath) ??
              macRun("/usr/bin/osascript", ["-e", COPY_AS, "--", filePath])
            ).catch(() => false);
            this.#hide("copied", false, cardId);
          }
        }
      )
    )
      return;
    this.#cardId = cardId;
    if (!isImg || !allowThumb || !this.#d.createThumbnail) return;
    void this.#d
      .createThumbnail(filePath, { width: 144, height: 144 })
      .then((img) => {
        if (!this.#disposed && this.#cardId === cardId && !img.isEmpty())
          this.#d.fileCardPresenter.updateThumbnail(
            "explicit",
            cardId,
            img.toPNG().toString("base64")
          );
      })
      .catch(noop);
  }
}
