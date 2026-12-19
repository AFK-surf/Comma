import { useCall, type FileSource } from "@comma/core-client";
import { useEffect, useRef, useState } from "react";
import { readFileBlob } from "../runtime-files/fileSources";

/**
 * The signed-in person's avatar at `avatarRevision`, as the core reads it; none without a revision. The previous
 * image stays while a new revision loads, and its URL is revoked only once nothing shows it.
 */
export function useProfileAvatarUrl(avatarRevision?: string) {
  return useAvatarUrl(
    avatarRevision ? { source: "avatar", revision: avatarRevision } : undefined
  );
}

type ReadResult = { ok: true; url: string } | { ok: false; retryable: boolean };

type Shared = {
  refs: number;
  url: string | undefined;
  read: Promise<ReadResult>;
  controller: AbortController;
};

const NON_RETRYABLE_CODES = new Set([
  "forbidden",
  "invalid_params",
  "no_core",
  "not_found",
  "org_icon_unsupported",
  "too_large",
  "unsupported",
]);

function isRetryableError(error: unknown): boolean {
  if (error && typeof error === "object") {
    const { code, status } = error as { code?: unknown; status?: unknown };
    if (typeof code === "string" && NON_RETRYABLE_CODES.has(code)) return false;
    if (
      typeof status === "number" &&
      status >= 400 &&
      status < 500 &&
      status !== 401 &&
      status !== 408 &&
      status !== 429
    ) {
      return false;
    }
  }
  return true;
}

// One read and one object URL per avatar, shared by every face that shows it (a list may show one person many
// times), per core: a signed-in account's core reads its own. An avatar no face shows any more is let go.
const shared = new WeakMap<object, Map<string, Shared>>();
// Mounted faces whose last transient read failed, woken if another face reads the same avatar successfully.
const retryWaiters = new WeakMap<object, Map<string, Set<() => void>>>();

function notifyRetryWaiters(call: object, key: string) {
  const waiters = retryWaiters.get(call)?.get(key);
  if (!waiters) return;
  for (const wake of Array.from(waiters)) wake();
}

function subscribeRetryWaiter(call: object, key: string, wake: () => void) {
  let byKey = retryWaiters.get(call);
  if (!byKey) retryWaiters.set(call, (byKey = new Map()));
  let waiters = byKey.get(key);
  if (!waiters) byKey.set(key, (waiters = new Set()));
  waiters.add(wake);
  return () => {
    waiters.delete(wake);
    if (waiters.size === 0 && byKey.get(key) === waiters) byKey.delete(key);
  };
}

function hold(call: object, key: string, read: (signal: AbortSignal) => Promise<Blob>) {
  let byKey = shared.get(call);
  if (!byKey) shared.set(call, (byKey = new Map()));
  let entry = byKey.get(key);
  if (!entry) {
    const controller = new AbortController();
    const made: Shared = {
      refs: 0,
      url: undefined,
      controller,
      read: read(controller.signal).then(
        // Let go meanwhile: no URL is made that nothing would revoke.
        (blob): ReadResult => {
          if (controller.signal.aborted) return { ok: false, retryable: false };
          made.url = URL.createObjectURL(blob);
          notifyRetryWaiters(call, key);
          return { ok: true, url: made.url };
        },
        (error): ReadResult => {
          // Never cache a failed read so subsequent mounts or recovery retries fetch anew.
          if (byKey.get(key) === made) byKey.delete(key);
          return {
            ok: false,
            retryable: !controller.signal.aborted && isRetryableError(error),
          };
        }
      ),
    };
    byKey.set(key, (entry = made));
  }
  entry.refs += 1;
  const held = entry;
  let released = false;
  return {
    entry: held,
    release: () => {
      if (released) return;
      released = true;
      held.refs -= 1;
      if (held.refs > 0) return;
      if (byKey.get(key) === held) byKey.delete(key);
      held.controller.abort();
      if (held.url) URL.revokeObjectURL(held.url);
    },
  };
}

/** An avatar the core reads (`source`, by its revision); none without one. */
export function useAvatarUrl(source: FileSource | undefined) {
  const call = useCall();
  const key = source ? JSON.stringify(source) : undefined;
  // Read an already-loaded shared object URL synchronously on mount/key switch so newly mounted
  // faces (e.g. switching Request <-> Group) never flash a 1-frame initials fallback before effects run.
  const cachedUrl = key ? shared.get(call)?.get(key)?.url : undefined;
  const [url, setUrl] = useState<string | undefined>(cachedUrl);
  const [attempt, setAttempt] = useState(0);
  // The avatar on show, held until the next one is read: a new revision does not blank it meanwhile.
  const showing = useRef<(() => void) | undefined>(undefined);

  useEffect(() => {
    if (!key) {
      showing.current?.();
      showing.current = undefined;
      setUrl(undefined);
      return;
    }
    const { entry, release } = hold(call, key, (signal) =>
      readFileBlob(call, JSON.parse(key) as FileSource, signal)
    );
    let live = true;
    let disarmRetry: (() => void) | undefined;
    const armRetry = () => {
      if (!live || disarmRetry) return;
      const trigger = () => {
        disarmRetry?.();
        disarmRetry = undefined;
        if (live) setAttempt((n) => n + 1);
      };
      const unsubscribeWaiter = subscribeRetryWaiter(call, key, trigger);
      // Bounded recovery: at most one shared retry per user window focus or browser online event.
      if (typeof window !== "undefined") {
        window.addEventListener("focus", trigger);
        window.addEventListener("online", trigger);
      }
      disarmRetry = () => {
        unsubscribeWaiter();
        if (typeof window !== "undefined") {
          window.removeEventListener("focus", trigger);
          window.removeEventListener("online", trigger);
        }
      };
    };
    const show = (made: string | undefined) => {
      if (!live) return;
      showing.current?.();
      showing.current = release;
      setUrl(made);
    };
    if (entry.url) {
      show(entry.url);
    } else {
      void entry.read.then((result) => {
        if (!live) return;
        if (result.ok) {
          show(result.url);
          return;
        }
        showing.current?.();
        showing.current = undefined;
        release();
        setUrl(undefined);
        if (result.retryable) armRetry();
      });
    }
    return () => {
      live = false;
      disarmRetry?.();
      disarmRetry = undefined;
      // Not shown yet: let it go now. Shown: it goes when the next one shows, or below on unmount.
      if (showing.current !== release) release();
    };
  }, [key, call, attempt]);

  useEffect(
    () => () => {
      showing.current?.();
      showing.current = undefined;
    },
    []
  );

  return key ? (cachedUrl ?? url) : undefined;
}
