/**
 * Imperative 240Hz Multi-AI Cursors & Provenance Overlay for the Comma Whiteboard (v3).
 *
 * 100x Performance Mandate:
 * - AI cursor transforms (`translate3d`), SVG progress ring (`stroke-dasharray` + `rotate`),
 *   provenance rounded-elbow dashed lines, and concurrent drag dashed ghosts are mutated
 *   directly on pooled DOM refs inside the canvas rAF tick (`syncFrame`).
 * - ZERO React re-renders per frame (`laid == 0`, `idle_2s == 0`).
 * - Strictly 1:1 with `whiteboard-ai-native-contract.md` (v3) & Opus 5.6 spec.
 */

import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { memo, useEffect, useImperativeHandle, useRef, type RefObject } from "react";
import { worldToScreen } from "./engine/camera";
import {
  FIGMA_CURSOR_ARROW_PATH,
  type AiCursorRenderSnapshot,
  type RemoteDragGhost,
  type WhiteboardCollabController,
} from "./engine/collab";
import type { WhiteboardCamera, WhiteboardNode } from "./engine/schema";

const SVG_NS = "http://www.w3.org/2000/svg";
const RING_RADIUS = 9.25;
const RING_CIRCUMFERENCE = 2 * Math.PI * RING_RADIUS;

export interface WhiteboardCollabLayerHandle {
  syncFrame(
    nowMs: number,
    camera: WhiteboardCamera,
    viewportW: number,
    viewportH: number,
    nodes: readonly WhiteboardNode[],
    isDarkCanvas: boolean
  ): void;
}

export interface WhiteboardCollabLayerProps {
  controller: WhiteboardCollabController | null;
  handleRef: RefObject<WhiteboardCollabLayerHandle | null>;
  /** Loads authenticated relative `/v1/...` avatar URLs via `@comma/core` (returns null on failure). */
  loadAvatarBlob?:
    | ((avatarUrl: string, signal: AbortSignal) => Promise<Blob | null>)
    | undefined;
}

interface AvatarCacheEntry {
  state: "loading" | "ready" | "error";
  objectUrl?: string | undefined;
  controller?: AbortController | undefined;
  listeners: Set<(objectUrl: string | null) => void>;
}

const MAX_AVATAR_CACHE_ENTRIES = 64;

function initialOf(name: string): string {
  const trimmed = name.trim();
  if (!trimmed) return "?";
  const first = Array.from(trimmed)[0];
  return first ? first.toUpperCase() : "?";
}

