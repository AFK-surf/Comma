/**
 * Cross-surface event bus connecting ConversationView ("Add to Whiteboard",
 * Properties batch apply, Router Chat handoff) with the right-sidebar
 * WhiteboardPanel.
 */

import type { WhiteboardAsset, WhiteboardNode } from "./engine/schema";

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
  /**
   * When true, the caller already confirmed the source media exists on the
   * loaded board and skipped `pinMessageAttachment`; the panel only selects
   * and focuses the existing node.
   */
  focusExistingOnly?: boolean | undefined;
}

export interface IncomingWhiteboardBatch {
  groupId: string;
  conversationId: string;
  boardId: string;
  items: readonly IncomingWhiteboardImage[];
}

export interface IncomingWhiteboardVideoPosterPatch {
  groupId: string;
  boardId: string;
  filePath: string;
  posterPath: string;
  posterBlob?: Blob | undefined;
}

export interface LoadedWhiteboardIndex {
  sourceKeys: ReadonlySet<string>;
  blobUuids: ReadonlySet<string>;
  filePaths: ReadonlySet<string>;
  nodeCount: number;
}

type Listener = (item: IncomingWhiteboardImage) => void;
type BatchListener = (batch: IncomingWhiteboardBatch) => void;
type VideoPosterPatchListener = (patch: IncomingWhiteboardVideoPosterPatch) => void;
type VoidListener = () => void;

const pendingQueue = new Map<string, IncomingWhiteboardImage[]>();
const listeners = new Map<string, Set<Listener>>();
const pendingBatchQueue = new Map<string, IncomingWhiteboardBatch[]>();
const batchListeners = new Map<string, Set<BatchListener>>();
const MAX_PENDING_VIDEO_POSTER_PATCHES = 32;
const pendingVideoPosterPatches = new Map<
  string,
  Map<string, IncomingWhiteboardVideoPosterPatch>
>();
const videoPosterPatchListeners = new Map<string, Set<VideoPosterPatchListener>>();

const loadedBoardIndex = new Map<string, LoadedWhiteboardIndex>();
const loadedBoardSubscribers = new Map<string, Set<VoidListener>>();

const applyingBoards = new Set<string>();
const applyingSubscribers = new Map<string, Set<VoidListener>>();

const activeBoards = new Set<string>();
const activeBoardSubscribers = new Map<string, Set<VoidListener>>();

function boardKey(groupId: string, boardId: string): string {
  return `${groupId}::${boardId}`;
}

function notify(map: Map<string, Set<VoidListener>>, key: string): void {
  const subs = map.get(key);
  if (!subs) return;
  for (const fn of subs) fn();
}

export function whiteboardMediaSourceKey(
  messageId: string,
  attachmentIndex: number
): string {
  return `${messageId}:${attachmentIndex}`;
}

export function buildLoadedWhiteboardIndex(
  nodes: readonly WhiteboardNode[]
): LoadedWhiteboardIndex {
  const sourceKeys = new Set<string>();
  const blobUuids = new Set<string>();
  const filePaths = new Set<string>();
  for (const node of nodes) {
    if (
      node.asset.source_message_id != null &&
      node.asset.source_attachment_index != null
    ) {
      sourceKeys.add(
        whiteboardMediaSourceKey(
          node.asset.source_message_id,
          node.asset.source_attachment_index
        )
      );
    }
    if (node.asset.source_blob_uuid) {
      blobUuids.add(node.asset.source_blob_uuid);
    }
    if (node.asset.file_path) {
      filePaths.add(node.asset.file_path);
    }
  }
  return {
    sourceKeys,
    blobUuids,
    filePaths,
    nodeCount: nodes.length,
  };
}

export function syncLoadedWhiteboardIndex(
  groupId: string,
  boardId: string,
  index: LoadedWhiteboardIndex
): void {
  const key = boardKey(groupId, boardId);
  loadedBoardIndex.set(key, index);
  notify(loadedBoardSubscribers, key);
}

