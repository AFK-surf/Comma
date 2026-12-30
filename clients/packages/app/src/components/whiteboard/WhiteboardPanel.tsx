/**
 * Comma Right-Sidebar 240Hz Figma-grade Whiteboard Panel.
 *
 * Wires together:
 * - Pure TS WhiteboardEngine + Canvas2D WhiteboardRenderer (0 React re-renders during interaction)
 * - Strict ETag CAS persistence (If-Match: "none" on 404 create, single-flight save queue, 412 live merge)
 * - One board per Task (`whiteboard-contract.md` v4): full-bleed canvas, a top-center
 *   connection status pill (reconnecting / read-only only), and the canvas dock (bottom center)
 * - Per-board canvas settings (background color, dot grid) saved in `.cboard.json`
 * - ResizeObserver with lockCenterOnResize & cached toolbar width (zero per-frame layout reflow)
 * - FloatingToolbar (Quick edit, Upscale, Remove BG, Split layers, Crop, Download, Send to Chat)
 * - Every edit belongs to the board's Task: Remove BG and Upscale call `image-ops` directly and
 *   concurrently; Quick edit and Split layers are sent into the Task and filled from its replies
 * - Drag-and-drop image upload + incoming "Open in Whiteboard" queue
 */

import { taskFileOwner } from "@comma/core/chat";
import { useCall, useTopic, type FileSource } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { Button } from "@comma/ui/components/Button";
import {
  ArrowRedoIcon,
  ArrowsRepeatIcon,
  ArrowUndoIcon,
  DotGridIcon,
  FullScreenIcon,
} from "@comma/ui/components/icons";
import { detectAppKeybindingPlatform } from "@comma/ui/components/settings-shortcut";
import { useTextEditContextMenuState } from "@comma/ui/components/menu";
import { toast } from "@comma/ui/components/toast";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { cx } from "@comma/ui/components/utils";
import {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type DragEvent,
  useId,
} from "react";
import { useOptionalChatRegistry } from "../chat/ChatProvider";
import { useStageDraftSelection } from "../chat/composer/draftSelections";
import { useCommaUiThemeName } from "../commaUiTheme";
import { useMembershipResolution } from "../people/TaskMembers";
import { downloadFile } from "../../runtime-files/fileDownloads";
import { readFileBlob } from "../../runtime-files/fileSources";
import { copyImageBlob } from "../../runtime-files/imageClipboard";
import {
  canSplitVideoAt,
  clampZoom,
  cloneBoard,
  computeFitCamera,
  computeVideoEditorFocusCamera,
  createEmptyBoard,
  createWhiteboardId,
  effectiveVideoRange,
  findExistingNodeByFilePath,
  findExistingNodeForIncoming,
  FULL_CROP,
  getWhiteboardInstanceEntropy,
  isDarkCanvasBackground,
  isFullCrop,
  isLocalUploadPlaceholder,
  isNodeVisibleInViewport,
  isValidUploadPath,
  isVideoEdited,
  isVideoTrimmed,
  LodImageCache,
  mergeBoards,
  nextZIndex,
  normalizeVideoMeta,
  parseHlc,
  placeBatchInGrid,
  placeDerivedNode,
  placeHorizontalFollowing,
  placeNodeInViewportCenter,
  placeStandaloneNode,
  resolveCanvasBackground,
  resolveFailedToastTargets,
  localVideoPosterKey,
  screenToWorld,
  stripLocalUploadPlaceholders,
  summarizeActionLabel,
  WhiteboardCollabController,
  WhiteboardEngine,
  WhiteboardRenderer,
  VIDEO_EDITOR_BAR_DEFAULT_H,
  VIDEO_EDITOR_BAR_GAP_PX,
  type CollabConnectionState,
  type WhiteboardCamera,
  type WhiteboardDocument,
  type WhiteboardEditAction,
  type WhiteboardNode,
  type WhiteboardNodeKind,
  type WhiteboardTheme,
  type WhiteboardVideoPlaybackRate,
} from "./engine";
import {
  WhiteboardCollabLayer,
  type WhiteboardCollabLayerHandle,
} from "./WhiteboardCollabLayer";
import {
  captureLoadedVideoSnapshot,
  classifyWhiteboardFile,
  decodeVideoMetadataAndPoster,
  detectBlobImageMime,
  detectImageMimeFromBytes,
  extractVideoFramePng,
  hasWhiteboardDropPayload,
  inferVideoMimeType,
  maybeCompressRetinaPng,
  normalizeImageUploadName,
  parseDraggedChatMedia,
  placeDroppedBatch,
  sampleVideoFilmstrip,
  seekVideoCoalesced,
  settleVideoFrameAt,
  sha256Hex,
  whiteboardSessionUploadCache,
} from "./mediaDrop";
import {
  VIDEO_EDITOR_FILMSTRIP_FRAMES,
  VIDEO_FRAME_STEP_MS,
  VideoEditorBar,
  videoEditorBarWidth,
  type VideoEditorBarHandle,
} from "./VideoEditorBar";
import {
  VIDEO_CARD_PLAYER_MIN_H,
  VIDEO_CARD_PLAYER_MIN_W,
  VideoCardPlayer,
  type VideoCardPlayerHandle,
} from "./VideoCardPlayer";
import { VideoToolbar } from "./VideoToolbar";
import {
  createThumbnailDataUrl,
  decodeBlobToImage,
  measureImageBlobDimensions,
  rasterizeCropToPng,
} from "./cropExport";
import {
  computeFloatingToolbarPosition,
  quickEditPlacement,
  FloatingToolbar,
  type FloatingToolbarAnchor,
} from "./FloatingToolbar";
import {
  BoardBreadcrumb,
  CanvasBackgroundPicker,
  CanvasDock,
  CanvasDockNavigator,
  HudDivider,
  HudIconButton,
  WhiteboardFailedToast,
  ZoomMenuButton,
  type ScrubberItem,
  whiteboardFloatingSurfaceClasses,
  whiteboardRaisedShadowClasses,
} from "./WhiteboardChrome";
import {
  createCoreWhiteboardClient,
  type WhiteboardClient,
  type WhiteboardImageOpAction,
} from "./whiteboardApi";
import {
  addLoadedWhiteboardMediaKey,
  buildLoadedWhiteboardIndex,
  clearLoadedWhiteboardMediaKeys,
  getLatestWhiteboardSendToChat,
  setWhiteboardPanelActive,
  subscribeIncomingWhiteboardBatches,
  subscribeIncomingWhiteboardImages,
  subscribeIncomingVideoPosterPatches,
  syncLoadedWhiteboardIndex,
  whiteboardMediaSourceKey,
  type IncomingWhiteboardBatch,
  type IncomingWhiteboardImage,
  type IncomingWhiteboardVideoPosterPatch,
} from "./whiteboardStore";
import {
  reorderActionToMode,
  WhiteboardCardContextMenu,
  type WhiteboardCardContextMenuAction,
} from "./WhiteboardCardContextMenu";
import {
  poseOfCrop,
  whiteboardBoardKey,
  whiteboardFly,
  type FlyTarget,
  type WhiteboardFlight,
} from "./whiteboardFlyTransition";
import { useWhiteboardFlightInbound } from "./WhiteboardFlyPortal";

export interface WhiteboardFocusTarget {
  messageId?: string | undefined;
  attachmentIndex?: number | undefined;
  filePath?: string | undefined;
  fileName?: string | undefined;
  mimeType?: string | undefined;
  kind?: WhiteboardNodeKind | undefined;
  /** Pixel size of the media, when the caller has it: a new card takes its shape. */
  naturalWidth?: number | undefined;
  naturalHeight?: number | undefined;
  /** The flight that carries it over from the chat (`whiteboardFlyTransition`). */
  flightId?: number | undefined;
  /** Monotonic request token so clicking the same media again re-focuses it. */
  requestId: number;
}

export interface BoardCapabilities {
  canWriteDoc: boolean;
  canUploadMedia: boolean;
  canRunAiOps: boolean;
  canPinAttachment: boolean;
  canSendToChat: boolean;
  canExportVideo: boolean;
}

export function computeBoardCapabilities(input: {
  effectiveReadOnly: boolean;
  isGuest: boolean;
  hideAiActions: boolean;
  hasStageSelection?: boolean | undefined;
}): BoardCapabilities {
  const canWriteDoc = !input.effectiveReadOnly;
  return {
    canWriteDoc,
    canUploadMedia: canWriteDoc && !input.isGuest,
    canRunAiOps: canWriteDoc && !input.isGuest && !input.hideAiActions,
    canPinAttachment: canWriteDoc && !input.isGuest,
    canSendToChat: Boolean(input.hasStageSelection) && !input.isGuest,
    canExportVideo: canWriteDoc && !input.isGuest,
  };
}

/** Collects the media keys (`${messageId}:${attachmentIndex}` and `file_path`) currently present on the board. */
export function extractPinnedMediaKeys(
  nodes: readonly WhiteboardNode[]
): ReadonlySet<string> {
  const keys = new Set<string>();
  for (const n of nodes) {
    if (
      n.asset.source_message_id &&
      n.asset.source_attachment_index !== null &&
      n.asset.source_attachment_index !== undefined
    ) {
      keys.add(`${n.asset.source_message_id}:${n.asset.source_attachment_index}`);
    }
    if (n.asset.file_path) {
      keys.add(n.asset.file_path);
    }
  }
  return keys;
}

interface WorkerImageOutput {
  filePath: string;
  mimeType: string;
  sourceMessageId: string;
  sourceAttachmentIndex: number;
  naturalWidth: number;
  naturalHeight: number;
  blob?: Blob | undefined;
}