function createAiCursorDomNode() {
  const root = document.createElement("div");
  root.className =
    "pointer-events-none absolute top-0 left-0 will-change-transform select-none";
  root.dataset.testid = "whiteboard-ai-cursor";

  // 3-layer arrow anchored strictly at (0, 0)
  const arrowWrap = document.createElement("div");
  arrowWrap.style.position = "absolute";
  arrowWrap.style.top = "0";
  arrowWrap.style.left = "0";
  arrowWrap.style.filter = "drop-shadow(0 1px 1.5px rgba(16, 24, 40, 0.30))";

  const svg = document.createElementNS(SVG_NS, "svg");
  svg.setAttribute("width", "24");
  svg.setAttribute("height", "24");
  svg.setAttribute("viewBox", "-4 -4 24 24");
  svg.setAttribute("overflow", "visible");
  svg.style.display = "block";
  svg.style.position = "absolute";
  svg.style.left = "-4px";
  svg.style.top = "-4px";

  const outerPath = document.createElementNS(SVG_NS, "path");
  outerPath.setAttribute("d", FIGMA_CURSOR_ARROW_PATH);
  outerPath.setAttribute("fill", "none");
  outerPath.setAttribute("stroke", "rgba(0, 0, 0, 0.24)");
  outerPath.setAttribute("stroke-width", "4");
  outerPath.setAttribute("stroke-linejoin", "round");
  outerPath.setAttribute("stroke-linecap", "round");

  const whitePath = document.createElementNS(SVG_NS, "path");
  whitePath.setAttribute("d", FIGMA_CURSOR_ARROW_PATH);
  whitePath.setAttribute("fill", "none");
  whitePath.setAttribute("stroke", "#FFFFFF");
  whitePath.setAttribute("stroke-width", "3");
  whitePath.setAttribute("stroke-linejoin", "round");
  whitePath.setAttribute("stroke-linecap", "round");

  const fillPath = document.createElementNS(SVG_NS, "path");
  fillPath.setAttribute("d", FIGMA_CURSOR_ARROW_PATH);
  fillPath.setAttribute("fill", "#6948EA");

  svg.appendChild(outerPath);
  svg.appendChild(whitePath);
  svg.appendChild(fillPath);
  arrowWrap.appendChild(svg);
  root.appendChild(arrowWrap);

  // Fixed 24px full-radius capsule pill
  const pill = document.createElement("div");
  pill.dataset.testid = "whiteboard-ai-cursor-pill";
  pill.style.position = "absolute";
  pill.style.top = "0";
  pill.style.left = "0";
  pill.style.height = "24px";
  pill.style.borderRadius = "12px";
  pill.style.display = "inline-flex";
  pill.style.alignItems = "center";
  pill.style.whiteSpace = "nowrap";
  pill.style.boxSizing = "border-box";
  pill.style.fontFamily =
    '-apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", sans-serif';

  // Concentric 24x24 avatar + progress ring centered strictly at (12, 12)
  const ringBox = document.createElement("div");
  ringBox.style.position = "relative";
  ringBox.style.width = "24px";
  ringBox.style.height = "24px";
  ringBox.style.flexShrink = "0";

  const avatarCircle = document.createElement("div");
  avatarCircle.style.position = "absolute";
  avatarCircle.style.left = "4px";
  avatarCircle.style.top = "4px";
  avatarCircle.style.width = "16px";
  avatarCircle.style.height = "16px";
  avatarCircle.style.borderRadius = "9999px";
  avatarCircle.style.overflow = "hidden";
  avatarCircle.style.display = "flex";
  avatarCircle.style.alignItems = "center";
  avatarCircle.style.justifyContent = "center";
  avatarCircle.style.fontSize = "9px";
  avatarCircle.style.fontWeight = "600";
  avatarCircle.style.lineHeight = "1";

  const avatarImg = document.createElement("img");
  avatarImg.alt = "";
  avatarImg.draggable = false;
  avatarImg.style.width = "100%";
  avatarImg.style.height = "100%";
  avatarImg.style.objectFit = "cover";
  avatarImg.style.display = "none";

  const avatarInitial = document.createElement("span");
  avatarInitial.style.lineHeight = "1";

  avatarCircle.appendChild(avatarImg);
  avatarCircle.appendChild(avatarInitial);

  const ringSvg = document.createElementNS(SVG_NS, "svg");
  ringSvg.setAttribute("width", "24");
  ringSvg.setAttribute("height", "24");
  ringSvg.setAttribute("viewBox", "0 0 24 24");
  ringSvg.style.position = "absolute";
  ringSvg.style.inset = "0";
  ringSvg.style.display = "block";

  const ringTrack = document.createElementNS(SVG_NS, "circle");
  ringTrack.setAttribute("cx", "12");
  ringTrack.setAttribute("cy", "12");
  ringTrack.setAttribute("r", String(RING_RADIUS));
  ringTrack.setAttribute("fill", "none");
  ringTrack.setAttribute("stroke-width", "1.5");

  const ringArc = document.createElementNS(SVG_NS, "circle");
  ringArc.setAttribute("cx", "12");
  ringArc.setAttribute("cy", "12");
  ringArc.setAttribute("r", String(RING_RADIUS));
  ringArc.setAttribute("fill", "none");
  ringArc.setAttribute("stroke-width", "1.5");
  ringArc.setAttribute("stroke-linecap", "round");

  ringSvg.appendChild(ringTrack);
  ringSvg.appendChild(ringArc);
  ringBox.appendChild(avatarCircle);
  ringBox.appendChild(ringSvg);

  // Text container (starts at x=27px when requester present: 4 + 16 + 7 = 27 -> 3px after 24px ringBox)
  const labelWrap = document.createElement("div");
  labelWrap.style.display = "inline-flex";
  labelWrap.style.alignItems = "center";
  labelWrap.style.gap = "5px";

  const workerSpan = document.createElement("span");
  workerSpan.style.fontSize = "12px";
  workerSpan.style.fontWeight = "600";
  workerSpan.style.lineHeight = "1";
  workerSpan.style.whiteSpace = "nowrap";

  const actionSpan = document.createElement("span");
  actionSpan.style.fontSize = "12px";
  actionSpan.style.fontWeight = "450";
  actionSpan.style.lineHeight = "1";
  actionSpan.style.whiteSpace = "nowrap";
  actionSpan.style.opacity = "0.84";
  actionSpan.style.display = "none";

  labelWrap.appendChild(workerSpan);
  labelWrap.appendChild(actionSpan);

  pill.appendChild(ringBox);
  pill.appendChild(labelWrap);
  root.appendChild(pill);

  return {
    root,
    fillPath,
    pill,
    ringBox,
    avatarCircle,
    avatarImg,
    avatarInitial,
    ringTrack,
    ringArc,
    labelWrap,
    workerSpan,
    actionSpan,
  };
}