export function syncLoadedWhiteboardMediaKeys(
  groupId: string,
  boardId: string,
  keys: Iterable<string>
): void {
  const key = boardKey(groupId, boardId);
  const prev = loadedBoardIndex.get(key);
  const sourceKeys = new Set(keys);
  loadedBoardIndex.set(key, {
    sourceKeys,
    blobUuids: prev?.blobUuids ?? new Set(),
    filePaths: prev?.filePaths ?? new Set(),
    nodeCount: prev ? Math.max(prev.nodeCount, sourceKeys.size) : sourceKeys.size,
  });
  notify(loadedBoardSubscribers, key);
}

export function addLoadedWhiteboardMediaKey(
  groupId: string,
  boardId: string,
  messageId: string,
  attachmentIndex: number,
  blobUuid?: string | null,
  filePath?: string | null
): void {
  const key = boardKey(groupId, boardId);
  const prev = loadedBoardIndex.get(key);
  const sourceKeys = new Set(prev?.sourceKeys);
  sourceKeys.add(whiteboardMediaSourceKey(messageId, attachmentIndex));
  const blobUuids = new Set(prev?.blobUuids);
  if (blobUuid) blobUuids.add(blobUuid);
  const filePaths = new Set(prev?.filePaths);
  if (filePath) filePaths.add(filePath);
  loadedBoardIndex.set(key, {
    sourceKeys,
    blobUuids,
    filePaths,
    nodeCount: (prev?.nodeCount ?? 0) + 1,
  });
  notify(loadedBoardSubscribers, key);
}

export function clearLoadedWhiteboardMediaKeys(groupId: string, boardId: string): void {
  const key = boardKey(groupId, boardId);
  pendingVideoPosterPatches.delete(key);
  if (loadedBoardIndex.delete(key)) {
    notify(loadedBoardSubscribers, key);
  }
}

export function getLoadedWhiteboardIndex(
  groupId: string,
  boardId: string
): LoadedWhiteboardIndex | null {
  return loadedBoardIndex.get(boardKey(groupId, boardId)) ?? null;
}

export function subscribeLoadedWhiteboardIndex(
  groupId: string,
  boardId: string,
  listener: VoidListener
): () => void {
  const key = boardKey(groupId, boardId);
  const subs = loadedBoardSubscribers.get(key) ?? new Set();
  subs.add(listener);
  loadedBoardSubscribers.set(key, subs);
  return () => {
    subs.delete(listener);
    if (subs.size === 0) loadedBoardSubscribers.delete(key);
  };
}

export function isMediaSourceOnLoadedWhiteboard(
  groupId: string,
  boardId: string,
  messageId: string,
  attachmentIndex: number,
  blobUuid?: string | null
): boolean {
  const idx = loadedBoardIndex.get(boardKey(groupId, boardId));
  if (!idx) return false;
  if (idx.sourceKeys.has(whiteboardMediaSourceKey(messageId, attachmentIndex))) {
    return true;
  }
  if (blobUuid && idx.blobUuids.has(blobUuid)) {
    return true;
  }
  return false;
}

export function tryAcquireWhiteboardBatchApply(
  groupId: string,
  boardId: string
): (() => void) | null {
  const key = boardKey(groupId, boardId);
  if (applyingBoards.has(key)) return null;
  applyingBoards.add(key);
  notify(applyingSubscribers, key);
  let released = false;
  return () => {
    if (released) return;
    released = true;
    applyingBoards.delete(key);
    notify(applyingSubscribers, key);
  };
}

export function isWhiteboardBatchApplying(groupId: string, boardId: string): boolean {
  return applyingBoards.has(boardKey(groupId, boardId));
}

export function subscribeWhiteboardBatchApplying(
  groupId: string,
  boardId: string,
  listener: VoidListener
): () => void {
  const key = boardKey(groupId, boardId);
  const subs = applyingSubscribers.get(key) ?? new Set();
  subs.add(listener);
  applyingSubscribers.set(key, subs);
  return () => {
    subs.delete(listener);
    if (subs.size === 0) applyingSubscribers.delete(key);
  };
}

export function setWhiteboardPanelActive(
  groupId: string,
  boardId: string,
  active: boolean
): void {
  const key = boardKey(groupId, boardId);
  const changed = active
    ? !activeBoards.has(key) && (activeBoards.add(key), true)
    : activeBoards.delete(key);
  if (changed) notify(activeBoardSubscribers, key);
}

