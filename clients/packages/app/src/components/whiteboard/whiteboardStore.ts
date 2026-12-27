/**
 * Cross-surface event bus connecting ConversationView ("Add to Whiteboard")
 * with the right-sidebar WhiteboardPanel.
 */

import type { WhiteboardAsset } from "./engine/schema";

export interface IncomingWhiteboardImage {
  id: string;
  kind?: "image" | "video" | undefined;
  groupId: string;
  conversationId: string;
  boardId: string;
  title: string;
  asset: WhiteboardAsset;
  naturalWidth: number;
  naturalHeight: number;
  durationMs?: number | undefined;
  posterPath?: string | undefined;
  posterBlob?: Blob | undefined;
  blob?: Blob | undefined;
  /** The flight that carries it over from the chat (`whiteboardFlyTransition`). */
  flightId?: number | undefined;
}

type Listener = (item: IncomingWhiteboardImage) => void;

const pendingQueue = new Map<string, IncomingWhiteboardImage[]>();
const listeners = new Map<string, Set<Listener>>();

function boardKey(groupId: string, boardId: string): string {
  return `${groupId}::${boardId}`;
}

export function enqueueIncomingWhiteboardImage(item: IncomingWhiteboardImage): void {
  const key = boardKey(item.groupId, item.boardId);
  const subs = listeners.get(key);
  if (subs && subs.size > 0) {
    for (const fn of subs) fn(item);
    return;
  }
  const q = pendingQueue.get(key) ?? [];
  q.push(item);
  pendingQueue.set(key, q);
}

export function subscribeIncomingWhiteboardImages(
  groupId: string,
  boardId: string,
  listener: Listener
): () => void {
  const key = boardKey(groupId, boardId);
  const subs = listeners.get(key) ?? new Set();
  subs.add(listener);
  listeners.set(key, subs);

  // Flush any queued additions that arrived while the sidebar tab was mounting.
  const queued = pendingQueue.get(key);
  if (queued && queued.length > 0) {
    pendingQueue.delete(key);
    for (const item of queued) listener(item);
  }

  return () => {
    subs.delete(listener);
    if (subs.size === 0) listeners.delete(key);
  };
}