type AiCursorDomEntry = ReturnType<typeof createAiCursorDomNode> & {
  lastStyleSig: string;
  lastWorkerLabel: string;
  lastActionLabel: string;
  lastAvatarSig: string;
  avatarGen: number;
  cleanupAvatarListeners: (() => void) | null;
};

function isRelativeApiAvatarUrl(url: string): boolean {
  return url.startsWith("/v1/");
}

function attachAvatarImage(entry: AiCursorDomEntry, srcUrl: string, gen: number): void {
  entry.cleanupAvatarListeners?.();
  const img = entry.avatarImg;
  const onLoad = () => {
    if (entry.avatarGen !== gen) return;
    img.style.display = "block";
    entry.avatarInitial.style.display = "none";
  };
  const onError = () => {
    if (entry.avatarGen !== gen) return;
    img.style.display = "none";
    img.removeAttribute("src");
    entry.avatarInitial.style.display = "inline";
  };
  img.addEventListener("load", onLoad);
  img.addEventListener("error", onError);
  entry.cleanupAvatarListeners = () => {
    img.removeEventListener("load", onLoad);
    img.removeEventListener("error", onError);
  };
  img.src = srcUrl;
  if (img.complete && img.naturalWidth > 0) {
    onLoad();
  }
}

function resolveCachedRelativeAvatar(
  rawUrl: string,
  cache: Map<string, AvatarCacheEntry>,
  loadAvatarBlob: (avatarUrl: string, signal: AbortSignal) => Promise<Blob | null>,
  onResolved: (objectUrl: string | null) => void
): () => void {
  const existing = cache.get(rawUrl);
  if (existing) {
    if (existing.state === "ready") {
      onResolved(existing.objectUrl ?? null);
      return () => {};
    }
    if (existing.state === "error") {
      onResolved(null);
      return () => {};
    }
    existing.listeners.add(onResolved);
    return () => {
      existing.listeners.delete(onResolved);
    };
  }

  // Bound cache size by evicting oldest resolved entry when full.
  if (cache.size >= MAX_AVATAR_CACHE_ENTRIES) {
    for (const [k, v] of cache) {
      if (v.state !== "loading") {
        if (v.objectUrl) URL.revokeObjectURL(v.objectUrl);
        cache.delete(k);
        break;
      }
    }
  }

  const controller = new AbortController();
  const item: AvatarCacheEntry = {
    state: "loading",
    controller,
    listeners: new Set([onResolved]),
  };
  cache.set(rawUrl, item);

  void loadAvatarBlob(rawUrl, controller.signal)
    .then((blob) => {
      if (controller.signal.aborted || cache.get(rawUrl) !== item) return;
      if (!blob) {
        item.state = "error";
        item.controller = undefined;
        const cbs = [...item.listeners];
        item.listeners.clear();
        for (const cb of cbs) cb(null);
        return;
      }
      const objectUrl = URL.createObjectURL(blob);
      item.state = "ready";
      item.objectUrl = objectUrl;
      item.controller = undefined;
      const cbs = [...item.listeners];
      item.listeners.clear();
      for (const cb of cbs) cb(objectUrl);
    })
    .catch(() => {
      if (controller.signal.aborted || cache.get(rawUrl) !== item) return;
      item.state = "error";
      item.controller = undefined;
      const cbs = [...item.listeners];
      item.listeners.clear();
      for (const cb of cbs) cb(null);
    });

  return () => {
    item.listeners.delete(onResolved);
  };
}

