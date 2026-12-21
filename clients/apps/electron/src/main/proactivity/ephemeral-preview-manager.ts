// Keep drafts in memory. Revalidate their revision and lease both at renewal and before committing a save.
import { basename, dirname, join } from "node:path";
import { close, fsync, open as openFd, rename, unlink, write } from "node:fs";
import { randomBytes } from "node:crypto";
import { promisify } from "node:util";

import {
  decodeValidatedImage,
  noProactiveDraftPreviewState,
  PROACTIVE_IMAGE_EXTENSIONS,
  type ProactiveDraftPreview,
  type ProactiveDraftPreviewState,
} from "@comma/native-bridge";

import type { MainClock } from "../clock";
import type { AuthEpochFence } from "./anchor-trigger";
import type {
  ApiResult,
  ProactiveApi,
  ProactiveDraftPreviewLease,
} from "./proactive-api";

export const LEASE_RENEW_AHEAD_MS = 5_000;
export const LEASE_RENEW_MIN_MS = 1_000;
export const PREVIEW_REQUEST_TIMEOUT_MS = 10_000;
export const DEFAULT_UNDO_WINDOW_MS = 10_000;

export interface AtomicFs {
  open(path: string, flags: string, mode: number): Promise<number>;
  write(fd: number, data: Uint8Array): Promise<void>;
  fsync(fd: number): Promise<void>;
  close(fd: number): Promise<void>;
  rename(from: string, to: string): Promise<void>;
  unlink(path: string): Promise<void>;
}

const openAsync = promisify(openFd);
const writeAsync = promisify(write);
const fsyncAsync = promisify(fsync);
const closeAsync = promisify(close);
const renameAsync = promisify(rename);
const unlinkAsync = promisify(unlink);

export const nodeAtomicFs: AtomicFs = {
  open: (path, flags, mode) => openAsync(path, flags, mode),
  write: async (fd, data) => {
    let offset = 0;
    while (offset < data.byteLength) {
      const { bytesWritten } = await writeAsync(
        fd,
        data,
        offset,
        data.byteLength - offset
      );
      if (bytesWritten <= 0)
        throw Object.assign(new Error("short write"), { code: "EIO" });
      offset += bytesWritten;
    }
  },
  fsync: (fd) => fsyncAsync(fd),
  close: (fd) => closeAsync(fd),
  rename: (from, to) => renameAsync(from, to),
  unlink: (path) => unlinkAsync(path),
};

export type AtomicWriteResult = "written" | "disk_full" | "write_failed" | "expired";

// Recheck authorization immediately before rename. Only the completed file may replace the destination.
export async function writeFileAtomically(
  fs: AtomicFs,
  path: string,
  data: Uint8Array,
  {
    mayCommit,
    tempSuffix = () => randomBytes(6).toString("hex"),
  }: { mayCommit: () => boolean; tempSuffix?: () => string }
): Promise<AtomicWriteResult> {
  const temporary = join(dirname(path), `.${basename(path)}.${tempSuffix()}.tmp`);
  let fd: number | undefined;
  let created = false;
  try {
    fd = await fs.open(temporary, "wx", 0o600);
    created = true;
    await fs.write(fd, data);
    await fs.fsync(fd);
    await fs.close(fd);
    fd = undefined;
    if (!mayCommit()) {
      await fs.unlink(temporary).catch(() => undefined);
      return "expired";
    }
    await fs.rename(temporary, path);
    created = false;
    // The rename itself lasts only once the directory is on disk.
    try {
      const dir = await fs.open(dirname(path), "r", 0);
      await fs.fsync(dir).catch(() => undefined);
      await fs.close(dir).catch(() => undefined);
    } catch {
      // A directory that cannot be opened for sync (some file systems) keeps the renamed file all the same.
    }
    return "written";
  } catch (error) {
    if (fd !== undefined) await fs.close(fd).catch(() => undefined);
    if (created) await fs.unlink(temporary).catch(() => undefined);
    const code = (error as NodeJS.ErrnoException | undefined)?.code;
    return code === "ENOSPC" || code === "EDQUOT" ? "disk_full" : "write_failed";
  }
}

function isUrlBoundaryBefore(c: number): boolean {
  return !(
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x5a) ||
    (c >= 0x61 && c <= 0x7a)
  );
}

