// The silent PRD's preview in Main (D6, REQ-R-02, REQ-R-03, REQ-R-04): the draft is read with Main's credential into
// Main's memory, shown to the memory-only preview window through `proactivity.activePreview`, and never written to a
// file, cache or download of Comma's. Its lease (`valid_until`, at most 60 s) is renewed before it ends; a renewal that
// is refused (403/404), cannot verify (503), times out or does not get through clears the preview at once. Closing it
// without Apply clears it and discards the draft on the server (`burn_at = now + 10 s`), with a 10-second undo that the
// proposal rows show (`undoBanner`, `undoChanged`): the window's state is only ever the one draft it opened.
// Saving `prd.md` writes the revision the person sees, and only to the file they pick: a temporary file in that
// directory, fsync, then an atomic rename; a cancelled dialog, a full disk or a draft that expired meanwhile is no
// success, and none of them discards the draft.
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

import { clockTimeoutSignal, type MainClock } from "../clock";
import type { AuthEpochFence } from "./anchor-trigger";
import type {
  ApiResult,
  ProactiveApi,
  ProactiveDraftPreviewLease,
} from "./proactive-api";

/** A renewal starts this long before the lease ends. */
export const LEASE_RENEW_AHEAD_MS = 5_000;
/** The soonest a renewal is made after the last (a lease of a few seconds is not hammered). */
export const LEASE_RENEW_MIN_MS = 1_000;
/** No request of the preview waits longer than this. */
export const PREVIEW_REQUEST_TIMEOUT_MS = 10_000;
/** The undo of a discard, when the server does not say. */
export const DEFAULT_UNDO_WINDOW_MS = 10_000;

/** The file system calls of an atomic save, by descriptor (a test gives a failing one). */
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

/**
 * Writes `data` to `path` all or nothing: a new temporary file beside it (same directory, so the rename stays on one
 * volume), written, fsynced and closed, then `mayCommit` asked, then renamed over `path`, then the directory synced.
 * Whatever fails, the temporary file is removed and `path` is as it was.
 */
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

/** A link of a preview may be opened only as `https:` without user info. */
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
  /** Whether `workspaceId` is the signed-in workspace now. */
  isCurrentWorkspace: (workspaceId: string) => boolean;
  publish: (state: ProactiveDraftPreviewState) => void;
  /** The native save dialog: the chosen path, or null when cancelled. */
  chooseSavePath: (suggestedFileName: string) => Promise<string | null>;
  /** Opens a checked `https:` URL in the default browser. */
  openExternal: (url: string) => Promise<void>;
  /**
   * The memory-only preview window, opened and closed by this manager alone as its preview starts and ends (never
   * by anyone acting on a draft that may no longer be the one shown).
   */
  openWindow?: () => void;
  closeWindow?: () => void;
  /** A discard's undo came or went (the rows show it; the window's state never does). */
  undoChanged?: () => void;
  fs?: AtomicFs;
  tempSuffix?: () => string;
}

interface OpenPreview {
  workspaceId: string;
  epoch: number;
  /** What the person sees: never swapped by a renewal (a newer discussion is only said, `discussionUpdated`). */
  shown: ProactiveDraftPreview;
  validUntilMs: number;
  renewing: boolean;
  cancelRenew?: (() => void) | undefined;
  cancelExpiry?: (() => void) | undefined;
}

/** A preview being read from the server, which its window may close before the answer comes. */
interface LoadingPreview {
  workspaceId: string;
  draftId: string;
  /** The revision when the caller knew it (a proposal row's): a close then discards at once. */
  draftRev: number | undefined;
  controller: AbortController;
  /** Closed while loading: its answer opens nothing, and only says the revision to discard. */
  closed: boolean;
}

/** A discard that did not get through (offline, timed out): sent again, in its epoch, with no text kept. */
interface PendingDiscard {
  workspaceId: string;
  draftId: string;
  draftRev: number;
  epoch: number;
}

/** Which draft a state of the window is about (never its text). */
interface DraftIdentity {
  workspaceId: string;
  draftId: string;
  draftRev: number | undefined;
}

function draftIdentity({ workspaceId, draftId, draftRev }: DraftIdentity) {
  return { workspaceId, draftId, ...(draftRev === undefined ? {} : { draftRev }) };
}

/** At most this many discards wait to be sent again; the oldest goes first (its draft still ends with its TTL). */
export const MAX_PENDING_DISCARDS = 16;

interface UndoBanner {
  draftId: string;
  draftRev: number;
  rowGeneration: number;
  expiresAtMs: number;
  cancel: () => void;
}

export class EphemeralPreviewManager {
  readonly #deps: EphemeralPreviewDeps;
  readonly #fs: AtomicFs;
  #open: OpenPreview | undefined;
  #undo: UndoBanner | undefined;
  #state: ProactiveDraftPreviewState = noProactiveDraftPreviewState;
  /** Moves with each open and close, so an answer for an older one is dropped. */
  #seq = 0;
  #loading: LoadingPreview | undefined;
  readonly #pendingDiscards = new Map<string, PendingDiscard>();
  #flushing = false;