export function isWhiteboardPanelActive(groupId: string, boardId: string): boolean {
  return activeBoards.has(boardKey(groupId, boardId));
}

export function subscribeWhiteboardPanelActive(
  groupId: string,
  boardId: string,
  listener: VoidListener
): () => void {
  const key = boardKey(groupId, boardId);
  const subs = activeBoardSubscribers.get(key) ?? new Set();
  subs.add(listener);
  activeBoardSubscribers.set(key, subs);
  return () => {
    subs.delete(listener);
    if (subs.size === 0) activeBoardSubscribers.delete(key);
  };
}

export interface WhiteboardSendToChatOrigin {
  sourceNodeId: string;
  sentAtMs: number;
}

const sendToChatOriginByBoard = new Map<string, WhiteboardSendToChatOrigin>();

function sendOriginKey(conversationId: string, boardId: string): string {
  return `${conversationId}::${boardId}`;
}

export function recordWhiteboardSendToChat(
  conversationId: string,
  boardId: string,
  sourceNodeId: string,
  sentAtMs: number
): void {
  sendToChatOriginByBoard.set(sendOriginKey(conversationId, boardId), {
    sourceNodeId,
    sentAtMs,
  });
}

export function getLatestWhiteboardSendToChat(
  conversationId: string,
  boardId: string
): WhiteboardSendToChatOrigin | null {
  return sendToChatOriginByBoard.get(sendOriginKey(conversationId, boardId)) ?? null;
}

export function clearWhiteboardSendToChat(
  conversationId: string,
  boardId: string
): void {
  sendToChatOriginByBoard.delete(sendOriginKey(conversationId, boardId));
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

export function enqueueIncomingWhiteboardBatch(batch: IncomingWhiteboardBatch): void {
  if (batch.items.length === 0) return;
  const key = boardKey(batch.groupId, batch.boardId);
  const subs = batchListeners.get(key);
  if (subs && subs.size > 0) {
    for (const fn of subs) fn(batch);
    return;
  }
  const q = pendingBatchQueue.get(key) ?? [];
  q.push(batch);
  pendingBatchQueue.set(key, q);
}

export function subscribeIncomingWhiteboardBatches(
  groupId: string,
  boardId: string,
  listener: BatchListener
): () => void {
  const key = boardKey(groupId, boardId);
  const subs = batchListeners.get(key) ?? new Set();
  subs.add(listener);
  batchListeners.set(key, subs);

  const queued = pendingBatchQueue.get(key);
  if (queued && queued.length > 0) {
    pendingBatchQueue.delete(key);
    for (const batch of queued) listener(batch);
  }

  return () => {
    subs.delete(listener);
    if (subs.size === 0) batchListeners.delete(key);
  };
}

export function patchIncomingVideoPoster(
  patch: IncomingWhiteboardVideoPosterPatch
): void {
  if (!patch.filePath || !patch.posterPath) return;
  const key = boardKey(patch.groupId, patch.boardId);
  const subs = videoPosterPatchListeners.get(key);
  if (subs && subs.size > 0) {
    for (const fn of subs) fn(patch);
    return;
  }
  const byFile = pendingVideoPosterPatches.get(key) ?? new Map();
  if (byFile.has(patch.filePath)) {
    byFile.delete(patch.filePath);
  }
  byFile.set(patch.filePath, patch);
  while (byFile.size > MAX_PENDING_VIDEO_POSTER_PATCHES) {
    const oldest = byFile.keys().next().value;
    if (oldest === undefined) break;
    byFile.delete(oldest);
  }
  pendingVideoPosterPatches.set(key, byFile);
}

export function subscribeIncomingVideoPosterPatches(
  groupId: string,
  boardId: string,
  listener: VideoPosterPatchListener
): () => void {
  const key = boardKey(groupId, boardId);
  const subs = videoPosterPatchListeners.get(key) ?? new Set();
  subs.add(listener);
  videoPosterPatchListeners.set(key, subs);

  const queued = pendingVideoPosterPatches.get(key);
  if (queued && queued.size > 0) {
    pendingVideoPosterPatches.delete(key);
    for (const patch of queued.values()) listener(patch);
  }

  return () => {
    subs.delete(listener);
    if (subs.size === 0) videoPosterPatchListeners.delete(key);
  };
}