function isUrlStopChar(c: number): boolean {
  return (
    c <= 0x20 ||
    c >= 0x80 ||
    c === 0x3c ||
    c === 0x3e ||
    c === 0x22 ||
    c === 0x27 ||
    c === 0x60 ||
    c === 0x5b ||
    c === 0x5d ||
    c === 0x7b ||
    c === 0x7d ||
    c === 0x7c ||
    c === 0x5c
  );
}

function isTrailingUrlPunct(c: number): boolean {
  return (
    c === 0x2e ||
    c === 0x2c ||
    c === 0x3b ||
    c === 0x3a ||
    c === 0x21 ||
    c === 0x3f ||
    c === 0x2a ||
    c === 0x5f ||
    c === 0x7e ||
    c === 0x27
  );
}

export function extractMarkdownUrls(md: string): string[] {
  const out: string[] = [];
  const n = md.length;
  let i = 0;
  while (i < n) {
    const isHttps = md.startsWith("https://", i);
    const isHttp = !isHttps && md.startsWith("http://", i);
    if ((isHttps || isHttp) && (i === 0 || isUrlBoundaryBefore(md.charCodeAt(i - 1)))) {
      let j = i + (isHttps ? 8 : 7);
      let parenDepth = 0;
      while (j < n) {
        const c = md.charCodeAt(j);
        if (isUrlStopChar(c)) break;
        if (c === 0x28) {
          parenDepth += 1;
        } else if (c === 0x29) {
          if (parenDepth === 0) break;
          parenDepth -= 1;
        }
        j += 1;
      }
      let end = j;
      while (end > i && isTrailingUrlPunct(md.charCodeAt(end - 1))) {
        end -= 1;
      }
      if (end > i + (isHttps ? 8 : 7)) {
        const candidate = md.slice(i, end);
        if (!out.includes(candidate)) out.push(candidate);
      }
      i = j;
    } else {
      i += 1;
    }
  }
  return out;
}

export function isOpenableSourceUrl(raw: string): boolean {
  try {
    const url = new URL(raw);
    return url.protocol === "https:" && url.username === "" && url.password === "";
  } catch {
    return false;
  }
}

export interface EphemeralPreviewDeps {
  clock: MainClock;
  api: ProactiveApi;
  fence: AuthEpochFence;
  isCurrentWorkspace: (workspaceId: string) => boolean;
  publish: (state: ProactiveDraftPreviewState) => void;
  chooseSavePath: (suggestedFileName: string) => Promise<string | null>;
  openExternal: (url: string) => Promise<void>;
  openWindow?: () => void;
  closeWindow?: () => void;
  undoChanged?: () => void;
  fs?: AtomicFs;
  tempSuffix?: () => string;
}

interface OpenPreview {
  workspaceId: string;
  epoch: number;
  shown: ProactiveDraftPreview;
  renewing: boolean;
  cancelRenew?: (() => void) | undefined;
  cancelExpiry?: (() => void) | undefined;
}

interface LoadingPreview extends DraftIdentity {
  controller: AbortController;
  closed: boolean;
  discardedRev?: number | undefined;
}

interface PendingDiscard extends RequiredDraft {
  epoch: number;
}

type RequiredDraft = DraftIdentity & { draftRev: number };
interface DraftIdentity {
  workspaceId: string;
  draftId: string;
  draftRev: number | undefined;
}

function draftIdentity({ workspaceId, draftId, draftRev }: DraftIdentity) {
  return { workspaceId, draftId, ...(draftRev === undefined ? {} : { draftRev }) };
}

export const MAX_PENDING_DISCARDS = 16;

interface UndoBanner {
  draftId: string;
  draftRev: number;
  rowGeneration: number;
  expiresAtMs: number;
  cancel: () => void;
}

function openIdentity({ workspaceId, shown }: OpenPreview) {
  return { workspaceId, draftId: shown.draftId, draftRev: shown.draftRev };
}

function cancelLease(open?: OpenPreview) {
  open?.cancelRenew?.();
  open?.cancelExpiry?.();
}

export class EphemeralPreviewManager {
  readonly #deps: EphemeralPreviewDeps;
  readonly #fs: AtomicFs;
  #open: OpenPreview | undefined;
  #undo: UndoBanner | undefined;
  #state: ProactiveDraftPreviewState = noProactiveDraftPreviewState;
  #seq = 0;
  #loading: LoadingPreview | undefined;
  readonly #pendingDiscards = new Map<string, PendingDiscard>();
  #flushing = false;