  constructor(deps: EphemeralPreviewDeps) {
    this.#deps = deps;
    this.#fs = deps.fs ?? nodeAtomicFs;
  }

  /** What the preview window shows now. */
  state(): ProactiveDraftPreviewState {
    return this.#state;
  }

  /** Whether the preview window shows (or is loading) this draft (and revision when given). */
  showsDraft(draftId: string, draftRev?: number) {
    if (this.#loading) {
      return (
        this.#loading.draftId === draftId &&
        (draftRev === undefined || this.#loading.draftRev === draftRev)
      );
    }
    return (
      this.#open?.shown.draftId === draftId &&
      (draftRev === undefined || this.#open.shown.draftRev === draftRev)
    );
  }

  /** The draft open now, as the person sees it. */
  get shown(): ProactiveDraftPreview | undefined {
    return this.#open?.shown;
  }

  /** No draft is shown or loading. */
  get idle() {
    return !this.#open && !this.#loading;
  }

  #signal(ms = PREVIEW_REQUEST_TIMEOUT_MS) {
    return AbortSignal.any([
      this.#deps.fence.signal,
      clockTimeoutSignal(this.#deps.clock, ms),
    ]);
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
      ...draftIdentity({
        workspaceId: open.workspaceId,
        draftId: open.shown.draftId,
        draftRev: open.shown.draftRev,
      }),
      preview: open.shown,
      lease: { validUntilMs: open.validUntilMs, renewing: open.renewing },
    });
  }

  /**
   * Forgets the open preview's text and timers; the state says why when `errorCode` is given, for the draft it is
   * about (the open one unless another is named): no text, only its identity, so the window can try it again.
   */
  #clearOpen(errorCode?: string, retryable?: boolean, draft?: DraftIdentity) {
    const open = this.#open;
    this.#open = undefined;
    this.#seq++;
    open?.cancelRenew?.();
    open?.cancelExpiry?.();
    const about =
      draft ??
      (open && {
        workspaceId: open.workspaceId,
        draftId: open.shown.draftId,
        draftRev: open.shown.draftRev,
      });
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

  /**
   * The preview ends: what is loading opens nothing, the text and lease go, and the window closes. Every way a preview
   * ends comes here.
   */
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