function applyCursorAppearance(
  entry: AiCursorDomEntry,
  c: AiCursorRenderSnapshot,
  avatarCache: Map<string, AvatarCacheEntry>,
  loadAvatarBlob?: (avatarUrl: string, signal: AbortSignal) => Promise<Blob | null>
): void {
  const hasRequester = c.requester !== null;
  const styleSig = `${c.colorIndex}|${hasRequester ? 1 : 0}|${c.isCompact ? 1 : 0}`;
  if (entry.lastStyleSig !== styleSig) {
    entry.lastStyleSig = styleSig;
    entry.root.dataset.aiSelf = c.isSelf ? "true" : "false";
    entry.root.dataset.aiCompact = c.isCompact ? "true" : "false";
    entry.fillPath.setAttribute("fill", c.colorHex);

    // Unified solid PAL[c] surface for all AI cursors; requester identity is shown by the concentric 16px avatar.
    entry.pill.style.backgroundColor = c.colorHex;
    entry.pill.style.color = "#FFFFFF";
    entry.pill.style.boxShadow =
      "0 1px 1px rgba(16,24,40,0.14), 0 3px 6px rgba(16,24,40,0.16), inset 0 0 0 0.5px rgba(255,255,255,0.34)";
    entry.ringArc.setAttribute("stroke", "#FFFFFF");
    entry.ringTrack.setAttribute("stroke", "rgba(255,255,255,0.30)");
    entry.avatarCircle.style.backgroundColor = "#FFFFFF";
    entry.avatarCircle.style.color = c.colorHex;

    if (!hasRequester) {
      entry.ringBox.style.display = "none";
      entry.labelWrap.style.display = "inline-flex";
      entry.labelWrap.style.marginLeft = "0";
      entry.pill.style.padding = "0 10px";
      entry.pill.style.width = "auto";
    } else if (c.isCompact) {
      entry.ringBox.style.display = "block";
      entry.labelWrap.style.display = "none";
      entry.pill.style.padding = "0";
      entry.pill.style.width = "24px";
    } else {
      entry.ringBox.style.display = "block";
      entry.labelWrap.style.display = "inline-flex";
      entry.labelWrap.style.marginLeft = "3px";
      entry.pill.style.padding = "0 10px 0 0";
      entry.pill.style.width = "auto";
    }
  }

  if (entry.lastWorkerLabel !== c.workerLabel) {
    entry.lastWorkerLabel = c.workerLabel;
    entry.workerSpan.textContent = c.workerLabel;
  }

  if (entry.lastActionLabel !== c.actionLabel) {
    entry.lastActionLabel = c.actionLabel;
    entry.actionSpan.textContent = c.actionLabel;
    entry.actionSpan.style.display = c.actionLabel ? "inline" : "none";
  }

  const avatarSig = c.requester
    ? `${c.requester.avatar_url ?? ""}|${c.requester.name}`
    : "";
  if (entry.lastAvatarSig !== avatarSig) {
    entry.lastAvatarSig = avatarSig;
    entry.avatarGen += 1;
    const gen = entry.avatarGen;
    entry.cleanupAvatarListeners?.();
    entry.cleanupAvatarListeners = null;

    // Always keep initial visible until <img> finishes loading; onerror falls back cleanly.
    entry.avatarInitial.textContent = c.requester ? initialOf(c.requester.name) : "";
    entry.avatarInitial.style.display = "inline";
    entry.avatarImg.style.display = "none";
    entry.avatarImg.removeAttribute("src");

    const rawUrl = c.requester?.avatar_url?.trim();
    if (rawUrl) {
      if (isRelativeApiAvatarUrl(rawUrl)) {
        if (loadAvatarBlob) {
          const cancelPending = resolveCachedRelativeAvatar(
            rawUrl,
            avatarCache,
            loadAvatarBlob,
            (objectUrl) => {
              if (entry.avatarGen !== gen || !objectUrl) return;
              attachAvatarImage(entry, objectUrl, gen);
            }
          );
          if (entry.avatarGen === gen && !entry.cleanupAvatarListeners) {
            entry.cleanupAvatarListeners = cancelPending;
          }
        }
      } else {
        attachAvatarImage(entry, rawUrl, gen);
      }
    }
  }
}

