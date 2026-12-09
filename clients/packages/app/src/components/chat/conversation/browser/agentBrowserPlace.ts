import { useSyncExternalStore } from "react";
import type { SessionBrowserBinding } from "@comma/core/contract";

/**
 * Where a reader shows an agent's browser: nowhere, floating over its chat, or docked as a tab in the Chat Sidebar.
 * One place per browser (`agentBrowserId`) in this window; the chat's trigger, the floating panel and the sidebar tab
 * all move it here, so each of them follows the others.
 */
export type AgentBrowserPlace = "closed" | "floating" | "docked";

export const agentBrowserId = (
  workspaceId: string,
  binding: Pick<SessionBrowserBinding, "agent_id" | "session_id">
) => JSON.stringify([workspaceId, binding.agent_id, binding.session_id]);

const places = new Map<string, AgentBrowserPlace>();
const listeners = new Set<() => void>();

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

export function useAgentBrowserPlace(id: string | undefined): AgentBrowserPlace {
  return useSyncExternalStore(subscribe, () => (id ? agentBrowserPlace(id) : "closed"));
}