const WHITEBOARD_AVATAR_PATH_RE =
  /^\/v1\/comma\/whiteboards\/([^/]+)\/([^/]+)\/avatars\/([^/]+)\/([^/?#]+)$/;
const COLLAB_AVATAR_PATH_RE =
  /^\/v1\/comma\/collaborations\/([^/]+)\/([^/]+)\/members\/([^/]+)\/avatar\/([^/?#]+)$/;
const ME_AVATAR_PATH_RE = /^\/v1\/comma\/me\/avatar\/([^/?#]+)$/;
const COLLEAGUE_AVATAR_PATH_RE =
  /^\/v1\/comma\/workspaces\/([^/]+)\/team-colleagues\/([^/]+)\/avatar\/([^/?#]+)$/;

export function parseWhiteboardAvatarFileSource(rawUrl: string): FileSource | null {
  const wbMatch = WHITEBOARD_AVATAR_PATH_RE.exec(rawUrl);
  if (wbMatch) {
    return {
      source: "whiteboard-avatar",
      group: decodeURIComponent(wbMatch[1]!),
      board: decodeURIComponent(wbMatch[2]!),
      user: decodeURIComponent(wbMatch[3]!),
      revision: decodeURIComponent(wbMatch[4]!),
    };
  }
  const collabMatch = COLLAB_AVATAR_PATH_RE.exec(rawUrl);
  if (collabMatch) {
    return {
      source: "collaboration-avatar",
      group: decodeURIComponent(collabMatch[1]!),
      task: decodeURIComponent(collabMatch[2]!),
      user: decodeURIComponent(collabMatch[3]!),
      revision: decodeURIComponent(collabMatch[4]!),
    };
  }
  const meMatch = ME_AVATAR_PATH_RE.exec(rawUrl);
  if (meMatch) {
    return {
      source: "avatar",
      revision: decodeURIComponent(meMatch[1]!),
    };
  }
  const colleagueMatch = COLLEAGUE_AVATAR_PATH_RE.exec(rawUrl);
  if (colleagueMatch) {
    return {
      source: "colleague-avatar",
      workspace: decodeURIComponent(colleagueMatch[1]!),
      colleague: decodeURIComponent(colleagueMatch[2]!),
      revision: decodeURIComponent(colleagueMatch[3]!),
    };
  }
  return null;
}

export interface WhiteboardPanelProps {
  workspaceId: string;
  groupId: string;
  /** The Task the board belongs to: every edit runs in it. */
  conversationId: string;
  boardId: string;
  initialTitle?: string | undefined;
  isActive?: boolean | undefined;
  theme?: WhiteboardTheme | undefined;
  whiteboardClient?: WhiteboardClient | undefined;
  /** Optional override for host HEIC/HEIF/TIFF image transcoding (tests). */
  transcodeImageOverride?:
    | ((input: {
        bytes: Uint8Array;
        name: string;
        mediaType: string;
      }) => Promise<{ bytes: Uint8Array; name: string; mediaType: string }>)
    | null
    | undefined;
  /** Optional collaboration controller override for deterministic tests and demos. */
  collabControllerOverride?: WhiteboardCollabController | null | undefined;
  /** Optional node focus request (e.g. Guest clicking "Edit in Whiteboard" on a chat image/video). */
  focusTarget?: WhiteboardFocusTarget | null | undefined;
  /** True when rendered for an unauthenticated External Email Guest session. */
  isGuest?: boolean | undefined;
  /** Hides AI editing actions (Quick edit, Remove BG, Upscale, Split layers) for External Email Guests. */
  hideAiActions?: boolean | undefined;
  /** Forces view-only mode (e.g. ended task). */
  readOnly?: boolean | undefined;
  onTitleChange?: ((title: string) => void) | undefined;
  /** Reports the set of pinned media keys (`messageId:attachmentIndex` & `file_path`) whenever board media change. */
  onPinnedMediaKeysChange?: ((keys: ReadonlySet<string>) => void) | undefined;
}

/** Threshold above which workspace image uploads switch to stream PUT (512MB limit). */
export const LARGE_IMAGE_STREAM_THRESHOLD_BYTES = 9_500_000;

export { isLocalUploadPlaceholder, stripLocalUploadPlaceholders };

function persistedContentUnchanged(
  a: WhiteboardDocument,
  b: WhiteboardDocument | null
): boolean {
  if (!b) return false;
  if (
    a.title !== b.title ||
    a.canvas.background !== b.canvas.background ||
    a.canvas.show_grid !== b.canvas.show_grid ||
    a.camera.x !== b.camera.x ||
    a.camera.y !== b.camera.y ||
    a.camera.zoom !== b.camera.zoom ||
    a.nodes.length !== b.nodes.length
  ) {
    return false;
  }
  for (let i = 0; i < a.nodes.length; i += 1) {
    if (JSON.stringify(a.nodes[i]) !== JSON.stringify(b.nodes[i])) {
      return false;
    }
  }
  return true;
}

/** Edits that run silently on `image-ops`, apart from the Task's conversation. */
export function isDirectImageOpAction(
  action: WhiteboardEditAction
): action is WhiteboardImageOpAction {
  return (
    action === "remove_bg" ||
    action === "upscale" ||
    action === "quick_edit" ||
    action === "split_layers"
  );
}

/** Safety grace window (> backend 180s timeout) before a running card can ever be considered orphaned. */
export const ORPHAN_RUNNING_GRACE_MS = 5 * 60 * 1000;

export interface OrphanRunningCheckOptions {
  nowMs: number;
  helloReceived: boolean;
  activeActivityIds?: ReadonlySet<string> | undefined;
  localActorId?: string | null | undefined;
  graceMs?: number | undefined;
}

/**
 * Image-op / drop placeholders left running with no local or active remote request behind them.
 * Never marks any running card as failed before `hello.activities` has been received,
 * within the 5-minute safety grace window, while covered by a live `ai_activity`,
 * or when initiated by a different collaborator.
 */
export function orphanedImageOpNodeIds(
  nodes: readonly WhiteboardNode[],
  inFlight: ReadonlySet<string>,
  options?: OrphanRunningCheckOptions
): string[] {
  const opts: OrphanRunningCheckOptions = options ?? {
    nowMs: uiClock.now(),
    helloReceived: false,
  };

  if (!opts.helloReceived) return [];
  const graceMs = opts.graceMs ?? ORPHAN_RUNNING_GRACE_MS;

  return nodes
    .filter((n) => {
      if (n.pending_task?.status !== "running") return false;
      const isDirectOpOrDrop =
        n.pending_task.task_id.startsWith("wb-op-") ||
        n.pending_task.task_id.startsWith("wb-drop-") ||
        n.pending_task.action === "remove_bg" ||
        n.pending_task.action === "upscale" ||
        n.pending_task.action === "quick_edit" ||
        n.pending_task.action === "split_layers";
      if (!isDirectOpOrDrop) return false;
      if (inFlight.has(n.id)) return false;
      if (
        opts.activeActivityIds?.has(n.id) ||
        opts.activeActivityIds?.has(n.pending_task.task_id)
      ) {
        return false;
      }
      if (opts.nowMs - n.updated_at_ms < graceMs) return false;
      const parsedHlc = n.hlc ? parseHlc(n.hlc) : null;
      if (parsedHlc) {
        if (!opts.localActorId || parsedHlc.actorId !== opts.localActorId) {
          return false;
        }
      }
      return true;
    })
    .map((n) => n.id);
}

/**
 * Returns the shortest remaining grace time (ms) among local direct-op/drop
 * running cards that were skipped ONLY because `nowMs - updated_at_ms < graceMs`,
 * or `null` when no such cards exist (so zero timers are scheduled at idle).
 */
export function nextOrphanGraceRemainingMs(
  nodes: readonly WhiteboardNode[],
  inFlight: ReadonlySet<string>,
  options: OrphanRunningCheckOptions
): number | null {
  if (!options.helloReceived) return null;
  const graceMs = options.graceMs ?? ORPHAN_RUNNING_GRACE_MS;
  let minRemaining = Infinity;
  for (const n of nodes) {
    if (n.pending_task?.status !== "running") continue;
    const isDirectOpOrDrop =
      n.pending_task.task_id.startsWith("wb-op-") ||
      n.pending_task.task_id.startsWith("wb-drop-") ||
      n.pending_task.action === "remove_bg" ||
      n.pending_task.action === "upscale" ||
      n.pending_task.action === "quick_edit" ||
      n.pending_task.action === "split_layers";
    if (!isDirectOpOrDrop) continue;
    if (inFlight.has(n.id)) continue;
    if (
      options.activeActivityIds?.has(n.id) ||
      options.activeActivityIds?.has(n.pending_task.task_id)
    ) {
      continue;
    }
    const parsedHlc = n.hlc ? parseHlc(n.hlc) : null;
    if (parsedHlc) {
      if (!options.localActorId || parsedHlc.actorId !== options.localActorId) {
        continue;
      }
    }
    const elapsed = options.nowMs - n.updated_at_ms;
    if (elapsed < graceMs) {
      const remaining = Math.max(0, graceMs - elapsed);
      if (remaining < minRemaining) minRemaining = remaining;
    }
  }
  return Number.isFinite(minRemaining) ? minRemaining : null;
}

/** Zoom stops the HUD's − / + buttons step through. */
const ZOOM_STOPS = [
  0.02, 0.05, 0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64,
] as const;

export function nextZoomStop(zoom: number, direction: 1 | -1): number {
  if (direction > 0) {
    return (
      ZOOM_STOPS.find((z) => z > zoom * 1.001) ?? ZOOM_STOPS[ZOOM_STOPS.length - 1]!
    );
  }
  for (let i = ZOOM_STOPS.length - 1; i >= 0; i -= 1) {
    if (ZOOM_STOPS[i]! < zoom * 0.999) return ZOOM_STOPS[i]!;
  }
  return ZOOM_STOPS[0];
}

/**
 * The order the dock walks the board's items in: reading order, rows by
 * vertical overlap (top to bottom), left to right inside a row.
 */
export function orderNodesForNavigation(
  nodes: readonly WhiteboardNode[]
): WhiteboardNode[] {
  const sorted = nodes.toSorted(
    (a, b) => a.y - b.y || a.x - b.x || a.z_index - b.z_index
  );
  const rows: { top: number; bottom: number; items: WhiteboardNode[] }[] = [];
  for (const n of sorted) {
    const cy = n.y + n.h * 0.5;
    const row = rows.find((r) => cy >= r.top && cy <= r.bottom);
    if (row) row.items.push(n);
    else rows.push({ top: n.y, bottom: n.y + n.h, items: [n] });
  }
  return rows.flatMap((r) => r.items.toSorted((a, b) => a.x - b.x));
}

/** World size of the card a chat picture or video gets. */
function chatMediaCardSize(
  kind: WhiteboardNodeKind,
  naturalW: number,
  naturalH: number
): { w: number; h: number } {
  const isVideo = kind === "video";
  const scale = Math.min(1, (isVideo ? 480 : 420) / Math.max(1, naturalW, naturalH));
  return {
    w: Math.max(isVideo ? 160 : 80, Math.round(naturalW * scale)),
    h: Math.max(isVideo ? 90 : 80, Math.round(naturalH * scale)),
  };
}

/** The view that shows one card opened from the chat: centered, at most 100%. */
function chatMediaFocusCamera(
  card: { x: number; y: number; w: number; h: number },
  viewport: { w: number; h: number }
): WhiteboardCamera {
  return computeFitCamera(
    { x: card.x, y: card.y, w: card.w, h: card.h },
    viewport.w,
    viewport.h,
    72,
    1.0
  );
}

/** Default bottom offset (px) for whiteboard overlays sitting 12px above CanvasDock (14 + 40 + 12). */
const FAILED_TOAST_DOCK_BOTTOM_PX = 66;

/** Whether a failed card has a valid source to retry against. */
function canRetryFailedNode(
  node: WhiteboardNode,
  nodes: readonly WhiteboardNode[],
  retrySources: ReadonlyMap<string, { sourceFilePath: string }>
): boolean {
  if (!node.pending_task || node.pending_task.task_id.startsWith("wb-drop-")) {
    return false;
  }
  return (
    Boolean(
      node.lineage.parent_node_id &&
      nodes.some(
        (n) => n.id === node.lineage.parent_node_id && Boolean(n.asset.file_path)
      )
    ) || Boolean(retrySources.get(node.id)?.sourceFilePath)
  );
}

/** Stops an offscreen player and frees its decoder and object URL (when fallback blob-backed). */
function disposeVideoEntry(entry: {
  video: HTMLVideoElement;
  url: string | null;
  streamRequestId: string | null;
}): void {
  entry.video.pause();
  entry.video.removeAttribute("src");
  entry.video.load();
  if (entry.url) URL.revokeObjectURL(entry.url);
}

/**
 * Builds the `FileSource` for streaming a whiteboard video via core `fileStream`.
 * Always binds `task` to the current whiteboard's Task `conversationId` (never
 * `node.asset.source_conversation_id`) so cross-workspace collaborators authorize
 * against the board's Task route instead of hitting the owner's private group route.
 */
function whiteboardVideoFileSource(
  groupId: string,
  boardTaskId: string,
  path: string
): FileSource {
  const task = taskFileOwner(path, boardTaskId) ?? (boardTaskId || undefined);
  return {
    source: "group-file",
    group: groupId,
    path,
    ...(task ? { task } : {}),
  };
}

interface VideoStreamRequest {
  requestId: string;
  ownerId: string;
  source: FileSource;
  mimeType: string;
}

const WhiteboardVideoStreamSubscriber = memo(function WhiteboardVideoStreamSubscriber({
  requestId,
  ownerId,
  source,
  mimeType,
  onStatus,
}: {
  requestId: string;
  ownerId: string;
  source: FileSource;
  mimeType: string;
  onStatus: (
    requestId: string,
    ownerId: string,
    result: { status: "ready"; url: string } | { status: "unsupported" | "failed" }
  ) => void;
}) {
  const { value, loading, error } = useTopic({
    topic: "fileStream",
    source: JSON.stringify(source),
    type: mimeType,
  });
  const onStatusRef = useRef(onStatus);
  onStatusRef.current = onStatus;
  useEffect(() => {
    if (error) {
      onStatusRef.current(requestId, ownerId, { status: "failed" });
      return;
    }
    if (!value) {
      if (!loading) {
        onStatusRef.current(requestId, ownerId, { status: "unsupported" });
      }
      return;
    }
    if (value.status === "ready" && value.url) {
      onStatusRef.current(requestId, ownerId, { status: "ready", url: value.url });
      return;
    }
    if (value.status === "unsupported" || value.status === "failed") {
      onStatusRef.current(requestId, ownerId, { status: value.status });
    }
  }, [error, loading, ownerId, requestId, value]);
  return null;
});

function matchesFocusVisible(el: HTMLElement): boolean {
  try {
    return el.matches(":focus-visible");
  } catch {
    return false;
  }
}

function requiredSlotsForEditAction(
  action: WhiteboardEditAction,
  isRetry: boolean
): number {
  if (action === "split_layers") return isRetry ? 1 : 2;
  return isRetry ? 0 : 1;
}

function videoExtensionFromMimeOrPath(mimeType: string, filePath: string): string {
  const normalized = mimeType.toLowerCase().split(";")[0]?.trim() ?? "";
  if (normalized === "video/quicktime") return "mov";
  if (normalized === "video/webm") return "webm";
  if (normalized === "video/x-m4v") return "m4v";
  if (normalized === "video/mp4") return "mp4";
  const match = /\.([a-z0-9]+)$/i.exec(filePath.split("?")[0] ?? "");
  return match?.[1]?.toLowerCase() || "mp4";
}

function imageExtensionFromMime(mimeType: string | undefined): string {
  const normalized = (mimeType ?? "").toLowerCase().split(";")[0]?.trim() ?? "";
  if (normalized === "image/jpeg") return "jpg";
  if (normalized === "image/webp") return "webp";
  if (normalized === "image/gif") return "gif";
  return "png";
}

const WHITEBOARD_DOWNLOAD_MAX_FILENAME_BYTES = 200;

function formatWhiteboardDownloadFileName(
  title: string | undefined,
  fallbackStem: string,
  ext: string
): string {
  const normalizedExt = ext.replace(/^\.+/, "").toLowerCase() || "png";
  const suffix = `.${normalizedExt}`;
  const rawStem = (title ?? "")
    .trim()
    .replace(/[\\/:*?"<>|]+/g, "_")
    .replace(/\.(png|jpe?g|webp|gif|heic|heif|mp4|mov|m4v|webm)$/i, "")
    .trim();
  const stem = rawStem || fallbackStem;
  const encoder = new TextEncoder();
  const suffixBytes = encoder.encode(suffix).byteLength;
  const maxStemBytes = Math.max(
    1,
    WHITEBOARD_DOWNLOAD_MAX_FILENAME_BYTES - suffixBytes
  );
  if (encoder.encode(stem).byteLength <= maxStemBytes) {
    return `${stem}${suffix}`;
  }
  let truncated = "";
  let usedBytes = 0;
  for (const ch of stem) {
    const chBytes = encoder.encode(ch).byteLength;
    if (usedBytes + chBytes > maxStemBytes) break;
    truncated += ch;
    usedBytes += chBytes;
  }
  return `${truncated.trim() || fallbackStem}${suffix}`;
}

function isTextControl(el: Element | null): boolean {
  return (
    el instanceof HTMLElement &&
    (el.tagName === "INPUT" ||
      el.tagName === "TEXTAREA" ||
      el.isContentEditable ||
      Boolean(el.closest('[contenteditable="true"]')))
  );
}

export function WhiteboardPanel({
  workspaceId,
  groupId,
  conversationId,
  boardId,
  initialTitle,
  isActive = true,
  theme: themeProp,
  whiteboardClient,
  transcodeImageOverride,
  collabControllerOverride,
  focusTarget,
  isGuest: isGuestProp = false,
  hideAiActions = false,
  readOnly = false,
  onTitleChange,
  onPinnedMediaKeysChange,
}: WhiteboardPanelProps) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const callCore = useCall();
  const chatRegistry = useOptionalChatRegistry();
  const stageSelection = useStageDraftSelection();
  const appThemeName = useCommaUiThemeName();
  const theme: WhiteboardTheme =
    themeProp ?? (appThemeName === "Dark mode" ? "dark" : "light");
  const themeRef = useRef(theme);
  themeRef.current = theme;

  const {
    membership,
    isResolving: isMembershipResolving,
    isForeignGroup,
  } = useMembershipResolution(
    whiteboardClient || isGuestProp ? undefined : conversationId,
    whiteboardClient || isGuestProp ? undefined : groupId
  );
  const unauthorizedForeignGroup =
    !whiteboardClient &&
    !isGuestProp &&
    !isMembershipResolving &&
    isForeignGroup &&
    !membership;

  const boardClient = useMemo(
    () =>
      whiteboardClient ??
      createCoreWhiteboardClient(
        callCore,
        membership
          ? { scope: "collaborator", groupId, taskId: conversationId }
          : undefined
      ),
    [callCore, conversationId, groupId, membership, whiteboardClient]
  );

  const boardKey = whiteboardBoardKey(groupId, boardId);
  const boardKeyRef = useRef(boardKey);
  boardKeyRef.current = boardKey;
  const flightInbound = useWhiteboardFlightInbound(boardKey);
  const isActiveRef = useRef(isActive);
  isActiveRef.current = isActive;

  useEffect(() => {
    setWhiteboardPanelActive(groupId, boardId, isActive);
    return () => {
      setWhiteboardPanelActive(groupId, boardId, false);
    };
  }, [boardId, groupId, isActive]);

  const portalScopeId = useId();
  const panelRef = useRef<HTMLDivElement | null>(null);
  const hadPanelFocusRef = useRef(false);
  const pointerHoveredRef = useRef(false);
  const isWithinWhiteboard = useCallback(
    (node: Node | null): boolean => {
      if (!node) return false;
      if (panelRef.current?.contains(node)) return true;
      return (
        node instanceof Element &&
        Boolean(node.closest(`[data-whiteboard-portal="${portalScopeId}"]`))
      );
    },
    [portalScopeId]
  );
  const focusPanel = useCallback(() => {
    hadPanelFocusRef.current = true;
    panelRef.current?.focus({ preventScroll: true });
  }, []);
  const containerRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const lastPointerPosRef = useRef<{ x: number; y: number } | null>(null);
  const toolbarOuterRef = useRef<HTMLDivElement | null>(null);
  const toolbarWidthRef = useRef<number>(560);
  const collabLayerRef = useRef<WhiteboardCollabLayerHandle | null>(null);
  const collabRef = useRef<WhiteboardCollabController | null>(null);
  const [collabController, setCollabController] =
    useState<WhiteboardCollabController | null>(null);
  const lastCollabTickMsRef = useRef<number>(0);
  const [collabState, setCollabState] = useState<CollabConnectionState>("disconnected");
  const [collabCanWrite, setCollabCanWrite] = useState<boolean | null>(null);
  const effectiveReadOnly =
    readOnly ||
    unauthorizedForeignGroup ||
    collabState === "readonly_ended" ||
    collabCanWrite === false;
  const effectiveReadOnlyRef = useRef(effectiveReadOnly);
  effectiveReadOnlyRef.current = effectiveReadOnly;
  const isGuestSession = Boolean(
    isGuestProp ||
    boardClient.isGuest ||
    collabController?.getLocalActor()?.is_guest === true
  );
  const capabilities = useMemo(
    () =>
      computeBoardCapabilities({
        effectiveReadOnly,
        isGuest: isGuestSession,
        hideAiActions,
        hasStageSelection: Boolean(stageSelection),
      }),
    [effectiveReadOnly, hideAiActions, isGuestSession, stageSelection]
  );
  const capabilitiesRef = useRef(capabilities);
  capabilitiesRef.current = capabilities;

  const loadCollabAvatarBlob = useCallback(
    async (avatarUrl: string, signal: AbortSignal): Promise<Blob | null> => {
      if (isGuestSession) {
        return (await boardClient.fetchAvatarBlob?.(avatarUrl, signal)) ?? null;
      }
      const source = parseWhiteboardAvatarFileSource(avatarUrl);
      if (!source) return null;
      try {
        return await readFileBlob(callCore, source, signal);
      } catch {
        return null;
      }
    },
    [boardClient, callCore, isGuestSession]
  );
  const orphanRecheckTimerRef = useRef<CancelUiTimer | null>(null);
  const cachedAllNodesRef = useRef<{
    docNodes: readonly WhiteboardNode[];
    docLen: number;
    virtualNodes: readonly WhiteboardNode[];
    allNodes: readonly WhiteboardNode[];
  } | null>(null);

  // Persistence & single-flight queue refs
  const revisionRef = useRef<string>("");
  const baseBoardRef = useRef<WhiteboardDocument | null>(null);
  const boardReadyRef = useRef(false);
  const seqRef = useRef(1);
  const cancelSaveTimerRef = useRef<CancelUiTimer | null>(null);
  const inFlightSaveRef = useRef(false);
  const pendingSaveRef = useRef(false);
  const inFlightDocRef = useRef<WhiteboardDocument | null>(null);

  const [boardTitle, setBoardTitle] = useState(
    initialTitle || messages.whiteboard_default_title()
  );
  const [boardReady, setBoardReady] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [loadAttempt, setLoadAttempt] = useState(0);
  /** In-flight `image-ops` requests by placeholder: deleting the card aborts its request. */
  const imageOpsRef = useRef(
    new Map<string, { taskId: string; controller: AbortController }>()
  );
  /** Active offscreen `<video>` elements by nodeId (for inline playback & frame extraction). */
  const videoElsRef = useRef(
    new Map<
      string,
      { video: HTMLVideoElement; url: string | null; streamRequestId: string | null }
    >()
  );
  const [videoStreamRequests, setVideoStreamRequests] = useState<
    readonly VideoStreamRequest[]
  >([]);
  const videoStreamSeqRef = useRef(0);
  const videoStreamWaitersRef = useRef(new Map<string, (url: string | null) => void>());
  const videoLoadPromisesRef = useRef(
    new Map<string, Promise<HTMLVideoElement | null>>()
  );
  const playingVideoIdRef = useRef<string | null>(null);
  const [playingVideoId, setPlayingVideoId] = useState<string | null>(null);
  const [videoTimeMs, setVideoTimeMs] = useState(0);
  /** The video whose bottom Video Editor Bar is open (it replaces the Canvas Dock). */
  const [videoEditorId, setVideoEditorId] = useState<string | null>(null);
  const videoEditorIdRef = useRef(videoEditorId);
  videoEditorIdRef.current = videoEditorId;
  const videoEditorBarRef = useRef<VideoEditorBarHandle | null>(null);
  /**
   * The hover player of a video card: the card it shows on (`null` when
   * hidden), the card being scrubbed (it stays up while the pointer drifts),
   * the box placed on the card's screen rect, and its imperative handle.
   */
  const [cardPlayerId, setCardPlayerId] = useState<string | null>(null);
  const cardPlayerIdRef = useRef<string | null>(null);
  const cardScrubIdRef = useRef<string | null>(null);
  const cardPlayerOuterRef = useRef<HTMLDivElement | null>(null);
  const cardPlayerRef = useRef<VideoCardPlayerHandle | null>(null);
  const editorBarHeightPx = useCallback(
    () => videoEditorBarRef.current?.heightPx() || VIDEO_EDITOR_BAR_DEFAULT_H,
    []
  );
  const [editorBarBottomClearPx, setEditorBarBottomClearPx] = useState(
    VIDEO_EDITOR_BAR_DEFAULT_H + 24
  );
  const knownNodeStatusRef = useRef<Map<string, "running" | "failed" | "ready">>(
    new Map()
  );
  const knownBoardKeyRef = useRef<string>("");
  const seededRef = useRef(false);
  const [liveFailedIds, setLiveFailedIds] = useState<string[]>([]);
  const [dismissedSelectionKey, setDismissedSelectionKey] = useState("");
  /**
   * Camera of one editing session: the view before it opened, the focus the
   * editor last set, and whether a split reframed the board. Transient only.
   */
  const editorCameraRef = useRef<{
    shownId: string | null;
    before: WhiteboardCamera | null;
    focus: WhiteboardCamera | null;
    reframed: boolean;
    skipFocusId: string | null;
  }>({ shownId: null, before: null, focus: null, reframed: false, skipFocusId: null });
  const [filmstripFrames, setFilmstripFrames] = useState<string[]>([]);
  const [isExportingVideo, setIsExportingVideo] = useState(false);
  const videoTimeMsRef = useRef(videoTimeMs);
  videoTimeMsRef.current = videoTimeMs;
  const dragDepthRef = useRef(0);
  const [isDragOver, setIsDragOver] = useState(false);
  const [uiVersion, setUiVersion] = useState(0);
  const [busyAction, setBusyAction] = useState(false);
  const [quickEditRequestToken, setQuickEditRequestToken] = useState(0);
  const cardMenuTriggerRef = useRef<Element | null>(null);
  const cardMenuState = useTextEditContextMenuState({ isEnabled: true });
  const cardMenuHandleOpenChangeRef = useRef(cardMenuState.handleOpenChange);
  cardMenuHandleOpenChangeRef.current = cardMenuState.handleOpenChange;
  const [viewportSize, setViewportSize] = useState({ w: 800, h: 600 });

  const lodCache = useMemo(() => new LodImageCache(), []);
  useEffect(() => () => lodCache.dispose(), [lodCache]);

  const rendererRef = useRef<WhiteboardRenderer | null>(null);
  const engineRef = useRef<WhiteboardEngine | null>(null);
  const zoomLabelRef = useRef<HTMLSpanElement | null>(null);
  const viewportSizeRef = useRef(viewportSize);
  viewportSizeRef.current = viewportSize;
  const messagesRef = useRef(messages);
  messagesRef.current = messages;

  // Single-flight ETag CAS save queue with live 412 reconciliation
  const flushSave = useCallback(async () => {
    const inst = engineRef.current;
    if (!inst || !boardReadyRef.current || effectiveReadOnlyRef.current) return;
    const rev = revisionRef.current;
    if (!rev) return;

    if (inFlightSaveRef.current) {
      pendingSaveRef.current = true;
      return;
    }

    const docToSave = stripLocalUploadPlaceholders(cloneBoard(inst.getDocument()));
    const baseToUse = baseBoardRef.current;
    if (persistedContentUnchanged(docToSave, baseToUse)) {
      return;
    }
    inFlightSaveRef.current = true;
    inFlightDocRef.current = docToSave;
    pendingSaveRef.current = false;

    try {
      const connId = collabRef.current?.getConnId() ?? undefined;
      const res = await boardClient.putWhiteboard(
        groupId,
        docToSave,
        rev,
        baseToUse,
        connId
      );
      if (res.kind === "ok") {
        revisionRef.current = res.revision;
        baseBoardRef.current = cloneBoard(res.board);
        if (res.merged) {
          // Reconcile remote merged document with any local edits made while PUT was in flight,
          // preserving any still-active local upload placeholders.
          const currentLocal = inst.getDocument();
          const activeLocalDrops = currentLocal.nodes.filter(isLocalUploadPlaceholder);
          const mergedBase = pendingSaveRef.current
            ? mergeBoards(
                docToSave,
                stripLocalUploadPlaceholders(currentLocal),
                res.board
              )
            : res.board;
          const reconciled =
            activeLocalDrops.length > 0
              ? { ...mergedBase, nodes: [...mergedBase.nodes, ...activeLocalDrops] }
              : mergedBase;
          inst.syncRemoteDocument(reconciled);
        }
      } else {
        toast.error(messagesRef.current.whiteboard_error_save());
      }
    } finally {
      inFlightSaveRef.current = false;
      inFlightDocRef.current = null;
      if (pendingSaveRef.current) {
        pendingSaveRef.current = false;
        void flushSave();
      }
    }
  }, [boardClient, groupId]);

  const schedulePersist = useCallback(
    (doc: WhiteboardDocument) => {
      if (
        !boardReadyRef.current ||
        !revisionRef.current ||
        effectiveReadOnlyRef.current
      ) {
        return;
      }
      if (
        persistedContentUnchanged(
          stripLocalUploadPlaceholders(doc),
          baseBoardRef.current
        )
      ) {
        return;
      }
      if (inFlightSaveRef.current) {
        pendingSaveRef.current = true;
        return;
      }
      if (cancelSaveTimerRef.current) {
        cancelSaveTimerRef.current();
        cancelSaveTimerRef.current = null;
      }
      cancelSaveTimerRef.current = uiClock.after(280, () => {
        cancelSaveTimerRef.current = null;
        void flushSave();
      });
    },
    [flushSave]
  );

  // Flush any debounced save on unmount rather than dropping it
  useEffect(
    () => () => {
      if (cancelSaveTimerRef.current) {
        cancelSaveTimerRef.current();
        cancelSaveTimerRef.current = null;
        void flushSave();
      }
    },
    [flushSave]
  );

  // 240Hz imperative DOM overlay sync — ZERO React re-renders & ZERO getBoundingClientRect calls!
  const syncOverlaysToEngine = useCallback((inst: WhiteboardEngine) => {
    const nowMs = uiClock.now();
    const vp = viewportSizeRef.current;
    const collab = collabRef.current;
    if (collab) {
      const dtSec =
        lastCollabTickMsRef.current > 0
          ? Math.min(0.05, Math.max(0, (nowMs - lastCollabTickMsRef.current) / 1000))
          : 1 / 240;
      lastCollabTickMsRef.current = nowMs;
      const cNow = inst.getCamera();
      const tickRes = collab.tick(nowMs, dtSec, cNow);
      const docNodes = inst.getRenderNodes();
      const virtualNodes = collab.getVirtualPlaceholderNodes(docNodes);
      let allNodes: readonly WhiteboardNode[];
      if (virtualNodes.length === 0) {
        allNodes = docNodes;
      } else {
        const cached = cachedAllNodesRef.current;
        if (
          cached &&
          cached.docNodes === docNodes &&
          cached.docLen === docNodes.length &&
          cached.virtualNodes === virtualNodes
        ) {
          allNodes = cached.allNodes;
        } else {
          const combined = [...docNodes, ...virtualNodes];
          cachedAllNodesRef.current = {
            docNodes,
            docLen: docNodes.length,
            virtualNodes,
            allNodes: combined,
          };
          allNodes = combined;
        }
      }
      const bgHex = resolveCanvasBackground(
        inst.getCanvasSettings().background,
        themeRef.current
      );
      collabLayerRef.current?.syncFrame(
        nowMs,
        cNow,
        vp.w,
        vp.h,
        allNodes,
        isDarkCanvasBackground(bgHex)
      );
      if (tickRes.needsAnotherFrame) {
        rendererRef.current?.requestDraw();
      }
    }

    const c = inst.getCamera();
    // A card still flying in from the chat has no controls yet
    const hiddenNodeId = whiteboardFly.hiddenNodeId(boardKeyRef.current);
    // Playing video in the open editor: move its playhead with the frame (no React render)
    const editorId = videoEditorIdRef.current;
    if (editorId && playingVideoIdRef.current === editorId) {
      const el = videoElsRef.current.get(editorId)?.video;
      if (el) videoEditorBarRef.current?.setPlayhead(Math.round(el.currentTime * 1000));
    }
    if (zoomLabelRef.current) {
      zoomLabelRef.current.textContent = `${Math.round(c.zoom * 100)}%`;
    }
    // Hover player: on the hovered (or scrubbed) video card, never on the one
    // the Video Editor Bar edits, never on a card too small to hold it
    const cardOuter = cardPlayerOuterRef.current;
    if (cardOuter) {
      const scrubId = cardScrubIdRef.current;
      const hoverId = scrubId ?? inst.getHoveredId();
      const card = hoverId
        ? inst.getDocument().nodes.find((n) => n.id === hoverId)
        : undefined;
      const sw = card ? card.w * c.zoom : 0;
      const sh = card ? card.h * c.zoom : 0;
      const shown =
        card?.kind === "video" &&
        !card.pending_task &&
        effectiveVideoRange(card.video).durationMs > 0 &&
        card.id !== videoEditorIdRef.current &&
        card.id !== hiddenNodeId &&
        (scrubId === card.id || inst.getMode() === "idle") &&
        sw >= VIDEO_CARD_PLAYER_MIN_W &&
        sh >= VIDEO_CARD_PLAYER_MIN_H;
      const shownId = shown && card ? card.id : null;
      if (shown && card) {
        cardOuter.style.left = `${card.x * c.zoom + c.x}px`;
        cardOuter.style.top = `${card.y * c.zoom + c.y}px`;
        cardOuter.style.width = `${sw}px`;
        cardOuter.style.height = `${sh}px`;
        cardOuter.style.visibility = "visible";
      } else {
        cardOuter.style.visibility = "hidden";
      }
      if (shownId !== cardPlayerIdRef.current) {
        cardPlayerIdRef.current = shownId;
        setCardPlayerId(shownId);
        // The duration pill gives way to the player's time, and comes back
        rendererRef.current?.requestDraw();
      }
      if (shownId && playingVideoIdRef.current === shownId) {
        const el = videoElsRef.current.get(shownId)?.video;
        if (el) cardPlayerRef.current?.setTime(Math.round(el.currentTime * 1000));
      }
    }
    const tb = toolbarOuterRef.current;
    if (tb) {
      const selBoundsNow = inst.getSelectionBounds();
      const shouldShow =
        inst.getMode() === "idle" &&
        inst.getSelectedIds().length > 0 &&
        (hiddenNodeId === null || !inst.getSelectedIds().includes(hiddenNodeId)) &&
        selBoundsNow !== null;
      if (!shouldShow || !selBoundsNow) {
        tb.style.visibility = "hidden";
        tb.style.pointerEvents = "none";
      } else {
        const pos = computeFloatingToolbarPosition(
          {
            x: selBoundsNow.x * c.zoom + c.x,
            y: selBoundsNow.y * c.zoom + c.y,
            w: selBoundsNow.w * c.zoom,
            h: selBoundsNow.h * c.zoom,
            viewportW: vp.w,
            viewportH: vp.h,
          },
          toolbarWidthRef.current
        );
        tb.style.left = `${pos.left}px`;
        tb.style.top = `${pos.top}px`;
        tb.dataset.quickEdit = quickEditPlacement(pos.top);
        tb.style.visibility = "visible";
        tb.style.pointerEvents = "auto";
      }
    }
  }, []);

  const engine = useMemo(() => {
    const empty = createEmptyBoard({
      id: boardId,
      title: initialTitle || "Whiteboard",
      conversationId,
      nowMs: uiClock.now(),
    });
    const inst = new WhiteboardEngine(empty, {
      onRenderNeeded: () => {
        rendererRef.current?.requestDraw();
        syncOverlaysToEngine(inst);
      },
      onDocumentCommitted: (doc) => schedulePersist(doc),
      onUiStateChanged: () => setUiVersion((v) => v + 1),
    });
    engineRef.current = inst;
    return inst;
    // Re-create engine when switching boards.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [boardId, groupId]);

  const syncCanvasCursor = useCallback(
    (sx?: number, sy?: number) => {
      const canvas = canvasRef.current;
      if (!canvas) return;
      const pt =
        sx !== undefined && sy !== undefined
          ? { x: sx, y: sy }
          : lastPointerPosRef.current;
      const nextCursor = pt
        ? engine.getCursorAt(pt.x, pt.y, effectiveReadOnlyRef.current)
        : engine.getMode() === "pan"
          ? "grabbing"
          : engine.isCloningDrag()
            ? "copy"
            : engine.getModifiers().spaceKey
              ? "grab"
              : "default";
      if (canvas.style.cursor !== nextCursor) {
        canvas.style.cursor = nextCursor;
      }
    },
    [engine]
  );

  const renderer = useMemo(() => {
    const r = new WhiteboardRenderer({
      engine,
      lodCache,
      theme: themeRef.current,
      loadAssetBlob: (node) =>
        boardClient.fetchGroupFileBlob(
          groupId,
          node.kind === "video" ? (node.video?.poster_path ?? "") : node.asset.file_path
        ),
      getVideoElement: (nodeId) => videoElsRef.current.get(nodeId)?.video ?? null,
      isVideoPlaying: () => playingVideoIdRef.current !== null,
      hidesDurationPill: (nodeId) => cardPlayerIdRef.current === nodeId,
      getRemoteCardOverrides: () =>
        collabRef.current?.getRemoteCardOverrides(uiClock.now()) ?? new Map(),
      getVirtualNodes: () =>
        collabRef.current?.getVirtualPlaceholderNodes(engine.getDocument().nodes) ?? [],
      getHiddenNodeId: () => whiteboardFly.hiddenNodeId(boardKey),
      onFrameDrawn: () => syncOverlaysToEngine(engine),
    });
    rendererRef.current = r;
    return r;
  }, [boardClient, boardKey, engine, groupId, lodCache, syncOverlaysToEngine]);

  useEffect(() => {
    renderer.setTheme(theme);
  }, [renderer, theme]);

  useEffect(() => {
    renderer.setLabels({
      removingBg: messages.whiteboard_status_removing_bg(),
      upscaling: messages.whiteboard_status_upscaling(),
      splittingLayers: messages.whiteboard_status_splitting_layers(),
      generating: messages.whiteboard_status_generating(),
      failed: messages.whiteboard_status_failed(),
    });
  }, [messages, renderer]);

  // Attach canvas & ResizeObserver (locks viewport center on sidebar drag-resize)
  useEffect(() => {
    const canvas = canvasRef.current;
    const container = containerRef.current;
    if (!canvas || !container) return undefined;

    renderer.attach(canvas);
    const updateSize = () => {
      const rect = container.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return;
      const w = Math.max(100, Math.round(rect.width));
      const h = Math.max(100, Math.round(rect.height));
      viewportSizeRef.current = { w, h };
      setViewportSize((prev) => (prev.w === w && prev.h === h ? prev : { w, h }));
      renderer.resize(w, h, window.devicePixelRatio || 1);
    };
    updateSize();

    const ro =
      typeof ResizeObserver !== "undefined"
        ? new ResizeObserver(() => updateSize())
        : null;
    ro?.observe(container);

    let dprMediaQuery: MediaQueryList | null = null;
    const handleDprChange = () => {
      updateSize();
      bindDprListener();
    };
    const bindDprListener = () => {
      dprMediaQuery?.removeEventListener?.("change", handleDprChange);
      dprMediaQuery = null;
      if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
        return;
      }
      const dpr = window.devicePixelRatio || 1;
      const mq = window.matchMedia(`(resolution: ${dpr}dppx)`);
      if (!mq || typeof mq.addEventListener !== "function") return;
      mq.addEventListener("change", handleDprChange, { once: true });
      dprMediaQuery = mq;
    };
    bindDprListener();

    return () => {
      ro?.disconnect();
      dprMediaQuery?.removeEventListener?.("change", handleDprChange);
      dprMediaQuery = null;
      renderer.dispose();
    };
  }, [renderer]);

  // Load the Task's board.
  // Strictly differentiates 404 (create-only with If-Match: "none") from 5xx/network error (read-only error banner, NEVER overwrite!).
  useEffect(() => {
    let cancelled = false;
    boardReadyRef.current = false;
    revisionRef.current = "";
    baseBoardRef.current = null;
    setBoardReady(false);
    setLoadError(null);

    if (isMembershipResolving) {
      return () => {
        cancelled = true;
      };
    }

    if (unauthorizedForeignGroup) {
      setLoadError(messagesRef.current.whiteboard_error_load());
      return () => {
        cancelled = true;
      };
    }

    void (async () => {
      const fetched = await boardClient.getWhiteboard(groupId, boardId);
      if (cancelled) return;

      if (fetched.kind === "ok") {
        revisionRef.current = fetched.revision;
        baseBoardRef.current = cloneBoard(fetched.board);
        boardReadyRef.current = true;
        setBoardTitle(fetched.board.title);
        engine.replaceDocument(fetched.board, false);
        onTitleChange?.(fetched.board.title);
        // Never mark running cards failed on initial GET before realtime `hello.activities`
        // arrives — reconciliation runs only after `hello` with grace & actor checks.
        // In non-realtime (offline/unit-test without mintRealtimeTicket) mode, still enforce
        // the 5-minute safety grace period so fresh running cards are never killed.
        if (
          !boardClient.mintRealtimeTicket &&
          !collabControllerOverride &&
          !effectiveReadOnlyRef.current
        ) {
          const nowMs = uiClock.now();
          const orphanedIds = orphanedImageOpNodeIds(
            fetched.board.nodes,
            new Set(imageOpsRef.current.keys()),
            {
              nowMs,
              helloReceived: true,
              localActorId: engine.getHlcClock() ? "local" : null,
            }
          );
          for (const id of orphanedIds) {
            engine.updateNode(
              id,
              (n) => ({
                ...n,
                pending_task: n.pending_task
                  ? {
                      ...n.pending_task,
                      status: "failed",
                      error: messagesRef.current.whiteboard_status_failed(),
                    }
                  : null,
              }),
              nowMs,
              false
            );
          }
        }
        setBoardReady(true);
      } else if (fetched.kind === "not_found") {
        const created = createEmptyBoard({
          id: boardId,
          title: initialTitle || messagesRef.current.whiteboard_default_title(),
          conversationId,
          nowMs: uiClock.now(),
        });
        setBoardTitle(created.title);
        engine.replaceDocument(created, false);
        if (effectiveReadOnlyRef.current) {
          boardReadyRef.current = true;
          setBoardReady(true);
          return;
        }
        const saved = await boardClient.putWhiteboard(groupId, created, "none", null);
        if (cancelled) return;
        if (saved.kind === "ok") {
          revisionRef.current = saved.revision;
          baseBoardRef.current = cloneBoard(saved.board);
          boardReadyRef.current = true;
          if (saved.merged) {
            engine.syncRemoteDocument(saved.board);
          }
          setBoardReady(true);
        } else {
          setLoadError(saved.message || messagesRef.current.whiteboard_error_load());
        }
      } else {
        // 5xx / timeout / invalid payload -> enter read-only error state, NEVER PUT!
        setLoadError(fetched.message || messagesRef.current.whiteboard_error_load());
      }
    })();

    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [
    boardClient,
    boardId,
    conversationId,
    engine,
    groupId,
    isMembershipResolving,
    loadAttempt,
    unauthorizedForeignGroup,
  ]);

  // Tells a flight from the chat where its card is, frame by frame: the card
  // itself once it is on the board, before that the place it is about to take.
  useEffect(() => {
    const resolve = (flight: WhiteboardFlight): FlyTarget | null => {
      const container = containerRef.current;
      if (!container || !isActiveRef.current) return null;
      const view = container.getBoundingClientRect();
      if (view.width <= 0 || view.height <= 0) return null;
      if (flight.nodeId === null) {
        const { kind, naturalW, naturalH } = flight.source;
        const size = chatMediaCardSize(kind, naturalW, naturalH);
        const resting = engine.getRestingCamera();
        const fitsCurrentZoom =
          size.w * resting.zoom <= Math.max(1, view.width - 48) &&
          size.h * resting.zoom <= Math.max(1, view.height - 48);
        const targetZoom = fitsCurrentZoom
          ? resting.zoom
          : chatMediaFocusCamera(
              { x: 0, y: 0, ...size },
              { w: view.width, h: view.height }
            ).zoom;
        const targetW = size.w * targetZoom;
        const targetH = size.h * targetZoom;
        return {
          pose: poseOfCrop(
            {
              x: view.left + (view.width - targetW) * 0.5,
              y: view.top + (view.height - targetH) * 0.5,
              w: targetW,
              h: targetH,
            },
            FULL_CROP
          ),
          placed: false,
          ready: false,
        };
      }
      const node = engine.getRenderNodes().find((n) => n.id === flight.nodeId);
      if (!node) return null;
      const cam = engine.getRestingCamera();
      return {
        pose: poseOfCrop(
          {
            x: view.left + node.x * cam.zoom + cam.x,
            y: view.top + node.y * cam.zoom + cam.y,
            w: node.w * cam.zoom,
            h: node.h * cam.zoom,
          },
          node.kind === "video" ? FULL_CROP : node.crop
        ),
        placed: true,
        ready: !engine.isCameraMoving() && renderer.hasNodePixels(node),
      };
    };
    return whiteboardFly.registerLanding(boardKey, {
      resolve,
      reveal: () => {
        renderer.renderFrame(uiClock.now());
        renderer.requestDraw();
      },
    });
  }, [boardKey, engine, renderer]);

  // A board that cannot load has no place for the card
  useEffect(() => {
    if (loadError && flightInbound) whiteboardFly.cancelBoard(boardKey);
  }, [boardKey, flightInbound, loadError]);

  // Subscribe to incoming "Add to Whiteboard" images and videos from ConversationView.
  // Strictly idempotent: match by file_path or (source_message_id, source_attachment_index).
  const addIncomingImage = useCallback(
    (incoming: IncomingWhiteboardImage) => {
      if (effectiveReadOnlyRef.current) {
        whiteboardFly.cancel(incoming.flightId);
        return;
      }
      const nowMs = uiClock.now();
      const vp = viewportSizeRef.current;
      const restingCam = engine.getRestingCamera();
      const existing = findExistingNodeForIncoming(
        engine.getDocument(),
        incoming.asset
      );
      if (existing) {
        whiteboardFly.claim(incoming.flightId, existing.id);
        engine.selectNodes([existing.id]);
        if (!isNodeVisibleInViewport(existing, restingCam, vp)) {
          engine.startCameraSpringTo(chatMediaFocusCamera(existing, vp), nowMs);
        }
        return;
      }
      if (incoming.focusExistingOnly) {
        whiteboardFly.cancel(incoming.flightId);
        return;
      }

      const isVideo =
        incoming.kind === "video" || incoming.asset.mime_type.startsWith("video/");
      const { w, h } = chatMediaCardSize(
        isVideo ? "video" : "image",
        incoming.naturalWidth,
        incoming.naturalHeight
      );
      const pos = placeNodeInViewportCenter(
        w,
        h,
        restingCam,
        vp,
        engine.getDocument().nodes
      );

      if (!isVideo && incoming.blob && incoming.asset.file_path) {
        lodCache.registerBlob(incoming.asset.file_path, incoming.blob);
      }
      if (incoming.posterBlob) {
        if (incoming.posterPath) {
          lodCache.registerBlob(incoming.posterPath, incoming.posterBlob);
        } else if (isVideo && incoming.asset.file_path) {
          lodCache.registerBlob(
            localVideoPosterKey(incoming.asset.file_path),
            incoming.posterBlob
          );
        }
      }

      seqRef.current += 1;
      const node: WhiteboardNode = {
        id: createWhiteboardId("n", nowMs, seqRef.current),
        kind: isVideo ? "video" : "image",
        title: incoming.title,
        x: pos.x,
        y: pos.y,
        w,
        h,
        natural_w: incoming.naturalWidth,
        natural_h: incoming.naturalHeight,
        z_index: nextZIndex(engine.getDocument().nodes),
        locked: false,
        asset: incoming.asset,
        crop: { ...FULL_CROP },
        ...(isVideo
          ? {
              video: {
                duration_ms: incoming.durationMs ?? 0,
                ...(incoming.posterPath ? { poster_path: incoming.posterPath } : {}),
                muted: false,
                playback_rate: 1,
                loop: true,
              },
            }
          : {}),
        lineage: {
          parent_node_id: null,
          source_task_id: null,
          action: null,
          prompt: null,
        },
        pending_task: null,
        updated_at_ms: nowMs,
      };
      if (!engine.hasCapacityFor(1)) {
        toast.error(messagesRef.current.whiteboard_error_pin());
        return;
      }
      // Before the card is on the canvas, so no frame shows it twice
      whiteboardFly.claim(incoming.flightId, node.id);
      if (!engine.addNode(node, nowMs, true)) {
        toast.error(messagesRef.current.whiteboard_error_pin());
        return;
      }
      if (
        incoming.asset.source_message_id != null &&
        incoming.asset.source_attachment_index != null
      ) {
        addLoadedWhiteboardMediaKey(
          groupId,
          boardId,
          incoming.asset.source_message_id,
          incoming.asset.source_attachment_index,
          incoming.asset.source_blob_uuid,
          incoming.asset.file_path
        );
      }
      // Keep the user's current camera untouched unless the card is larger than
      // the current viewport (e.g. deeply zoomed in), in which case gently zoom
      // out so the entire card is visible.
      const cardTooBigForViewport =
        vp.w > 0 &&
        vp.h > 0 &&
        (w * restingCam.zoom > Math.max(1, vp.w - 48) ||
          h * restingCam.zoom > Math.max(1, vp.h - 48));
      if (cardTooBigForViewport) {
        engine.startCameraSpringTo(chatMediaFocusCamera(node, vp), nowMs);
      }
    },
    [boardId, engine, groupId, lodCache]
  );

  const applyIncomingVideoPosterPatch = useCallback(
    (patch: IncomingWhiteboardVideoPosterPatch) => {
      if (effectiveReadOnlyRef.current || !patch.filePath || !patch.posterPath) return;
      const matches = engine
        .getDocument()
        .nodes.filter(
          (n) =>
            n.kind === "video" &&
            n.asset.file_path === patch.filePath &&
            !n.video?.poster_path
        );
      if (matches.length === 0) return;
      const localKey = localVideoPosterKey(patch.filePath);
      lodCache.moveAsset(localKey, patch.posterPath);
      if (patch.posterBlob) {
        lodCache.registerBlob(patch.posterPath, patch.posterBlob);
      }
      const nowMs = uiClock.now();
      for (const node of matches) {
        engine.updateNode(
          node.id,
          (n) => ({
            ...n,
            video: {
              duration_ms: n.video?.duration_ms ?? 0,
              ...n.video,
              poster_path: patch.posterPath,
            },
          }),
          nowMs,
          false
        );
      }
    },
    [engine, lodCache]
  );

  useEffect(() => {
    if (!boardReady) return undefined;
    const unsubImages = subscribeIncomingWhiteboardImages(
      groupId,
      boardId,
      addIncomingImage
    );
    const unsubPosters = subscribeIncomingVideoPosterPatches(
      groupId,
      boardId,
      applyIncomingVideoPosterPatch
    );
    return () => {
      unsubPosters();
      unsubImages();
    };
  }, [addIncomingImage, applyIncomingVideoPosterPatch, boardId, boardReady, groupId]);

  const addIncomingBatch = useCallback(
    (batch: IncomingWhiteboardBatch) => {
      if (effectiveReadOnlyRef.current || batch.items.length === 0) return;
      const nowMs = uiClock.now();
      const vp = viewportSizeRef.current;
      const existingDoc = engine.getDocument();
      const existingNodes = existingDoc.nodes;
      const wasEmpty = existingNodes.length === 0;

      // Authoritative dedup against live nodes AND within the batch itself.
      const matchedExistingIds: string[] = [];
      const seenBatchSourceKeys = new Set<string>();
      const seenBatchBlobUuids = new Set<string>();
      const seenBatchFilePaths = new Set<string>();
      const freshItems: IncomingWhiteboardImage[] = [];

      for (const item of batch.items) {
        const existing = findExistingNodeForIncoming(existingDoc, item.asset);
        if (existing) {
          matchedExistingIds.push(existing.id);
          continue;
        }
        const srcKey =
          item.asset.source_message_id != null &&
          item.asset.source_attachment_index != null
            ? whiteboardMediaSourceKey(
                item.asset.source_message_id,
                item.asset.source_attachment_index
              )
            : null;
        if (srcKey && seenBatchSourceKeys.has(srcKey)) continue;
        if (
          item.asset.source_blob_uuid &&
          seenBatchBlobUuids.has(item.asset.source_blob_uuid)
        ) {
          continue;
        }
        if (item.asset.file_path && seenBatchFilePaths.has(item.asset.file_path)) {
          continue;
        }
        if (srcKey) seenBatchSourceKeys.add(srcKey);
        if (item.asset.source_blob_uuid) {
          seenBatchBlobUuids.add(item.asset.source_blob_uuid);
        }
        if (item.asset.file_path) seenBatchFilePaths.add(item.asset.file_path);
        freshItems.push(item);
      }

      if (freshItems.length === 0) {
        if (matchedExistingIds.length > 0) {
          const uniqueIds = [...new Set(matchedExistingIds)];
          engine.selectNodes(uniqueIds);
          const matchedNodes = existingNodes.filter((n) => uniqueIds.includes(n.id));
          if (matchedNodes.length > 0) {
            let minX = Infinity;
            let minY = Infinity;
            let maxX = -Infinity;
            let maxY = -Infinity;
            for (const n of matchedNodes) {
              if (n.x < minX) minX = n.x;
              if (n.y < minY) minY = n.y;
              if (n.x + n.w > maxX) maxX = n.x + n.w;
              if (n.y + n.h > maxY) maxY = n.y + n.h;
            }
            engine.startCameraSpringTo(
              computeFitCamera(
                { x: minX, y: minY, w: maxX - minX, h: maxY - minY },
                vp.w,
                vp.h,
                72,
                1.0
              ),
              nowMs
            );
          }
        }
        return;
      }

      const placements = placeBatchInGrid(
        freshItems.map((it) => ({
          naturalWidth: it.naturalWidth,
          naturalHeight: it.naturalHeight,
        })),
        existingNodes
      );

      let nextZ = nextZIndex(existingNodes);
      const createdNodes: WhiteboardNode[] = [];
      for (let i = 0; i < freshItems.length; i += 1) {
        const incoming = freshItems[i]!;
        const rect = placements[i]!;
        const isVideo =
          incoming.kind === "video" || incoming.asset.mime_type.startsWith("video/");

        if (!isVideo && incoming.blob && incoming.asset.file_path) {
          lodCache.registerBlob(incoming.asset.file_path, incoming.blob);
        }
        if (incoming.posterBlob) {
          if (incoming.posterPath) {
            lodCache.registerBlob(incoming.posterPath, incoming.posterBlob);
          } else if (isVideo && incoming.asset.file_path) {
            lodCache.registerBlob(
              localVideoPosterKey(incoming.asset.file_path),
              incoming.posterBlob
            );
          }
        }

        seqRef.current += 1;
        createdNodes.push({
          id: createWhiteboardId("n", nowMs, seqRef.current),
          kind: isVideo ? "video" : "image",
          title: incoming.title,
          x: rect.x,
          y: rect.y,
          w: rect.w,
          h: rect.h,
          natural_w: incoming.naturalWidth,
          natural_h: incoming.naturalHeight,
          z_index: nextZ,
          locked: false,
          asset: incoming.asset,
          crop: { ...FULL_CROP },
          ...(isVideo
            ? {
                video: {
                  duration_ms: incoming.durationMs ?? 0,
                  ...(incoming.posterPath ? { poster_path: incoming.posterPath } : {}),
                  muted: false,
                  playback_rate: 1,
                  loop: true,
                },
              }
            : {}),
          lineage: {
            parent_node_id: null,
            source_task_id: null,
            action: null,
            prompt: null,
          },
          pending_task: null,
          updated_at_ms: nowMs,
        });
        nextZ += 1;
      }

      // Single atomic commit -> single undo entry + single PUT .cboard.json.
      if (!engine.addNodes(createdNodes, nowMs, true)) {
        toast.error(messagesRef.current.whiteboard_error_pin());
        return;
      }
      syncLoadedWhiteboardIndex(
        groupId,
        boardId,
        buildLoadedWhiteboardIndex(engine.getDocument().nodes)
      );

      let minX = Infinity;
      let minY = Infinity;
      let maxX = -Infinity;
      let maxY = -Infinity;
      for (const n of createdNodes) {
        if (n.x < minX) minX = n.x;
        if (n.y < minY) minY = n.y;
        if (n.x + n.w > maxX) maxX = n.x + n.w;
        if (n.y + n.h > maxY) maxY = n.y + n.h;
      }
      const bounds = { x: minX, y: minY, w: maxX - minX, h: maxY - minY };
      const targetCam = wasEmpty
        ? computeFitCamera(bounds, vp.w, vp.h)
        : computeFitCamera(bounds, vp.w, vp.h, 72, 1.0);
      engine.startCameraSpringTo(targetCam, nowMs);
    },
    [boardId, engine, groupId, lodCache]
  );

  useEffect(() => {
    if (!boardReady) return undefined;
    return subscribeIncomingWhiteboardBatches(groupId, boardId, addIncomingBatch);
  }, [addIncomingBatch, boardId, boardReady, groupId]);

  // Auto-return loop: when the user sent a whiteboard card to Chat via "Send to Chat",
  // newly arriving Assistant image/video replies in this Task automatically pin and
  // appear to the right of the source card (strictly idempotent, never replays history).
  const seenAssistantMsgIdsRef = useRef<Set<string> | null>(null);
  const inFlightAutoReturnKeysRef = useRef<Set<string>>(new Set());
  useEffect(() => {
    seenAssistantMsgIdsRef.current = null;
    inFlightAutoReturnKeysRef.current.clear();
  }, [boardId, conversationId, groupId]);

  useEffect(() => {
    if (
      !boardReady ||
      !isActive ||
      effectiveReadOnly ||
      isGuestSession ||
      !chatRegistry ||
      !workspaceId ||
      !groupId ||
      !conversationId
    ) {
      return undefined;
    }
    const handle = chatRegistry.retain(workspaceId, groupId, conversationId);
    type ChannelAttachment = {
      blockType?: string;
      fileName?: string;
      mediaType?: string;
      mimeType?: string;
      attachmentIndex?: number;
    };
    type ChannelMessage = {
      messageId?: string;
      id?: string;
      role?: string;
      createdAt?: number;
      attachments?: readonly ChannelAttachment[];
    };
    const processSnapshot = () => {
      const snap = handle.channel.getSnapshot() as {
        messages?: readonly ChannelMessage[];
      };
      const msgs = snap.messages ?? [];
      if (seenAssistantMsgIdsRef.current === null) {
        const initial = new Set<string>();
        for (const m of msgs) {
          const mid = m.messageId ?? m.id;
          if (mid && m.role === "assistant") initial.add(mid);
        }
        seenAssistantMsgIdsRef.current = initial;
        return;
      }
      const origin = getLatestWhiteboardSendToChat(conversationId, boardId);
      for (const m of msgs) {
        const mid = m.messageId ?? m.id;
        if (!mid || m.role !== "assistant") continue;
        const alreadySeen = seenAssistantMsgIdsRef.current.has(mid);
        seenAssistantMsgIdsRef.current.add(mid);
        if (alreadySeen || !origin) continue;
        if (typeof m.createdAt === "number" && m.createdAt < origin.sentAtMs - 1_000) {
          continue;
        }
        const atts = m.attachments ?? [];
        for (let idx = 0; idx < atts.length; idx += 1) {
          const att = atts[idx]!;
          const attIndex =
            typeof att.attachmentIndex === "number" ? att.attachmentIndex : idx;
          const mime = (att.mediaType ?? att.mimeType ?? "").toLowerCase();
          const isImg = att.blockType === "image" || mime.startsWith("image/");
          const isVid = att.blockType === "video" || mime.startsWith("video/");
          if (!isImg && !isVid) continue;
          const dedupKey = whiteboardMediaSourceKey(mid, attIndex);
          if (inFlightAutoReturnKeysRef.current.has(dedupKey)) continue;
          const existing = findExistingNodeForIncoming(engine.getDocument(), {
            file_path: "",
            source_conversation_id: conversationId,
            source_message_id: mid,
            source_attachment_index: attIndex,
          });
          if (existing) continue;
          inFlightAutoReturnKeysRef.current.add(dedupKey);
          void (async () => {
            try {
              const pinned = await boardClient.pinMessageAttachment(
                groupId,
                conversationId,
                mid,
                attIndex
              );
              if (!pinned.path) return;
              const blob = isVid
                ? null
                : await boardClient.fetchGroupFileBlob(groupId, pinned.path);
              const resolvedMime = isVid
                ? inferVideoMimeType(att.fileName || "video.mp4", mime)
                : blob
                  ? await detectBlobImageMime(blob, mime)
                  : mime || "image/png";
              const dims =
                !isVid && blob
                  ? await measureImageBlobDimensions(blob)
                  : { width: isVid ? 1280 : 1024, height: isVid ? 720 : 1024 };
              if (
                findExistingNodeForIncoming(engine.getDocument(), {
                  file_path: pinned.path,
                  source_conversation_id: conversationId,
                  source_message_id: mid,
                  source_attachment_index: attIndex,
                })
              ) {
                return;
              }
              const { w, h } = chatMediaCardSize(
                isVid ? "video" : "image",
                dims.width,
                dims.height
              );
              const currentNodes = engine.getDocument().nodes;
              const sourceNode = currentNodes.find((n) => n.id === origin.sourceNodeId);
              const pos = sourceNode
                ? placeDerivedNode(sourceNode, w, h, currentNodes)
                : placeNodeInViewportCenter(
                    w,
                    h,
                    engine.getRestingCamera(),
                    viewportSizeRef.current,
                    currentNodes
                  );
              if (!isVid && blob) lodCache.registerBlob(pinned.path, blob);
              const nowMs = uiClock.now();
              seqRef.current += 1;
              const nodeId = createWhiteboardId("n", nowMs, seqRef.current);
              const node: WhiteboardNode = {
                id: nodeId,
                kind: isVid ? "video" : "image",
                title: (att.fileName || (isVid ? "Video" : "Image")).replace(
                  /\.[^.]+$/,
                  ""
                ),
                x: pos.x,
                y: pos.y,
                w,
                h,
                natural_w: dims.width,
                natural_h: dims.height,
                z_index: nextZIndex(currentNodes),
                locked: false,
                asset: {
                  file_path: pinned.path,
                  mime_type: resolvedMime,
                  source_conversation_id: conversationId,
                  source_message_id: mid,
                  source_attachment_index: attIndex,
                },
                crop: { ...FULL_CROP },
                ...(isVid
                  ? {
                      video: {
                        duration_ms: 0,
                        muted: false,
                        playback_rate: 1,
                        loop: true,
                      },
                    }
                  : {}),
                lineage: {
                  parent_node_id: sourceNode ? sourceNode.id : null,
                  source_task_id: conversationId,
                  action: null,
                  prompt: null,
                },
                pending_task: null,
                updated_at_ms: nowMs,
              };
              engine.addNode(node, nowMs, true);
              addLoadedWhiteboardMediaKey(groupId, boardId, mid, attIndex);
              const reducedMotion = isReducedMotionEnabled();
              engine.startNodeRevealAnimation(nodeId, nowMs, reducedMotion);
              if (sourceNode) {
                engine.ensurePairInView(sourceNode, node, nowMs, reducedMotion);
              }
            } catch {
              /* Auto-return is best-effort; user can still click Open in Whiteboard. */
            } finally {
              inFlightAutoReturnKeysRef.current.delete(dedupKey);
            }
          })();
        }
      }
    };
    processSnapshot();
    const unsub = handle.channel.subscribe(processSnapshot);
    return () => {
      unsub();
      handle.release();
    };
  }, [
    boardClient,
    boardId,
    boardReady,
    chatRegistry,
    conversationId,
    effectiveReadOnly,
    engine,
    groupId,
    isActive,
    isGuestSession,
    lodCache,
    workspaceId,
  ]);

  // Focus & select a specific node when opened from a chat media item (e.g. Guest workspace).
  const lastHandledFocusIdRef = useRef<number | null>(null);
  useEffect(() => {
    if (!boardReady || !focusTarget) return;
    if (lastHandledFocusIdRef.current === focusTarget.requestId) return;
    lastHandledFocusIdRef.current = focusTarget.requestId;

    const nodes = engine.getDocument().nodes;
    const normalizedFileName = focusTarget.fileName
      ?.replace(/\.[^.]+$/, "")
      .toLowerCase();
    let matched =
      (focusTarget.messageId
        ? nodes.find(
            (n) =>
              n.asset.source_message_id === focusTarget.messageId &&
              (focusTarget.attachmentIndex === undefined ||
                n.asset.source_attachment_index === focusTarget.attachmentIndex)
          )
        : undefined) ??
      (focusTarget.filePath
        ? findExistingNodeByFilePath(engine.getDocument(), focusTarget.filePath)
        : undefined) ??
      (focusTarget.fileName
        ? nodes.find(
            (n) =>
              n.asset.file_path.endsWith(`/${focusTarget.fileName}`) ||
              n.asset.file_path === focusTarget.fileName ||
              (normalizedFileName !== undefined &&
                n.title.toLowerCase() === normalizedFileName)
          )
        : undefined);

    if (!matched) {
      if (
        effectiveReadOnlyRef.current ||
        !focusTarget.filePath ||
        !isValidUploadPath(focusTarget.filePath)
      ) {
        whiteboardFly.cancel(focusTarget.flightId);
        return;
      }
      const kind: WhiteboardNodeKind =
        focusTarget.kind ??
        (focusTarget.mimeType?.startsWith("video/") ? "video" : "image");
      const mimeType =
        focusTarget.mimeType || (kind === "video" ? "video/mp4" : "image/png");
      const { naturalWidth, naturalHeight } = focusTarget;
      const { w: cardW, h: cardH } =
        naturalWidth && naturalHeight
          ? chatMediaCardSize(kind, naturalWidth, naturalHeight)
          : kind === "video"
            ? { w: 480, h: 270 }
            : { w: 400, h: 300 };
      const pos = placeStandaloneNode(cardW, cardH, nodes);
      const nowMs = uiClock.now();
      seqRef.current += 1;
      const inserted: WhiteboardNode = {
        id: createWhiteboardId("n", nowMs, seqRef.current),
        kind,
        title:
          focusTarget.fileName?.replace(/\.[^.]+$/, "") ||
          messagesRef.current.whiteboard_default_title(),
        x: pos.x,
        y: pos.y,
        w: cardW,
        h: cardH,
        natural_w: naturalWidth || cardW,
        natural_h: naturalHeight || cardH,
        z_index: nextZIndex(nodes),
        locked: false,
        asset: {
          file_path: focusTarget.filePath,
          mime_type: mimeType,
          source_conversation_id: conversationId,
          source_message_id: focusTarget.messageId ?? null,
          source_attachment_index: focusTarget.attachmentIndex ?? null,
        },
        crop: { ...FULL_CROP },
        ...(kind === "video"
          ? {
              video: {
                duration_ms: 0,
                muted: false,
                playback_rate: 1,
                loop: true,
              },
            }
          : {}),
        lineage: {
          parent_node_id: null,
          source_task_id: null,
          action: null,
          prompt: null,
        },
        pending_task: null,
        updated_at_ms: nowMs,
      };
      whiteboardFly.claim(focusTarget.flightId, inserted.id);
      engine.addNode(inserted, nowMs, true);
      matched = inserted;
    }
    whiteboardFly.claim(focusTarget.flightId, matched.id);
    engine.selectNodes([matched.id]);
    engine.startCameraSpringTo(
      chatMediaFocusCamera(matched, viewportSizeRef.current),
      uiClock.now()
    );
  }, [boardReady, conversationId, engine, focusTarget]);

  // Reconcile orphaned running cards ONLY after realtime `hello.activities` has been received.
  const reconcileOrphanedRunningNodes = useCallback(
    (ctrl: WhiteboardCollabController) => {
      if (orphanRecheckTimerRef.current) {
        orphanRecheckTimerRef.current();
        orphanRecheckTimerRef.current = null;
      }
      if (effectiveReadOnlyRef.current || !ctrl.hasReceivedHello()) return;
      const nowMs = uiClock.now();
      const activeActivityIds = new Set<string>();
      for (const act of ctrl.getActivities()) {
        activeActivityIds.add(act.id);
        if (act.node_id) activeActivityIds.add(act.node_id);
      }
      const inFlightIds = new Set(imageOpsRef.current.keys());
      const checkOpts: OrphanRunningCheckOptions = {
        nowMs,
        helloReceived: true,
        activeActivityIds,
        localActorId: ctrl.getMyUserId(),
      };
      const orphanedIds = orphanedImageOpNodeIds(
        engine.getDocument().nodes,
        inFlightIds,
        checkOpts
      );
      for (const id of orphanedIds) {
        engine.updateNode(
          id,
          (n) => ({
            ...n,
            pending_task: n.pending_task
              ? {
                  ...n.pending_task,
                  status: "failed",
                  error: messagesRef.current.whiteboard_status_failed(),
                }
              : null,
          }),
          nowMs,
          false
        );
      }
      const minRemainingMs = nextOrphanGraceRemainingMs(
        engine.getDocument().nodes,
        inFlightIds,
        checkOpts
      );
      if (minRemainingMs !== null) {
        orphanRecheckTimerRef.current = uiClock.after(
          Math.max(0, Math.ceil(minRemainingMs)) + 50,
          () => {
            orphanRecheckTimerRef.current = null;
            if (collabRef.current === ctrl) {
              reconcileOrphanedRunningNodes(ctrl);
            }
          }
        );
      }
    },
    [engine]
  );

  // Real-time collaboration controller lifecycle
  useEffect(() => {
    if (!boardReady) return undefined;
    if (collabControllerOverride) {
      collabRef.current = collabControllerOverride;
      engine.setHlcClock(collabControllerOverride.getHlcClock());
      setCollabController(collabControllerOverride);
      setCollabState(collabControllerOverride.getConnectionState());
      setCollabCanWrite(collabControllerOverride.canWrite());
      if (collabControllerOverride.hasReceivedHello()) {
        reconcileOrphanedRunningNodes(collabControllerOverride);
      }
      rendererRef.current?.requestDraw();
      return () => {
        if (orphanRecheckTimerRef.current) {
          orphanRecheckTimerRef.current();
          orphanRecheckTimerRef.current = null;
        }
        if (collabRef.current === collabControllerOverride) {
          collabRef.current = null;
          setCollabController(null);
          setCollabCanWrite(null);
        }
      };
    }
    if (!boardClient.mintRealtimeTicket) return undefined;

    let cancelled = false;
    const ctrl = new WhiteboardCollabController({
      mintTicket: () => boardClient.mintRealtimeTicket!(groupId, boardId),
      onConnectionStateChanged: (nextState) => {
        if (!cancelled) setCollabState(nextState);
      },
      onCanWriteChanged: (canWrite) => {
        if (!cancelled) {
          if (!canWrite) effectiveReadOnlyRef.current = true;
          setCollabCanWrite(canWrite);
        }
      },
      onHelloReceived: () => {
        if (!cancelled) reconcileOrphanedRunningNodes(ctrl);
      },
      onActivitiesChanged: () => {
        if (!cancelled) rendererRef.current?.requestDraw();
      },
      onAnimationNeeded: () => {
        if (!cancelled) rendererRef.current?.requestDraw();
      },
      getCommittedNodeRect: (nodeId) => {
        const n = engine.getDocument().nodes.find((item) => item.id === nodeId);
        return n ? { x: n.x, y: n.y, w: n.w, h: n.h } : null;
      },
      onRemoteRevision: (rev) => {
        if (cancelled || rev === revisionRef.current) return;
        void boardClient.getWhiteboard(groupId, boardId).then((res) => {
          if (cancelled || res.kind !== "ok") return;
          revisionRef.current = res.revision;
          const merged = mergeBoards(
            baseBoardRef.current,
            engine.getDocument(),
            res.board,
            uiClock.now()
          );
          baseBoardRef.current = cloneBoard(res.board);
          engine.syncRemoteDocument(merged);
        });
      },
    });
    collabRef.current = ctrl;
    engine.setHlcClock(ctrl.getHlcClock());
    setCollabController(ctrl);
    void ctrl.connect();

    return () => {
      cancelled = true;
      if (orphanRecheckTimerRef.current) {
        orphanRecheckTimerRef.current();
        orphanRecheckTimerRef.current = null;
      }
      ctrl.disconnect();
      if (collabRef.current === ctrl) {
        collabRef.current = null;
        setCollabController(null);
        setCollabCanWrite(null);
      }
    };
  }, [
    boardClient,
    boardId,
    boardReady,
    collabControllerOverride,
    engine,
    groupId,
    reconcileOrphanedRunningNodes,
  ]);

  // Placeholders of the board's Task edits: filled or failed in place, only while still theirs.
  const docSnapshot = engine.getDocument();
  const loadedIndexSig = useMemo(() => {
    if (!boardReady) return null;
    const keys: string[] = [String(docSnapshot.nodes.length)];
    for (const node of docSnapshot.nodes) {
      if (
        node.asset.source_message_id != null &&
        node.asset.source_attachment_index != null
      ) {
        keys.push(
          `s:${whiteboardMediaSourceKey(
            node.asset.source_message_id,
            node.asset.source_attachment_index
          )}`
        );
      }
      if (node.asset.source_blob_uuid) {
        keys.push(`b:${node.asset.source_blob_uuid}`);
      }
      if (node.asset.file_path) {
        keys.push(`p:${node.asset.file_path}`);
      }
    }
    return [...new Set(keys)].toSorted().join("\n");
  }, [boardReady, docSnapshot.nodes]);

  useEffect(() => {
    if (loadedIndexSig === null) {
      clearLoadedWhiteboardMediaKeys(groupId, boardId);
      return undefined;
    }
    syncLoadedWhiteboardIndex(
      groupId,
      boardId,
      buildLoadedWhiteboardIndex(engine.getDocument().nodes)
    );
    return () => {
      clearLoadedWhiteboardMediaKeys(groupId, boardId);
    };
  }, [boardId, engine, groupId, loadedIndexSig]);

  const pinnedMediaSig = useMemo(() => {
    if (!boardReady || !onPinnedMediaKeysChange) return null;
    return [...extractPinnedMediaKeys(docSnapshot.nodes)].toSorted().join("\n");
  }, [boardReady, docSnapshot.nodes, onPinnedMediaKeysChange]);

  useEffect(() => {
    if (pinnedMediaSig === null || !onPinnedMediaKeysChange) return;
    onPinnedMediaKeysChange(
      pinnedMediaSig === "" ? new Set<string>() : new Set(pinnedMediaSig.split("\n"))
    );
  }, [onPinnedMediaKeysChange, pinnedMediaSig]);
  const isStillPending = useCallback(
    (nodeId: string, taskId: string) =>
      engine.getDocument().nodes.find((n) => n.id === nodeId)?.pending_task?.task_id ===
      taskId,
    [engine]
  );

  const completePlaceholder = useCallback(
    (update: { nodeId: string; taskId: string; outputs: WorkerImageOutput[] }) => {
      const first = update.outputs[0];
      if (!first || !isStillPending(update.nodeId, update.taskId)) return;
      for (const out of update.outputs) {
        if (out.blob) lodCache.registerBlob(out.filePath, out.blob);
      }
      const nowMs = uiClock.now();
      const existing = engine.getDocument().nodes.find((n) => n.id === update.nodeId);
      if (!existing) return;
      const asset = (out: WorkerImageOutput) => ({
        file_path: out.filePath,
        mime_type: out.mimeType,
        source_conversation_id: conversationId,
        source_message_id: out.sourceMessageId || null,
        source_attachment_index: out.sourceMessageId ? out.sourceAttachmentIndex : null,
      });

      const firstAspect = first.naturalHeight / Math.max(1, first.naturalWidth);
      const firstH = Math.max(80, Math.round(existing.w * firstAspect));
      const siblingSizes = update.outputs.slice(1).map((out) => ({
        w: existing.w,
        h: Math.max(
          80,
          Math.round(existing.w * (out.naturalHeight / Math.max(1, out.naturalWidth)))
        ),
      }));
      const siblingPositions = placeHorizontalFollowing(
        { x: existing.x, y: existing.y, w: existing.w, h: firstH },
        siblingSizes,
        engine.getDocument().nodes.filter((n) => n.id !== existing.id)
      );

      const siblings: WhiteboardNode[] = update.outputs.slice(1).map((out, idx) => {
        seqRef.current += 1;
        const pos = siblingPositions[idx]!;
        const size = siblingSizes[idx]!;
        return {
          id: createWhiteboardId("n", nowMs, seqRef.current),
          kind: "image",
          title: `${existing.title} (${idx + 2})`,
          x: pos.x,
          y: pos.y,
          w: size.w,
          h: size.h,
          natural_w: out.naturalWidth,
          natural_h: out.naturalHeight,
          z_index: nextZIndex(engine.getDocument().nodes) + idx,
          locked: false,
          asset: asset(out),
          crop: { ...FULL_CROP },
          lineage: { ...existing.lineage, source_task_id: conversationId },
          pending_task: null,
          updated_at_ms: nowMs,
        };
      });

      const completed = engine.completePlaceholderNode(
        update.nodeId,
        (node) => ({
          ...node,
          h: firstH,
          natural_w: first.naturalWidth,
          natural_h: first.naturalHeight,
          asset: asset(first),
          lineage: { ...node.lineage, source_task_id: conversationId },
          pending_task: null,
        }),
        siblings,
        nowMs
      );
      if (!completed) {
        if (engine.getDocument().nodes.some((n) => n.id === update.nodeId)) {
          const errMsg = messagesRef.current.whiteboard_error_pin();
          engine.updateNode(
            update.nodeId,
            (node) => ({
              ...node,
              pending_task: node.pending_task
                ? { ...node.pending_task, status: "failed", error: errMsg }
                : null,
            }),
            nowMs,
            false
          );
          toast.error(errMsg);
        }
        return false;
      }
      const reducedMotion = isReducedMotionEnabled();
      engine.startNodeRevealAnimation(update.nodeId, nowMs, reducedMotion);
      for (const sib of siblings) {
        engine.startNodeRevealAnimation(sib.id, nowMs, reducedMotion);
      }
      return true;
    },
    [conversationId, engine, isStillPending, lodCache]
  );

  const failPlaceholder = useCallback(
    (update: { nodeId: string; taskId: string; error: string }) => {
      if (!isStillPending(update.nodeId, update.taskId)) return;
      engine.updateNode(
        update.nodeId,
        (node) => ({
          ...node,
          pending_task: node.pending_task
            ? { ...node.pending_task, status: "failed", error: update.error }
            : null,
        }),
        uiClock.now(),
        false
      );
    },
    [engine, isStillPending]
  );

  // Legacy `edit-tasks` watcher removed: direct image-ops & server-pushed `hello.activities`
  // handle all active edits and orphan reconciliation without dual-track chat polling.

  // A deleted (or retried) image-op card drops its request: a late answer lands nowhere.
  useEffect(() => {
    for (const [nodeId, op] of imageOpsRef.current) {
      if (!isStillPending(nodeId, op.taskId)) {
        op.controller.abort();
        collabRef.current?.finishOptimisticAiActivity(op.taskId, "canceled");
        imageOpsRef.current.delete(nodeId);
      }
    }
  }, [docSnapshot, isStillPending, uiVersion]);
  useEffect(() => {
    const ops = imageOpsRef.current;
    return () => {
      for (const op of ops.values()) op.controller.abort();
      ops.clear();
    };
  }, [engine]);

  // Sample the 12-frame filmstrip lazily when the editor opens, from its own decoder so
  // playback never seeks (cached per asset: 0 re-decode on handle drag or reopen).
  // Prefers core `fileStream` so large videos are never downloaded whole into memory.
  const filmstripNode = videoEditorId
    ? (docSnapshot.nodes.find((n) => n.id === videoEditorId) ?? null)
    : null;
  const editorAssetPath = filmstripNode?.asset.file_path || null;
  const editorMimeType = filmstripNode
    ? inferVideoMimeType(
        filmstripNode.title || filmstripNode.asset.file_path,
        filmstripNode.asset.mime_type
      )
    : "video/mp4";

  const videoMetaSyncedRef = useRef<Set<string>>(new Set());
  const videoPosterBackfilledRef = useRef<Set<string>>(new Set());
  const videoWarmupAttemptedRef = useRef<Set<string>>(new Set());
  const videoWarmupActiveRef = useRef<{ nodeId: string; cancel: () => void } | null>(
    null
  );
  const [videoWarmupTick, setVideoWarmupTick] = useState(0);
  const videoLifecycleAliveRef = useRef(true);

  const releaseVideoStreamRequest = useCallback(
    (requestId: string | null | undefined) => {
      if (!requestId) return;
      setVideoStreamRequests((prev) =>
        prev.some((req) => req.requestId === requestId)
          ? prev.filter((req) => req.requestId !== requestId)
          : prev
      );
      const waiter = videoStreamWaitersRef.current.get(requestId);
      if (waiter) {
        videoStreamWaitersRef.current.delete(requestId);
        waiter(null);
      }
    },
    []
  );

  const requestVideoStreamUrl = useCallback(
    (
      ownerId: string,
      source: FileSource,
      mimeType: string
    ): { requestId: string; promise: Promise<string | null> } => {
      videoStreamSeqRef.current += 1;
      const requestId = `${ownerId}#${videoStreamSeqRef.current}`;
      const promise = new Promise<string | null>((resolve) => {
        videoStreamWaitersRef.current.set(requestId, resolve);
        setVideoStreamRequests((prev) => [
          ...prev,
          { requestId, ownerId, source, mimeType },
        ]);
      });
      return { requestId, promise };
    },
    []
  );

  const syncVideoMetadata = useCallback(
    (nodeId: string, video: HTMLVideoElement) => {
      if (
        !videoLifecycleAliveRef.current ||
        effectiveReadOnlyRef.current ||
        video.readyState < 1 ||
        !(video.videoWidth > 0) ||
        !(video.videoHeight > 0) ||
        videoMetaSyncedRef.current.has(nodeId)
      ) {
        return;
      }
      const liveNode = engine
        .getDocument()
        .nodes.find((n) => n.id === nodeId && n.kind === "video");
      if (!liveNode) return;

      const realW = Math.max(1, Math.round(video.videoWidth));
      const realH = Math.max(1, Math.round(video.videoHeight));
      const realDuration =
        Number.isFinite(video.duration) && video.duration > 0
          ? Math.round(video.duration * 1000)
          : 0;
      const currentDuration = liveNode.video?.duration_ms ?? 0;
      const durationMissing = currentDuration <= 0 && realDuration > 0;
      const durationSkewed =
        currentDuration > 0 &&
        realDuration > 0 &&
        Math.abs(currentDuration - realDuration) > 500 &&
        (currentDuration > realDuration * 2 || realDuration > currentDuration * 2);
      const isPlaceholderGeom =
        liveNode.natural_w <= 1 ||
        liveNode.natural_h <= 1 ||
        (liveNode.natural_w === 1280 &&
          liveNode.natural_h === 720 &&
          (realW !== 1280 || realH !== 720));
      const needsNaturalUpdate =
        liveNode.natural_w !== realW || liveNode.natural_h !== realH;

      videoMetaSyncedRef.current.add(nodeId);
      if (
        !durationMissing &&
        !durationSkewed &&
        !isPlaceholderGeom &&
        !needsNaturalUpdate
      ) {
        return;
      }

      engine.updateNode(
        nodeId,
        (n) => {
          let nextX = n.x;
          let nextY = n.y;
          let nextW = n.w;
          let nextH = n.h;
          const curRatio = n.w / Math.max(1, n.h);
          const realRatio = realW / Math.max(1, realH);
          if (isPlaceholderGeom && Math.abs(curRatio - realRatio) > 0.03) {
            const centerX = n.x + n.w * 0.5;
            const centerY = n.y + n.h * 0.5;
            const area = Math.max(1, n.w * n.h);
            nextW = Math.max(160, Math.round(Math.sqrt(area * realRatio)));
            nextH = Math.max(90, Math.round(nextW / realRatio));
            nextX = Math.round(centerX - nextW * 0.5);
            nextY = Math.round(centerY - nextH * 0.5);
          }

          const baseVideo = {
            duration_ms: n.video?.duration_ms ?? 0,
            ...n.video,
          };
          const nextVideo =
            durationMissing || durationSkewed
              ? (normalizeVideoMeta({
                  ...baseVideo,
                  duration_ms: realDuration,
                }) ?? { ...baseVideo, duration_ms: realDuration })
              : baseVideo;

          return {
            ...n,
            x: nextX,
            y: nextY,
            w: nextW,
            h: nextH,
            natural_w: realW,
            natural_h: realH,
            video: nextVideo,
          };
        },
        uiClock.now(),
        false
      );
    },
    [engine]
  );

  const backfillVideoPoster = useCallback(
    async (
      nodeId: string,
      filePath: string,
      video: HTMLVideoElement
    ): Promise<void> => {
      if (!videoLifecycleAliveRef.current || video.readyState < 2) return;
      if (!filePath || videoPosterBackfilledRef.current.has(filePath)) return;
      const liveNode = engine
        .getDocument()
        .nodes.find((n) => n.id === nodeId && n.kind === "video");
      if (!liveNode || liveNode.video?.poster_path) return;
      videoPosterBackfilledRef.current.add(filePath);

      const snapshot = await captureLoadedVideoSnapshot(video).catch(() => null);
      if (!videoLifecycleAliveRef.current || !snapshot?.posterBlob) return;
      const currentNode = engine
        .getDocument()
        .nodes.find((n) => n.id === nodeId && n.kind === "video");
      if (!currentNode || currentNode.video?.poster_path) return;

      const capturedPosterBlob = snapshot.posterBlob;
      lodCache.registerBlob(localVideoPosterKey(filePath), capturedPosterBlob);
      rendererRef.current?.requestDraw();

      if (effectiveReadOnlyRef.current) return;

      const posterFileName = `${(currentNode.title || "video").replace(/\.[^.]+$/, "")}-poster.png`;
      void boardClient
        .uploadGroupFile(groupId, capturedPosterBlob, posterFileName)
        .then((uploaded) => {
          if (
            !videoLifecycleAliveRef.current ||
            effectiveReadOnlyRef.current ||
            !uploaded.path
          ) {
            return;
          }
          applyIncomingVideoPosterPatch({
            groupId,
            boardId,
            filePath,
            posterPath: uploaded.path,
            posterBlob: capturedPosterBlob,
          });
        })
        .catch(() => {
          /* Keep local poster if upload fails. */
        });
    },
    [applyIncomingVideoPosterPatch, boardClient, boardId, engine, groupId, lodCache]
  );

  useEffect(() => {
    setFilmstripFrames([]);
    if (!editorAssetPath) return undefined;
    let cancelled = false;
    let streamRequestId: string | null = null;
    let tempVideo: HTMLVideoElement | null = null;
    void (async () => {
      let source: Blob | HTMLVideoElement | null = null;
      if (!boardClient.isGuest) {
        const req = requestVideoStreamUrl(
          `filmstrip:${editorAssetPath}`,
          whiteboardVideoFileSource(groupId, conversationId, editorAssetPath),
          editorMimeType
        );
        streamRequestId = req.requestId;
        const streamUrl = await req.promise;
        if (cancelled) {
          releaseVideoStreamRequest(streamRequestId);
          streamRequestId = null;
          return;
        }
        if (streamUrl && typeof document !== "undefined") {
          const video = document.createElement("video");
          video.crossOrigin = "anonymous";
          video.muted = true;
          video.playsInline = true;
          video.preload = "auto";
          video.src = streamUrl;
          tempVideo = video;
          source = video;
        } else {
          streamRequestId = null;
        }
      }
      if (!source) {
        source = await boardClient.fetchGroupFileBlob(groupId, editorAssetPath);
      }
      if (cancelled || !source) return;
      const frames = await sampleVideoFilmstrip(
        source,
        VIDEO_EDITOR_FILMSTRIP_FRAMES,
        `${editorAssetPath}#${VIDEO_EDITOR_FILMSTRIP_FRAMES}`
      ).catch(() => []);
      if (!cancelled) setFilmstripFrames(frames);
    })().finally(() => {
      if (tempVideo) {
        tempVideo.pause();
        tempVideo.removeAttribute("src");
        tempVideo.load();
        tempVideo = null;
      }
      releaseVideoStreamRequest(streamRequestId);
      streamRequestId = null;
    });
    return () => {
      cancelled = true;
      releaseVideoStreamRequest(streamRequestId);
      streamRequestId = null;
    };
  }, [
    boardClient,
    conversationId,
    editorAssetPath,
    editorMimeType,
    groupId,
    releaseVideoStreamRequest,
    requestVideoStreamUrl,
  ]);

  // Idle serial background streaming warmup for cold/drag/batch/auto-return/legacy videos
  // missing a poster or duration. Keeps at most 1 temporary decoder active while idle
  // and 0 active decoders at rest; skipped for Guest sessions (no core `fileStream`).
  // Lifetime is held in `videoWarmupActiveRef` so `docSnapshot.nodes` updates (including
  // our own `loadedmetadata` write) do not abort an in-flight warmup before `loadeddata`.
  useEffect(() => {
    if (
      !boardReady ||
      boardClient.isGuest ||
      playingVideoId !== null ||
      videoEditorId !== null
    ) {
      videoWarmupActiveRef.current?.cancel();
      return;
    }

    const active = videoWarmupActiveRef.current;
    if (active) {
      if (!docSnapshot.nodes.some((n) => n.id === active.nodeId)) {
        active.cancel();
      } else {
        return;
      }
    }

    const candidate = docSnapshot.nodes.find(
      (n) =>
        n.kind === "video" &&
        Boolean(n.asset.file_path) &&
        !n.pending_task &&
        !videoWarmupAttemptedRef.current.has(n.asset.file_path) &&
        ((!n.video?.poster_path &&
          !lodCache.getBlob(localVideoPosterKey(n.asset.file_path))) ||
          (n.video?.duration_ms ?? 0) <= 0)
    );
    if (!candidate) return;

    const filePath = candidate.asset.file_path;
    videoWarmupAttemptedRef.current.add(filePath);

    let cancelled = false;
    let finished = false;
    let streamRequestId: string | null = null;
    let tempVideo: HTMLVideoElement | null = null;
    let cancelTimer: CancelUiTimer | null = null;
    let removeListeners: (() => void) | null = null;

    const finish = () => {
      if (finished) return;
      finished = true;
      cancelTimer?.();
      cancelTimer = null;
      removeListeners?.();
      removeListeners = null;
      if (tempVideo) {
        tempVideo.pause();
        tempVideo.removeAttribute("src");
        tempVideo.load();
        tempVideo = null;
      }
      releaseVideoStreamRequest(streamRequestId);
      streamRequestId = null;
      if (videoWarmupActiveRef.current === activeHandle) {
        videoWarmupActiveRef.current = null;
      }
      if (!cancelled && videoLifecycleAliveRef.current) {
        setVideoWarmupTick((t) => t + 1);
      }
    };

    const activeHandle = {
      nodeId: candidate.id,
      cancel: () => {
        cancelled = true;
        finish();
      },
    };
    videoWarmupActiveRef.current = activeHandle;

    void (async () => {
      const req = requestVideoStreamUrl(
        `warmup:${candidate.id}`,
        whiteboardVideoFileSource(groupId, conversationId, filePath),
        inferVideoMimeType(candidate.title || filePath, candidate.asset.mime_type)
      );
      streamRequestId = req.requestId;
      const streamUrl = await req.promise;
      if (cancelled || !streamUrl || typeof document === "undefined") {
        finish();
        return;
      }

      const video = document.createElement("video");
      video.crossOrigin = "anonymous";
      video.muted = true;
      video.playsInline = true;
      video.preload = "auto";
      video.src = streamUrl;
      tempVideo = video;

      cancelTimer = uiClock.after(5_000, finish);

      const onMeta = () => {
        if (cancelled || finished) return;
        syncVideoMetadata(candidate.id, video);
        const liveNode = engine
          .getDocument()
          .nodes.find((n) => n.id === candidate.id && n.kind === "video");
        if (
          !liveNode ||
          Boolean(liveNode.video?.poster_path) ||
          Boolean(lodCache.getBlob(localVideoPosterKey(filePath)))
        ) {
          finish();
        }
      };
      const onData = () => {
        if (cancelled || finished) return;
        syncVideoMetadata(candidate.id, video);
        void backfillVideoPoster(candidate.id, filePath, video).finally(finish);
      };
      const onError = () => finish();

      video.addEventListener("loadedmetadata", onMeta, { once: true });
      video.addEventListener("loadeddata", onData, { once: true });
      video.addEventListener("error", onError, { once: true });
      removeListeners = () => {
        video.removeEventListener("loadedmetadata", onMeta);
        video.removeEventListener("loadeddata", onData);
        video.removeEventListener("error", onError);
      };

      if (video.readyState >= 1) onMeta();
      if (!finished && video.readyState >= 2) onData();
    })();
  }, [
    backfillVideoPoster,
    boardClient.isGuest,
    boardReady,
    conversationId,
    docSnapshot.nodes,
    engine,
    groupId,
    lodCache,
    playingVideoId,
    releaseVideoStreamRequest,
    requestVideoStreamUrl,
    syncVideoMetadata,
    videoEditorId,
    videoWarmupTick,
  ]);

  const handleVideoStreamStatus = useCallback(
    (
      requestId: string,
      ownerId: string,
      result: { status: "ready"; url: string } | { status: "unsupported" | "failed" }
    ) => {
      const waiter = videoStreamWaitersRef.current.get(requestId);
      if (result.status === "ready") {
        if (waiter) {
          videoStreamWaitersRef.current.delete(requestId);
          waiter(result.url);
        }
        const liveEntry = videoElsRef.current.get(ownerId);
        if (
          liveEntry &&
          liveEntry.streamRequestId === requestId &&
          liveEntry.url === null &&
          liveEntry.video.getAttribute("src") !== result.url
        ) {
          const prevTime = liveEntry.video.currentTime;
          const wasPlaying = !liveEntry.video.paused && !liveEntry.video.ended;
          liveEntry.video.crossOrigin = "anonymous";
          liveEntry.video.src = result.url;
          if (prevTime > 0) liveEntry.video.currentTime = prevTime;
          if (wasPlaying) {
            void liveEntry.video.play().catch(() => {});
          }
        }
        return;
      }
      releaseVideoStreamRequest(requestId);
    },
    [releaseVideoStreamRequest]
  );

  // Cleanup offscreen `<video>` elements and fileStream subscriptions on unmount / board switch
  useEffect(() => {
    videoLifecycleAliveRef.current = true;
    videoMetaSyncedRef.current.clear();
    videoPosterBackfilledRef.current.clear();
    videoWarmupAttemptedRef.current.clear();
    videoWarmupActiveRef.current?.cancel();
    videoWarmupActiveRef.current = null;
    const videos = videoElsRef.current;
    const waiters = videoStreamWaitersRef.current;
    const loadPromises = videoLoadPromisesRef.current;
    return () => {
      videoLifecycleAliveRef.current = false;
      videoWarmupActiveRef.current?.cancel();
      videoWarmupActiveRef.current = null;
      playingVideoIdRef.current = null;
      for (const entry of videos.values()) disposeVideoEntry(entry);
      videos.clear();
      loadPromises.clear();
      for (const resolve of waiters.values()) resolve(null);
      waiters.clear();
      setVideoStreamRequests([]);
    };
  }, [engine]);

  const stopVideoPlayback = useCallback(
    (nodeId?: string) => {
      const targetId = nodeId ?? playingVideoIdRef.current;
      if (!targetId) return;
      const entry = videoElsRef.current.get(targetId);
      if (entry) {
        entry.video.pause();
      }
      if (playingVideoIdRef.current === targetId) {
        playingVideoIdRef.current = null;
        setPlayingVideoId(null);
      }
      renderer.requestDraw();
    },
    [renderer]
  );

  // A video gone from the board (deleted, undone, replaced) stops at once and
  // gives back its decoder, fileStream subscription (even while still opening),
  // and object URL; Undo makes a new one when needed
  useEffect(() => {
    const videos = videoElsRef.current;
    const live = new Set(docSnapshot.nodes.map((n) => n.id));
    for (const [id, entry] of videos) {
      if (live.has(id)) continue;
      if (playingVideoIdRef.current === id) stopVideoPlayback(id);
      disposeVideoEntry(entry);
      videos.delete(id);
      releaseVideoStreamRequest(entry.streamRequestId);
    }
    setVideoStreamRequests((prev) => {
      let changed = false;
      const next: VideoStreamRequest[] = [];
      for (const req of prev) {
        const isTransient =
          req.ownerId.startsWith("filmstrip:") || req.ownerId.startsWith("warmup:");
        if (!isTransient && !live.has(req.ownerId)) {
          changed = true;
          const waiter = videoStreamWaitersRef.current.get(req.requestId);
          if (waiter) {
            videoStreamWaitersRef.current.delete(req.requestId);
            waiter(null);
          }
          continue;
        }
        next.push(req);
      }
      return changed ? next : prev;
    });
  }, [docSnapshot.nodes, releaseVideoStreamRequest, stopVideoPlayback]);

  const ensureVideoElement = useCallback(
    async (node: WhiteboardNode): Promise<HTMLVideoElement | null> => {
      const existing = videoElsRef.current.get(node.id);
      if (existing) return existing.video;
      const inflight = videoLoadPromisesRef.current.get(node.id);
      if (inflight) return inflight;

      const loadPromise = (async (): Promise<HTMLVideoElement | null> => {
        let streamUrl: string | null = null;
        let streamRequestId: string | null = null;
        if (!boardClient.isGuest && node.asset.file_path) {
          const fileSource = whiteboardVideoFileSource(
            groupId,
            conversationId,
            node.asset.file_path
          );
          const mimeType = inferVideoMimeType(
            node.title || node.asset.file_path,
            node.asset.mime_type
          );
          const req = requestVideoStreamUrl(node.id, fileSource, mimeType);
          streamRequestId = req.requestId;
          streamUrl = await req.promise;
          if (!streamUrl) streamRequestId = null;
        }

        if (!videoLifecycleAliveRef.current) {
          releaseVideoStreamRequest(streamRequestId);
          return null;
        }
        // Deleted (or raced by another call) while stream/blob resolved
        if (!engine.getDocument().nodes.some((n) => n.id === node.id)) {
          releaseVideoStreamRequest(streamRequestId);
          return null;
        }
        const raced = videoElsRef.current.get(node.id);
        if (raced) {
          releaseVideoStreamRequest(streamRequestId);
          return raced.video;
        }

        let objectUrl: string | null = null;
        if (!streamUrl) {
          const blob = await boardClient.fetchGroupFileBlob(
            groupId,
            node.asset.file_path
          );
          if (
            !blob ||
            !videoLifecycleAliveRef.current ||
            !engine.getDocument().nodes.some((n) => n.id === node.id)
          ) {
            return null;
          }
          const racedAfterBlob = videoElsRef.current.get(node.id);
          if (racedAfterBlob) return racedAfterBlob.video;
          objectUrl = URL.createObjectURL(blob);
        }

        const video = document.createElement("video");
        video.playsInline = true;
        video.preload = "auto";
        video.muted = Boolean(node.video?.muted);
        video.playbackRate = node.video?.playback_rate ?? 1;
        if (streamUrl) {
          video.crossOrigin = "anonymous";
          video.src = streamUrl;
        } else if (objectUrl) {
          video.src = objectUrl;
        }

        video.addEventListener("timeupdate", () => {
          const liveNode = engine.getDocument().nodes.find((n) => n.id === node.id);
          const range = effectiveVideoRange(liveNode?.video);
          const shouldLoop = liveNode?.video?.loop !== false;
          const curMs = Math.round(video.currentTime * 1000);
          if (range.endMs > range.startMs && curMs >= range.endMs) {
            if (shouldLoop) {
              video.currentTime = range.startMs / 1000;
              setVideoTimeMs(range.startMs);
            } else {
              video.currentTime = range.endMs / 1000;
              setVideoTimeMs(range.endMs);
              stopVideoPlayback(node.id);
            }
          } else {
            setVideoTimeMs(curMs);
          }
          rendererRef.current?.requestDraw();
        });

        // A finished seek has a new frame for the canvas
        video.addEventListener("seeked", () => rendererRef.current?.requestDraw());

        video.addEventListener("ended", () => {
          const liveNode = engine.getDocument().nodes.find((n) => n.id === node.id);
          const range = effectiveVideoRange(liveNode?.video);
          const shouldLoop = liveNode?.video?.loop !== false;
          if (shouldLoop && playingVideoIdRef.current === node.id) {
            video.currentTime = range.startMs / 1000;
            setVideoTimeMs(range.startMs);
            void video.play().catch(() => stopVideoPlayback(node.id));
          } else {
            stopVideoPlayback(node.id);
          }
        });

        video.addEventListener(
          "loadedmetadata",
          () => syncVideoMetadata(node.id, video),
          { once: true }
        );
        video.addEventListener(
          "loadeddata",
          () => {
            rendererRef.current?.requestDraw();
            syncVideoMetadata(node.id, video);
            void backfillVideoPoster(node.id, node.asset.file_path, video);
          },
          { once: true }
        );

        videoElsRef.current.set(node.id, {
          video,
          url: objectUrl,
          streamRequestId,
        });
        if (video.readyState >= 1) syncVideoMetadata(node.id, video);
        if (video.readyState >= 2) {
          void backfillVideoPoster(node.id, node.asset.file_path, video);
        }
        return video;
      })();

      videoLoadPromisesRef.current.set(node.id, loadPromise);
      try {
        return await loadPromise;
      } finally {
        if (videoLoadPromisesRef.current.get(node.id) === loadPromise) {
          videoLoadPromisesRef.current.delete(node.id);
        }
      }
    },
    [
      backfillVideoPoster,
      boardClient,
      conversationId,
      engine,
      groupId,
      releaseVideoStreamRequest,
      requestVideoStreamUrl,
      stopVideoPlayback,
      syncVideoMetadata,
    ]
  );

  const handleToggleVideoPlay = useCallback(
    async (node: WhiteboardNode) => {
      if (playingVideoIdRef.current === node.id) {
        stopVideoPlayback(node.id);
        return;
      }
      stopVideoPlayback();
      const video = await ensureVideoElement(node);
      if (!video) {
        toast.error(messages.whiteboard_video_error_decode());
        return;
      }
      const range = effectiveVideoRange(node.video);
      video.muted = Boolean(node.video?.muted);
      video.playbackRate = node.video?.playback_rate ?? 1;
      const curMs = Math.round(video.currentTime * 1000);
      if (curMs < range.startMs || (range.endMs > 0 && curMs >= range.endMs)) {
        video.currentTime = range.startMs / 1000;
        setVideoTimeMs(range.startMs);
      }
      playingVideoIdRef.current = node.id;
      setPlayingVideoId(node.id);
      try {
        await video.play();
      } catch {
        // Synthetic jsdom or autoplay-blocked environment: keep paused cleanly.
        playingVideoIdRef.current = null;
        setPlayingVideoId(null);
      }
      renderer.requestDraw();
    },
    [ensureVideoElement, messages, renderer, stopVideoPlayback]
  );

  const handleScrubVideo = useCallback(
    async (node: WhiteboardNode, timeMs: number) => {
      setVideoTimeMs(timeMs);
      const video = await ensureVideoElement(node);
      if (!video) return;
      seekVideoCoalesced(video, timeMs);
      renderer.requestDraw();
    },
    [ensureVideoElement, renderer]
  );

  const handleToggleVideoMute = useCallback(
    (node: WhiteboardNode) => {
      if (effectiveReadOnlyRef.current) return;
      const nextMuted = !node.video?.muted;
      engine.updateNode(
        node.id,
        (n) => ({
          ...n,
          video: {
            duration_ms: n.video?.duration_ms ?? 0,
            ...n.video,
            muted: nextMuted,
          },
        }),
        uiClock.now(),
        false
      );
    },
    [engine]
  );

  const handleToggleVideoLoop = useCallback(
    (node: WhiteboardNode) => {
      if (effectiveReadOnlyRef.current) return;
      const nextLoop = node.video?.loop === false;
      engine.updateNode(
        node.id,
        (n) => ({
          ...n,
          video: {
            duration_ms: n.video?.duration_ms ?? 0,
            ...n.video,
            loop: nextLoop,
          },
        }),
        uiClock.now(),
        false
      );
    },
    [engine]
  );

  const handleStepVideoFrame = useCallback(
    (node: WhiteboardNode, deltaMs: number) => {
      const range = effectiveVideoRange(node.video);
      const nextMs = Math.max(
        range.startMs,
        Math.min(range.endMs, videoTimeMsRef.current + deltaMs)
      );
      void handleScrubVideo(node, nextMs);
    },
    [handleScrubVideo]
  );

  const handleSplitVideo = useCallback(
    async (node: WhiteboardNode) => {
      if (
        !boardReadyRef.current ||
        effectiveReadOnlyRef.current ||
        !capabilitiesRef.current.canExportVideo ||
        node.kind !== "video" ||
        !node.video
      ) {
        return;
      }
      const splitMs = Math.round(videoTimeMsRef.current);
      if (!canSplitVideoAt(node.video, splitMs)) return;

      stopVideoPlayback(node.id);
      setBusyAction(true);
      try {
        let rightPosterPath = node.video.poster_path;
        const existingEl = videoElsRef.current.get(node.id)?.video;
        if (existingEl && existingEl.readyState >= 2) {
          try {
            const frame = await extractVideoFramePng(existingEl);
            const up = await boardClient.uploadGroupFile(
              groupId,
              frame.blob,
              `${node.title || "clip"}-split-poster.png`
            );
            rightPosterPath = up.path;
            lodCache.registerBlob(up.path, frame.blob);
          } catch {
            /* Keep source poster on extraction error. */
          }
        }

        const nowMs = uiClock.now();
        const oldRange = effectiveVideoRange(node.video);
        const pos = placeDerivedNode(node, node.w, node.h, engine.getDocument().nodes);
        seqRef.current += 1;
        const rightId = createWhiteboardId("n", nowMs, seqRef.current);
        const rightClip: WhiteboardNode = {
          id: rightId,
          kind: "video",
          title: `${node.title || "Video"} (2)`,
          x: pos.x,
          y: pos.y,
          w: node.w,
          h: node.h,
          natural_w: node.natural_w,
          natural_h: node.natural_h,
          z_index: nextZIndex(engine.getDocument().nodes),
          locked: false,
          asset: { ...node.asset },
          crop: { ...FULL_CROP },
          video: {
            ...node.video,
            trim_start_ms: splitMs,
            trim_end_ms: oldRange.endMs,
            ...(rightPosterPath ? { poster_path: rightPosterPath } : {}),
          },
          lineage: {
            parent_node_id: node.id,
            source_task_id: conversationId,
            action: null,
            prompt: null,
          },
          pending_task: null,
          updated_at_ms: nowMs,
        };

        if (engine.splitVideoNode(node.id, splitMs, rightClip, nowMs)) {
          // The pair stays framed: no focus on the right clip, no restore on close
          editorCameraRef.current.reframed = true;
          editorCameraRef.current.skipFocusId = rightId;
          const reducedMotion = isReducedMotionEnabled();
          engine.startNodeBirthAnimation(rightId, node, nowMs, reducedMotion);
          engine.ensurePairInView(
            node,
            rightClip,
            nowMs,
            reducedMotion,
            editorBarHeightPx() + VIDEO_EDITOR_BAR_GAP_PX
          );
          setVideoTimeMs(splitMs);
        }
      } finally {
        setBusyAction(false);
      }
    },
    [
      boardClient,
      conversationId,
      editorBarHeightPx,
      engine,
      groupId,
      lodCache,
      stopVideoPlayback,
    ]
  );

  const handleSetVideoSpeed = useCallback(
    (node: WhiteboardNode, rate: WhiteboardVideoPlaybackRate) => {
      if (effectiveReadOnlyRef.current || !capabilitiesRef.current.canExportVideo)
        return;
      engine.updateNode(
        node.id,
        (n) => ({
          ...n,
          video: {
            duration_ms: n.video?.duration_ms ?? 0,
            ...n.video,
            playback_rate: rate,
          },
        }),
        uiClock.now(),
        false
      );
    },
    [engine]
  );

  /** Live seek while scrubbing or trimming: no React state, the canvas shows the frame. */
  const handleSeekVideoLive = useCallback(
    (node: WhiteboardNode, timeMs: number) => {
      videoTimeMsRef.current = timeMs;
      const el = videoElsRef.current.get(node.id)?.video;
      if (el) {
        seekVideoCoalesced(el, timeMs);
        renderer.requestDraw();
      } else {
        void ensureVideoElement(node).then((video) => {
          if (!video) return;
          seekVideoCoalesced(video, videoTimeMsRef.current);
          renderer.requestDraw();
        });
      }
    },
    [ensureVideoElement, renderer]
  );

  /** One trim drag, committed on pointer-up as a single undoable step. */
  const handleCommitVideoTrim = useCallback(
    (node: WhiteboardNode, startMs: number, endMs: number) => {
      if (effectiveReadOnlyRef.current || !capabilitiesRef.current.canExportVideo)
        return;
      const total = node.video?.duration_ms ?? 0;
      const full = startMs <= 0 && endMs >= total;
      engine.updateNode(
        node.id,
        (n) => {
          const nextVideo = {
            duration_ms: n.video?.duration_ms ?? total,
            ...n.video,
          };
          if (full) {
            delete nextVideo.trim_start_ms;
            delete nextVideo.trim_end_ms;
          } else {
            nextVideo.trim_start_ms = startMs;
            nextVideo.trim_end_ms = endMs;
          }
          return { ...n, video: nextVideo };
        },
        uiClock.now(),
        true
      );
    },
    [engine]
  );

  const handleResetVideoTrim = useCallback(
    (node: WhiteboardNode) => {
      if (effectiveReadOnlyRef.current || !capabilitiesRef.current.canExportVideo)
        return;
      engine.updateNode(
        node.id,
        (n) => {
          const nextVideo = {
            duration_ms: n.video?.duration_ms ?? 0,
            ...n.video,
          };
          delete nextVideo.trim_start_ms;
          delete nextVideo.trim_end_ms;
          return { ...n, video: nextVideo };
        },
        uiClock.now(),
        true
      );
    },
    [engine]
  );

  const handleExtractVideoFrame = useCallback(
    async (node: WhiteboardNode) => {
      if (!boardReadyRef.current || !capabilitiesRef.current.canUploadMedia) return;
      setBusyAction(true);
      try {
        let frameBlob: Blob | null = null;
        let naturalW = node.natural_w;
        let naturalH = node.natural_h;

        // The frame under the playhead (the selected video's time, kept in its range)
        const range = effectiveVideoRange(node.video);
        const video = await ensureVideoElement(node);
        const atMs =
          video && playingVideoIdRef.current === node.id
            ? video.currentTime * 1000
            : Math.max(range.startMs, Math.min(range.endMs, videoTimeMsRef.current));
        if (video && (await settleVideoFrameAt(video, atMs))) {
          try {
            const extracted = await extractVideoFramePng(video);
            frameBlob = extracted.blob;
            naturalW = extracted.width;
            naturalH = extracted.height;
          } catch {
            frameBlob = null;
          }
        }
        if (!frameBlob && node.video?.poster_path) {
          frameBlob =
            lodCache.getBlob(node.video.poster_path) ??
            (await boardClient.fetchGroupFileBlob(groupId, node.video.poster_path));
        }

        if (!frameBlob) {
          toast.error(messages.whiteboard_video_error_extract());
          return;
        }

        const uploaded = await boardClient.uploadGroupFile(
          groupId,
          frameBlob,
          `${node.title || "frame"}-frame.png`
        );
        lodCache.registerBlob(uploaded.path, frameBlob);

        const nowMs = uiClock.now();
        const aspect = naturalH / Math.max(1, naturalW);
        const w = node.w;
        const h = Math.max(80, Math.round(w * aspect));
        const pos = placeDerivedNode(node, w, h, engine.getDocument().nodes);

        seqRef.current += 1;
        const frameNode: WhiteboardNode = {
          id: createWhiteboardId("n", nowMs, seqRef.current),
          kind: "image",
          title: `${node.title || "Video"} · ${messages.whiteboard_video_extract_frame()}`,
          x: pos.x,
          y: pos.y,
          w,
          h,
          natural_w: naturalW,
          natural_h: naturalH,
          z_index: nextZIndex(engine.getDocument().nodes),
          locked: false,
          asset: {
            file_path: uploaded.path,
            mime_type: "image/png",
            source_conversation_id: conversationId,
            source_message_id: null,
            source_attachment_index: null,
          },
          crop: { ...FULL_CROP },
          lineage: {
            parent_node_id: node.id,
            source_task_id: conversationId,
            action: null,
            prompt: null,
          },
          pending_task: null,
          updated_at_ms: nowMs,
        };

        if (!engine.addNode(frameNode, nowMs, true)) {
          toast.error(messages.whiteboard_error_pin());
          return;
        }
        const reducedMotion = isReducedMotionEnabled();
        engine.startNodeBirthAnimation(frameNode.id, node, nowMs, reducedMotion);
        engine.startNodeRevealAnimation(frameNode.id, nowMs, reducedMotion);
        engine.ensurePairInView(
          node,
          frameNode,
          nowMs,
          reducedMotion,
          editorBarHeightPx() + VIDEO_EDITOR_BAR_GAP_PX
        );
      } catch {
        toast.error(messages.whiteboard_video_error_extract());
      } finally {
        setBusyAction(false);
      }
    },
    [
      boardClient,
      conversationId,
      editorBarHeightPx,
      engine,
      ensureVideoElement,
      groupId,
      lodCache,
      messages,
    ]
  );

  // Keyboard & window blur bindings (scoped to active tab only)
  useEffect(() => {
    if (!isActive || !boardReady) {
      engine.handleWindowBlur();
      return undefined;
    }

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.isComposing || e.keyCode === 229) {
        return;
      }

      const panel = panelRef.current;
      const activeEl = document.activeElement;
      if (!panel || !activeEl || !panel.contains(activeEl)) {
        return;
      }

      const target = e.target as HTMLElement | null;
      if (isTextControl(target) || isTextControl(activeEl)) {
        return;
      }

      if (
        target?.closest?.('[data-whiteboard-quick-edit="true"]') ||
        activeEl.closest('[data-whiteboard-quick-edit="true"]')
      ) {
        return;
      }

      const mod = e.metaKey || e.ctrlKey;
      const nowMs = uiClock.now();
      const isReadOnly = effectiveReadOnlyRef.current;

      if (e.key === "Alt") {
        engine.setModifiers({ altKey: true }, nowMs);
      } else if (e.key === "Shift") {
        engine.setModifiers({ shiftKey: true }, nowMs);
      } else if (e.key === "Meta" || e.key === "Control") {
        engine.setModifiers({ metaOrCtrlKey: true }, nowMs);
      } else if (e.code === "Space" && !mod && !e.altKey) {
        const sel = engine.getSelectedNodes();
        if (sel.length === 1 && sel[0]?.kind === "video" && !sel[0].pending_task) {
          // Space is play/pause here, even over a focused button of the toolbar or editor
          // (it would press that button too): this listener captures, so it stops the key
          e.preventDefault();
          e.stopPropagation();
          if (!e.repeat) void handleToggleVideoPlay(sel[0]);
        } else {
          const isKeyboardFocusedButton =
            activeEl instanceof HTMLElement &&
            (activeEl.tagName === "BUTTON" ||
              activeEl.getAttribute("role") === "button") &&
            (activeEl.hasAttribute("data-focus-visible") ||
              (!activeEl.hasAttribute("data-rac") && matchesFocusVisible(activeEl)));
          if (!isKeyboardFocusedButton) {
            e.preventDefault();
            e.stopPropagation();
            engine.setModifiers({ spaceKey: true }, nowMs);
            syncCanvasCursor();
          }
        }
      } else if (e.key === "Escape" && videoEditorIdRef.current) {
        e.preventDefault();
        setVideoEditorId(null);
      } else if (engine.getMode() === "crop") {
        if (e.key === "Enter" && !isReadOnly) {
          e.preventDefault();
          engine.commitCrop(nowMs);
        } else if (e.key === "Escape") {
          e.preventDefault();
          engine.cancelCrop();
        }
      } else if (!mod && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "m") {
        if (isReadOnly) return;
        const sel = engine.getSelectedNodes();
        if (sel.length === 1 && sel[0]?.kind === "video" && !sel[0].pending_task) {
          e.preventDefault();
          if (!e.repeat) handleToggleVideoMute(sel[0]);
        }
      } else if (!mod && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "s") {
        if (isReadOnly) return;
        const sel = engine.getSelectedNodes();
        if (sel.length === 1 && sel[0]?.kind === "video" && !sel[0].pending_task) {
          e.preventDefault();
          if (!e.repeat) void handleSplitVideo(sel[0]);
        }
      } else if (!mod && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "l") {
        if (isReadOnly) return;
        const sel = engine.getSelectedNodes();
        if (sel.length === 1 && sel[0]?.kind === "video" && !sel[0].pending_task) {
          e.preventDefault();
          if (!e.repeat) handleToggleVideoLoop(sel[0]);
        }
      } else if (!mod && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "g") {
        if (isReadOnly) return;
        e.preventDefault();
        if (!e.repeat) engine.setShowGrid(!engine.getCanvasSettings().show_grid, nowMs);
      } else if (mod && e.key.toLowerCase() === "z") {
        if (isReadOnly) {
          e.preventDefault();
          return;
        }
        e.preventDefault();
        if (e.shiftKey) engine.redo(nowMs);
        else engine.undo(nowMs);
      } else if (mod && e.key.toLowerCase() === "d") {
        if (isReadOnly) {
          e.preventDefault();
          return;
        }
        e.preventDefault();
        engine.duplicateSelected(nowMs);
      } else if (mod && e.key.toLowerCase() === "a") {
        e.preventDefault();
        engine.selectAll();
      } else if (!e.altKey && (e.key === "]" || e.key === "[")) {
        if (isReadOnly || engine.getSelectedIds().length === 0) return;
        e.preventDefault();
        const mode =
          e.key === "]" ? (mod ? "forward" : "front") : mod ? "backward" : "back";
        engine.reorderNodes(engine.getSelectedIds(), mode, nowMs);
      } else if (e.key === "Backspace" || e.key === "Delete") {
        if (isReadOnly) {
          e.preventDefault();
          return;
        }
        if (engine.getSelectedIds().length > 0) {
          e.preventDefault();
          engine.deleteSelected(nowMs);
        }
      } else if (
        e.key === "ArrowUp" ||
        e.key === "ArrowDown" ||
        e.key === "ArrowLeft" ||
        e.key === "ArrowRight"
      ) {
        const sel = engine.getSelectedNodes();
        if (
          sel.length === 1 &&
          sel[0]?.kind === "video" &&
          !sel[0].pending_task &&
          (e.key === "ArrowLeft" || e.key === "ArrowRight")
        ) {
          e.preventDefault();
          const delta =
            (e.shiftKey ? 1000 : VIDEO_FRAME_STEP_MS) *
            (e.key === "ArrowLeft" ? -1 : 1);
          handleStepVideoFrame(sel[0], delta);
        } else if (!isReadOnly && engine.getSelectedIds().length > 0) {
          e.preventDefault();
          const step = e.shiftKey ? 10 : 1;
          const dx = e.key === "ArrowLeft" ? -step : e.key === "ArrowRight" ? step : 0;
          const dy = e.key === "ArrowUp" ? -step : e.key === "ArrowDown" ? step : 0;
          engine.nudgeSelected(dx, dy, nowMs);
        }
      } else if (e.key === "Escape") {
        engine.clearSelection();
      }
    };

    const onKeyUp = (e: KeyboardEvent) => {
      const nowMs = uiClock.now();
      if (e.key === "Alt") engine.setModifiers({ altKey: false }, nowMs);
      else if (e.key === "Shift") engine.setModifiers({ shiftKey: false }, nowMs);
      else if (e.key === "Meta" || e.key === "Control") {
        engine.setModifiers({ metaOrCtrlKey: false }, nowMs);
      } else if (e.code === "Space") {
        engine.setModifiers({ spaceKey: false }, nowMs);
      }
      syncCanvasCursor();
    };

    const onBlur = () => {
      engine.handleWindowBlur();
      syncCanvasCursor();
    };

    const onWindowPointerDown = (e: PointerEvent) => {
      const target = e.target;
      if (target instanceof Node && !isWithinWhiteboard(target)) {
        hadPanelFocusRef.current = false;
      }
    };

    const onWindowFocusIn = (e: FocusEvent) => {
      const target = e.target;
      if (target instanceof Node) {
        hadPanelFocusRef.current = isWithinWhiteboard(target);
      }
    };

    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("keyup", onKeyUp);
    window.addEventListener("blur", onBlur);
    window.addEventListener("pointerdown", onWindowPointerDown, true);
    window.addEventListener("focusin", onWindowFocusIn, true);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("keyup", onKeyUp);
      window.removeEventListener("blur", onBlur);
      window.removeEventListener("pointerdown", onWindowPointerDown, true);
      window.removeEventListener("focusin", onWindowFocusIn, true);
    };
  }, [
    boardReady,
    engine,
    handleSplitVideo,
    handleStepVideoFrame,
    handleToggleVideoLoop,
    handleToggleVideoMute,
    handleToggleVideoPlay,
    isActive,
    isWithinWhiteboard,
    syncCanvasCursor,
  ]);

  // Non-passive wheel listener for smooth logarithmic zoom & 1:1 trackpad pan
  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return undefined;
    const onWheel = (e: WheelEvent) => {
      e.preventDefault();
      cardMenuHandleOpenChangeRef.current(false);
      const rect = canvas.getBoundingClientRect();
      const sx = e.clientX - rect.left;
      const sy = e.clientY - rect.top;
      const isZoom = e.ctrlKey || e.metaKey;
      engine.handleWheel(sx, sy, e.deltaX, e.deltaY, isZoom);
    };
    canvas.addEventListener("wheel", onWheel, { passive: false });
    return () => canvas.removeEventListener("wheel", onWheel);
  }, [engine]);

  // ---------------------------------------------------------------------------
  // Toolbar Actions (AI Edit, Crop, Download, Send to Chat)
  // ---------------------------------------------------------------------------

  const resolveNodeImageSource = useCallback(
    async (node: WhiteboardNode) => {
      const key = node.asset.file_path || node.id;
      const cached = lodCache.getBest(key, 0);
      if (cached) return cached.image;
      const blob =
        lodCache.getBlob(key) ??
        (await boardClient.fetchGroupFileBlob(groupId, node.asset.file_path));
      if (!blob) return null;
      lodCache.registerBlob(key, blob);
      return decodeBlobToImage(blob);
    },
    [boardClient, groupId, lodCache]
  );

  /** Snapshot of resolved AI op source metadata so Retry still works if the reference node was deleted mid-run. */
  const retrySourceByNodeIdRef = useRef(
    new Map<
      string,
      {
        sourceNodeId: string;
        sourceFilePath: string;
        sourceTitle: string;
        naturalW: number;
        naturalH: number;
      }
    >()
  );

  /** Remove BG / Upscale / Quick Edit: straight to `image-ops`, silently on canvas, never inserts Chat messages. */
  const runImageOp = useCallback(
    async (
      nodeId: string,
      taskId: string,
      action: WhiteboardImageOpAction,
      source: Pick<WhiteboardNode, "id" | "title" | "natural_w" | "natural_h">,
      sourceFilePath: string,
      prompt?: string
    ) => {
      imageOpsRef.current.get(nodeId)?.controller.abort();
      const controller = new AbortController();
      imageOpsRef.current.set(nodeId, { taskId, controller });
      const workerKind =
        action === "remove_bg"
          ? "remove_bg"
          : action === "upscale"
            ? "upscale"
            : "image_model";
      const workerLabel =
        action === "remove_bg"
          ? messagesRef.current.whiteboard_remove_bg()
          : action === "upscale"
            ? messagesRef.current.whiteboard_upscale()
            : action === "split_layers"
              ? messagesRef.current.whiteboard_split_layers()
              : messagesRef.current.whiteboard_ai_worker_image();
      collabRef.current?.startOptimisticAiActivity({
        id: taskId,
        sourceNodeId: source.id,
        nodeId,
        workerKind,
        workerLabel,
        actionLabel: action === "quick_edit" ? summarizeActionLabel(prompt) : "",
      });
      try {
        const res = await boardClient.runImageOp(
          workspaceId,
          boardId,
          {
            client_request_id: taskId,
            task_conversation_id: conversationId,
            action,
            source_node_id: source.id,
            source_file_path: sourceFilePath,
            source_title: source.title || "Image",
            node_id: nodeId,
            ...(prompt ? { prompt } : {}),
          },
          controller.signal
        );
        if (controller.signal.aborted) return;
        const rawLayers =
          action === "split_layers" && res.layers && res.layers.length > 0
            ? res.layers
            : [
                {
                  file_path: res.file_path,
                  mime_type: res.mime_type,
                  name: res.name,
                  size: res.size,
                  natural_w: res.natural_w,
                  natural_h: res.natural_h,
                },
              ];
        const outputs: WorkerImageOutput[] = await Promise.all(
          rawLayers.map(async (layer) => {
            const blob = await boardClient.fetchGroupFileBlob(groupId, layer.file_path);
            if (controller.signal.aborted) {
              return {
                filePath: layer.file_path,
                mimeType: layer.mime_type || "image/png",
                sourceMessageId: "",
                sourceAttachmentIndex: 0,
                naturalWidth: source.natural_w,
                naturalHeight: source.natural_h,
              };
            }
            const hasServerDims =
              typeof layer.natural_w === "number" &&
              layer.natural_w > 0 &&
              typeof layer.natural_h === "number" &&
              layer.natural_h > 0;
            const dims = hasServerDims
              ? { width: layer.natural_w!, height: layer.natural_h! }
              : blob
                ? await measureImageBlobDimensions(blob)
                : { width: source.natural_w, height: source.natural_h };
            return {
              filePath: layer.file_path,
              mimeType: layer.mime_type || "image/png",
              sourceMessageId: "",
              sourceAttachmentIndex: 0,
              naturalWidth: dims.width,
              naturalHeight: dims.height,
              blob: blob ?? undefined,
            };
          })
        );
        if (controller.signal.aborted) return;
        const completed = completePlaceholder({
          nodeId,
          taskId,
          outputs,
        });
        if (completed) {
          collabRef.current?.finishOptimisticAiActivity(taskId, "done");
          retrySourceByNodeIdRef.current.delete(nodeId);
        } else {
          collabRef.current?.finishOptimisticAiActivity(taskId, "failed");
        }
      } catch {
        if (controller.signal.aborted) {
          collabRef.current?.finishOptimisticAiActivity(taskId, "canceled");
          return;
        }
        collabRef.current?.finishOptimisticAiActivity(taskId, "failed");
        // The card shows words a person reads, never the server's reply.
        failPlaceholder({
          nodeId,
          taskId,
          error: messagesRef.current.whiteboard_status_failed(),
        });
      } finally {
        if (imageOpsRef.current.get(nodeId)?.controller === controller) {
          imageOpsRef.current.delete(nodeId);
        }
      }
    },
    [
      boardClient,
      boardId,
      completePlaceholder,
      conversationId,
      failPlaceholder,
      groupId,
      workspaceId,
    ]
  );

  // One ffmpeg export per distinct edit at a time: a second request for the same
  // clip (double click, Download then Send) shares the export in flight
  const videoExportsRef = useRef(
    new Map<
      string,
      Promise<{ filePath: string; mimeType: string; durationMs: number } | null>
    >()
  );
  /** The file that shows a video as edited: the source when unedited, else one export. */
  const resolveVideoOutputFile = useCallback(
    async (
      node: WhiteboardNode
    ): Promise<{ filePath: string; mimeType: string; durationMs: number } | null> => {
      if (node.kind !== "video") return null;
      if (!isVideoEdited(node.video) || !capabilitiesRef.current.canExportVideo) {
        return {
          filePath: node.asset.file_path,
          mimeType: node.asset.mime_type,
          durationMs: node.video?.duration_ms ?? 0,
        };
      }
      const exportVideo = boardClient.exportVideo;
      if (!exportVideo) {
        toast.error(messages.whiteboard_video_error_export());
        return null;
      }
      const range = effectiveVideoRange(node.video);
      const muted = Boolean(node.video?.muted);
      const playbackRate = node.video?.playback_rate ?? 1;
      const key = [
        node.asset.file_path,
        range.startMs,
        range.endMs,
        muted,
        playbackRate,
      ].join("|");
      const exports = videoExportsRef.current;
      const inFlight = exports.get(key);
      if (inFlight) return inFlight;
      const run = (async () => {
        setIsExportingVideo(true);
        try {
          const exported = await exportVideo(workspaceId, boardId, {
            task_conversation_id: conversationId,
            source_file_path: node.asset.file_path,
            source_title: node.title || "Video",
            trim_start_ms: range.startMs,
            trim_end_ms: range.endMs,
            muted,
            playback_rate: playbackRate,
            format: "mp4",
          });
          return {
            filePath: exported.file_path,
            mimeType: exported.mime_type || "video/mp4",
            durationMs: exported.duration_ms,
          };
        } catch {
          toast.error(messages.whiteboard_video_error_export());
          return null;
        } finally {
          exports.delete(key);
          if (exports.size === 0) setIsExportingVideo(false);
        }
      })();
      exports.set(key, run);
      return run;
    },
    [boardClient, boardId, conversationId, messages, workspaceId]
  );

  const handleEditAction = useCallback(
    async (
      action: WhiteboardEditAction,
      prompt?: string,
      retryNode?: WhiteboardNode
    ) => {
      if (!boardReadyRef.current || !capabilitiesRef.current.canRunAiOps) return;
      const liveSourceNode = retryNode
        ? engine
            .getDocument()
            .nodes.find((n) => n.id === retryNode.lineage.parent_node_id)
        : engine.getSelectedNodes()[0];
      const savedRetrySource = retryNode
        ? retrySourceByNodeIdRef.current.get(retryNode.id)
        : undefined;
      if (!liveSourceNode?.asset.file_path && !savedRetrySource?.sourceFilePath) {
        if (retryNode) toast.error(messages.whiteboard_status_failed());
        return;
      }

      if (!isDirectImageOpAction(action)) return;

      const neededSlots = requiredSlotsForEditAction(action, Boolean(retryNode));
      if (!engine.hasCapacityFor(neededSlots)) {
        toast.error(messages.whiteboard_error_pin());
        return;
      }

      setBusyAction(true);
      let placeholderId: string | undefined = retryNode?.id;
      const nowMs = uiClock.now();
      seqRef.current += 1;
      const clientReqId = `wb-op-${nowMs.toString(36)}-${String(seqRef.current).padStart(4, "0")}-${getWhiteboardInstanceEntropy()}`;
      const pendingTask = {
        task_id: clientReqId,
        action,
        status: "running" as const,
        prompt: prompt ?? null,
        error: null,
      };
      const actionLabel =
        action === "remove_bg"
          ? messages.whiteboard_remove_bg()
          : action === "upscale"
            ? messages.whiteboard_upscale()
            : action === "split_layers"
              ? messages.whiteboard_split_layers()
              : messages.whiteboard_quick_edit();

      try {
        let sourceFilePath =
          liveSourceNode?.asset.file_path ?? savedRetrySource!.sourceFilePath;
        const sourceDescriptor: Pick<
          WhiteboardNode,
          "id" | "title" | "natural_w" | "natural_h"
        > = liveSourceNode
          ? liveSourceNode
          : {
              id: savedRetrySource!.sourceNodeId,
              title: savedRetrySource!.sourceTitle,
              natural_w: savedRetrySource!.naturalW,
              natural_h: savedRetrySource!.naturalH,
            };

        // Video quick edit: extract current frame PNG silently and run through `image-ops`
        // (never sends an automated Chat message). If no frame is available, abort cleanly.
        if (liveSourceNode && liveSourceNode.kind === "video") {
          let frameBlob: Blob | null = null;
          const range = effectiveVideoRange(liveSourceNode.video);
          const video = await ensureVideoElement(liveSourceNode);
          const atMs =
            video && playingVideoIdRef.current === liveSourceNode.id
              ? video.currentTime * 1000
              : Math.max(range.startMs, Math.min(range.endMs, videoTimeMsRef.current));
          if (video && (await settleVideoFrameAt(video, atMs))) {
            try {
              const extracted = await extractVideoFramePng(video);
              frameBlob = extracted.blob;
            } catch {
              frameBlob = null;
            }
          }
          if (frameBlob) {
            const uploaded = await boardClient.uploadGroupFile(
              groupId,
              frameBlob,
              `wb-crop-${boardId}-${liveSourceNode.id}.png`
            );
            lodCache.registerBlob(uploaded.path, frameBlob);
            sourceFilePath = uploaded.path;
          } else if (liveSourceNode.video?.poster_path) {
            sourceFilePath = liveSourceNode.video.poster_path;
          } else {
            toast.error(messages.whiteboard_video_error_extract());
            return;
          }
        }

        // If image node has a non-full crop, rasterize cropped PNG & upload with board-scoped prefix.
        // NEVER silently fall back to the uncropped original on export/upload failure!
        if (
          liveSourceNode &&
          liveSourceNode.kind !== "video" &&
          !isFullCrop(liveSourceNode.crop)
        ) {
          const decoded = await resolveNodeImageSource(liveSourceNode);
          if (!decoded) {
            toast.error(messages.whiteboard_error_crop());
            return;
          }
          try {
            const exported = await rasterizeCropToPng(decoded, liveSourceNode.crop);
            const uploaded = await boardClient.uploadGroupFile(
              groupId,
              exported.blob,
              `wb-crop-${boardId}-${liveSourceNode.id}.png`
            );
            sourceFilePath = uploaded.path;
          } catch {
            toast.error(messages.whiteboard_error_crop());
            return;
          }
        }

        // The skeleton card beside the source, owned by this Task
        if (!placeholderId && liveSourceNode) {
          const pos = placeDerivedNode(
            liveSourceNode,
            liveSourceNode.w,
            liveSourceNode.h,
            engine.getDocument().nodes
          );
          seqRef.current += 1;
          placeholderId = createWhiteboardId("n", nowMs, seqRef.current);
          const placeholder: WhiteboardNode = {
            id: placeholderId,
            kind: "image",
            title: `${liveSourceNode.title || messages.whiteboard_default_title()} · ${actionLabel}`,
            x: pos.x,
            y: pos.y,
            w: liveSourceNode.w,
            h: liveSourceNode.h,
            natural_w: liveSourceNode.natural_w,
            natural_h: liveSourceNode.natural_h,
            z_index: nextZIndex(engine.getDocument().nodes),
            locked: false,
            asset: { file_path: "", mime_type: "image/png" },
            crop: { ...FULL_CROP },
            lineage: {
              parent_node_id: liveSourceNode.id,
              source_task_id: conversationId,
              action,
              prompt: prompt ?? null,
            },
            pending_task: pendingTask,
            updated_at_ms: nowMs,
          };
          if (
            !engine.hasCapacityFor(neededSlots) ||
            !engine.addNode(placeholder, nowMs, true)
          ) {
            placeholderId = undefined;
            toast.error(messages.whiteboard_error_pin());
            return;
          }
          const reducedMotion = isReducedMotionEnabled();
          engine.startNodeBirthAnimation(
            placeholderId,
            liveSourceNode,
            nowMs,
            reducedMotion
          );
          engine.ensurePairInView(liveSourceNode, placeholder, nowMs, reducedMotion);
        } else if (placeholderId) {
          engine.updateNode(
            placeholderId,
            (n) => ({
              ...n,
              lineage: { ...n.lineage, source_task_id: conversationId },
              pending_task: pendingTask,
            }),
            nowMs,
            false
          );
        }

        if (!placeholderId) return;
        retrySourceByNodeIdRef.current.set(placeholderId, {
          sourceNodeId: sourceDescriptor.id,
          sourceFilePath,
          sourceTitle: sourceDescriptor.title || "Image",
          naturalW: sourceDescriptor.natural_w,
          naturalH: sourceDescriptor.natural_h,
        });

        void runImageOp(
          placeholderId,
          clientReqId,
          action,
          sourceDescriptor,
          sourceFilePath,
          prompt
        );
      } catch {
        const msg = messages.whiteboard_status_failed();
        if (placeholderId) {
          failPlaceholder({ nodeId: placeholderId, taskId: clientReqId, error: msg });
        }
        toast.error(msg);
      } finally {
        setBusyAction(false);
      }
    },
    [
      boardClient,
      boardId,
      conversationId,
      engine,
      ensureVideoElement,
      failPlaceholder,
      groupId,
      lodCache,
      messages,
      resolveNodeImageSource,
      runImageOp,
    ]
  );

  const handleCopySelectedImage = useCallback(async () => {
    const selected = engine.getSelectedNodes();
    const node = selected.length === 1 ? selected[0] : undefined;
    if (!node || node.kind !== "image" || node.pending_task || outputBusyRef.current) {
      return;
    }
    outputBusyRef.current = true;
    setBusyAction(true);
    try {
      let blob: Blob | null = null;
      if (!isFullCrop(node.crop)) {
        const decoded = await resolveNodeImageSource(node);
        if (!decoded) {
          toast.error(messages.whiteboard_error_crop());
          return;
        }
        const exported = await rasterizeCropToPng(decoded, node.crop);
        blob = exported.blob;
      } else {
        const key = node.asset.file_path || node.id;
        blob =
          lodCache.getBlob(key) ??
          (await boardClient.fetchGroupFileBlob(groupId, node.asset.file_path));
      }
      if (!blob) {
        toast.error(messages.drive_preview_copy_failed_title());
        return;
      }
      await copyImageBlob(blob);
      toast.success(messages.drive_preview_copied_title(), {
        description: messages.drive_preview_copied_description({
          name: node.title || "whiteboard-image",
        }),
        id: "whiteboard-image-copy",
      });
    } catch {
      toast.error(messages.drive_preview_copy_failed_title());
    } finally {
      outputBusyRef.current = false;
      setBusyAction(false);
    }
  }, [boardClient, engine, groupId, lodCache, messages, resolveNodeImageSource]);

  // Download and Send run one at a time: a double click is one action
  const outputBusyRef = useRef(false);
  const handleDownload = useCallback(async () => {
    const selected = engine.getSelectedNodes();
    if (selected.length === 0 || outputBusyRef.current) return;
    outputBusyRef.current = true;
    setBusyAction(true);
    try {
      for (const node of selected) {
        if (node.kind === "video") {
          const out = await resolveVideoOutputFile(node);
          if (!out) continue;
          const ext =
            out.mimeType === "video/quicktime"
              ? "mov"
              : out.mimeType === "video/x-m4v"
                ? "m4v"
                : out.mimeType === "video/webm"
                  ? "webm"
                  : "mp4";
          const fileName = formatWhiteboardDownloadFileName(
            node.title,
            "whiteboard-video",
            ext
          );
          await downloadFile(
            {
              fileName,
              resolve: async () => {
                const blob =
                  lodCache.getBlob(out.filePath) ??
                  (await boardClient.fetchGroupFileBlob(groupId, out.filePath));
                if (!blob) throw new Error("Failed to fetch video file");
                return blob;
              },
            },
            { locale }
          );
          continue;
        }
        if (node.kind === "image" && !isFullCrop(node.crop)) {
          try {
            const decoded = await resolveNodeImageSource(node);
            if (!decoded) {
              toast.error(messages.whiteboard_error_crop());
              continue;
            }
            const exported = await rasterizeCropToPng(decoded, node.crop);
            const fileName = formatWhiteboardDownloadFileName(
              node.title,
              "whiteboard-crop",
              "png"
            );
            await downloadFile(
              {
                fileName,
                resolve: async () => exported.blob,
              },
              { locale }
            );
          } catch {
            toast.error(messages.whiteboard_error_crop());
          }
          continue;
        }
        const key = node.asset.file_path || node.id;
        const ext = imageExtensionFromMime(node.asset.mime_type);
        const fileName = formatWhiteboardDownloadFileName(
          node.title,
          "whiteboard-image",
          ext
        );
        await downloadFile(
          {
            fileName,
            resolve: async () => {
              const blob =
                lodCache.getBlob(key) ??
                (await boardClient.fetchGroupFileBlob(groupId, node.asset.file_path));
              if (!blob) throw new Error("Failed to fetch image file");
              return blob;
            },
          },
          { locale }
        );
      }
    } finally {
      outputBusyRef.current = false;
      setBusyAction(false);
    }
  }, [
    boardClient,
    engine,
    groupId,
    locale,
    lodCache,
    messages,
    resolveNodeImageSource,
    resolveVideoOutputFile,
  ]);

  const handleSendToChat = useCallback(async () => {
    const selected = engine.getSelectedNodes();
    if (selected.length === 0 || !stageSelection || outputBusyRef.current) return;
    outputBusyRef.current = true;
    setBusyAction(true);
    try {
      let stagedCount = 0;
      let failedCount = 0;
      for (const node of selected) {
        let picture:
          | { bytes: Uint8Array; type: "image/png" | "image/jpeg" | "image/webp" }
          | undefined;
        let mediaFile:
          | { bytes: Uint8Array; name: string; size: number; type?: string | undefined }
          | undefined;
        let thumbnail: string | undefined;

        let resolvedFilePath = node.asset.file_path;
        let resolvedDurationMs = node.video?.duration_ms;

        if (node.kind === "video") {
          const out = await resolveVideoOutputFile(node);
          if (!out) {
            failedCount += 1;
            continue;
          }
          resolvedFilePath = out.filePath;
          resolvedDurationMs = out.durationMs;
          const videoBlob =
            lodCache.getBlob(resolvedFilePath) ??
            (await boardClient.fetchGroupFileBlob(groupId, resolvedFilePath));
          if (!videoBlob) {
            failedCount += 1;
            continue;
          }
          const videoBytes = new Uint8Array(await videoBlob.arrayBuffer());
          const videoMime =
            out.mimeType || videoBlob.type || node.asset.mime_type || "video/mp4";
          const videoExt = videoExtensionFromMimeOrPath(videoMime, resolvedFilePath);
          const safeTitle =
            (node.title || "Video")
              .trim()
              .replace(/[\\/:*?"<>|]+/g, "_")
              .replace(/\.[a-z0-9]+$/i, "") || "whiteboard-video";
          mediaFile = {
            bytes: videoBytes,
            name: `${safeTitle}.${videoExt}`,
            size: videoBytes.byteLength,
            type: videoMime,
          };
          const posterPath = node.video?.poster_path;
          if (posterPath) {
            const posterBlob =
              lodCache.getBlob(posterPath) ??
              (await boardClient.fetchGroupFileBlob(groupId, posterPath));
            if (posterBlob) {
              const decodedPoster = await decodeBlobToImage(posterBlob).catch(
                () => null
              );
              if (decodedPoster) {
                thumbnail = createThumbnailDataUrl(decodedPoster, FULL_CROP, 48);
              }
            }
          }
        } else if (!isFullCrop(node.crop)) {
          const decoded = await resolveNodeImageSource(node).catch(() => null);
          if (!decoded) {
            failedCount += 1;
            continue;
          }
          try {
            const exported = await rasterizeCropToPng(decoded, node.crop);
            picture = { bytes: exported.bytes, type: "image/png" };
            thumbnail = createThumbnailDataUrl(decoded, node.crop, 48);
          } catch {
            failedCount += 1;
            continue;
          }
        } else {
          const key = node.asset.file_path || node.id;
          const blob =
            lodCache.getBlob(key) ??
            (await boardClient.fetchGroupFileBlob(groupId, node.asset.file_path));
          if (!blob) {
            failedCount += 1;
            continue;
          }
          const bytes = new Uint8Array(await blob.arrayBuffer());
          const detected = detectImageMimeFromBytes(bytes);
          const mime: "image/png" | "image/jpeg" | "image/webp" =
            detected === "image/jpeg" || detected === "image/webp"
              ? detected
              : detected === "image/png"
                ? "image/png"
                : node.asset.mime_type === "image/jpeg" ||
                    node.asset.mime_type === "image/webp"
                  ? node.asset.mime_type
                  : "image/png";
          picture = { bytes, type: mime };
          const decoded = await resolveNodeImageSource(node).catch(() => null);
          thumbnail = decoded
            ? createThumbnailDataUrl(decoded, node.crop, 48)
            : undefined;
        }

        const ok = stageSelection(conversationId, {
          note: node.title || (node.kind === "video" ? "Video" : "Image"),
          picture,
          mediaFile,
          thumbnail,
          about: {
            kind: "whiteboard",
            boardId,
            boardTitle,
            nodeId: node.id,
            nodeKind: node.kind,
            title: node.title || (node.kind === "video" ? "Video" : "Image"),
            filePath: resolvedFilePath,
            naturalWidth: node.natural_w,
            naturalHeight: node.natural_h,
            crop: { ...node.crop },
            ...(node.kind === "video" && resolvedDurationMs !== undefined
              ? { durationMs: resolvedDurationMs }
              : {}),
          },
        });
        if (ok) stagedCount += 1;
      }

      if (failedCount > 0) {
        toast.error(messages.whiteboard_error_load());
      } else if (stagedCount === 0) {
        toast.warning(messages.chat_attachments_over());
      }
    } finally {
      outputBusyRef.current = false;
      setBusyAction(false);
    }
  }, [
    boardClient,
    boardId,
    boardTitle,
    conversationId,
    engine,
    groupId,
    lodCache,
    messages,
    resolveNodeImageSource,
    resolveVideoOutputFile,
    stageSelection,
  ]);

  const handleCardContextMenuAction = useCallback(
    (action: WhiteboardCardContextMenuAction) => {
      const nowMs = uiClock.now();
      const selected = engine.getSelectedNodes();
      const single = selected.length === 1 ? selected[0] : undefined;

      const reorderMode = reorderActionToMode(action);
      if (reorderMode) {
        if (!effectiveReadOnlyRef.current) {
          engine.reorderNodes(engine.getSelectedIds(), reorderMode, nowMs);
        }
        return;
      }

      switch (action) {
        case "quick_edit":
          setQuickEditRequestToken((t) => t + 1);
          return;
        case "remove_bg":
          void handleEditAction("remove_bg");
          return;
        case "upscale":
          void handleEditAction("upscale");
          return;
        case "split_layers":
          void handleEditAction("split_layers");
          return;
        case "crop":
          engine.enterCropMode();
          return;
        case "reset_crop":
          if (single) {
            engine.updateNode(
              single.id,
              (n) => ({ ...n, crop: { ...FULL_CROP } }),
              nowMs,
              true
            );
          }
          return;
        case "trim":
          if (single && single.kind === "video") {
            setVideoEditorId((cur) => (cur === single.id ? null : single.id));
          }
          return;
        case "reset_trim":
          if (single && single.kind === "video") {
            handleResetVideoTrim(single);
          }
          return;
        case "extract_frame":
          if (single && single.kind === "video") {
            void handleExtractVideoFrame(single);
          }
          return;
        case "send_to_chat":
          void handleSendToChat();
          return;
        case "copy":
          void handleCopySelectedImage();
          return;
        case "download":
          void handleDownload();
          return;
        case "duplicate":
          engine.duplicateSelected(nowMs);
          return;
        case "retry":
          if (single?.pending_task?.status === "failed") {
            void handleEditAction(
              single.pending_task.action,
              single.pending_task.prompt ?? undefined,
              single
            );
          }
          return;
        case "delete":
          if (single?.kind === "video") {
            stopVideoPlayback(single.id);
            setVideoEditorId(null);
          }
          if (single?.pending_task) {
            retrySourceByNodeIdRef.current.delete(single.id);
          }
          engine.deleteSelected(nowMs);
          return;
      }
    },
    [
      engine,
      handleCopySelectedImage,
      handleDownload,
      handleEditAction,
      handleExtractVideoFrame,
      handleResetVideoTrim,
      handleSendToChat,
      stopVideoPlayback,
    ]
  );

  const transcodeAppleImage = useCallback(
    async (
      file: File
    ): Promise<{
      filePath: string;
      mimeType: string;
      naturalW: number;
      naturalH: number;
      blob: Blob | null;
    } | null> => {
      const bytes = new Uint8Array(await file.arrayBuffer());
      const input = {
        bytes,
        name: file.name,
        mediaType: file.type || "image/heic",
      };
      try {
        const localOut =
          transcodeImageOverride !== undefined
            ? transcodeImageOverride
              ? await transcodeImageOverride(input)
              : null
            : boardClient.transcodeImage
              ? await boardClient.transcodeImage(input)
              : null;
        if (localOut) {
          const blob = new Blob([localOut.bytes as Uint8Array<ArrayBuffer>], {
            type: localOut.mediaType || "image/jpeg",
          });
          const name = localOut.name || file.name.replace(/\.[^.]+$/, ".jpg");
          const uploaded = await boardClient.uploadGroupFile(groupId, blob, name);
          const dims = await measureImageBlobDimensions(blob);
          return {
            filePath: uploaded.path,
            mimeType: localOut.mediaType || "image/jpeg",
            naturalW: dims.width,
            naturalH: dims.height,
            blob,
          };
        }
      } catch {
        // Fall through to backend normalizeMedia if available.
      }

      if (boardClient.normalizeMedia) {
        try {
          const normalized = await boardClient.normalizeMedia(
            workspaceId,
            boardId,
            conversationId,
            file,
            file.name
          );
          const blob = await boardClient
            .fetchGroupFileBlob(groupId, normalized.file_path)
            .catch(() => null);
          return {
            filePath: normalized.file_path,
            mimeType: normalized.mime_type || "image/jpeg",
            naturalW: normalized.natural_w,
            naturalH: normalized.natural_h,
            blob,
          };
        } catch {
          // Surface unsupported/normalize error below.
        }
      }

      toast.error(messages.chat_heic_unsupported_browser());
      return null;
    },
    [
      boardClient,
      boardId,
      conversationId,
      groupId,
      messages,
      transcodeImageOverride,
      workspaceId,
    ]
  );

  // Shared drop & clipboard paste ingestion: instant pure Skeleton -> 180ms reveal
  const ingestFilesAtWorld = useCallback(
    async (files: File[], cursorWorld: { x: number; y: number }) => {
      if (
        !boardReadyRef.current ||
        !capabilitiesRef.current.canUploadMedia ||
        files.length === 0
      ) {
        return;
      }

      const validEntries: Array<{
        file: File;
        classification: "image" | "transcode-image" | "video";
      }> = [];
      let unsupportedSeen = false;

      for (const file of files) {
        const classification = classifyWhiteboardFile(file);
        if (classification === "unsupported") {
          unsupportedSeen = true;
          continue;
        }
        validEntries.push({ file, classification });
      }

      if (unsupportedSeen) {
        toast.error(messages.whiteboard_error_unsupported_format());
      }
      if (validEntries.length === 0) return;

      // Pre-measure local image dimensions in parallel (~5ms in-memory) so the
      // optimistic local preview card opens at its exact final aspect ratio
      // without any size jump once the background upload completes.
      const preMeasured = await Promise.all(
        validEntries.map(async (entry) => {
          if (entry.classification !== "image") return null;
          try {
            return await measureImageBlobDimensions(entry.file);
          } catch {
            return null;
          }
        })
      );

      const placeholderSizes = validEntries.map((entry, idx) => {
        if (entry.classification === "video") return { w: 320, h: 180 };
        const dims = preMeasured[idx];
        if (dims && dims.width > 0 && dims.height > 0) {
          return chatMediaCardSize("image", dims.width, dims.height);
        }
        return { w: 280, h: 210 };
      });
      const positions = placeDroppedBatch(
        cursorWorld,
        placeholderSizes,
        engine.getDocument().nodes
      );
      const nowMs = uiClock.now();
      const jobs: Array<{
        file: File;
        classification: "image" | "transcode-image" | "video";
        nodeId: string;
        taskId: string;
        dims: { width: number; height: number } | null;
      }> = [];

      if (!engine.hasCapacityFor(validEntries.length)) {
        toast.error(messages.whiteboard_error_pin());
        return;
      }
      for (let i = 0; i < validEntries.length; i += 1) {
        const entry = validEntries[i]!;
        const pos = positions[i]!;
        const size = placeholderSizes[i]!;
        const dims = preMeasured[i] ?? null;
        seqRef.current += 1;
        const nodeId = createWhiteboardId("n", nowMs, seqRef.current);
        const taskId = `wb-drop-${nowMs.toString(36)}-${String(seqRef.current).padStart(4, "0")}`;
        if (entry.classification === "image") {
          lodCache.registerBlob(nodeId, entry.file);
        }
        jobs.push({
          file: entry.file,
          classification: entry.classification,
          nodeId,
          taskId,
          dims,
        });
        engine.addNode(
          {
            id: nodeId,
            kind: entry.classification === "video" ? "video" : "image",
            title:
              entry.file.name.replace(/\.[^.]+$/, "") ||
              (entry.classification === "video" ? "Video" : "Image"),
            x: pos.x,
            y: pos.y,
            w: size.w,
            h: size.h,
            natural_w: dims?.width ?? size.w,
            natural_h: dims?.height ?? size.h,
            z_index: nextZIndex(engine.getDocument().nodes),
            locked: false,
            asset: { file_path: "", mime_type: entry.file.type || "image/png" },
            crop: { ...FULL_CROP },
            lineage: {
              parent_node_id: null,
              source_task_id: conversationId,
              action: null,
              prompt: null,
            },
            pending_task: {
              task_id: taskId,
              action: "quick_edit",
              status: "running",
              prompt: null,
              error: null,
            },
            updated_at_ms: nowMs,
          },
          nowMs,
          i === validEntries.length - 1
        );
      }

      if (jobs.length > 1) {
        engine.selectNodes(jobs.map((j) => j.nodeId));
      }

      await Promise.all(
        jobs.map(async (job) => {
          const { file, classification, nodeId, taskId, dims: initialDims } = job;
          if (classification === "transcode-image") {
            const transcoded = await transcodeAppleImage(file);
            if (!transcoded) {
              failPlaceholder({
                nodeId,
                taskId,
                error: messages.chat_heic_unsupported_browser(),
              });
              return;
            }
            if (!isStillPending(nodeId, taskId)) return;
            if (transcoded.blob) {
              lodCache.registerBlob(transcoded.filePath, transcoded.blob);
            }
            const scale = Math.min(
              1,
              420 / Math.max(1, transcoded.naturalW, transcoded.naturalH)
            );
            const w = Math.max(80, Math.round(transcoded.naturalW * scale));
            const h = Math.max(80, Math.round(transcoded.naturalH * scale));
            const doneMs = uiClock.now();
            engine.completePlaceholderNode(
              nodeId,
              (n) => ({
                ...n,
                kind: "image",
                w,
                h,
                natural_w: transcoded.naturalW,
                natural_h: transcoded.naturalH,
                asset: {
                  file_path: transcoded.filePath,
                  mime_type: transcoded.mimeType,
                  source_conversation_id: conversationId,
                  source_message_id: null,
                  source_attachment_index: null,
                },
                pending_task: null,
              }),
              [],
              doneMs
            );
            return;
          }

          if (classification === "video") {
            try {
              const uploadFn =
                boardClient.uploadGroupFileStream ?? boardClient.uploadGroupFile;
              const uploaded = await uploadFn(groupId, file, file.name);
              const info = await decodeVideoMetadataAndPoster(file).catch(() => ({
                width: 1280,
                height: 720,
                durationMs: 0,
                posterBlob: null,
              }));
              let posterPath: string | undefined;
              if (info.posterBlob) {
                const posterUp = await boardClient.uploadGroupFile(
                  groupId,
                  info.posterBlob,
                  `${file.name.replace(/\.[^.]+$/, "")}-poster.png`
                );
                posterPath = posterUp.path;
                lodCache.registerBlob(posterPath, info.posterBlob);
              }
              if (!isStillPending(nodeId, taskId)) return;
              const scale = Math.min(1, 480 / Math.max(1, info.width, info.height));
              const w = Math.max(160, Math.round(info.width * scale));
              const h = Math.max(90, Math.round(info.height * scale));
              const doneMs = uiClock.now();
              engine.completePlaceholderNode(
                nodeId,
                (n) => ({
                  ...n,
                  kind: "video",
                  w,
                  h,
                  natural_w: info.width,
                  natural_h: info.height,
                  asset: {
                    file_path: uploaded.path,
                    mime_type: inferVideoMimeType(file.name, file.type),
                    source_conversation_id: conversationId,
                    source_message_id: null,
                    source_attachment_index: null,
                  },
                  video: {
                    duration_ms: info.durationMs,
                    ...(posterPath ? { poster_path: posterPath } : {}),
                    muted: false,
                    playback_rate: 1,
                    loop: true,
                  },
                  pending_task: null,
                }),
                [],
                doneMs
              );
            } catch {
              toast.error(messages.whiteboard_video_error_decode());
              failPlaceholder({
                nodeId,
                taskId,
                error: messages.whiteboard_video_error_decode(),
              });
            }
            return;
          }

          // Standard image:
          // 1. Detect real magic-byte MIME, transcode non-whitelisted formats (BMP/AVIF) to PNG
          // 2. Smart client-side WebP compression for >1.5MB Retina PNGs (>=35% reduction only)
          // 3. Session-scoped SHA-256 content-hash dedup (0ms / 0 bytes on repeat drop/paste)
          // 4. Prefer zero-disk stream PUT (`uploadGroupFileStream`) on workspace scope
          // 5. Preserve any x/y/w/h changes the user made while upload was in flight
          try {
            const rawBytes = new Uint8Array(await file.arrayBuffer());
            const detectedMime = detectImageMimeFromBytes(rawBytes);
            let uploadBlob: Blob = file;
            let actualMime: string = detectedMime ?? (file.type || "image/png");

            const isUnsupportedServerFormat =
              !detectedMime &&
              (/^image\/(bmp|avif)$/i.test(file.type) ||
                /\.(bmp|avif)$/i.test(file.name));
            if (isUnsupportedServerFormat) {
              const decodedImg = await decodeBlobToImage(file);
              if (decodedImg) {
                const exported = await rasterizeCropToPng(decodedImg, FULL_CROP);
                uploadBlob = exported.blob;
                actualMime = "image/png";
              }
            } else if (detectedMime && file.type !== detectedMime) {
              uploadBlob = new Blob([rawBytes], { type: detectedMime });
            }

            if (actualMime === "image/png") {
              const compressed = await maybeCompressRetinaPng(uploadBlob, actualMime);
              uploadBlob = compressed.blob;
              actualMime = compressed.mime;
            }

            const normalizedName = normalizeImageUploadName(file.name, actualMime);
            const uploadBytes =
              uploadBlob === file
                ? rawBytes
                : new Uint8Array(await uploadBlob.arrayBuffer());
            const scopeTag = isGuestSession
              ? "guest"
              : membership
                ? "collaborator"
                : "workspace";
            const contentHash = await sha256Hex(uploadBytes);
            const dedupCacheKey = contentHash
              ? `${groupId}:${scopeTag}:${conversationId}:${contentHash}`
              : null;
            const cachedPath = dedupCacheKey
              ? whiteboardSessionUploadCache.get(dedupCacheKey)
              : undefined;

            let uploaded: { path: string; name: string; size: number };
            if (cachedPath) {
              uploaded = {
                path: cachedPath,
                name: normalizedName,
                size: uploadBlob.size,
              };
            } else {
              const preferStream =
                !isGuestSession &&
                !membership &&
                Boolean(boardClient.uploadGroupFileStream);
              if (preferStream) {
                try {
                  uploaded = await boardClient.uploadGroupFileStream!(
                    groupId,
                    uploadBlob,
                    normalizedName
                  );
                } catch (err) {
                  if (uploadBlob.size <= LARGE_IMAGE_STREAM_THRESHOLD_BYTES) {
                    uploaded = await boardClient.uploadGroupFile(
                      groupId,
                      uploadBlob,
                      normalizedName
                    );
                  } else {
                    throw err;
                  }
                }
              } else {
                const canFallbackStream =
                  !isGuestSession && Boolean(boardClient.uploadGroupFileStream);
                if (
                  canFallbackStream &&
                  uploadBlob.size > LARGE_IMAGE_STREAM_THRESHOLD_BYTES
                ) {
                  uploaded = await boardClient.uploadGroupFileStream!(
                    groupId,
                    uploadBlob,
                    normalizedName
                  );
                } else {
                  try {
                    uploaded = await boardClient.uploadGroupFile(
                      groupId,
                      uploadBlob,
                      normalizedName
                    );
                  } catch (err) {
                    const msg = err instanceof Error ? err.message : String(err);
                    if (canFallbackStream && /\b413\b|too large|payload/i.test(msg)) {
                      uploaded = await boardClient.uploadGroupFileStream!(
                        groupId,
                        uploadBlob,
                        normalizedName
                      );
                    } else {
                      throw err;
                    }
                  }
                }
              }
              if (dedupCacheKey && uploaded.path) {
                whiteboardSessionUploadCache.set(dedupCacheKey, uploaded.path);
              }
            }

            const dims = initialDims ?? (await measureImageBlobDimensions(uploadBlob));
            if (!isStillPending(nodeId, taskId)) return;
            lodCache.registerBlob(uploaded.path, uploadBlob);
            const fallbackSize = chatMediaCardSize("image", dims.width, dims.height);
            const doneMs = uiClock.now();
            engine.completePlaceholderNode(
              nodeId,
              (n) => ({
                ...n,
                kind: "image",
                // Preserve any user drag/resize made while the upload was in flight when
                // initial dimensions were already measured optimistically at t=0.
                w: initialDims ? n.w : fallbackSize.w,
                h: initialDims ? n.h : fallbackSize.h,
                natural_w: dims.width,
                natural_h: dims.height,
                asset: {
                  file_path: uploaded.path,
                  mime_type: actualMime,
                  source_conversation_id: conversationId,
                  source_message_id: null,
                  source_attachment_index: null,
                },
                pending_task: null,
              }),
              [],
              doneMs
            );
          } catch {
            toast.error(messages.whiteboard_error_pin());
            failPlaceholder({
              nodeId,
              taskId,
              error: messages.whiteboard_error_pin(),
            });
          }
        })
      );
    },
    [
      boardClient,
      conversationId,
      engine,
      failPlaceholder,
      groupId,
      isGuestSession,
      isStillPending,
      lodCache,
      membership,
      messages,
      transcodeAppleImage,
    ]
  );

  // Clipboard paste (⌘V / Ctrl+V) drops pasted image/video files at viewport center
  useEffect(() => {
    if (!isActive || !boardReady) return undefined;
    const onPaste = (e: ClipboardEvent) => {
      if (e.defaultPrevented) return;
      if (!capabilitiesRef.current.canUploadMedia) return;
      const panel = panelRef.current;
      if (!panel) return;
      const activeEl = document.activeElement;
      const target = e.target as HTMLElement | null;
      const focusedInPanel = Boolean(activeEl && panel.contains(activeEl));
      let matchesHover = false;
      try {
        matchesHover = panel.matches(":hover");
      } catch {
        matchesHover = false;
      }
      const hoveredInPanel = pointerHoveredRef.current || matchesHover;
      if (!focusedInPanel && !hoveredInPanel) {
        return;
      }
      if (
        !focusedInPanel &&
        hoveredInPanel &&
        activeEl?.closest?.(
          '[data-testid="floating-router-window"], dialog, [role="dialog"], [role="alertdialog"], [aria-modal="true"], [role="menu"], [role="listbox"]'
        )
      ) {
        return;
      }
      if (
        (target instanceof Node &&
          isWithinWhiteboard(target) &&
          isTextControl(target)) ||
        (activeEl instanceof Node &&
          isWithinWhiteboard(activeEl) &&
          isTextControl(activeEl)) ||
        target?.closest?.('[data-whiteboard-quick-edit="true"]') ||
        activeEl?.closest?.('[data-whiteboard-quick-edit="true"]')
      ) {
        return;
      }
      const files: File[] = [...(e.clipboardData?.files ?? [])];
      if (files.length === 0 && e.clipboardData?.items) {
        for (const item of e.clipboardData.items) {
          if (item.kind === "file") {
            const f = item.getAsFile();
            if (f) files.push(f);
          }
        }
      }
      if (files.length === 0) return;
      if (
        !focusedInPanel &&
        !files.every((file) => classifyWhiteboardFile(file) !== "unsupported")
      ) {
        return;
      }
      e.preventDefault();
      if (!focusedInPanel) {
        e.stopPropagation();
        panel.focus({ preventScroll: true });
      }
      const centerWorld = screenToWorld(
        engine.getCamera(),
        viewportSizeRef.current.w * 0.5,
        viewportSizeRef.current.h * 0.5
      );
      void ingestFilesAtWorld(files, centerWorld);
    };
    const onWindowBlur = () => {
      pointerHoveredRef.current = false;
    };
    const onPointerOutside = (ev: PointerEvent) => {
      const panel = panelRef.current;
      if (panel && ev.target instanceof Node && !panel.contains(ev.target)) {
        pointerHoveredRef.current = false;
      }
    };
    window.addEventListener("paste", onPaste, true);
    window.addEventListener("blur", onWindowBlur);
    window.addEventListener("pointerover", onPointerOutside, true);
    window.addEventListener("pointerdown", onPointerOutside, true);
    return () => {
      pointerHoveredRef.current = false;
      window.removeEventListener("paste", onPaste, true);
      window.removeEventListener("blur", onWindowBlur);
      window.removeEventListener("pointerover", onPointerOutside, true);
      window.removeEventListener("pointerdown", onPointerOutside, true);
    };
  }, [boardReady, engine, ingestFilesAtWorld, isActive, isWithinWhiteboard]);

  // Drag-and-drop OS images/videos (incl. Apple HEIC/HEIF/TIFF & MOV/M4V) + in-app chat media
  const handleDragEnter = useCallback((e: DragEvent<HTMLDivElement>) => {
    if (
      !capabilitiesRef.current.canUploadMedia ||
      !hasWhiteboardDropPayload(e.dataTransfer)
    )
      return;
    e.preventDefault();
    dragDepthRef.current += 1;
    setIsDragOver(true);
  }, []);

  const handleDragOver = useCallback((e: DragEvent<HTMLDivElement>) => {
    if (
      !capabilitiesRef.current.canUploadMedia ||
      !hasWhiteboardDropPayload(e.dataTransfer)
    )
      return;
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
  }, []);

  const handleDragLeave = useCallback((e: DragEvent<HTMLDivElement>) => {
    if (
      !capabilitiesRef.current.canUploadMedia ||
      !hasWhiteboardDropPayload(e.dataTransfer)
    )
      return;
    e.preventDefault();
    dragDepthRef.current = Math.max(0, dragDepthRef.current - 1);
    if (dragDepthRef.current === 0) {
      setIsDragOver(false);
    }
  }, []);

  const handleDrop = useCallback(
    async (e: DragEvent<HTMLDivElement>) => {
      e.preventDefault();
      dragDepthRef.current = 0;
      setIsDragOver(false);
      if (!boardReadyRef.current || !capabilitiesRef.current.canUploadMedia) return;

      const rect = containerRef.current?.getBoundingClientRect();
      const screenX = rect ? e.clientX - rect.left : viewportSizeRef.current.w * 0.5;
      const screenY = rect ? e.clientY - rect.top : viewportSizeRef.current.h * 0.5;
      const cursorWorld = screenToWorld(engine.getCamera(), screenX, screenY);

      // 1. In-app chat media drag (`application/x-comma-whiteboard-media`): instant Skeleton -> pin -> 180ms reveal
      const chatMedia = parseDraggedChatMedia(e.dataTransfer);
      if (chatMedia) {
        if (!capabilitiesRef.current.canPinAttachment) return;
        if (!engine.hasCapacityFor(1)) {
          toast.error(messages.whiteboard_error_pin());
          return;
        }
        const initSize =
          chatMedia.kind === "video" ? { w: 320, h: 180 } : { w: 280, h: 210 };
        const [initPos] = placeDroppedBatch(
          cursorWorld,
          [initSize],
          engine.getDocument().nodes
        );
        const startMs = uiClock.now();
        seqRef.current += 1;
        const placeholderId = createWhiteboardId("n", startMs, seqRef.current);
        const taskId = `wb-drop-${startMs.toString(36)}-${String(seqRef.current).padStart(4, "0")}`;
        engine.addNode(
          {
            id: placeholderId,
            kind: chatMedia.kind === "video" ? "video" : "image",
            title:
              chatMedia.fileName.replace(/\.[^.]+$/, "") ||
              (chatMedia.kind === "video" ? "Video" : "Image"),
            x: initPos!.x,
            y: initPos!.y,
            w: initSize.w,
            h: initSize.h,
            natural_w: initSize.w,
            natural_h: initSize.h,
            z_index: nextZIndex(engine.getDocument().nodes),
            locked: false,
            asset: { file_path: "", mime_type: chatMedia.mimeType || "image/png" },
            crop: { ...FULL_CROP },
            lineage: {
              parent_node_id: null,
              source_task_id: conversationId,
              action: null,
              prompt: null,
            },
            pending_task: {
              task_id: taskId,
              action: "quick_edit",
              status: "running",
              prompt: null,
              error: null,
            },
            updated_at_ms: startMs,
          },
          startMs,
          true
        );

        try {
          const pinned = await boardClient.pinMessageAttachment(
            groupId,
            chatMedia.conversationId,
            chatMedia.messageId,
            chatMedia.attachmentIndex
          );
          if (!isStillPending(placeholderId, taskId)) return;
          const nowMs = uiClock.now();
          if (chatMedia.kind === "video") {
            const { w, h } = chatMediaCardSize("video", 1280, 720);
            engine.completePlaceholderNode(
              placeholderId,
              (n) => ({
                ...n,
                kind: "video",
                w,
                h,
                natural_w: 1280,
                natural_h: 720,
                asset: {
                  file_path: pinned.path,
                  mime_type: inferVideoMimeType(chatMedia.fileName, chatMedia.mimeType),
                  source_conversation_id: chatMedia.conversationId,
                  source_message_id: chatMedia.messageId,
                  source_attachment_index: chatMedia.attachmentIndex,
                },
                video: {
                  duration_ms: 0,
                  muted: false,
                  playback_rate: 1,
                  loop: true,
                },
                pending_task: null,
              }),
              [],
              nowMs
            );
            engine.startNodeRevealAnimation(
              placeholderId,
              nowMs,
              isReducedMotionEnabled()
            );
          } else {
            const blob = await boardClient.fetchGroupFileBlob(groupId, pinned.path);
            if (!isStillPending(placeholderId, taskId)) return;
            const dims = blob
              ? await measureImageBlobDimensions(blob)
              : { width: 1024, height: 1024 };
            if (!isStillPending(placeholderId, taskId)) return;
            if (blob) lodCache.registerBlob(pinned.path, blob);
            const scale = Math.min(1, 420 / Math.max(1, dims.width, dims.height));
            const w = Math.max(80, Math.round(dims.width * scale));
            const h = Math.max(80, Math.round(dims.height * scale));
            engine.completePlaceholderNode(
              placeholderId,
              (n) => ({
                ...n,
                kind: "image",
                w,
                h,
                natural_w: dims.width,
                natural_h: dims.height,
                asset: {
                  file_path: pinned.path,
                  mime_type: chatMedia.mimeType || blob?.type || "image/png",
                  source_conversation_id: chatMedia.conversationId,
                  source_message_id: chatMedia.messageId,
                  source_attachment_index: chatMedia.attachmentIndex,
                },
                pending_task: null,
              }),
              [],
              nowMs
            );
            engine.startNodeRevealAnimation(
              placeholderId,
              nowMs,
              isReducedMotionEnabled()
            );
          }
        } catch {
          toast.error(messages.whiteboard_error_pin());
          failPlaceholder({
            nodeId: placeholderId,
            taskId,
            error: messages.whiteboard_error_pin(),
          });
        }
        return;
      }

      // 2. OS file drop (images, Apple HEIC/HEIF/TIFF, MP4/WebM/MOV/M4V)
      const files = [...(e.dataTransfer?.files ?? [])];
      await ingestFilesAtWorld(files, cursorWorld);
    },
    [
      boardClient,
      conversationId,
      engine,
      failPlaceholder,
      groupId,
      ingestFilesAtWorld,
      isStillPending,
      lodCache,
      messages,
    ]
  );

  // Camera controls of the zoom HUD (all go through the analytical spring)
  const handleZoomTo = useCallback(
    (zoom: number) => {
      const c = engine.getCamera();
      const vp = viewportSizeRef.current;
      const z = clampZoom(zoom);
      const centerX = vp.w * 0.5;
      const centerY = vp.h * 0.5;
      const wx = (centerX - c.x) / c.zoom;
      const wy = (centerY - c.y) / c.zoom;
      engine.startCameraSpringTo(
        { x: centerX - wx * z, y: centerY - wy * z, zoom: z },
        uiClock.now()
      );
    },
    [engine]
  );

  const handleFitView = useCallback(() => {
    const nodes = engine.getDocument().nodes;
    if (nodes.length === 0) {
      engine.startCameraSpringTo({ x: 0, y: 0, zoom: 1 }, uiClock.now());
      return;
    }
    let minX = Infinity;
    let minY = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;
    for (const n of nodes) {
      minX = Math.min(minX, n.x);
      minY = Math.min(minY, n.y);
      maxX = Math.max(maxX, n.x + n.w);
      maxY = Math.max(maxY, n.y + n.h);
    }
    const vp = viewportSizeRef.current;
    const fit = computeFitCamera(
      { x: minX, y: minY, w: maxX - minX, h: maxY - minY },
      vp.w,
      vp.h
    );
    engine.startCameraSpringTo(fit, uiClock.now());
  }, [engine]);

  // Item navigation of the dock: reading order, thumbnails from the LOD cache
  const thumbUrlsRef = useRef<Map<string, { blob: Blob; url: string }>>(new Map());
  useEffect(
    () => () => {
      for (const entry of thumbUrlsRef.current.values()) URL.revokeObjectURL(entry.url);
      thumbUrlsRef.current.clear();
    },
    []
  );
  const thumbFor = useCallback(
    (node: WhiteboardNode): string | null => {
      const key =
        (node.kind === "video" && node.video?.poster_path) ||
        node.asset.file_path ||
        node.id;
      const blob = lodCache.getBlob(key);
      if (!blob) return null;
      const cached = thumbUrlsRef.current.get(key);
      if (cached && cached.blob === blob) return cached.url;
      if (cached) URL.revokeObjectURL(cached.url);
      const url = URL.createObjectURL(blob);
      thumbUrlsRef.current.set(key, { blob, url });
      return url;
    },
    [lodCache]
  );
  const navNodesRef = useRef<WhiteboardNode[]>([]);
  const focusNodeAt = useCallback(
    (index: number) => {
      const node = navNodesRef.current[index];
      if (!node) return;
      engine.selectNodes([node.id]);
      const vp = viewportSizeRef.current;
      engine.startCameraSpringTo(
        computeFitCamera(
          { x: node.x, y: node.y, w: node.w, h: node.h },
          vp.w,
          vp.h,
          120,
          1.25
        ),
        uiClock.now()
      );
    },
    [engine]
  );

  const modKey = useMemo(
    () => (detectAppKeybindingPlatform() === "macos" ? "⌘" : "Ctrl"),
    []
  );

  // Derived UI state (only recalculated on discrete committed state changes)
  void uiVersion;
  const selectedNodes = engine.getSelectedNodes();
  const selBounds = engine.getSelectionBounds();
  const cam = engine.getCamera();
  const mode = engine.getMode();
  const cropSession = engine.getCropSession();
  const zoomPercent = Math.round(cam.zoom * 100);
  const canvasSettings = engine.getCanvasSettings();
  const canvasBg = resolveCanvasBackground(canvasSettings.background, theme);
  const singleSelected = selectedNodes.length === 1 ? selectedNodes[0] : undefined;
  const singleSelectedVideo =
    singleSelected?.kind === "video" && singleSelected.pending_task === null
      ? singleSelected
      : undefined;
  const singleSelectedVideoId = singleSelectedVideo?.id ?? null;
  const selVideoMeta = singleSelectedVideo?.video;
  const selRange = effectiveVideoRange(selVideoMeta);
  const selMuted = Boolean(selVideoMeta?.muted);
  const selRate = selVideoMeta?.playback_rate ?? 1;
  // The selected video's node is the only source of its mute, speed and range:
  // after any change (a click, Undo/Redo, a split, a reset) the player follows it
  // and the playhead is kept inside the range
  const syncedVideoIdRef = useRef<string | null>(null);
  useEffect(() => {
    const sameVideo = syncedVideoIdRef.current === singleSelectedVideoId;
    syncedVideoIdRef.current = singleSelectedVideoId;
    if (!singleSelectedVideoId) return;
    const el = videoElsRef.current.get(singleSelectedVideoId)?.video;
    if (el) {
      el.muted = selMuted;
      el.playbackRate = selRate;
    }
    const curMs = el
      ? Math.round(el.currentTime * 1000)
      : sameVideo
        ? videoTimeMsRef.current
        : selRange.startMs;
    const clamped = Math.max(selRange.startMs, Math.min(selRange.endMs, curMs));
    if (el && clamped !== curMs) seekVideoCoalesced(el, clamped);
    setVideoTimeMs(clamped);
    renderer.requestDraw();
  }, [
    renderer,
    selMuted,
    selRange.endMs,
    selRange.startMs,
    selRate,
    singleSelectedVideoId,
  ]);
  // Only the selected video plays: selecting anything else pauses it
  useEffect(() => {
    const playing = playingVideoIdRef.current;
    if (playing && playing !== singleSelectedVideoId) stopVideoPlayback(playing);
  }, [singleSelectedVideoId, stopVideoPlayback]);
  // An open editor shows the selected video in the same render the selection
  // changes, so switching videos never reads as a close and a reopen
  const cardPlayerNode = cardPlayerId
    ? docSnapshot.nodes.find((n) => n.id === cardPlayerId && n.kind === "video")
    : undefined;
  const editorNode =
    videoEditorId && singleSelectedVideo ? singleSelectedVideo : undefined;
  // Entering the editor frames its video above the bar; leaving restores the
  // view unless the user moved the camera, or a split or delete reframed it
  const editorNodeId = editorNode?.id ?? null;
  useEffect(() => {
    const session = editorCameraRef.current;
    const prevId = session.shownId;
    if (prevId === editorNodeId) return;
    session.shownId = editorNodeId;
    const reducedMotion = isReducedMotionEnabled();
    const nowMs = uiClock.now();
    if (!editorNodeId) {
      const { before, focus, reframed } = session;
      const stillThere = engine.getDocument().nodes.some((n) => n.id === prevId);
      if (
        before &&
        focus &&
        !reframed &&
        stillThere &&
        engine.isCameraHeadingTo(focus)
      ) {
        engine.glideCameraTo(before, nowMs, reducedMotion);
      }
      editorCameraRef.current = {
        shownId: null,
        before: null,
        focus: null,
        reframed: false,
        skipFocusId: null,
      };
      return;
    }
    if (!prevId) {
      session.before = engine.getCamera();
      session.reframed = false;
    } else if (session.focus && !engine.isCameraHeadingTo(session.focus)) {
      // The user moved the camera while editing the previous video
      session.reframed = true;
    }
    if (session.skipFocusId === editorNodeId) {
      session.skipFocusId = null;
      session.focus = null;
      return;
    }
    const node = engine.getDocument().nodes.find((n) => n.id === editorNodeId);
    const vp = viewportSizeRef.current;
    const target = node
      ? computeVideoEditorFocusCamera(node, vp.w, vp.h, editorBarHeightPx())
      : null;
    session.focus = target;
    if (target) engine.glideCameraTo(target, nowMs, reducedMotion);
  }, [editorBarHeightPx, editorNodeId, engine]);
  // The editor follows the selected video; any other selection closes it
  useEffect(() => {
    if (videoEditorId && singleSelectedVideoId !== videoEditorId) {
      setVideoEditorId(singleSelectedVideoId);
    }
  }, [singleSelectedVideoId, videoEditorId]);
  // Keep the failed toast positioned 12px above VideoEditorBar when it is open.
  useEffect(() => {
    if (!editorNodeId) return;
    setEditorBarBottomClearPx(editorBarHeightPx() + 24);
  }, [editorBarHeightPx, editorNodeId, viewportSize.w]);

  // Track live generation failures (running -> failed, or newly inserted failed)
  // while keeping cold-loaded historical failed cards silent until clicked.
  useEffect(() => {
    if (knownBoardKeyRef.current !== boardKey || !boardReady) {
      knownBoardKeyRef.current = boardKey;
      knownNodeStatusRef.current = new Map();
      seededRef.current = false;
      setLiveFailedIds([]);
      setDismissedSelectionKey("");
      return;
    }

    const nextStatuses = new Map<string, "running" | "failed" | "ready">();
    for (const node of docSnapshot.nodes) {
      nextStatuses.set(
        node.id,
        node.pending_task?.status === "running"
          ? "running"
          : node.pending_task?.status === "failed"
            ? "failed"
            : "ready"
      );
    }

    if (!seededRef.current) {
      knownNodeStatusRef.current = nextStatuses;
      seededRef.current = true;
      setLiveFailedIds([]);
      setDismissedSelectionKey("");
      return;
    }

    const prevStatuses = knownNodeStatusRef.current;
    const newlyFailed: string[] = [];
    for (const node of docSnapshot.nodes) {
      const nextStatus = nextStatuses.get(node.id)!;
      const prevStatus = prevStatuses.get(node.id);
      if (
        nextStatus === "failed" &&
        (prevStatus === "running" || prevStatus === undefined)
      ) {
        newlyFailed.push(node.id);
      }
    }
    knownNodeStatusRef.current = nextStatuses;

    if (newlyFailed.length > 0) {
      setDismissedSelectionKey("");
    }

    setLiveFailedIds((prev) => {
      const pruned = prev.filter((id) => nextStatuses.get(id) === "failed");
      if (newlyFailed.length === 0) {
        return pruned.length === prev.length ? prev : pruned;
      }
      const merged = [...pruned];
      for (const id of newlyFailed) {
        if (!merged.includes(id)) merged.push(id);
      }
      return merged;
    });
  }, [boardKey, boardReady, docSnapshot.nodes, uiVersion]);

  const selectedFailedIds = selectedNodes
    .filter((n) => n.pending_task?.status === "failed")
    .map((n) => n.id);
  const selectedFailedKey = selectedFailedIds.join(",");
  useEffect(() => {
    if (dismissedSelectionKey && selectedFailedKey !== dismissedSelectionKey) {
      setDismissedSelectionKey("");
    }
  }, [dismissedSelectionKey, selectedFailedKey]);

  const failedToastTargetIds = resolveFailedToastTargets({
    readOnly: effectiveReadOnly,
    cropActive: cropSession !== null,
    selectedFailedIds,
    liveFailedIds,
    dismissedSelectionKey,
  });
  const failedToastNodes = failedToastTargetIds
    .map((id) => docSnapshot.nodes.find((n) => n.id === id))
    .filter(
      (n): n is WhiteboardNode => n !== undefined && n.pending_task?.status === "failed"
    );
  const failedToastCanRetry =
    capabilities.canRunAiOps &&
    failedToastNodes.some((node) =>
      canRetryFailedNode(node, docSnapshot.nodes, retrySourceByNodeIdRef.current)
    );
  const failedToastLabel =
    failedToastNodes.length > 1
      ? `${messages.whiteboard_status_failed()} (${failedToastNodes.length})`
      : failedToastNodes[0]?.pending_task?.error || messages.whiteboard_status_failed();
  const navNodes = orderNodesForNavigation(docSnapshot.nodes);
  navNodesRef.current = navNodes;
  const navItems: ScrubberItem[] = navNodes.map((node) => ({
    id: node.id,
    title: node.title || boardTitle,
    thumb: () => thumbFor(node),
  }));
  const focusedNavIndex = singleSelected
    ? navNodes.findIndex((n) => n.id === singleSelected.id)
    : -1;
  const showHistoryInDock = viewportSize.w >= 560;
  const gridLabel = canvasSettings.show_grid
    ? messages.whiteboard_grid_hide()
    : messages.whiteboard_grid_show();

  const hasReadySelection = selectedNodes.some((n) => n.pending_task === null);
  const toolbarAnchor: FloatingToolbarAnchor | null =
    boardReady && mode === "idle" && hasReadySelection && selBounds
      ? {
          x: selBounds.x * cam.zoom + cam.x,
          y: selBounds.y * cam.zoom + cam.y,
          w: selBounds.w * cam.zoom,
          h: selBounds.h * cam.zoom,
          viewportW: viewportSize.w,
          viewportH: viewportSize.h,
        }
      : null;

  const hasToolbar = Boolean(toolbarAnchor);
  // Reclaim panel focus when an internal toolbar/editor button becomes disabled or unmounts
  useEffect(() => {
    if (!isActive || !boardReady || !hadPanelFocusRef.current) return;
    const activeEl = document.activeElement;
    if (
      !activeEl ||
      activeEl === document.body ||
      activeEl === document.documentElement
    ) {
      panelRef.current?.focus({ preventScroll: true });
    }
  }, [
    boardReady,
    busyAction,
    cardMenuState.isOpen,
    cropSession,
    editorNode,
    hasToolbar,
    isActive,
    isExportingVideo,
    selectedNodes.length,
  ]);

  const runningNodes = docSnapshot.nodes.filter(
    (n) => n.pending_task?.status === "running"
  );
  const runningStatusLabel = (action: WhiteboardEditAction) => {
    switch (action) {
      case "remove_bg":
        return messages.whiteboard_status_removing_bg();
      case "upscale":
        return messages.whiteboard_status_upscaling();
      case "split_layers":
        return messages.whiteboard_status_splitting_layers();
      default:
        return messages.whiteboard_status_generating();
    }
  };

  return (
    <div
      ref={panelRef}
      tabIndex={-1}
      className="relative size-full min-h-0 min-w-0 overflow-hidden text-primary select-none outline-none"
      style={{ backgroundColor: canvasBg }}
      data-testid="whiteboard-panel"
      data-board-ready={boardReady ? "true" : undefined}
      data-canvas-background={canvasBg}
      onPointerEnter={() => {
        pointerHoveredRef.current = true;
      }}
      onPointerLeave={() => {
        pointerHoveredRef.current = false;
      }}
      onFocus={() => {
        hadPanelFocusRef.current = true;
      }}
      onBlur={(e) => {
        const next = e.relatedTarget;
        if (next instanceof Node && isWithinWhiteboard(next)) {
          return;
        }
        if (next instanceof Node) {
          hadPanelFocusRef.current = false;
          engine.handleWindowBlur();
          syncCanvasCursor();
          return;
        }
        if (hadPanelFocusRef.current) {
          queueMicrotask(() => {
            if (!hadPanelFocusRef.current) return;
            const cur = document.activeElement;
            if (!cur || cur === document.body || cur === document.documentElement) {
              panelRef.current?.focus({ preventScroll: true });
            }
          });
        } else {
          engine.handleWindowBlur();
          syncCanvasCursor();
        }
      }}
      onDragEnter={handleDragEnter}
      onDragOver={handleDragOver}
      onDragLeave={handleDragLeave}
      onDrop={(e) => void handleDrop(e)}
    >
      {/* Full-bleed canvas viewport */}
      <div ref={containerRef} className="absolute inset-0 overflow-hidden">
        <canvas
          ref={canvasRef}
          className="block size-full touch-none"
          data-testid="whiteboard-canvas"
          onContextMenu={(e) => {
            e.preventDefault();
            e.stopPropagation();
            if (!boardReadyRef.current) return;
            focusPanel();
            const rect = e.currentTarget.getBoundingClientRect();
            const sx = e.clientX - rect.left;
            const sy = e.clientY - rect.top;
            const hit = engine.hitTestNodeAtScreen(sx, sy);
            if (!hit) {
              cardMenuState.handleOpenChange(false);
              return;
            }
            if (!engine.getSelectedIds().includes(hit.id)) {
              engine.selectNodes([hit.id]);
            }
            cardMenuTriggerRef.current = e.currentTarget;
            cardMenuState.openAtPointer(
              e.currentTarget,
              e.clientX,
              e.clientY,
              e.currentTarget
            );
          }}
          onPointerDown={(e) => {
            if (!boardReadyRef.current) return;
            focusPanel();
            if (e.button === 0 || e.button === 1) {
              cardMenuState.handleOpenChange(false);
            }
            try {
              e.currentTarget.setPointerCapture(e.pointerId);
            } catch {
              // Synthetic or detached pointer events may not support capture
            }
            const rect = e.currentTarget.getBoundingClientRect();
            const sx = e.clientX - rect.left;
            const sy = e.clientY - rect.top;
            lastPointerPosRef.current = { x: sx, y: sy };
            engine.handlePointerDown(sx, sy, {
              button: e.button,
              shiftKey: e.shiftKey,
              altKey: e.altKey,
              metaOrCtrlKey: e.metaKey || e.ctrlKey,
              nowMs: uiClock.now(),
              readOnly: effectiveReadOnlyRef.current,
            });
            syncCanvasCursor(sx, sy);
            if (
              !effectiveReadOnlyRef.current &&
              (engine.getMode() === "drag" || engine.getMode() === "resize")
            ) {
              collabRef.current?.setLocalDraggingNodes(engine.getSelectedIds());
            }
          }}
          onPointerMove={(e) => {
            if (!boardReadyRef.current) return;
            const rect = e.currentTarget.getBoundingClientRect();
            const sx = e.clientX - rect.left;
            const sy = e.clientY - rect.top;
            lastPointerPosRef.current = { x: sx, y: sy };
            engine.handlePointerMove(sx, sy, {
              shiftKey: e.shiftKey,
              altKey: e.altKey,
              metaOrCtrlKey: e.metaKey || e.ctrlKey,
              nowMs: uiClock.now(),
              readOnly: effectiveReadOnlyRef.current,
            });
            syncCanvasCursor(sx, sy);
            const collab = collabRef.current;
            if (collab) {
              const liveMode = engine.getMode();
              if (liveMode === "drag" || liveMode === "resize") {
                const active = engine.getActiveSelectionNodes();
                if (active.length > 0) {
                  collab.sendLiveOps(
                    active.map((n) => ({
                      id: n.id,
                      x: n.x,
                      y: n.y,
                      w: n.w,
                      h: n.h,
                    }))
                  );
                }
              }
            }
          }}
          onPointerUp={(e) => {
            try {
              if (e.currentTarget.hasPointerCapture(e.pointerId)) {
                e.currentTarget.releasePointerCapture(e.pointerId);
              }
            } catch {
              // Ignore release errors on synthetic pointers
            }
            engine.handlePointerUp(uiClock.now());
            const rect = e.currentTarget.getBoundingClientRect();
            const sx = e.clientX - rect.left;
            const sy = e.clientY - rect.top;
            lastPointerPosRef.current = { x: sx, y: sy };
            syncCanvasCursor(sx, sy);
            collabRef.current?.setLocalDraggingNodes([]);
            collabRef.current?.sendLiveOps([]);
          }}
          onDoubleClick={() => {
            if (effectiveReadOnlyRef.current) return;
            // Double-click a video opens its editor (like double-clicking an image to crop)
            const sel = engine.getSelectedNodes();
            const node = sel.length === 1 ? sel[0] : undefined;
            if (node?.kind === "video" && node.pending_task === null) {
              setVideoEditorId(node.id);
            }
          }}
          onPointerCancel={(e) => {
            try {
              if (e.currentTarget.hasPointerCapture(e.pointerId)) {
                e.currentTarget.releasePointerCapture(e.pointerId);
              }
            } catch {
              // Ignore release errors on synthetic pointers
            }
            engine.handlePointerCancel();
            syncCanvasCursor();
          }}
          onPointerLeave={(e) => {
            // Onto the card's player still hovers the card
            const to = e.relatedTarget;
            if (to instanceof Node && cardPlayerOuterRef.current?.contains(to)) return;
            lastPointerPosRef.current = null;
            engine.clearHover();
            if (canvasRef.current) canvasRef.current.style.cursor = "default";
          }}
        />
      </div>

      {/* Hover player of a video card, placed on the card by the overlay sync */}
      <div
        ref={cardPlayerOuterRef}
        className="pointer-events-none absolute overflow-hidden"
        style={{ left: 0, top: 0, visibility: "hidden" }}
        onPointerLeave={(e) => {
          const to = e.relatedTarget;
          if (cardScrubIdRef.current) return;
          if (to instanceof Node && canvasRef.current?.contains(to)) return;
          engine.clearHover();
        }}
      >
        {cardPlayerNode ? (
          <VideoCardPlayer
            key={cardPlayerNode.id}
            handleRef={cardPlayerRef}
            startMs={effectiveVideoRange(cardPlayerNode.video).startMs}
            endMs={effectiveVideoRange(cardPlayerNode.video).endMs}
            currentTimeMs={
              cardPlayerNode.id === singleSelectedVideoId
                ? videoTimeMs
                : Math.round(
                    (videoElsRef.current.get(cardPlayerNode.id)?.video.currentTime ??
                      0) * 1000
                  )
            }
            isPlaying={playingVideoId === cardPlayerNode.id}
            muted={Boolean(cardPlayerNode.video?.muted)}
            onActivate={() => {
              focusPanel();
              if (singleSelectedVideoId !== cardPlayerNode.id) {
                engine.selectNodes([cardPlayerNode.id]);
              }
            }}
            onTogglePlay={() => void handleToggleVideoPlay(cardPlayerNode)}
            onToggleMute={() => handleToggleVideoMute(cardPlayerNode)}
            onSeek={(ms) => handleSeekVideoLive(cardPlayerNode, ms)}
            onSeekEnd={(ms) => void handleScrubVideo(cardPlayerNode, ms)}
            onScrubbingChange={(scrubbing) => {
              cardScrubIdRef.current = scrubbing ? cardPlayerNode.id : null;
              syncOverlaysToEngine(engine);
            }}
          />
        ) : null}
      </div>

      {/* Visually hidden status announcements for pure skeleton cards (no visible pill/text) */}
      {runningNodes.map((node) => (
        <output
          key={`status-${node.id}`}
          aria-label={runningStatusLabel(node.pending_task!.action)}
          data-testid={`whiteboard-skeleton-status-${node.id}`}
          className="sr-only"
        />
      ))}

      {/* Imperative 240Hz Multi-AI Cursors, Provenance Lines & Concurrent Drag Ghosts */}
      <WhiteboardCollabLayer
        controller={collabController}
        handleRef={collabLayerRef}
        loadAvatarBlob={loadCollabAvatarBlob}
      />

      {/* Connection status pill (top center, shown only on reconnecting / read-only) */}
      <BoardBreadcrumb
        connectionState={effectiveReadOnly ? "readonly_ended" : collabState}
      />

      {/* Read-only load error (never overwrites remote board on 5xx/timeout) */}
      {loadError ? (
        <div
          className={cx(
            "pointer-events-auto absolute top-3 left-1/2 z-30 flex h-9 max-w-[calc(100%-24px)] -translate-x-1/2 items-center gap-md rounded-xl ps-md pe-xxs",
            whiteboardFloatingSurfaceClasses,
            whiteboardRaisedShadowClasses
          )}
          role="alert"
          data-testid="whiteboard-load-error"
        >
          <span aria-hidden className="size-1.5 shrink-0 rounded-full bg-error-solid" />
          <span className="truncate text-sm text-primary">
            {messages.whiteboard_error_load()}
          </span>
          <Button
            hierarchy="secondary-gray"
            size="medium"
            className="rounded-lg"
            iconLeading={<ArrowsRepeatIcon />}
            data-testid="whiteboard-load-retry"
            onPress={() => setLoadAttempt((n) => n + 1)}
          >
            {messages.whiteboard_retry()}
          </Button>
        </div>
      ) : null}

      {/* Drop-zone overlay while dragging files or chat media over the canvas */}
      {isDragOver ? (
        <div
          className="pointer-events-none absolute inset-3 z-40 flex items-center justify-center rounded-2xl border-[1.5px] border-dashed border-[#0D99FF] bg-[#0D99FF]/[0.06]"
          data-testid="whiteboard-drop-overlay"
        >
          <div
            className={cx(
              "rounded-full px-lg py-sm text-sm font-medium text-primary",
              whiteboardFloatingSurfaceClasses,
              whiteboardRaisedShadowClasses
            )}
          >
            {messages.whiteboard_drop_hint()}
          </div>
        </div>
      ) : null}

      {/* Floating selection toolbar (dedicated video toolbar for single video node) */}
      {!effectiveReadOnly && toolbarAnchor && singleSelectedVideo ? (
        <VideoToolbar
          portalScopeId={portalScopeId}
          outerRef={toolbarOuterRef}
          anchor={toolbarAnchor}
          isPlaying={playingVideoId === singleSelectedVideo.id}
          isEditorOpen={editorNode !== undefined}
          isTrimmed={isVideoTrimmed(singleSelectedVideo.video)}
          hideAiActions={!capabilities.canRunAiOps}
          canExtractFrame={capabilities.canUploadMedia}
          canSendToChat={capabilities.canSendToChat}
          canEditVideo={capabilities.canExportVideo}
          isBusy={busyAction}
          isExporting={isExportingVideo}
          onBarWidthChange={(w) => {
            toolbarWidthRef.current = w;
          }}
          onTogglePlay={() => void handleToggleVideoPlay(singleSelectedVideo)}
          onToggleEditor={() =>
            setVideoEditorId((cur) => (cur ? null : singleSelectedVideo.id))
          }
          onExtractFrame={() => void handleExtractVideoFrame(singleSelectedVideo)}
          onQuickEditClose={focusPanel}
          onQuickEdit={(prompt) => void handleEditAction("quick_edit", prompt)}
          onDownload={() => void handleDownload()}
          onSendToChat={() => void handleSendToChat()}
          onDuplicate={() => engine.duplicateSelected(uiClock.now())}
          onResetTrim={() => handleResetVideoTrim(singleSelectedVideo)}
          onDelete={() => {
            stopVideoPlayback(singleSelectedVideo.id);
            setVideoEditorId(null);
            engine.deleteSelected(uiClock.now());
          }}
        />
      ) : !effectiveReadOnly && toolbarAnchor ? (
        <FloatingToolbar
          portalScopeId={portalScopeId}
          outerRef={toolbarOuterRef}
          anchor={toolbarAnchor}
          selectedCount={selectedNodes.length}
          canCrop={singleSelected !== undefined && singleSelected.pending_task === null}
          canResetCrop={
            singleSelected !== undefined &&
            singleSelected.pending_task === null &&
            !isFullCrop(singleSelected.crop)
          }
          hideAiActions={!capabilities.canRunAiOps}
          canSendToChat={capabilities.canSendToChat}
          isBusy={busyAction}
          quickEditRequestToken={quickEditRequestToken}
          onQuickEditClose={focusPanel}
          onBarWidthChange={(w) => {
            toolbarWidthRef.current = w;
          }}
          onEditAction={(action, prompt) => void handleEditAction(action, prompt)}
          onStartCrop={() => engine.enterCropMode()}
          onResetCrop={() => {
            if (!singleSelected) return;
            engine.updateNode(
              singleSelected.id,
              (n) => ({ ...n, crop: { ...FULL_CROP } }),
              uiClock.now(),
              true
            );
          }}
          onDuplicate={() => engine.duplicateSelected(uiClock.now())}
          onDelete={() => engine.deleteSelected(uiClock.now())}
          onDownload={() => void handleDownload()}
          onSendToChat={() => void handleSendToChat()}
        />
      ) : null}

      {/* Figma-aligned canvas card right-click context menu */}
      <WhiteboardCardContextMenu
        portalScopeId={portalScopeId}
        triggerRef={cardMenuTriggerRef}
        isOpen={cardMenuState.isOpen}
        onOpenChange={(open) => {
          cardMenuState.handleOpenChange(open);
          if (!open && hadPanelFocusRef.current) {
            focusPanel();
            queueMicrotask(() => {
              if (!hadPanelFocusRef.current) return;
              const cur = document.activeElement;
              if (!cur || cur === document.body || cur === document.documentElement) {
                focusPanel();
              }
            });
          }
        }}
        pointerOffsets={cardMenuState.pointerOffsets}
        selectedNodes={selectedNodes}
        capabilities={capabilities}
        canReorder={{
          front: engine.canReorderNodes(engine.getSelectedIds(), "front"),
          forward: engine.canReorderNodes(engine.getSelectedIds(), "forward"),
          backward: engine.canReorderNodes(engine.getSelectedIds(), "backward"),
          back: engine.canReorderNodes(engine.getSelectedIds(), "back"),
        }}
        canRetryFailed={
          capabilities.canRunAiOps &&
          Boolean(
            singleSelected &&
            canRetryFailedNode(
              singleSelected,
              docSnapshot.nodes,
              retrySourceByNodeIdRef.current
            )
          )
        }
        isBusy={busyAction}
        onAction={handleCardContextMenuAction}
      />

      {/* Bottom Video Editor Bar: takes the Canvas Dock's place while open */}
      {editorNode ? (
        <VideoEditorBar
          portalScopeId={portalScopeId}
          handleRef={videoEditorBarRef}
          title={editorNode.title || "Video"}
          barWidth={videoEditorBarWidth(viewportSize.w)}
          durationMs={editorNode.video?.duration_ms ?? 0}
          startMs={effectiveVideoRange(editorNode.video).startMs}
          endMs={effectiveVideoRange(editorNode.video).endMs}
          currentTimeMs={videoTimeMs}
          isPlaying={playingVideoId === editorNode.id}
          muted={Boolean(editorNode.video?.muted)}
          loop={editorNode.video?.loop !== false}
          playbackRate={editorNode.video?.playback_rate ?? 1}
          canUndo={engine.canUndo()}
          canRedo={engine.canRedo()}
          canSplit={canSplitVideoAt(editorNode.video, videoTimeMs)}
          canEditVideo={capabilities.canExportVideo}
          isTrimmed={isVideoTrimmed(editorNode.video)}
          isBusy={busyAction}
          filmstripFrames={filmstripFrames}
          posterUrl={thumbFor(editorNode)}
          onTogglePlay={() => void handleToggleVideoPlay(editorNode)}
          onSeek={(ms) => handleSeekVideoLive(editorNode, ms)}
          onSeekEnd={(ms) => setVideoTimeMs(ms)}
          onTrimDragStart={() => stopVideoPlayback(editorNode.id)}
          onCommitTrim={(s, e) => handleCommitVideoTrim(editorNode, s, e)}
          onSplit={() => void handleSplitVideo(editorNode)}
          onResetTrim={() => handleResetVideoTrim(editorNode)}
          onUndo={() => engine.undo(uiClock.now())}
          onRedo={() => engine.redo(uiClock.now())}
          onSetSpeed={(rate) => handleSetVideoSpeed(editorNode, rate)}
          onToggleLoop={() => handleToggleVideoLoop(editorNode)}
          onToggleMute={() => handleToggleVideoMute(editorNode)}
          onClose={() => {
            setVideoEditorId(null);
            focusPanel();
          }}
        />
      ) : null}

      {/* Whiteboard failed generation toast (centered above CanvasDock / VideoEditorBar) */}
      {failedToastNodes.length > 0 ? (
        <WhiteboardFailedToast
          label={failedToastLabel}
          canRetry={failedToastCanRetry}
          bottomPx={editorNode ? editorBarBottomClearPx : FAILED_TOAST_DOCK_BOTTOM_PX}
          onRetry={() => {
            if (!capabilitiesRef.current.canRunAiOps) return;
            const retryable = failedToastNodes.filter((node) =>
              canRetryFailedNode(
                node,
                docSnapshot.nodes,
                retrySourceByNodeIdRef.current
              )
            );
            if (retryable.length === 0) return;
            const retryIds = new Set(retryable.map((n) => n.id));
            setLiveFailedIds((prev) => prev.filter((id) => !retryIds.has(id)));
            for (const node of retryable) {
              void handleEditAction(
                node.pending_task!.action,
                node.pending_task!.prompt ?? undefined,
                node
              );
            }
          }}
          onDismiss={() => {
            setLiveFailedIds([]);
            if (selectedFailedKey) {
              setDismissedSelectionKey(selectedFailedKey);
            }
          }}
        />
      ) : null}

      {/* Crop mode confirm / cancel */}
      {cropSession ? (
        <div
          className={cx(
            "pointer-events-auto absolute bottom-[66px] left-1/2 z-30 flex h-9 -translate-x-1/2 items-center gap-xxs rounded-xl p-xxs",
            whiteboardFloatingSurfaceClasses,
            whiteboardRaisedShadowClasses
          )}
          data-testid="whiteboard-crop-bar"
          onPointerDown={(e) => e.stopPropagation()}
        >
          <Button
            hierarchy="tertiary-gray"
            size="normal"
            className="rounded-lg"
            data-testid="whiteboard-crop-cancel"
            onPress={() => {
              engine.cancelCrop();
              focusPanel();
            }}
          >
            {messages.whiteboard_crop_cancel()}
          </Button>
          <Button
            hierarchy="primary-gray"
            size="normal"
            className="rounded-lg"
            data-testid="whiteboard-crop-confirm"
            onPress={() => {
              engine.commitCrop(uiClock.now());
              focusPanel();
            }}
          >
            {messages.whiteboard_crop_apply()}
          </Button>
        </div>
      ) : null}

      {/* Canvas dock (bottom center): items, fit, history, grid, background, zoom */}
      {editorNode ? null : (
        <CanvasDock>
          {navItems.length > 0 ? (
            <CanvasDockNavigator
              items={navItems}
              focusedIndex={focusedNavIndex}
              label={boardTitle}
              onFocusIndex={focusNodeAt}
            />
          ) : null}
          <HudIconButton
            label={messages.whiteboard_fit_view()}
            icon={<FullScreenIcon />}
            testId="whiteboard-fit-view"
            onPress={handleFitView}
          />
          <HudDivider />
          {showHistoryInDock && !effectiveReadOnly ? (
            <>
              <HudIconButton
                label={messages.whiteboard_undo()}
                icon={<ArrowUndoIcon />}
                shortcut={[modKey, "Z"]}
                isDisabled={!engine.canUndo()}
                testId="whiteboard-undo"
                onPress={() => engine.undo(uiClock.now())}
              />
              <HudIconButton
                label={messages.whiteboard_redo()}
                icon={<ArrowRedoIcon />}
                shortcut={[modKey, "⇧", "Z"]}
                isDisabled={!engine.canRedo()}
                testId="whiteboard-redo"
                onPress={() => engine.redo(uiClock.now())}
              />
            </>
          ) : null}
          {!effectiveReadOnly ? (
            <>
              <HudIconButton
                label={gridLabel}
                icon={<DotGridIcon />}
                shortcut="G"
                active={canvasSettings.show_grid}
                testId="whiteboard-grid-toggle"
                onPress={() =>
                  engine.setShowGrid(!canvasSettings.show_grid, uiClock.now())
                }
              />
              <CanvasBackgroundPicker
                portalScopeId={portalScopeId}
                background={canvasSettings.background}
                theme={theme}
                onChange={(bg) => engine.setCanvasBackground(bg, uiClock.now())}
                onPreview={(bg) => engine.previewCanvasBackground(bg)}
              />
            </>
          ) : null}
          <HudDivider />
          <ZoomMenuButton
            portalScopeId={portalScopeId}
            zoomPercent={zoomPercent}
            labelRef={zoomLabelRef}
            onZoomIn={() => handleZoomTo(nextZoomStop(engine.getCamera().zoom, 1))}
            onZoomOut={() => handleZoomTo(nextZoomStop(engine.getCamera().zoom, -1))}
            onZoomReset={() => handleZoomTo(1)}
            onFit={handleFitView}
          />
        </CanvasDock>
      )}
      {videoStreamRequests.map((req) => (
        <WhiteboardVideoStreamSubscriber
          key={req.requestId}
          requestId={req.requestId}
          ownerId={req.ownerId}
          source={req.source}
          mimeType={req.mimeType}
          onStatus={handleVideoStreamStatus}
        />
      ))}
    </div>
  );
}