export const WhiteboardAiCursorsLayer = memo(function WhiteboardAiCursorsLayer({
  controller,
  handleRef,
  loadAvatarBlob,
}: WhiteboardCollabLayerProps) {
  const provenanceSvgRef = useRef<SVGSVGElement>(null);
  const ghostsHostRef = useRef<HTMLDivElement>(null);
  const cursorsHostRef = useRef<HTMLDivElement>(null);
  const cursorPoolRef = useRef(new Map<string, AiCursorDomEntry>());
  const provenancePoolRef = useRef(new Map<string, SVGPathElement>());
  const ghostPoolRef = useRef(new Map<string, HTMLDivElement>());
  const avatarCacheRef = useRef(new Map<string, AvatarCacheEntry>());
  const loadAvatarBlobRef = useRef(loadAvatarBlob);
  loadAvatarBlobRef.current = loadAvatarBlob;

  useEffect(() => {
    const cursorPool = cursorPoolRef.current;
    const provenancePool = provenancePoolRef.current;
    const ghostPool = ghostPoolRef.current;
    const avatarCache = avatarCacheRef.current;
    return () => {
      for (const entry of cursorPool.values()) {
        entry.cleanupAvatarListeners?.();
        entry.root.remove();
      }
      cursorPool.clear();
      for (const p of provenancePool.values()) p.remove();
      provenancePool.clear();
      for (const el of ghostPool.values()) el.remove();
      ghostPool.clear();
      for (const cached of avatarCache.values()) {
        cached.controller?.abort();
        cached.listeners.clear();
        if (cached.objectUrl) URL.revokeObjectURL(cached.objectUrl);
      }
      avatarCache.clear();
    };
  }, []);

  useImperativeHandle(
    handleRef,
    () => ({
      syncFrame(nowMs, camera, viewportW, viewportH, nodes, isDarkCanvas) {
        if (!controller) return;
        const reducedMotion = isReducedMotionEnabled();
        const { cursors, provenanceLines } = controller.computeAiFrame(
          nowMs,
          camera,
          viewportW,
          viewportH,
          nodes,
          reducedMotion
        );

        // 1. Provenance rounded-elbow dashed lines (pooled SVG paths)
        const provSvg = provenanceSvgRef.current;
        if (provSvg) {
          const activeProvIds = new Set<string>();
          for (const line of provenanceLines) {
            activeProvIds.add(line.id);
            let pathEl = provenancePoolRef.current.get(line.id);
            if (!pathEl) {
              pathEl = document.createElementNS(SVG_NS, "path");
              pathEl.setAttribute("fill", "none");
              pathEl.setAttribute("stroke-width", "1.5");
              pathEl.setAttribute("stroke-dasharray", "3 4");
              pathEl.setAttribute("stroke-linecap", "round");
              pathEl.setAttribute("stroke-linejoin", "round");
              pathEl.dataset.testid = `whiteboard-ai-provenance-${line.id}`;
              provenancePoolRef.current.set(line.id, pathEl);
              provSvg.appendChild(pathEl);
            }
            pathEl.setAttribute("d", line.pathD);
            pathEl.setAttribute(
              "stroke",
              isDarkCanvas ? line.darkColorHex : line.colorHex
            );
            pathEl.setAttribute("opacity", line.opacity.toFixed(3));
          }
          for (const [id, pathEl] of provenancePoolRef.current) {
            if (!activeProvIds.has(id)) {
              pathEl.remove();
              provenancePoolRef.current.delete(id);
            }
          }
        }

        // 2. Multi-AI cursors (GPU translate3d + concentric SVG arc, zero React re-renders)
        const cursorsHost = cursorsHostRef.current;
        if (cursorsHost) {
          const activeIds = new Set<string>();
          for (const c of cursors) {
            activeIds.add(c.id);
            let entry = cursorPoolRef.current.get(c.id);
            if (!entry) {
              const created = createAiCursorDomNode();
              entry = {
                ...created,
                lastStyleSig: "",
                lastWorkerLabel: "\0",
                lastActionLabel: "\0",
                lastAvatarSig: "\0",
                avatarGen: 0,
                cleanupAvatarListeners: null,
              };
              entry.root.dataset.activityId = c.id;
              cursorPoolRef.current.set(c.id, entry);
              cursorsHost.appendChild(entry.root);
            }

            applyCursorAppearance(
              entry,
              c,
              avatarCacheRef.current,
              loadAvatarBlobRef.current
            );

            entry.root.style.transform = `translate3d(${c.tipX.toFixed(1)}px, ${c.tipY.toFixed(1)}px, 0)`;
            entry.root.style.opacity = c.opacity.toFixed(3);
            entry.pill.style.transform = `translate3d(${c.pillOffsetX.toFixed(1)}px, ${c.pillOffsetY.toFixed(1)}px, 0)`;

            if (c.requester !== null) {
              const dashLen =
                Math.max(0, Math.min(1, c.ringProgress)) * RING_CIRCUMFERENCE;
              entry.ringArc.setAttribute(
                "stroke-dasharray",
                `${dashLen.toFixed(2)} ${RING_CIRCUMFERENCE.toFixed(2)}`
              );
              entry.ringArc.setAttribute(
                "transform",
                `rotate(${(c.ringRotationDeg - 90).toFixed(1)} 12 12)`
              );
            }
          }

          for (const [id, entry] of cursorPoolRef.current) {
            if (!activeIds.has(id)) {
              entry.cleanupAvatarListeners?.();
              entry.root.remove();
              cursorPoolRef.current.delete(id);
            }
          }
        }

        // 3. Concurrent drag dashed ghost outlines (pooled DOM nodes)
        const ghostsHost = ghostsHostRef.current;
        if (ghostsHost) {
          const ghosts: RemoteDragGhost[] = controller.getRemoteDragGhosts(nowMs);
          const activeKeys = new Set<string>();
          for (const g of ghosts) {
            const key = `${g.nodeId}::${g.connId}`;
            activeKeys.add(key);
            let el = ghostPoolRef.current.get(key);
            if (!el) {
              el = document.createElement("div");
              el.className =
                "pointer-events-none absolute top-0 left-0 will-change-transform";
              el.dataset.testid = `whiteboard-drag-ghost-${g.nodeId}-${g.connId}`;
              el.style.borderRadius = "4px";
              ghostPoolRef.current.set(key, el);
              ghostsHost.appendChild(el);
            }
            const tl = worldToScreen(camera, g.x, g.y);
            const sw = Math.max(1, g.w * camera.zoom);
            const sh = Math.max(1, g.h * camera.zoom);
            el.style.transform = `translate3d(${tl.x.toFixed(1)}px, ${tl.y.toFixed(1)}px, 0)`;
            el.style.width = `${sw.toFixed(1)}px`;
            el.style.height = `${sh.toFixed(1)}px`;
            el.style.border = `1.5px dashed ${g.colorHex}`;
            el.style.backgroundColor = `color-mix(in srgb, ${g.colorHex} 10%, transparent)`;
          }
          for (const [key, el] of ghostPoolRef.current) {
            if (!activeKeys.has(key)) {
              el.remove();
              ghostPoolRef.current.delete(key);
            }
          }
        }
      },
    }),
    [controller]
  );

  return (
    <div
      className="pointer-events-none absolute inset-0 z-15 overflow-hidden will-change-transform [contain:layout_style]"
      data-testid="whiteboard-collab-layer"
    >
      <svg
        ref={provenanceSvgRef}
        aria-hidden
        className="pointer-events-none absolute inset-0 size-full overflow-visible"
        data-testid="whiteboard-ai-provenance-layer"
      />
      <div ref={ghostsHostRef} />
      <div ref={cursorsHostRef} />
    </div>
  );
});

export const WhiteboardCollabLayer = WhiteboardAiCursorsLayer;
