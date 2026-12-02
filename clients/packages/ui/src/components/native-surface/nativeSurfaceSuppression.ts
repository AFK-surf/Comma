import { useSyncExternalStore } from "react";
import { uiClock, type CancelUiTimer } from "../../clock";

/**
 * A native surface — an Electron `WebContentsView`, such as the browser in the
 * right sidebar — composites above the renderer's entire DOM, so no z-index
 * lifts a DOM overlay over one.
 *
 * `toastObstructionRight` solves that for overlays that can step aside: a
 * surface publishes how far in from the window's right edge it reaches and the
 * toast stack anchors clear of it. An overlay that owns the whole window —
 * a media preview, a lightbox, a modal dialog — has nowhere to step. Those
 * claim suppression instead, and the surface swaps to a DOM stand-in and hides
 * itself for as long as the claim is held.
 *
 * Because capturing the stand-in and hiding the native view are asynchronous
 * across Electron processes, surfaces also report when they are composited
 * visible on screen. While any claim is held and at least one native surface
 * has not finished hiding yet, `data-native-surface-hiding="true"` on `:root`
 * holds entering overlays invisible and pauses their enter animation until the
 * native surface is gone (failing open after `NATIVE_SURFACE_HIDE_TIMEOUT_MS`
 * so a stalled capture can never strand an overlay invisible).
 */
export const NATIVE_SURFACE_HIDE_TIMEOUT_MS = 400;

const claims = new Set<string>();
const visibleSurfaces = new Set<string>();
const suppressedListeners = new Set<() => void>();
const hidingListeners = new Set<() => void>();
let suppressed = false;
let hiding = false;
let hideTimedOut = false;
let cancelHideTimeout: CancelUiTimer | undefined;

const syncDocumentHidingAttribute = (nextHiding: boolean) => {
  if (typeof document === "undefined") return;
  if (nextHiding) {
    document.documentElement.dataset.nativeSurfaceHiding = "true";
  } else {
    delete document.documentElement.dataset.nativeSurfaceHiding;
  }
};

const clearHideTimeout = () => {
  cancelHideTimeout?.();
  cancelHideTimeout = undefined;
};

const publish = () => {
  const nextSuppressed = claims.size > 0;
  if (!nextSuppressed || visibleSurfaces.size === 0) {
    clearHideTimeout();
    hideTimedOut = false;
  }
  const nextHiding = nextSuppressed && visibleSurfaces.size > 0 && !hideTimedOut;
  if (nextHiding && !hiding) {
    clearHideTimeout();
    cancelHideTimeout = uiClock.after(NATIVE_SURFACE_HIDE_TIMEOUT_MS, () => {
      cancelHideTimeout = undefined;
      hideTimedOut = true;
      publish();
    });
  } else if (!nextHiding) {
    clearHideTimeout();
  }

  const suppressedChanged = nextSuppressed !== suppressed;
  const hidingChanged = nextHiding !== hiding;
  suppressed = nextSuppressed;
  hiding = nextHiding;
  if (hidingChanged) {
    syncDocumentHidingAttribute(nextHiding);
  }
  if (suppressedChanged) {
    for (const listener of suppressedListeners) listener();
  }
  if (hidingChanged) {
    for (const listener of hidingListeners) listener();
  }
};

/** Reports that `claimId` covers the window and native surfaces must hide. */
export const claimNativeSurfaceSuppression = (claimId: string) => {
  if (claims.has(claimId)) return;
  claims.add(claimId);
  publish();
};

/** Drops `claimId`'s claim. Surfaces return once no claim remains. */
export const releaseNativeSurfaceSuppression = (claimId: string) => {
  if (!claims.delete(claimId)) return;
  publish();
};

/** Reports that native surface `surfaceId` is composited visible above the DOM. */
export const markNativeSurfaceVisible = (surfaceId: string) => {
  if (visibleSurfaces.has(surfaceId)) return;
  visibleSurfaces.add(surfaceId);
  publish();
};

/** Reports that native surface `surfaceId` is no longer visible above the DOM. */
export const markNativeSurfaceHidden = (surfaceId: string) => {
  if (!visibleSurfaces.delete(surfaceId)) return;
  publish();
};

export const isNativeSurfaceSuppressed = () => suppressed;

/**
 * Whether an overlay has claimed suppression while a live native surface is
 * still finishing its stand-in handoff and hide IPC.
 */
export const isNativeSurfaceHiding = () => hiding;

const subscribeSuppressed = (listener: () => void) => {
  suppressedListeners.add(listener);
  return () => {
    suppressedListeners.delete(listener);
  };
};

const subscribeHiding = (listener: () => void) => {
  hidingListeners.add(listener);
  return () => {
    hidingListeners.delete(listener);
  };
};

/**
 * Whether any DOM overlay currently needs native surfaces out of the way.
 * Server snapshots read `false`: there is no native surface to hide there.
 */
export const useNativeSurfaceSuppressed = () =>
  useSyncExternalStore(subscribeSuppressed, isNativeSurfaceSuppressed, () => false);

/**
 * Whether overlays are waiting for live native surfaces to finish hiding.
 * Server snapshots read `false`: there is no native surface to hide there.
 */
export const useNativeSurfaceHiding = () =>
  useSyncExternalStore(subscribeHiding, isNativeSurfaceHiding, () => false);