  /**
   * The preview of `draftId` (and `draftRev` when given) ends, when it is the one shown or loading; another draft or
   * revision opened since is left exactly as it is: its window, text and lease.
   */
  #endDraft(draftId: string, draftRev?: number) {
    if (!this.showsDraft(draftId, draftRev)) return false;
    this.#end();
    return true;
  }

  /** REQ-ARCH-03: another account, workspace or epoch. Everything goes, with no request, and the window closes. */
  reset() {
    const hadUndo = this.#undo !== undefined;
    this.#undo?.cancel();
    this.#undo = undefined;
    if (hadUndo) this.#deps.undoChanged?.();
    // The old epoch's discards are not sent under the new one; those drafts end with their TTL.
    this.#pendingDiscards.clear();
    this.#end();
  }

  /** The discards still to send (for tests and diagnostics). */
  get pendingDiscards(): readonly PendingDiscard[] {
    return [...this.#pendingDiscards.values()];
  }

  #fresh(workspaceId: string) {
    return this.#deps.isCurrentWorkspace(workspaceId);
  }

  async previewDraft({
    workspaceId,
    draftId,
    draftRev,
  }: {
    workspaceId: string;
    draftId: string;
    /** The revision when known (a proposal row's), so a close while loading discards at once. */
    draftRev?: number | undefined;
  }): Promise<{
    ok: boolean;
    preview?: ProactiveDraftPreview;
    errorCode?: string;
    retryable?: boolean;
  }> {
    if (!this.#fresh(workspaceId)) return { ok: false, errorCode: "stale_workspace" };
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
        this.#clearOpen("draft_rev_changed", false, {
          workspaceId,
          draftId,
          draftRev: loading.draftRev,
        });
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
    if (result.ok) void this.flushPendingDiscards();
    if (!result.ok) {
      // The window stays, saying why (gently when it may be tried again) for this draft; no text is kept.
      this.#clearOpen(result.errorCode, result.retryable, {
        workspaceId,
        draftId,
        draftRev: loading.draftRev,
      });
      return { ok: false, errorCode: result.errorCode, retryable: result.retryable };
    }
    return this.#arrived(workspaceId, epoch, result.value);
  }

  /** A draft read for the window: shown with its lease, unless that lease ended already (then nothing of it stays). */
  #arrived(workspaceId: string, epoch: number, preview: ProactiveDraftPreview) {
    const open = this.#show(workspaceId, epoch, preview);
    if (!open || this.#open !== open) {
      return {
        ok: false,
        errorCode: this.#state.errorCode ?? "lease_expired",
      } as const;
    }
    return { ok: true, preview: open.shown } as const;
  }

  #show(workspaceId: string, epoch: number, preview: ProactiveDraftPreview) {
    this.#open?.cancelRenew?.();
    this.#open?.cancelExpiry?.();
    const open: OpenPreview = {
      workspaceId,
      epoch,
      shown: preview,
      validUntilMs: preview.validUntilMs,
      renewing: false,
    };
    this.#open = open;
    this.#armLease();
    if (this.#open !== open) return undefined;
    this.#publishOpen();
    return open;
  }

  /** Renews before the lease ends; a lease that ends unrenewed clears the preview. */
  #armLease() {
    const open = this.#open;
    if (!open) return;
    const now = this.#deps.clock.now();
    const left = Math.min(open.validUntilMs, open.shown.expiresAtMs) - now;
    const code = (at = this.#deps.clock.now()) =>
      at >= open.shown.expiresAtMs ? "draft_expired" : "lease_expired";
    if (left <= 0) return this.#end(code(now), true);
    open.cancelExpiry?.();
    open.cancelExpiry = this.#deps.clock.setTimer(left, () => {
      if (this.#open === open) this.#end(code(), true);
    });
    open.cancelRenew?.();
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
    open.validUntilMs = fresh.validUntilMs;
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
    const left = open.validUntilMs - this.#deps.clock.now();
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

  /**
   * The preview closes without Apply (its window closed, or Dismiss): the text goes from memory now, then the server
   * is asked to discard the draft, which it can undo for 10 seconds.
   */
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

  async discardDraft({
    workspaceId,
    draftId,
    draftRev,
  }: {
    workspaceId: string;
    draftId: string;
    draftRev: number;
  }): Promise<{
    ok: boolean;
    rowGeneration?: number;
    burnAtMs?: number;
    undoWindowMs?: number;
  }> {
    if (!this.#fresh(workspaceId)) return { ok: false };
    // Its window closes now, before the server answers (offline too); a preview of another draft stays as it is.
    this.#endDraft(draftId);
    return this.#discard(workspaceId, draftId, draftRev);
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
        result.retryable ||
        result.errorCode === "network" ||
        result.errorCode === "aborted"
      )
        this.#keepDiscard({ workspaceId, draftId, draftRev, epoch });
      return { ok: false };
    }
    this.#pendingDiscards.delete(draftId);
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

  #keepDiscard(discard: PendingDiscard) {
    this.#pendingDiscards.delete(discard.draftId);
    this.#pendingDiscards.set(discard.draftId, discard);
    while (this.#pendingDiscards.size > MAX_PENDING_DISCARDS)
      this.#pendingDiscards.delete(this.#pendingDiscards.keys().next().value!);
  }

  /**
   * Sends the discards that did not get through again (the network is back: a focus, a trigger or an answer came).
   * Only those of the current epoch; a refusal that would not change (gone, burned, forbidden) is dropped.
   */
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
        if (this.#pendingDiscards.get(discard.draftId) !== discard) continue;
        if (result.ok || !(result.retryable || result.errorCode === "network"))
          this.#pendingDiscards.delete(discard.draftId);
        // Still offline: the rest wait for the next chance.
        else if (!result.ok) break;
      }
    } finally {
      this.#flushing = false;
    }
  }

  /** The discard's undo, for the proposal rows. */
  get undoBanner() {
    const undo = this.#undo;
    return undo
      ? {
          draftId: undo.draftId,
          draftRev: undo.draftRev,
          rowGeneration: undo.rowGeneration,
          expiresAtMs: undo.expiresAtMs,
        }
      : undefined;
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
    if (!this.#fresh(workspaceId)) return { ok: false, errorCode: "stale_workspace" };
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

  /** Applied (a Task made of it): the preview goes from memory; returns whether that draft's preview closed. */
  applied(draftId: string, draftRev?: number) {
    return this.#endDraft(draftId, draftRev);
  }

  /** Saved to the person's file and burned on the server: its preview ends, if it is still the one shown. */
  savedAndBurned(draftId: string) {
    this.#endDraft(draftId);
  }

  async saveDraftLocal({
    workspaceId,
    draftId,
    draftRev,
    suggestedFileName,
    burnAfterSave,
  }: {
    workspaceId: string;
    draftId: string;
    draftRev: number;
    suggestedFileName: string;
    burnAfterSave: boolean;
  }): Promise<{
    ok: boolean;
    savedPath?: string;
    canceled?: boolean;
    errorCode?: string;
  }> {
    if (!this.#fresh(workspaceId)) return { ok: false, errorCode: "stale_workspace" };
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
        now >= open.validUntilMs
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

  /** Opens one of the open preview's own links, on the person's click, after checking it is `https:`. */
  async openExternalSource({ url }: { url: string }): Promise<{ ok: boolean }> {
    const open = this.#open;
    if (!open || !isOpenableSourceUrl(url)) return { ok: false };
    const own =
      open.shown.contributingSources.some((source) => source.url === url) ||
      open.shown.bodyMarkdown.includes(url);
    if (!own) return { ok: false };
    try {
      await this.#deps.openExternal(new URL(url).href);
      return { ok: true };
    } catch {
      return { ok: false };
    }
  }
}

/** A plain file name for the dialog: no directory, no control characters, locked to `ext`. */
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
