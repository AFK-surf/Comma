import { uiClock } from "@comma/ui/clock";
import { useSyncExternalStore } from "react";
import type { SessionBrowserBinding } from "@comma/core/contract";

/**
 * Where a reader shows an agent's browser: nowhere, floating over its chat, or docked as a tab in the Chat Sidebar.
 * One place per browser (`agentBrowserId`) in this window; the chat's trigger, the floating panel and the sidebar tab
 * all move it here, so each of them follows the others.
 */
export type AgentBrowserPlace = "closed" | "floating" | "docked";

export type AgentBrowserRect = {
  left: number;
  top: number;
  width: number;
  height: number;
};

export const agentBrowserId = (
  workspaceId: string,
  binding: Pick<SessionBrowserBinding, "agent_id" | "session_id">
) => JSON.stringify([workspaceId, binding.agent_id, binding.session_id]);

const places = new Map<string, AgentBrowserPlace>();
const closedVersions = new Map<string, string>();
const listeners = new Set<() => void>();
const viewerIds = new Map<string, string>();
const autoOpenedHandoffs = new Set<string>();
const originRects = new Map<string, { rect: AgentBrowserRect; at: number }>();
const ORIGIN_TTL_MS = 1000;

/**
 * Stable viewer UUID per browser session in this window so moving between
 * inline, floating, and docked surfaces keeps the same BrowserViews instance,
 * live frame, SSE stream, and control lease without triggering 409 conflicts.
 */
export function agentBrowserViewerId(id: string): string {
  let viewer = viewerIds.get(id);
  if (!viewer) {
    viewer = crypto.randomUUID();
    viewerIds.set(id, viewer);
  }
  return viewer;
}

export function hasAgentBrowserAutoOpened(id: string): boolean {
  return autoOpenedHandoffs.has(id);
}

export function markAgentBrowserAutoOpened(id: string): void {
  autoOpenedHandoffs.add(id);
}

/**
 * Records the browser surface's viewport rectangle right before moving between
 * inline and floating modes so the destination can run a single GPU-composited
 * FLIP transition from the exact previous footprint.
 */
export function recordAgentBrowserOrigin(id: string, rect: AgentBrowserRect) {
  if (rect.width <= 0 || rect.height <= 0) return;
  originRects.set(id, {
    rect: {
      left: rect.left,
      top: rect.top,
      width: rect.width,
      height: rect.height,
    },
    at: uiClock.monotonic(),
  });
}

export function consumeAgentBrowserOrigin(id: string): AgentBrowserRect | undefined {
  const entry = originRects.get(id);
  if (!entry) return undefined;
  originRects.delete(id);
  if (uiClock.monotonic() - entry.at > ORIGIN_TTL_MS) return undefined;
  return entry.rect;
}

export function setAgentBrowserPlace(id: string, place: AgentBrowserPlace) {
  if ((places.get(id) ?? "closed") === place) return;
  if (place === "closed") places.delete(id);
  else places.set(id, place);
  for (const listener of listeners) listener();
}

export function agentBrowserPlace(id: string): AgentBrowserPlace {
  return places.get(id) ?? "closed";
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function markAgentBrowserClosed(id: string, updatedAt: string) {
  if (closedVersions.get(id) === updatedAt) return;
  closedVersions.set(id, updatedAt);
  for (const listener of listeners) listener();
}

export function isAgentBrowserClosedVersion(
  id: string | undefined,
  updatedAt: string | undefined
): boolean {
  if (!id || !updatedAt) return false;
  return closedVersions.get(id) === updatedAt;
}

export function useAgentBrowserPlace(id: string | undefined): AgentBrowserPlace {
  return useSyncExternalStore(subscribe, () => (id ? agentBrowserPlace(id) : "closed"));
}

export function useAgentBrowserClosed(
  id: string | undefined,
  updatedAt: string | undefined
): boolean {
  return useSyncExternalStore(subscribe, () =>
    isAgentBrowserClosedVersion(id, updatedAt)
  );
}