  constructor(deps: EphemeralPreviewDeps) {
    this.#deps = deps;
    this.#fs = deps.fs ?? nodeAtomicFs;
  }

  state(): ProactiveDraftPreviewState {
    return this.#state;
  }

  showsDraft(draftId: string, draftRev?: number) {
    const draft = this.#loading ?? this.#open?.shown;
    return (
      draft?.draftId === draftId &&
      (draftRev === undefined || draft.draftRev === draftRev)
    );
  }

  get shown(): ProactiveDraftPreview | undefined {
    return this.#open?.shown;
  }

  get idle() {
    return !this.#open && !this.#loading;
  }

  #signal(ms = PREVIEW_REQUEST_TIMEOUT_MS) {
    return this.#deps.fence.requestSignal(this.#deps.clock, ms);
  }

  #publish(state: ProactiveDraftPreviewState) {
    this.#state = state;
    this.#deps.publish(state);
  }

  #publishOpen() {
    const open = this.#open;
    if (!open) return;
    this.#publish({
      status: "open",
      ...openIdentity(open),
      preview: open.shown,
      lease: { validUntilMs: open.shown.validUntilMs, renewing: open.renewing },
    });
  }

  #clearOpen(errorCode?: string, retryable?: boolean, draft?: DraftIdentity) {
    const open = this.#open;
    this.#open = undefined;
    this.#seq++;
    cancelLease(open);
    const about = draft ?? (open && openIdentity(open));
    this.#publish(
      errorCode
        ? {
            status: "error",
            ...(about ? draftIdentity(about) : {}),
            errorCode,
            ...(retryable === undefined ? {} : { retryable }),
          }
        : noProactiveDraftPreviewState
    );
  }

  // Clear state before closing the window. Its close callback may reenter.
  #end(errorCode?: string, retryable?: boolean, draft?: DraftIdentity) {
    const loading = this.#loading;
    this.#loading = undefined;
    if (loading) {
      loading.closed = true;
      loading.controller.abort();
    }
    this.#clearOpen(errorCode, retryable, draft);
    this.#deps.closeWindow?.();
  }

  #endDraft(draftId: string, draftRev?: number) {
    if (!this.showsDraft(draftId, draftRev)) return false;
    this.#end();
    return true;
  }

  reset() {
    const hadUndo = this.#undo !== undefined;
    this.#undo?.cancel();
    this.#undo = undefined;
    if (hadUndo) this.#deps.undoChanged?.();
    // The old epoch's discards are not sent under the new one; those drafts end with their TTL.
    this.#pendingDiscards.clear();
    this.#end();
  }

  get pendingDiscards(): readonly PendingDiscard[] {
    return [...this.#pendingDiscards.values()];
  }

  async previewDraft({
    workspaceId,
    draftId,
    draftRev,
  }: {
    workspaceId: string;
    draftId: string;
    draftRev?: number | undefined;
  }): Promise<{
    ok: boolean;
    preview?: ProactiveDraftPreview;
    errorCode?: string;
    retryable?: boolean;
  }> {
    if (!this.#deps.isCurrentWorkspace(workspaceId))
      return { ok: false, errorCode: "stale_workspace" };
    this.#removePendingDiscardFor(workspaceId, draftId);
    const epoch = this.#deps.fence.epoch;
    this.#deps.openWindow?.();
    if (this.#open && this.#open.shown.draftId !== draftId) this.#clearOpen();
    const seq = ++this.#seq;
    const knownRev = draftRev ?? this.#open?.shown.draftRev;
    if (!this.#open)
      this.#publish({
        status: "loading",
        ...draftIdentity({ workspaceId, draftId, draftRev: knownRev }),
      });
    this.#loading?.controller.abort();
    const loading: LoadingPreview = {
      workspaceId,
      draftId,
      draftRev: knownRev,
      controller: new AbortController(),
      closed: false,
    };
    this.#loading = loading;
    const result = await this.#deps.api.preview(
      workspaceId,
      draftId,
      AbortSignal.any([this.#signal(), loading.controller.signal]),
      knownRev
    );
    if (this.#loading === loading) this.#loading = undefined;
    if (
      result.ok &&
      (result.value.draftId !== draftId ||
        (loading.draftRev !== undefined && result.value.draftRev !== loading.draftRev))
    ) {
      if (!loading.closed && seq === this.#seq && this.#deps.fence.isCurrent(epoch))
        this.#clearOpen("draft_rev_changed", false, loading);
      return { ok: false, errorCode: "draft_rev_changed", retryable: false };
    }
    if (loading.closed) {
      // Its window closed while it loaded: nothing opens, no lease runs, no text stays; the answer only names the
      // revision to discard when nothing else did.
      if (
        loading.draftRev === undefined &&
        result.ok &&
        this.#deps.fence.isCurrent(epoch)
      )
        void this.#discard(workspaceId, draftId, result.value.draftRev);
      return { ok: false, errorCode: "closed" };
    }
    if (seq !== this.#seq || !this.#deps.fence.isCurrent(epoch))
      return { ok: false, errorCode: "aborted" };
    if (!result.ok) {
      // The window stays, saying why (gently when it may be tried again) for this draft; no text is kept.
      this.#clearOpen(result.errorCode, result.retryable, loading);
      return { ok: false, errorCode: result.errorCode, retryable: result.retryable };
    }
    if (loading.discardedRev === result.value.draftRev) {
      this.#clearOpen("draft_discarded", false, {
        workspaceId,
        draftId,
        draftRev: result.value.draftRev,
      });
      return { ok: false, errorCode: "draft_discarded", retryable: false };
    }
    this.#removePendingDiscardFor(workspaceId, draftId);
    void this.flushPendingDiscards();
    cancelLease(this.#open);
    const open: OpenPreview = {
      workspaceId,
      epoch,
      shown: result.value,
      renewing: false,
    };
    this.#open = open;
    this.#armLease();
    if (this.#open === open) this.#publishOpen();
    // Arming or publishing may synchronously close an expired preview.
    return this.#open === open
      ? { ok: true, preview: open.shown }
      : { ok: false, errorCode: this.#state.errorCode ?? "lease_expired" };
  }

  // Whichever ends first, lease or lifetime, clears the preview.
  #armLease() {
    const open = this.#open;
    if (!open) return;
    const now = this.#deps.clock.now();
    const left = Math.min(open.shown.validUntilMs, open.shown.expiresAtMs) - now;
    const code = (at = this.#deps.clock.now()) =>
      at >= open.shown.expiresAtMs ? "draft_expired" : "lease_expired";
    if (left <= 0) return this.#end(code(now), true);
    cancelLease(open);
    open.cancelExpiry = this.#deps.clock.setTimer(left, () => {
      if (this.#open === open) this.#end(code(), true);
    });
    open.cancelRenew = this.#deps.clock.setTimer(
      Math.max(LEASE_RENEW_MIN_MS, left - LEASE_RENEW_AHEAD_MS),
      () => void this.#renew(open)
    );
  }

  #verifyLive(open: OpenPreview, signal: AbortSignal) {
    const { draftId, draftRev, artifactKind } = open.shown;
    return artifactKind === "prd"
      ? this.#deps.api.preview(open.workspaceId, draftId, signal, draftRev)
      : this.#deps.api.previewLease(open.workspaceId, draftId, draftRev, signal);
  }

  // Renew metadata only. Never replace the artifact the user saw.
  #applyLease(
    open: OpenPreview,
    fresh: ProactiveDraftPreview | ProactiveDraftPreviewLease
  ): string | null {
    if (
      this.#open !== open ||
      fresh.draftId !== open.shown.draftId ||
      fresh.draftRev !== open.shown.draftRev ||
      fresh.rowGeneration !== open.shown.rowGeneration
    ) {
      if (this.#open === open) this.#end("draft_rev_changed", false);
      return "draft_rev_changed";
    }
    open.shown = {
      ...open.shown,
      validUntilMs: fresh.validUntilMs,
      expiresAtMs: fresh.expiresAtMs,
      staleUnverified: fresh.staleUnverified,
      discussionUpdated:
        open.shown.discussionUpdated ||
        fresh.discussionUpdated ||
        ("evidenceRev" in fresh && fresh.evidenceRev !== open.shown.evidenceRev),
    };
    this.#armLease();
    if (this.#open !== open) return this.#state.errorCode ?? "lease_expired";
    this.#publishOpen();
    return null;
  }

  async #renew(open: OpenPreview) {
    if (this.#open !== open) return;
    const seq = this.#seq;
    open.renewing = true;
    this.#publishOpen();
    const left = open.shown.validUntilMs - this.#deps.clock.now();
    const result = await this.#verifyLive(
      open,
      this.#signal(
        Math.max(LEASE_RENEW_MIN_MS, Math.min(PREVIEW_REQUEST_TIMEOUT_MS, left))
      )
    );
    if (
      this.#open !== open ||
      seq !== this.#seq ||
      !this.#deps.fence.isCurrent(open.epoch)
    )
      return;
    open.renewing = false;
    if (!result.ok) {
      this.#end(result.errorCode, result.retryable);
      return;
    }
    this.#applyLease(open, result.value);
  }

  async closeWithoutApply(): Promise<{ ok: boolean }> {
    const open = this.#open;
    const loading = this.#loading;
    if (!open && loading) {
      // Closed before the draft came: what is loading opens nothing.
      this.#loading = undefined;
      loading.closed = true;
      this.#clearOpen();
      if (loading.draftRev === undefined) return { ok: true };
      loading.controller.abort();
      return this.#discard(loading.workspaceId, loading.draftId, loading.draftRev);
    }
    if (!open) return { ok: false };
    this.#clearOpen();
    return this.#discard(open.workspaceId, open.shown.draftId, open.shown.draftRev);
  }

  async discardDraft({ workspaceId, draftId, draftRev }: RequiredDraft): Promise<{
    ok: boolean;
    rowGeneration?: number;
    burnAtMs?: number;
    undoWindowMs?: number;
  }> {
    if (!this.#deps.isCurrentWorkspace(workspaceId)) return { ok: false };
    // Its window closes now, before the server answers (offline too); a preview of another draft stays as it is.
    this.#endDraft(draftId);
    return this.#discard(workspaceId, draftId, draftRev);
  }

  #removePendingDiscardFor(workspaceId: string, draftId: string) {
    const existing = this.#pendingDiscards.get(draftId);
    if (existing && existing.workspaceId === workspaceId)
      this.#pendingDiscards.delete(draftId);
  }

  #isActiveDraft(workspaceId: string, draftId: string): boolean {
    if (
      this.#open &&
      this.#open.workspaceId === workspaceId &&
      this.#open.shown.draftId === draftId
    )
      return true;
    if (
      this.#loading &&
      this.#loading.workspaceId === workspaceId &&
      this.#loading.draftId === draftId &&
      !this.#loading.closed
    )
      return true;
    return false;
  }

  #invalidateOpenIfDiscarded(workspaceId: string, draftId: string, draftRev: number) {
    if (
      this.#loading &&
      this.#loading.workspaceId === workspaceId &&
      this.#loading.draftId === draftId &&
      !this.#loading.closed
    ) {
      this.#loading.discardedRev = draftRev;
    }
    if (
      this.#open &&
      this.#open.workspaceId === workspaceId &&
      this.#open.shown.draftId === draftId &&
      this.#open.shown.draftRev === draftRev
    ) {
      this.#end("draft_discarded", false, { workspaceId, draftId, draftRev });
    }
  }

  async #discard(workspaceId: string, draftId: string, draftRev: number) {
    const epoch = this.#deps.fence.epoch;
    const result = await this.#deps.api.discard(
      workspaceId,
      draftId,
      draftRev,
      this.#signal()
    );
    if (!this.#deps.fence.isCurrent(epoch)) return { ok: false };
    if (!result.ok) {
      // Offline or too slow: sent again later in this epoch (the text is gone already and stays gone).
      if (
        (result.retryable ||
          result.errorCode === "network" ||
          result.errorCode === "aborted") &&
        !this.#isActiveDraft(workspaceId, draftId)
      )
        this.#keepDiscard({ workspaceId, draftId, draftRev, epoch });
      return { ok: false };
    }
    this.#pendingDiscards.delete(draftId);
    this.#invalidateOpenIfDiscarded(workspaceId, draftId, draftRev);
    // The undo lasts until the server burns the draft (`burnAtMs`), never longer than its window: an answer that
    // came late leaves less of it, and one that came after it leaves none.
    const now = this.#deps.clock.now();
    const maxWindow = result.value.undoWindowMs || DEFAULT_UNDO_WINDOW_MS;
    const remainingMs = Math.min(result.value.burnAtMs - now, maxWindow);
    this.#undo?.cancel();
    if (remainingMs <= 0) {
      this.#undo = undefined;
      this.#deps.undoChanged?.();
      return { ok: true, ...result.value };
    }
    const expiresAtMs = now + remainingMs;
    const banner: UndoBanner = {
      draftId,
      draftRev,
      rowGeneration: result.value.rowGeneration,
      expiresAtMs,
      cancel: this.#deps.clock.setTimer(remainingMs, () => {
        if (this.#undo !== banner) return;
        this.#undo = undefined;
        this.#deps.undoChanged?.();
      }),
    };
    this.#undo = banner;
    this.#deps.undoChanged?.();
    return { ok: true, ...result.value };
  }

  // Retry metadata only. No draft bytes survive a discard.
  #keepDiscard(discard: PendingDiscard) {
    this.#pendingDiscards.delete(discard.draftId);
    this.#pendingDiscards.set(discard.draftId, discard);
    while (this.#pendingDiscards.size > MAX_PENDING_DISCARDS)
      this.#pendingDiscards.delete(this.#pendingDiscards.keys().next().value!);
  }

  async flushPendingDiscards() {
    if (this.#flushing || this.#pendingDiscards.size === 0) return;
    this.#flushing = true;
    try {
      for (const discard of this.#pendingDiscards.values()) {
        if (!this.#deps.fence.isCurrent(discard.epoch)) {
          this.#pendingDiscards.delete(discard.draftId);
          continue;
        }
        const result = await this.#deps.api.discard(
          discard.workspaceId,
          discard.draftId,
          discard.draftRev,
          this.#signal()
        );
        if (!this.#deps.fence.isCurrent(discard.epoch)) {
          if (this.#pendingDiscards.get(discard.draftId) === discard)
            this.#pendingDiscards.delete(discard.draftId);
          continue;
        }
        if (result.ok) {
          if (this.#pendingDiscards.get(discard.draftId) === discard)
            this.#pendingDiscards.delete(discard.draftId);
          this.#invalidateOpenIfDiscarded(
            discard.workspaceId,
            discard.draftId,
            discard.draftRev
          );
        } else {
          if (this.#pendingDiscards.get(discard.draftId) !== discard) continue;
          if (!(result.retryable || result.errorCode === "network"))
            this.#pendingDiscards.delete(discard.draftId);
          // Still offline: the rest wait for the next chance.
          else break;
        }
      }
    } finally {
      this.#flushing = false;
    }
  }

  get undoBanner() {
    if (!this.#undo) return undefined;
    const { draftId, draftRev, rowGeneration, expiresAtMs } = this.#undo;
    return { draftId, draftRev, rowGeneration, expiresAtMs };
  }

  async undoDiscardDraft({
    workspaceId,
    draftId,
    rowGeneration,
  }: {
    workspaceId: string;
    draftId: string;
    rowGeneration: number;
  }): Promise<{ ok: boolean; errorCode?: string }> {
    if (!this.#deps.isCurrentWorkspace(workspaceId))
      return { ok: false, errorCode: "stale_workspace" };
    this.#removePendingDiscardFor(workspaceId, draftId);
    const epoch = this.#deps.fence.epoch;
    const result = await this.#deps.api.undoDiscard(
      workspaceId,
      draftId,
      rowGeneration,
      this.#signal()
    );
    if (!this.#deps.fence.isCurrent(epoch)) return { ok: false, errorCode: "aborted" };
    if (this.#undo?.draftId === draftId) {
      this.#undo.cancel();
      this.#undo = undefined;
      this.#deps.undoChanged?.();
    }
    return result.ok ? { ok: true } : { ok: false, errorCode: result.errorCode };
  }

  applied(draftId: string, draftRev?: number) {
    return this.#endDraft(draftId, draftRev);
  }

  savedAndBurned(draftId: string) {
    this.#endDraft(draftId);
  }

  async saveDraftLocal({
    workspaceId,
    draftId,
    draftRev,
    suggestedFileName,
    burnAfterSave,
  }: RequiredDraft & {
    suggestedFileName: string;
    burnAfterSave: boolean;
  }): Promise<{
    ok: boolean;
    savedPath?: string;
    canceled?: boolean;
    errorCode?: string;
  }> {
    if (!this.#deps.isCurrentWorkspace(workspaceId))
      return { ok: false, errorCode: "stale_workspace" };
    const open = this.#open;
    // The revision the person sees, locked now: a renewal does not change what is written.
    if (!open || open.shown.draftId !== draftId)
      return { ok: false, errorCode: "draft_not_open" };
    if (open.shown.draftRev !== draftRev)
      return { ok: false, errorCode: "draft_rev_mismatch" };
    const snapshot = open.shown;
    const isImage = snapshot.artifactKind === "image";
    const isDemo = snapshot.artifactKind === "demo";
    const ext = isImage
      ? PROACTIVE_IMAGE_EXTENSIONS[snapshot.artifactMime]
      : isDemo
        ? ".html"
        : ".md";
    const payload = isImage
      ? decodeValidatedImage(snapshot.imageBase64, snapshot.artifactMime)
      : new TextEncoder().encode(isDemo ? snapshot.demoHtml : snapshot.bodyMarkdown);
    if (!payload) return { ok: false, errorCode: "invalid_image" };
    const epoch = this.#deps.fence.epoch;
    const failure = (): string | null => {
      if (!this.#deps.fence.isCurrent(epoch)) return "aborted";
      const now = this.#deps.clock.now();
      if (now >= open.shown.expiresAtMs) return "draft_expired";
      if (
        this.#open !== open ||
        this.#open.shown.draftId !== draftId ||
        this.#open.shown.draftRev !== draftRev ||
        this.#open.shown.rowGeneration !== snapshot.rowGeneration ||
        now >= open.shown.validUntilMs
      )
        return "lease_expired";
      return null;
    };
    const before = failure();
    if (before) return { ok: false, errorCode: before };
    const path = await this.#deps.chooseSavePath(safeFileName(suggestedFileName, ext));
    if (path === null) return { ok: false, canceled: true };
    const chosen = failure();
    if (chosen) return { ok: false, errorCode: chosen };
    const allowed = isImage
      ? snapshot.artifactMime === "image/jpeg"
        ? [".jpg", ".jpeg"]
        : [ext]
      : isDemo
        ? [".html"]
        : null;
    if (allowed && !allowed.some((s) => path.toLowerCase().endsWith(s)))
      return { ok: false, errorCode: "invalid_extension" };
    const live = await this.#verifyLive(open, this.#signal());
    if (!live.ok) {
      if (this.#open === open) this.#end(live.errorCode, live.retryable);
      return { ok: false, errorCode: live.errorCode };
    }
    const appliedErr = this.#applyLease(open, live.value) ?? failure();
    if (appliedErr) return { ok: false, errorCode: appliedErr };
    const written = await writeFileAtomically(this.#fs, path, payload, {
      mayCommit: () => failure() === null,
      ...(this.#deps.tempSuffix ? { tempSuffix: this.#deps.tempSuffix } : {}),
    });
    if (written === "expired")
      return { ok: false, errorCode: failure() ?? "draft_expired" };
    if (written !== "written") return { ok: false, errorCode: written };
    if (!burnAfterSave) return { ok: true, savedPath: path };
    const ack: ApiResult<null> = await this.#deps.api.applySaveLocalAck(
      {
        workspaceId,
        mailKey: snapshot.mailKey,
        draftId,
        draftRev,
        intentEpoch: snapshot.intentEpoch,
        burnAfterSave: true,
      },
      this.#signal()
    );
    // The file is the person's either way; a draft not burned now ends with its TTL.
    if (!ack.ok) return { ok: true, savedPath: path, errorCode: "ack_failed" };
    this.savedAndBurned(draftId);
    return { ok: true, savedPath: path };
  }

  async openExternalSource({ url }: { url: string }): Promise<{ ok: boolean }> {
    const open = this.#open;
    if (!open || !isOpenableSourceUrl(url)) return { ok: false };
    const own =
      open.shown.contributingSources.some((source) => source.url === url) ||
      extractMarkdownUrls(open.shown.bodyMarkdown).includes(url);
    if (!own) return { ok: false };
    try {
      await this.#deps.openExternal(new URL(url).href);
      return { ok: true };
    } catch {
      return { ok: false };
    }
  }
}

export function safeFileName(name: string, ext = ".md"): string {
  const plain = [...name]
    .map((c) =>
      c === "/" || c === "\\" || c === ":" || c.codePointAt(0)! < 0x20 ? "-" : c
    )
    .join("")
    .replace(/^\.+/, "")
    .trim()
    .slice(0, 120);
  const stripped =
    ext === ".md" ? plain : plain.replace(/\.(?:md|png|jpe?g|webp|html)$/i, "");
  const base = stripped || (ext === ".md" ? "prd" : ext === ".html" ? "demo" : "image");
  return base.toLowerCase().endsWith(ext) ? base : `${base}${ext}`;
}
